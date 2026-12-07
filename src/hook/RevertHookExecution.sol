// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.30;

import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";

import {IVault} from "../vault/interfaces/IVault.sol";
import {TickLinkedList} from "./lib/TickLinkedList.sol";
import {PositionModeFlags} from "./lib/PositionModeFlags.sol";
import {RevertHookConfig} from "./RevertHookConfig.sol";

/// @title RevertHookExecution
/// @notice Hook orchestration, delegatecall entrypoints, and unlocked execution flow
abstract contract RevertHookExecution is RevertHookConfig {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using TickLinkedList for TickLinkedList.List;

    function autoExit(PoolKey calldata poolKey, uint256 tokenId, bool isUpper) external payable {
        _runVaultAction(address(positionActions), tokenId, abi.encodeCall(positionActions.autoExit, (poolKey, tokenId, isUpper)));
    }

    function autoRange(PoolKey calldata poolKey, uint256 tokenId) external payable {
        _runVaultAction(address(positionActions), tokenId, abi.encodeCall(positionActions.autoRange, (poolKey, tokenId)));
    }

    function autoLeverage(PoolKey calldata poolKey, uint256 tokenId, bool isUpperTrigger) external payable {
        _runVaultAction(address(autoLeverageActions), tokenId,
            abi.encodeCall(autoLeverageActions.autoLeverage, (poolKey, tokenId, isUpperTrigger))
        );
    }

    /// @dev V4Vault wraps transformer reverts. Catch an environmental failure after the EVM
    /// has rolled back every action-side state change at the delegatecall boundary.
    function _runVaultAction(address target, uint256 id, bytes memory data) private {
        (bool success, bytes memory reason) = target.delegatecall(data);
        if (success) return;
        if (_hookTransformToken() == id && _vaults[msg.sender] && _isEnvironmental(bytes4(reason))) {
            _setDispatchStatus(DispatchStatus.DEFERRED);
            return;
        }
        assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
    }

    function autoLendForceExit(uint256 tokenId) external payable {
        if (_actionActive()) revert AutomationActionActive();
        _setActionActive(true);
        bool wasActive = _isActivated(tokenId);
        _delegatecallPassthrough(address(autoLendActions), abi.encodeCall(autoLendActions.autoLendForceExit, (tokenId)));
        _checkpointIfDeactivated(tokenId, wasActive);
        _setActionActive(false);
    }

    function autoCollect(uint256[] calldata tokenIds) external payable {
        if (_actionActive()) revert AutomationActionActive();
        _delegatecallPassthrough(address(collectActions), abi.encodeCall(collectActions.autoCollect, (tokenIds)));
    }

    function settleDisableForVault(uint256 tokenId, PoolKey calldata key) external {
        _delegatecallPassthrough(address(collectActions), abi.encodeCall(collectActions.settleDisableForVault, (tokenId, key)));
    }

    function autoCollectForVault(uint256 tokenId, address caller) external payable {
        _delegatecallPassthrough(address(collectActions), abi.encodeCall(collectActions.autoCollectForVault, (tokenId, caller)));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) {
            revert Unauthorized();
        }

        if (_actionActive()) revert AutomationActionActive();
        _setActionActive(true);
        uint256 rawAction;
        assembly ("memory-safe") {
            rawAction := calldataload(data.offset)
        }

        if (rawAction > uint8(UnlockAction.IMMEDIATE_AUTO_LEVERAGE)) {
            revert InvalidConfig();
        }

        if (rawAction == uint8(UnlockAction.AUTO_COLLECT)) {
            (, uint256 tokenId, address caller) = abi.decode(data, (UnlockAction, uint256, address));
            _executeAutoCollect(tokenId, caller);
        } else if (rawAction == uint8(UnlockAction.IMMEDIATE_AUTO_LEVERAGE)) {
            (, uint256 tokenId, bool isUpperTrigger) = abi.decode(data, (UnlockAction, uint256, bool));
            _executeImmediateAutoLeverageUnlocked(tokenId, isUpperTrigger);
        } else {
            (, uint256 tokenId, bool isUpperTrigger, int24 tick) =
                abi.decode(data, (UnlockAction, uint256, bool, int24));
            _executeImmediateActionUnlocked(tokenId, isUpperTrigger, tick);
        }
        _setActionActive(false);
        return bytes("");
    }

    function _executeAutoCollect(uint256 tokenId, address caller) internal {
        if (!_tryDelegatecall(address(collectActions), abi.encodeCall(collectActions.executeAutoCollect, (tokenId, caller)))) {
            _emitActionFailed(tokenId, Mode.AUTO_COLLECT);
        }
    }

    function _emitActionFailed(uint256 tokenId, Mode mode) internal {
        emit HookActionFailed(tokenId, mode);
    }

    function _hasDirectionReversed(int24 previousLiveTick, int24 currentLiveTick, bool increasing)
        internal
        pure
        returns (bool)
    {
        return increasing ? currentLiveTick < previousLiveTick : currentLiveTick > previousLiveTick;
    }

    function _requeueTokenIdsAtTick(
        TickLinkedList.List storage list,
        int24 tick,
        uint256[] memory tokenIds,
        uint256 startIndex
    ) internal {
        // Restore the unprocessed suffix in its original pop order.
        for (uint256 i = tokenIds.length; i > startIndex;) {
            unchecked { --i; }
            list.insert(tick, tokenIds[i]);
        }
    }
}
