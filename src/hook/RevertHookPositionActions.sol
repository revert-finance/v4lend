// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.30;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import {IPermit2} from "@uniswap/v4-periphery/lib/permit2/src/interfaces/IPermit2.sol";

import {ILiquidityCalculator} from "../shared/math/LiquidityCalculator.sol";
import {IVault} from "../vault/interfaces/IVault.sol";
import {IV4Oracle} from "../oracle/interfaces/IV4Oracle.sol";
import {AutoRangeLib} from "../shared/planning/AutoRangeLib.sol";
import {RevertHookCollectActions} from "./RevertHookCollectActions.sol";
import {IHookRouteController} from "./interfaces/IHookRouteController.sol";
import {RevertHookActionBase} from "./RevertHookActionBase.sol";
import {RevertHookSwapActions} from "./RevertHookSwapActions.sol";

/// @title RevertHookPositionActions
/// @notice Contains auto-exit, auto-range, and auto-compound functions for RevertHook (called via delegatecall)
contract RevertHookPositionActions is RevertHookActionBase {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    RevertHookCollectActions public immutable collectActions;

    constructor(
        IPermit2 _permit2,
        IV4Oracle _v4Oracle,
        ILiquidityCalculator _liquidityCalculator,
        IHookRouteController _hookRouteController,
        RevertHookSwapActions _swapActions
    ) RevertHookActionBase(_permit2, _v4Oracle, _liquidityCalculator, _hookRouteController, _swapActions) {
        collectActions = new RevertHookCollectActions(_permit2, _v4Oracle, _liquidityCalculator, _hookRouteController, _swapActions);
    }

    // ==================== Auto Exit ====================

    /// @notice Executes auto-exit for a position when trigger conditions are met
    /// @dev For vault positions with debt, repays debt before sending remaining tokens to owner
    /// @param poolKey The pool key for the position
    /// @param tokenId The token ID of the position
    /// @param isUpperTrigger True if triggered by upper tick, false if lower tick
    function autoExit(PoolKey calldata poolKey, uint256 tokenId, bool isUpperTrigger) external {
        _requireAuthorization(poolKey, tokenId);

        address owner = _getOwner(tokenId, false);
        address beneficiary = owner;
        uint256 debtShares;

        // Check if this is a vault position with debt
        if (_vaults[owner]) {
            beneficiary = IVault(owner).ownerOf(tokenId);
            debtShares = IVault(owner).loans(tokenId);
            if (debtShares > 0) {
                // The config was validated against the owner at the time it was set; a directly
                // held NFT can be deposited into any vault afterwards without the hook seeing it.
                // If that vault's asset is neither pool currency the debt cannot be repaid out of
                // the proceeds, and removing the collateral would only fail the vault's health
                // check after a pointless swap (V4LE-51). Skip before touching anything, say why,
                // and retire the config: its trigger nodes are already gone, and re-arming it on
                // the next add would be refused for this vault anyway. Zero-debt exits still run.
                address lendAsset = IVault(owner).asset();
                (, bool lendInPool) = _lendCurrency(poolKey, lendAsset);
                if (!lendInPool) {
                    emit AutoExitIncompatibleVaultAsset(tokenId, owner, lendAsset);
                    emit HookActionFailed(tokenId, Mode.AUTO_EXIT);
                    _disablePosition(tokenId);
                    return;
                }
            }
        }

        // Remove all liquidity and collect fees
        (Currency currency0, Currency currency1, uint256 amount0, uint256 amount1) =
            _decreaseLiquidity(poolKey, tokenId, false);
        if (amount0 == 0 && amount1 == 0) {
            emit HookActionFailed(tokenId, Mode.AUTO_EXIT);
            return;
        }

        if (debtShares > 0) {
            _autoExitWithDebtRepayment(
                tokenId, poolKey, IVault(owner), beneficiary, isUpperTrigger, currency0, currency1, amount0, amount1
            );
            return;
        }

        // No debt case: swap based on trigger direction and send to owner
        if (_shouldSwapOnAutoExit(tokenId, isUpperTrigger)) {
            bool swapZeroForOne = !isUpperTrigger;
            uint256 swapAmount = swapZeroForOne ? amount0 : amount1;
            BalanceDelta swapDelta = _executeSwap(poolKey, swapZeroForOne, swapAmount, tokenId, Mode.AUTO_EXIT);
            (amount0, amount1) = _applyBalanceDelta(swapDelta, amount0, amount1);
        }

        _finishAutoExit(tokenId, currency0, currency1, amount0, amount1, beneficiary);
    }

    function _finishAutoExit(
        uint256 tokenId,
        Currency currency0,
        Currency currency1,
        uint256 amount0,
        uint256 amount1,
        address beneficiary
    ) internal {
        _sendLeftoverTokens(tokenId, currency0, currency1, beneficiary);
        _disablePosition(tokenId);

        emit AutoExit(tokenId, currency0, currency1, amount0, amount1);
    }

    /// @notice Handles auto-exit for vault positions with outstanding debt
    /// @dev Swaps to lend asset and repays debt, respecting the trigger direction for final token
    function _autoExitWithDebtRepayment(
        uint256 tokenId,
        PoolKey memory poolKey,
        IVault vault,
        address beneficiary,
        bool isUpperTrigger,
        Currency currency0,
        Currency currency1,
        uint256 amount0,
        uint256 amount1
    ) internal {
        address lendAsset = vault.asset();
        (Currency lendToken,) = _lendCurrency(poolKey, lendAsset);
        bool swapOnExit = _shouldSwapOnAutoExit(tokenId, isUpperTrigger);

        (uint256 currentDebt,,,,) = vault.loanInfo(tokenId);

        bool sellToken0 = lendToken == currency1;
        uint256 lendAmount = sellToken0 ? amount1 : amount0;
        uint256 availableInput = sellToken0 ? amount0 : amount1;
        if (lendAmount < currentDebt && availableInput != 0) {
            (PoolKey memory route, bool samePool) = _resolveSwapPool(poolKey, sellToken0);
            if (!samePool) _validateSwapPoolPrice(route);
            (bool ok, bytes memory data) = address(swapActions).delegatecall(abi.encodeCall(
                swapActions.executeSwapExactOut, (route, sellToken0, currentDebt - lendAmount, availableInput, tokenId)
            ));
            BalanceDelta delta;
            if (ok) {
                delta = abi.decode(data, (BalanceDelta));
            } else if (bytes4(data) == RevertHookSwapActions.ExactOutputInputExceeded.selector) {
                delta = _executeSwapResolved(route, sellToken0, availableInput, tokenId, Mode.AUTO_EXIT, !samePool);
            } else {
                assembly ("memory-safe") { revert(add(data, 32), mload(data)) }
            }
            (amount0, amount1) = _applyBalanceDelta(delta, amount0, amount1);
            lendAmount = sellToken0 ? amount1 : amount0;
        }
        uint256 paid = _repayDebtToVault(tokenId, vault, lendToken, lendAsset, lendAmount, currentDebt);
        if (sellToken0) amount1 -= paid;
        else amount0 -= paid;

        if (swapOnExit) {
            // Match debt-free exits: upper -> token0, lower -> token1. Consolidate the
            // non-target balance even when repayment did not require an initial swap.
            bool swapZeroForOne = !isUpperTrigger;
            uint256 remainingInput = swapZeroForOne ? amount0 : amount1;
            uint256 remainingDebt = currentDebt - paid;
            if (swapZeroForOne != sellToken0 && remainingDebt != 0) {
                remainingInput = remainingInput > remainingDebt ? remainingInput - remainingDebt : 0;
            }
            if (remainingInput != 0) {
                BalanceDelta delta = _executeSwap(poolKey, swapZeroForOne, remainingInput, tokenId, Mode.AUTO_EXIT);
                (amount0, amount1) = _applyBalanceDelta(delta, amount0, amount1);
            }
            if (remainingDebt != 0) {
                (remainingDebt,,,,) = vault.loanInfo(tokenId);
                _repayDebtToVault(tokenId, vault, lendToken, lendAsset, sellToken0 ? amount1 : amount0, remainingDebt);
            }
        }

        _finishAutoExit(tokenId, currency0, currency1, amount0, amount1, beneficiary);
    }

    function _shouldSwapOnAutoExit(uint256 tokenId, bool isUpperTrigger) internal view returns (bool) {
        return isUpperTrigger
            ? _positionConfigs[tokenId].autoExitSwapOnUpperTrigger
            : _positionConfigs[tokenId].autoExitSwapOnLowerTrigger;
    }

    // ==================== Auto Range ====================

    /// @notice Executes auto-range for a position when trigger conditions are met
    /// @param poolKey The pool key for the position
    /// @param tokenId The token ID of the position
    function autoRange(PoolKey calldata poolKey, uint256 tokenId) external {
        _requireAuthorization(poolKey, tokenId);
        (, PositionInfo oldPositionInfo) = positionManager.getPoolAndPositionInfo(tokenId);

        // Calculate new tick range based on current tick
        (int24 newTickLower, int24 newTickUpper) = AutoRangeLib.plan(
            _getCurrentTick(poolKey.toId()),
            poolKey.tickSpacing,
            _positionConfigs[tokenId].autoRangeLowerDelta,
            _positionConfigs[tokenId].autoRangeUpperDelta
        );

        // Both should already be rejected at configuration time; the clamp at a TickMath bound can
        // collapse the range or reproduce the current one for an edge position (V4LE-74).
        if (
            !AutoRangeLib.isValidRange(newTickLower, newTickUpper)
                || AutoRangeLib.isSameRange(
                    oldPositionInfo.tickLower(), oldPositionInfo.tickUpper(), newTickLower, newTickUpper
                )
        ) {
            revert InvalidConfig();
        }

        // Remove all liquidity from current position
        (Currency currency0, Currency currency1, uint256 amount0, uint256 amount1) =
            _decreaseLiquidity(poolKey, tokenId, false);
        if (amount0 == 0 && amount1 == 0) {
            emit HookActionFailed(tokenId, Mode.AUTO_RANGE);
            return;
        }

        // Swap to optimal ratio for new range
        (amount0, amount1) =
            _calculateAndSwap(tokenId, poolKey, newTickLower, newTickUpper, amount0, amount1, Mode.AUTO_RANGE);

        address owner = _getOwner(tokenId, false);
        address beneficiary = _vaults[owner] ? IVault(owner).ownerOf(tokenId) : owner;

        // Approve tokens and mint new position
        _approvePair(currency0, currency1, amount0, amount1);
        (
            uint256 newTokenId,,
            // forge-lint: disable-next-line(unsafe-typecast)
        ) = _mintPosition(poolKey, newTickLower, newTickUpper, uint128(amount0), uint128(amount1), owner);

        if (newTokenId == 0) {
            // If remint fails, restore liquidity on the original position without re-arming the consumed trigger.
            (amount0, amount1) = _calculateAndSwap(
                tokenId,
                poolKey,
                oldPositionInfo.tickLower(),
                oldPositionInfo.tickUpper(),
                amount0,
                amount1,
                Mode.AUTO_RANGE
            );
            _approvePair(currency0, currency1, amount0, amount1);
            (
                uint256 restored0,
                uint256 restored1
                // forge-lint: disable-next-line(unsafe-typecast)
            ) = _increaseLiquidity(tokenId, poolKey, oldPositionInfo, uint128(amount0), uint128(amount1));
            _sendLeftoverTokens(tokenId, currency0, currency1, beneficiary);
            if (restored0 > 0 || restored1 > 0) {
                _removePositionTriggers(tokenId, poolKey);
                _deactivatePosition(tokenId);
            } else {
                _disablePosition(tokenId);
            }
            emit HookActionFailed(tokenId, Mode.AUTO_RANGE);
            return;
        }

        // Send leftover tokens and copy config to new position
        _sendLeftoverTokens(tokenId, currency0, currency1, beneficiary);
        _migrateRemintedPosition(tokenId, newTokenId);

        emit AutoRange(tokenId, newTokenId, currency0, currency1, amount0, amount1);
    }

}
