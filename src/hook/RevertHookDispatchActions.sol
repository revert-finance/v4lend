// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.30;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import {IV4Oracle} from "../oracle/interfaces/IV4Oracle.sol";
import {AutoLeverageLib} from "../shared/planning/AutoLeverageLib.sol";
import {IVault} from "../vault/interfaces/IVault.sol";
import {PositionModeFlags} from "./lib/PositionModeFlags.sol";
import {RevertHookLookupBase} from "./RevertHookLookupBase.sol";
import {RevertHookPositionActions} from "./RevertHookPositionActions.sol";
import {RevertHookAutoLeverageActions} from "./RevertHookAutoLeverageActions.sol";
import {RevertHookAutoLendActions} from "./RevertHookAutoLendActions.sol";

/// @notice Chooses and runs automation actions against the hook's storage.
contract RevertHookDispatchActions is RevertHookLookupBase {
    address private immutable self = address(this);
    IPositionManager internal immutable positionManager;
    IPoolManager internal immutable poolManager;
    RevertHookPositionActions private immutable positionActions;
    RevertHookAutoLeverageActions private immutable autoLeverageActions;
    RevertHookAutoLendActions private immutable autoLendActions;

    constructor(
        IV4Oracle oracle, RevertHookPositionActions positions, RevertHookAutoLeverageActions leverage,
        RevertHookAutoLendActions lending
    ) {
        positionManager = oracle.positionManager();
        poolManager = oracle.poolManager();
        positionActions = positions;
        autoLeverageActions = leverage;
        autoLendActions = lending;
    }

    function _positionManagerRef() internal view override returns (IPositionManager) { return positionManager; }
    function _poolManagerRef() internal view override returns (IPoolManager) { return poolManager; }

    function dispatch(PoolKey calldata key, uint256 id, bool upper, int24 tick, bool immediateLeverage)
        external returns (DispatchStatus status)
    {
        if (address(this) == self) revert Unauthorized();
        (, PositionInfo live) = positionManager.getPoolAndPositionInfo(id);
        if (live.hasSubscriber()) {
            _removePositionTriggers(id, key);
            _disablePosition(id);
            emit AutomationDisarmed(id);
            return DispatchStatus.CONSUMED;
        }
        PositionConfig storage config = _positionConfigs[id];
        Mode mode = immediateLeverage ? Mode.AUTO_LEVERAGE : _selectMode(key, id, upper, tick, config);
        bool attempted;
        if (!immediateLeverage && !_isLiveTriggerTick(key, id, config, live, upper, tick)) {
            // The popped node no longer matches one of the position's live trigger ticks
            // (V4LE-4099): consume it without an action, through the same activation tail as
            // every other consumption, so the activated <=> armed invariant has a single exit.
            status = DispatchStatus.CONSUMED;
        } else {
            _setDispatchStatus(DispatchStatus.EXECUTED);
            (status, attempted) = _run(key, id, upper, mode);
            _setDispatchStatus(DispatchStatus.EXECUTED);
        }
        if (status == DispatchStatus.DEFERRED) {
            // Only an attempted action spends the deferral budget. The vault-mutex pre-check
            // (V4LE-14) attempts nothing and is entirely under a third party's control, so
            // counting it would turn the one-transform disarm into a four-transform one.
            if (!attempted || ++_positionStates[id].deferrals < 4) return status;
            status = DispatchStatus.CONSUMED;
            if (mode == Mode.AUTO_LEVERAGE) autoLeverageNeedsAttention[id] = true;
        }
        delete _positionStates[id].deferrals;
        if (status == DispatchStatus.CONSUMED) {
            // One failure event per consumption, carrying mode, side and tick; the action-level
            // two-argument form is left to the sidecars' soft failures and autoCollect.
            emit HookActionFailed(id, mode, upper, tick);
            if (_isActivated(id) && !_hasArmedTrigger(key, id)) {
                _deactivatePosition(id);
                emit AutomationDisarmed(id);
            }
        }
    }

    function _isLiveTriggerTick(
        PoolKey calldata key, uint256 id, PositionConfig storage config, PositionInfo live, bool upper, int24 tick
    ) private view returns (bool) {
        int24[4] memory ticks = _computeTriggerTicks(id, key, config, live.tickLower(), live.tickUpper());
        uint256 index = upper ? 2 : 0;
        return tick == ticks[index] || tick == ticks[index + 1];
    }

    function _hasArmedTrigger(PoolKey calldata key, uint256 id) private view returns (bool) {
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(id);
        int24[4] memory ticks = _computeTriggerTicks(id, key, _positionConfigs[id], info.tickLower(), info.tickUpper());
        PoolId pool = PoolIdLibrary.toId(key);
        return _lowerTriggerAfterSwap[pool].slotOf[ticks[0]][id] != 0
            || _lowerTriggerAfterSwap[pool].slotOf[ticks[1]][id] != 0
            || _upperTriggerAfterSwap[pool].slotOf[ticks[2]][id] != 0
            || _upperTriggerAfterSwap[pool].slotOf[ticks[3]][id] != 0;
    }

    /// @return status The dispatch outcome.
    /// @return attempted Whether an action was actually run (false only for the vault-mutex
    ///         pre-check deferral, which the deferral budget must not count).
    function _run(PoolKey calldata key, uint256 id, bool upper, Mode mode)
        private returns (DispatchStatus status, bool attempted)
    {
        attempted = true;
        (address owner, bool exists) = _tryGetOwner(id, false);
        if (!exists || (mode == Mode.AUTO_LEVERAGE && !_vaults[owner]) || (mode == Mode.AUTO_LEND && _vaults[owner])) {
            return (DispatchStatus.CONSUMED, attempted);
        }
        address target;
        bytes memory data;
        if (mode == Mode.AUTO_EXIT) {
            target = address(positionActions);
            data = abi.encodeCall(positionActions.autoExit, (key, id, upper));
        } else if (mode == Mode.AUTO_RANGE) {
            target = address(positionActions);
            data = abi.encodeCall(positionActions.autoRange, (key, id));
        } else if (mode == Mode.AUTO_LEVERAGE) {
            target = address(autoLeverageActions);
            data = abi.encodeCall(autoLeverageActions.autoLeverage, (key, id, upper));
        } else if (mode == Mode.AUTO_LEND) {
            target = address(autoLendActions);
            uint256 shares = _positionStates[id].autoLendShares;
            data = shares == 0 ? abi.encodeCall(autoLendActions.autoLendDeposit, (key, id, upper))
                : abi.encodeCall(autoLendActions.autoLendWithdraw, (key, id, shares));
        } else {
            return (DispatchStatus.CONSUMED, attempted);
        }

        bool success;
        bytes4 errorSelector;
        uint256 budget = ACTION_GAS_BUDGET;
        if (_vaults[owner]) {
            if (IVault(owner).transformedTokenId() != 0) return (DispatchStatus.DEFERRED, false);
            _setHookTransformToken(id);
            data = abi.encodeCall(IVault.transform, (id, address(this), data));
            uint256 replacementId;
            assembly ("memory-safe") {
                success := call(budget, owner, 0, add(data, 32), mload(data), 0, 32)
                if and(success, eq(returndatasize(), 32)) { replacementId := mload(0) }
            }
            _setHookTransformToken(0);
            if (mode == Mode.AUTO_RANGE && success && replacementId != id
                && PositionModeFlags.hasAutoLeverage(_positionConfigs[replacementId].modeFlags)) {
                _catchUpLeverage(key, replacementId, owner);
            }
        } else {
            assembly ("memory-safe") {
                success := delegatecall(budget, target, add(data, 32), mload(data), 0, 0)
            }
        }
        if (success) return (_dispatchStatus(), attempted);
        assembly ("memory-safe") {
            if iszero(lt(returndatasize(), 4)) {
                returndatacopy(0, 0, 4)
                errorSelector := mload(0)
            }
        }
        // CollateralFail can only come from the vault's own frame here: V4Vault.transform runs
        // _requireLoanIsHealthy after the transformer returns, and an action that reverted inside
        // the transform surfaces as TransformFailed instead. An environmental deferral inside the
        // action (_runVaultAction swallowed it and returned cleanly) leaves the loan unchanged, so
        // on a loan that is already unhealthy - a gap past a debt-bearing stop-loss, exactly when
        // the exit that would repay it matters - that check reverts and would roll the transient
        // DEFERRED back into a consumption. Treat it as environmental; the deferral budget bounds
        // the retries.
        if (_isEnvironmental(errorSelector) || errorSelector == CollateralFail.selector) {
            return (DispatchStatus.DEFERRED, attempted);
        }
        if (mode == Mode.AUTO_LEVERAGE) autoLeverageNeedsAttention[id] = true;
        return (DispatchStatus.CONSUMED, attempted);
    }

    /// @dev After the hook's own remint of a vault-held AUTO_RANGE|AUTO_LEVERAGE position, run
    ///      the leverage action on the replacement when it is due (V4LE-2047). The range action
    ///      has completed, so nothing here may revert the swap (S3: revert only when nothing has
    ///      executed yet): a second budget that is not available or a loan that cannot be read
    ///      flags the replacement for attention instead - its leverage nodes stay armed at the
    ///      carried base tick and the owner's next setPositionConfig runs the immediate leverage.
    function _catchUpLeverage(PoolKey calldata key, uint256 id, address owner) private {
        // The range action completed. Its old token ID must never be requeued.
        _setDispatchStatus(DispatchStatus.EXECUTED);
        uint256 ratio;
        try IVault(owner).loanInfo(id) returns (uint256 debt, uint256, uint256 collateral, uint256, uint256) {
            ratio = AutoLeverageLib.currentRatio(debt, collateral);
        } catch {
            autoLeverageNeedsAttention[id] = true;
            return;
        }
        int24 bucket = _getTickLower(_getCurrentTick(PoolIdLibrary.toId(key)), key.tickSpacing);
        (int24 lower, int24 upper) = _calculateLeverageTriggerTicks(_positionStates[id].autoLeverageBaseTick, key.tickSpacing);
        uint16 target = _positionConfigs[id].autoLeverageTargetBps;
        if (lower < bucket && bucket < upper && ratio == target) return;
        if (gasleft() < DISPATCH_GAS_FLOOR) {
            autoLeverageNeedsAttention[id] = true;
            return;
        }
        (DispatchStatus status,) = _run(key, id, ratio == target ? bucket >= upper : ratio < target, Mode.AUTO_LEVERAGE);
        if (status != DispatchStatus.EXECUTED) {
            autoLeverageNeedsAttention[id] = true;
        }
        // The nested leverage dispatch rewrote the transient status; the range action completed.
        _setDispatchStatus(DispatchStatus.EXECUTED);
    }

    function _selectMode(PoolKey calldata key, uint256 id, bool upper, int24 tick, PositionConfig storage config)
        private view returns (Mode)
    {
        uint8 flags = config.modeFlags;
        if (PositionModeFlags.hasAutoExit(flags)) {
            int24 exitTick = _calculateExitTick(id, upper, config.autoExitIsRelative, config.autoExitTickLower, config.autoExitTickUpper);
            if (tick == exitTick) return Mode.AUTO_EXIT;
            PoolId pool = PoolIdLibrary.toId(key);
            bool armed = upper ? _upperTriggerAfterSwap[pool].slotOf[exitTick][id] != 0
                : _lowerTriggerAfterSwap[pool].slotOf[exitTick][id] != 0;
            if (armed) {
                int24 bucket = _getTickLower(_getCurrentTick(pool), key.tickSpacing);
                if (upper ? bucket >= exitTick : bucket <= exitTick) return Mode.AUTO_EXIT;
            }
        }
        if (PositionModeFlags.hasAutoRange(flags)) {
            if (!PositionModeFlags.hasAutoLeverage(flags)) return Mode.AUTO_RANGE;
            (, PositionInfo info) = positionManager.getPoolAndPositionInfo(id);
            (int24 rl, int24 ru) = _calculateRangeTriggerTicks(info.tickLower(), info.tickUpper(), config.autoRangeLowerLimit, config.autoRangeUpperLimit, key.tickSpacing);
            (int24 ll, int24 lu) = _calculateLeverageTriggerTicks(_positionStates[id].autoLeverageBaseTick, key.tickSpacing);
            return (upper ? ru <= lu : rl >= ll) ? Mode.AUTO_RANGE : Mode.AUTO_LEVERAGE;
        }
        if (PositionModeFlags.hasAutoLeverage(flags)) return Mode.AUTO_LEVERAGE;
        if (PositionModeFlags.hasAutoLend(flags)) return Mode.AUTO_LEND;
        return Mode.AUTO_COLLECT; // No actionable trigger mode.
    }

    function _calculateExitTick(
        uint256 tokenId,
        bool isUpperTrigger,
        bool autoExitIsRelative,
        int24 autoExitTickLower,
        int24 autoExitTickUpper
    ) internal view returns (int24 exitTick) {
        if (autoExitIsRelative) {
            (PoolKey memory key, PositionInfo posInfo) = positionManager.getPoolAndPositionInfo(tokenId);
            // same saturating arithmetic as _computeTriggerTicksCore, so the fired node and the exit
            // tick recomputed here always agree (V4LE-130)
            if (isUpperTrigger) {
                exitTick = autoExitTickUpper != type(int24).max
                    ? _offsetTick(posInfo.tickUpper(), int256(autoExitTickUpper))
                    : type(int24).max;
            } else {
                exitTick = autoExitTickLower != type(int24).min
                    ? _offsetTick(posInfo.tickLower(), -int256(autoExitTickLower) - key.tickSpacing)
                    : type(int24).min;
            }
        } else {
            exitTick = isUpperTrigger ? autoExitTickUpper : autoExitTickLower;
        }
    }

}
