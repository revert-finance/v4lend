// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.30;

import {NativeAssetLib} from "../shared/NativeAssetLib.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import {IPermit2} from "@uniswap/v4-periphery/lib/permit2/src/interfaces/IPermit2.sol";

import {ILiquidityCalculator} from "../shared/math/LiquidityCalculator.sol";
import {IVault} from "../vault/interfaces/IVault.sol";
import {IV4Oracle} from "../oracle/interfaces/IV4Oracle.sol";
import {PositionModeFlags} from "./lib/PositionModeFlags.sol";
import {IHookRouteController} from "./interfaces/IHookRouteController.sol";
import {RevertHookActionBase} from "./RevertHookActionBase.sol";
import {RevertHookSwapActions} from "./RevertHookSwapActions.sol";

/// @title RevertHookCollectActions
/// @notice Collects and reinvests or harvests position fees through hook delegatecalls
contract RevertHookCollectActions is RevertHookActionBase {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    address private immutable _selfAddress = address(this);

    constructor(
        IPermit2 _permit2,
        IV4Oracle _v4Oracle,
        ILiquidityCalculator _liquidityCalculator,
        IHookRouteController _hookRouteController,
        RevertHookSwapActions _swapActions
    ) RevertHookActionBase(_permit2, _v4Oracle, _liquidityCalculator, _hookRouteController, _swapActions) {}

    /// @notice Exclude uncollected fees earned before this activation from the next protocol charge.
    function checkpointActivation(uint256 tokenId, PoolKey calldata key) external {
        if (address(this) == _selfAddress) revert Unauthorized();
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(tokenId);
        _inactiveFees[tokenId] = _uncollectedFees(tokenId, key, info);
    }

    /// @notice Freeze the active interval even when an action could not touch liquidity.
    /// @dev The dispatcher may run with the manager unlocked or without NFT approval.
    ///      Recording the obligation leaves settlement to the next liquidity touch.
    function checkpointDeactivation(uint256 tokenId, uint16 feeBps) external {
        if (address(this) == _selfAddress) revert Unauthorized();
        (PoolKey memory key, PositionInfo info) = positionManager.getPoolAndPositionInfo(tokenId);
        _checkpointDeactivation(tokenId, key, info, feeBps);
    }

    function _checkpointDeactivation(uint256 tokenId, PoolKey memory key, PositionInfo info, uint16 feeBps) private {
        PendingProtocolFee memory gross = _uncollectedFees(tokenId, key, info);
        PendingProtocolFee memory exempt = _inactiveFees[tokenId];
        PendingProtocolFee storage pending = _pendingProtocolFees[tokenId];
        uint128 fee0 = gross.amount0 > exempt.amount0
            ? uint128(uint256(gross.amount0 - exempt.amount0) * feeBps / 10_000) : 0;
        uint128 fee1 = gross.amount1 > exempt.amount1
            ? uint128(uint256(gross.amount1 - exempt.amount1) * feeBps / 10_000) : 0;
        if (fee0 != 0 || fee1 != 0) {
            pending.amount0 += fee0;
            pending.amount1 += fee1;
            emit ProtocolFeeDeferred(tokenId, key.currency0, key.currency1, pending.amount0, pending.amount1);
        }
        delete _inactiveFees[tokenId];
        _positionStates[tokenId].accumulatedActiveTime = 0;
        _positionStates[tokenId].lastCollect = uint32(block.timestamp);
    }

    function _uncollectedFees(uint256 tokenId, PoolKey memory key, PositionInfo info)
        private view returns (PendingProtocolFee memory fees)
    {
        (uint128 liquidity, uint256 last0, uint256 last1) = StateLibrary.getPositionInfo(
            poolManager, key.toId(), address(positionManager), info.tickLower(), info.tickUpper(), bytes32(tokenId));
        // Removal or burn already realized all fees for this position.
        if (liquidity == 0) return fees;
        (uint256 now0, uint256 now1) = StateLibrary.getFeeGrowthInside(poolManager, key.toId(), info.tickLower(), info.tickUpper());
        // PoolManager accumulates fee growth modulo 2**256.
        unchecked {
            fees.amount0 = uint128(FullMath.mulDiv(now0 - last0, liquidity, 1 << 128));
            fees.amount1 = uint128(FullMath.mulDiv(now1 - last1, liquidity, 1 << 128));
        }
    }

    /// @notice Settle fees before an active position's owner disables automation.
    /// @dev Disabling must always be possible, so this never reverts on the collect's account.
    ///      The fee-only collect (INCREASE(0) + TAKE_PAIR, run directly or inside a vault
    ///      transform) pays the protocol cut for the active interval and the net fees to the
    ///      owner. When it cannot run - the hook's NFT approval was revoked, the vault refuses or
    ///      fails the transform (no transform approval, liquidation in progress, health check),
    ///      the carried fee exceeds the uncollected fees so the collect's delta would go negative,
    ///      or a foreign PositionManager delta is outstanding - the active interval is crystallised
    ///      into the carried fee instead (same as a dispatch that disarms the position) and settles
    ///      on the position's next liquidity touch. Either way the fee clock stops here.
    /// @param feeBps The protocol's LP fee cut, for the crystallised fallback
    function settleOnDisable(uint256 tokenId, PoolKey calldata key, uint16 feeBps) external {
        if (address(this) == _selfAddress) revert Unauthorized();
        // A liquidity touch has already settled this interval if neither fee-growth
        // accumulator changed. No NFT approval is necessary in that case.
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(tokenId);
        (uint128 liquidity, uint256 last0, uint256 last1) = StateLibrary.getPositionInfo(
            poolManager, key.toId(), address(positionManager), info.tickLower(), info.tickUpper(), bytes32(tokenId));
        if (liquidity == 0) return;
        (uint256 now0, uint256 now1) = StateLibrary.getFeeGrowthInside(poolManager, key.toId(), info.tickLower(), info.tickUpper());
        if (last0 == now0 && last1 == now1) return;
        address owner = _getOwner(tokenId, false);
        bool settled;
        if (_vaults[owner]) {
            _setHookTransformToken(tokenId);
            // A failed transform rolls the collect back in full; the transform entry reverts on a
            // collect it could not run so that outcome lands here as well.
            try IVault(owner).transform(tokenId, address(this), abi.encodeCall(this.settleDisableForVault, (tokenId, key)))
                returns (uint256) {
                settled = true;
            } catch {}
            _setHookTransformToken(0);
        } else {
            settled = _collectOnDisable(tokenId, key, owner);
        }
        if (!settled) _checkpointDeactivation(tokenId, key, info, feeBps);
    }

    function settleDisableForVault(uint256 tokenId, PoolKey calldata key) external {
        _requireAuthorization(key, tokenId);
        if (!_collectOnDisable(tokenId, key, _getOwner(tokenId, true))) revert InvalidConfig();
    }

    /// @dev Fee-only collect paid out to `recipient`. Returns false, with nothing changed, when the
    ///      PositionManager batch could not run (see settleOnDisable for the cases).
    function _collectOnDisable(uint256 tokenId, PoolKey calldata key, address recipient) private returns (bool) {
        uint256 before0 = key.currency0.balanceOfSelf();
        uint256 before1 = key.currency1.balanceOfSelf();
        bytes memory actions = abi.encodePacked(uint8(Actions.INCREASE_LIQUIDITY), uint8(Actions.TAKE_PAIR));
        bytes memory primary = abi.encode(tokenId, uint256(0), type(uint128).max, type(uint128).max, bytes(""));
        if (TransientStateLibrary.isUnlocked(poolManager)) {
            // Inside a third party's unlock: the shared builder refuses a foreign delta and catches a
            // failed batch; a take the hook cannot receive surfaces as a revert, caught here too.
            (bool ok, bytes memory result) = address(swapActions).delegatecall(abi.encodeCall(
                swapActions.modifyLiquiditiesWithPair, (positionManager, actions, primary, key.currency0, key.currency1, 0)
            ));
            if (!ok || !abi.decode(result, (bool))) return false;
        } else {
            bytes[] memory params = new bytes[](2);
            params[0] = primary;
            params[1] = abi.encode(key.currency0, key.currency1, address(this));
            try positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp) {}
            catch {
                return false;
            }
        }
        uint256 paid0 = key.currency0.balanceOfSelf() - before0;
        uint256 paid1 = key.currency1.balanceOfSelf() - before1;
        NativeAssetLib.payWrapped(weth, key.currency0, recipient, paid0);
        NativeAssetLib.payWrapped(weth, key.currency1, recipient, paid1);
        emit SendLeftoverTokens(tokenId, key.currency0, key.currency1, paid0, paid1, recipient);
        return true;
    }

    // ==================== Auto Collect ====================

    /// @notice Auto-collects fees from multiple positions
    /// @param tokenIds Array of token IDs to collect from
    function autoCollect(uint256[] calldata tokenIds) external {
        address caller = msg.sender;
        uint256 length = tokenIds.length;
        for (uint256 i; i < length;) {
            uint256 tokenId = tokenIds[i];
            address owner = _getOwner(tokenId, false);
            if (_vaults[owner]) {
                IVault(owner)
                    .transform(tokenId, address(this), abi.encodeCall(this.autoCollectForVault, (tokenId, caller)));
            } else {
                poolManager.unlock(abi.encode(UnlockAction.AUTO_COLLECT, tokenId, caller));
            }
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Auto-collect callback for vault-owned positions
    /// @param tokenId The token ID to collect from
    /// @param caller The original caller (for rewards)
    function autoCollectForVault(uint256 tokenId, address caller) external {
        if (!_vaults[msg.sender]) revert Unauthorized();
        _validateCaller(positionManager, tokenId);
        poolManager.unlock(abi.encode(UnlockAction.AUTO_COLLECT, tokenId, caller));
    }

    /// @notice Executes the auto-collect logic (called from unlockCallback)
    /// @param tokenId The token ID to collect from
    /// @param caller The original caller (for rewards)
    function executeAutoCollect(uint256 tokenId, address caller) external {
        PositionConfig storage config = _positionConfigs[tokenId];
        AutoCollectMode collectMode = config.autoCollectMode;

        // Skip if collect is disabled or position is not active
        if (collectMode == AutoCollectMode.NONE || !PositionModeFlags.hasAutoCollect(config.modeFlags) || !_isActivated(tokenId)) {
            return;
        }

        (PoolKey memory poolKey, PositionInfo positionInfo) = positionManager.getPoolAndPositionInfo(tokenId);

        if (address(poolKey.hooks) != address(this) || positionInfo.hasSubscriber()) return;

        _validateSwapPoolPrice(poolKey);

        // Collect fees only (no liquidity removal)
        (,, uint256 fees0, uint256 fees1) = _decreaseLiquidity(poolKey, tokenId, true);
        if (fees0 == 0 && fees1 == 0) return;

        // Process based on collect mode
        if (collectMode == AutoCollectMode.AUTO_COLLECT) {
            // Swap to optimal ratio and add back as liquidity
            (fees0, fees1) = _calculateAndSwap(
                tokenId, poolKey, positionInfo.tickLower(), positionInfo.tickUpper(), fees0, fees1, Mode.AUTO_COLLECT
            );
        } else if (collectMode == AutoCollectMode.HARVEST_TOKEN_0 || collectMode == AutoCollectMode.HARVEST_TOKEN_1) {
            // Swap everything into the harvested token
            bool zeroForOne = collectMode == AutoCollectMode.HARVEST_TOKEN_1;
            (fees0, fees1) = _applyBalanceDelta(
                _executeSwap(poolKey, zeroForOne, zeroForOne ? fees0 : fees1, tokenId, Mode.AUTO_COLLECT), fees0, fees1
            );
        }
        // HARVEST_TOKENS mode: no swap needed, fees are sent directly to owner

        // Pay rewards to caller
        uint256 reward0 = fees0 * _AUTO_COLLECT_REWARD_BPS / 10000;
        uint256 reward1 = fees1 * _AUTO_COLLECT_REWARD_BPS / 10000;
        if (collectMode == AutoCollectMode.AUTO_COLLECT) {
            fees0 -= reward0;
            fees1 -= reward1;
            _approvePair(poolKey.currency0, poolKey.currency1, fees0, fees1);
            _increaseLiquidity(tokenId, poolKey, positionInfo, uint128(fees0), uint128(fees1));
        }

        NativeAssetLib.payWrapped(weth, poolKey.currency0, caller, reward0);
        NativeAssetLib.payWrapped(weth, poolKey.currency1, caller, reward1);
        emit SendRewards(tokenId, poolKey.currency0, poolKey.currency1, reward0, reward1, caller);
        // Send remaining tokens to owner
        _sendLeftoverTokens(tokenId, poolKey.currency0, poolKey.currency1, _getOwner(tokenId, true));
    }


}
