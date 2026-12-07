// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.30;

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

    constructor(
        IPermit2 _permit2,
        IV4Oracle _v4Oracle,
        ILiquidityCalculator _liquidityCalculator,
        IHookRouteController _hookRouteController,
        RevertHookSwapActions _swapActions
    ) RevertHookActionBase(_permit2, _v4Oracle, _liquidityCalculator, _hookRouteController, _swapActions) {}

    /// @notice Settle fees before an active position's owner disables automation.
    function settleOnDisable(uint256 tokenId, PoolKey calldata key) external {
        // A liquidity touch has already settled this interval if neither fee-growth
        // accumulator changed. No NFT approval is necessary in that case.
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(tokenId);
        (uint128 liquidity, uint256 last0, uint256 last1) = StateLibrary.getPositionInfo(
            poolManager, key.toId(), address(positionManager), info.tickLower(), info.tickUpper(), bytes32(tokenId));
        if (liquidity == 0) return;
        (uint256 now0, uint256 now1) = StateLibrary.getFeeGrowthInside(poolManager, key.toId(), info.tickLower(), info.tickUpper());
        if (last0 == now0 && last1 == now1) return;
        address owner = _getOwner(tokenId, false);
        if (_vaults[owner]) {
            _setHookTransformToken(tokenId);
            IVault(owner).transform(tokenId, address(this), abi.encodeCall(this.settleDisableForVault, (tokenId, key)));
            _setHookTransformToken(0);
        } else {
            _collectOnDisable(tokenId, key, owner);
        }
    }

    function settleDisableForVault(uint256 tokenId, PoolKey calldata key) external {
        _requireAuthorization(key, tokenId);
        _collectOnDisable(tokenId, key, _getOwner(tokenId, true));
    }

    function _collectOnDisable(uint256 tokenId, PoolKey calldata key, address recipient) private {
        bytes memory actions = abi.encodePacked(uint8(Actions.INCREASE_LIQUIDITY), uint8(Actions.TAKE_PAIR));
        bytes memory primary = abi.encode(tokenId, uint256(0), type(uint128).max, type(uint128).max, bytes(""));
        if (TransientStateLibrary.isUnlocked(poolManager)) {
            if (!_modifyLiquiditiesWithPair(actions, primary, key.currency0, key.currency1, 0)) revert InvalidConfig();
        } else {
            bytes[] memory params = new bytes[](2);
            params[0] = primary;
            params[1] = abi.encode(key.currency0, key.currency1, address(this));
            positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);
        }
        _sendLeftoverTokens(tokenId, key.currency0, key.currency1, recipient);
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

        if (address(poolKey.hooks) != address(this)) return;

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
        (fees0, fees1) = _payCollectRewards(tokenId, poolKey.currency0, poolKey.currency1, fees0, fees1, caller);

        if (collectMode == AutoCollectMode.AUTO_COLLECT) {
            _approvePair(poolKey.currency0, poolKey.currency1, fees0, fees1);
            // forge-lint: disable-next-line(unsafe-typecast)
            _increaseLiquidity(tokenId, poolKey, positionInfo, uint128(fees0), uint128(fees1));
        }

        // Send remaining tokens to owner
        _sendLeftoverTokens(tokenId, poolKey.currency0, poolKey.currency1, _getOwner(tokenId, true));
    }

    // ==================== Internal Helpers ====================

    /// @notice Pays collect rewards to the caller
    function _payCollectRewards(
        uint256 tokenId,
        Currency currency0,
        Currency currency1,
        uint256 amount0,
        uint256 amount1,
        address recipient
    ) internal returns (uint256, uint256) {
        uint256 reward0 = amount0 * _AUTO_COLLECT_REWARD_BPS / 10000;
        uint256 reward1 = amount1 * _AUTO_COLLECT_REWARD_BPS / 10000;

        if (reward0 > 0) currency0.transfer(recipient, reward0);
        if (reward1 > 0) currency1.transfer(recipient, reward1);

        emit SendRewards(tokenId, currency0, currency1, reward0, reward1, recipient);
        return (amount0 - reward0, amount1 - reward1);
    }
}
