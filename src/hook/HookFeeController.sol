// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.30;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

import {RevertHookState} from "./RevertHookState.sol";
import {IHookFeeController} from "./interfaces/IHookFeeController.sol";
import {HookOwnedControllerBase} from "./HookOwnedControllerBase.sol";

/// @dev The hook's PoolManager getter (BaseHook's public immutable) and PositionManager getter, read
///      to reject both system contracts as a fee recipient.
interface IHookSystemContractGetters {
    function poolManager() external view returns (address);
    function positionManager() external view returns (address);
}

interface IHookFeeState {
    function positionStates(uint256 tokenId) external view returns
        (uint32,uint32,uint32,address,uint256,uint256,address,int24);
    function inactiveFees(uint256 tokenId) external view returns (uint128,uint128);
    function pendingProtocolFees(uint256 tokenId) external view returns (uint128,uint128);
}

contract HookFeeController is HookOwnedControllerBase, IHookFeeController {
    error InvalidConfig();

    event SetProtocolFeeRecipient(address protocolFeeRecipient);
    event SetLpFeeBps(uint16 lpFeeBps);
    event SetAutoLendFeeBps(uint16 autoLendFeeBps);
    event SetDefaultSwapFeeBps(uint8 indexed mode, uint16 newFeeBps);
    event SetPoolOverrideSwapFeeBps(PoolId indexed swapPoolId, uint8 indexed mode, uint16 newFeeBps);
    event ClearPoolOverrideSwapFeeBps(PoolId indexed swapPoolId, uint8 indexed mode);

    struct PoolOverride {
        uint16 feeBps;
        bool hasOverride;
    }

    /// @notice Cap on lpFeeBps and autoLendFeeBps: both are taken from the position's GAIN (collected
    ///         LP fees, auto-lend interest), so 100% would confiscate the whole yield. 50% leaves the
    ///         owner room for any plausible fee policy while making a total-confiscation
    ///         misconfiguration impossible. Deployments use 100 bps (script/Deploy*.s.sol).
    uint16 public constant MAX_GAIN_FEE_BPS = 5_000;
    /// @notice Cap on per-mode swap fees: these are taken from the swap OUTPUT of hook-executed
    ///         automation swaps, i.e. from principal, so they are held an order of magnitude tighter.
    uint16 public constant MAX_SWAP_FEE_BPS = 1_000;

    // A quoter deployed for an existing pre-checkpoint hook must mirror that hook's fee clock.
    bool private immutable _legacyFeeClock;
    address internal _protocolFeeRecipient;
    uint16 internal _lpFeeBps;
    uint16 internal _autoLendFeeBps;
    mapping(uint8 mode => uint16 feeBps) internal _defaultSwapFeeBps;
    mapping(PoolId swapPoolId => mapping(uint8 mode => PoolOverride poolOverride)) internal _poolOverrides;

    constructor(address hook_, address protocolFeeRecipient_, uint16 lpFeeBps_, uint16 autoLendFeeBps_)
        HookOwnedControllerBase(hook_)
    {
        if (hook_.code.length != 0) {
            (bool ok, bytes memory result) = hook_.staticcall(abi.encodeCall(IHookFeeState.inactiveFees, (0)));
            _legacyFeeClock = !ok || result.length != 64;
        }
        _validateGainFeeBps(lpFeeBps_);
        _validateGainFeeBps(autoLendFeeBps_);
        _validateProtocolFeeRecipient(protocolFeeRecipient_);
        _protocolFeeRecipient = protocolFeeRecipient_;
        _lpFeeBps = lpFeeBps_;
        _autoLendFeeBps = autoLendFeeBps_;
    }

    /// @notice Mirrors the hook's time-weighted collection charge without advancing its checkpoints.
    function quoteProtocolFees(uint256 tokenId, uint128 grossFees0, uint128 grossFees1)
        external view returns (uint256 owed0, uint256 owed1)
    {
        (uint32 lastCollect,uint32 active,uint32 lastActivated,,,,,) = IHookFeeState(hook).positionStates(tokenId);
        uint32 now32 = uint32(block.timestamp);
        if (lastActivated != 0) active += now32 - lastActivated;
        uint32 elapsed = lastCollect == 0 ? 0 : now32 - lastCollect;
        if (!_legacyFeeClock && elapsed == 0 && lastActivated != 0) {
            elapsed = 1;
            active = 1;
        }
        if (active > elapsed) active = elapsed;
        (uint128 pending0,uint128 pending1) = IHookFeeState(hook).pendingProtocolFees(tokenId);
        owed0 = pending0;
        owed1 = pending1;
        if (elapsed != 0 && active != 0) {
            if (!_legacyFeeClock) {
                (uint128 exempt0, uint128 exempt1) = IHookFeeState(hook).inactiveFees(tokenId);
                grossFees0 = grossFees0 > exempt0 ? grossFees0 - exempt0 : 0;
                grossFees1 = grossFees1 > exempt1 ? grossFees1 - exempt1 : 0;
            }
            uint256 denominator = 10000 * uint256(elapsed);
            owed0 += uint256(grossFees0) * active * _lpFeeBps / denominator;
            owed1 += uint256(grossFees1) * active * _lpFeeBps / denominator;
        }
    }

    function protocolFeeRecipient() external view returns (address) {
        return _protocolFeeRecipient;
    }

    function lpFeeBps() external view returns (uint16) {
        return _lpFeeBps;
    }

    function autoLendFeeBps() external view returns (uint16) {
        return _autoLendFeeBps;
    }

    function swapFeeBps(PoolId swapPoolId, uint8 mode) external view returns (uint16) {
        if (!_isSupportedSwapMode(mode)) {
            return 0;
        }

        PoolOverride memory poolOverride = _poolOverrides[swapPoolId][mode];
        return poolOverride.hasOverride ? poolOverride.feeBps : _defaultSwapFeeBps[mode];
    }

    function setProtocolFeeRecipient(address newProtocolFeeRecipient) external {
        _checkOwner();
        _validateProtocolFeeRecipient(newProtocolFeeRecipient);
        _protocolFeeRecipient = newProtocolFeeRecipient;
        emit SetProtocolFeeRecipient(newProtocolFeeRecipient);
    }

    function setLpFeeBps(uint16 newLpFeeBps) external {
        _checkOwner();
        _validateGainFeeBps(newLpFeeBps);
        _lpFeeBps = newLpFeeBps;
        emit SetLpFeeBps(newLpFeeBps);
    }

    function setAutoLendFeeBps(uint16 newAutoLendFeeBps) external {
        _checkOwner();
        _validateGainFeeBps(newAutoLendFeeBps);
        _autoLendFeeBps = newAutoLendFeeBps;
        emit SetAutoLendFeeBps(newAutoLendFeeBps);
    }

    function setDefaultSwapFeeBps(uint8 mode, uint16 newFeeBps) external {
        _checkOwner();
        _validateSwapConfig(mode, newFeeBps);
        _defaultSwapFeeBps[mode] = newFeeBps;
        emit SetDefaultSwapFeeBps(mode, newFeeBps);
    }

    function setPoolOverrideSwapFeeBps(PoolId swapPoolId, uint8 mode, uint16 newFeeBps) external {
        _checkOwner();
        _validateSwapConfig(mode, newFeeBps);
        _poolOverrides[swapPoolId][mode] = PoolOverride({feeBps: newFeeBps, hasOverride: true});
        emit SetPoolOverrideSwapFeeBps(swapPoolId, mode, newFeeBps);
    }

    function clearPoolOverrideSwapFeeBps(PoolId swapPoolId, uint8 mode) external {
        _checkOwner();
        _validateSwapMode(mode);
        delete _poolOverrides[swapPoolId][mode];
        emit ClearPoolOverrideSwapFeeBps(swapPoolId, mode);
    }

    function _validateSwapConfig(uint8 mode, uint16 newFeeBps) internal pure {
        _validateSwapMode(mode);
        if (newFeeBps > MAX_SWAP_FEE_BPS) {
            revert InvalidConfig();
        }
    }

    function _validateSwapMode(uint8 mode) internal pure {
        if (!_isSupportedSwapMode(mode)) {
            revert InvalidConfig();
        }
    }

    function _validateGainFeeBps(uint16 newFeeBps) internal pure {
        if (newFeeBps > MAX_GAIN_FEE_BPS) {
            revert InvalidConfig();
        }
    }

    /// @dev Fees are DIRECT-SEND: the hook `take`s swap fees and `transfer`s auto-lend fees straight
    ///      to this recipient, so it must be an address that can actually hold them. Rejected:
    ///      - address(0);
    ///      - the hook: a `take` to it lands in the hook's own balance, which the next action's
    ///        settlement sweeps to whoever that user is;
    ///      - this controller: it has no withdrawal path, the fees would be stranded;
    ///      - the PoolManager: a `take` to it is a self-transfer that debits the hook's delta while
    ///        the tokens never leave the manager - the fee is destroyed;
    ///      - the v4 PositionManager (external audit V4LE-27): its SWEEP action is permissionless
    ///        (`modifyLiquiditiesWithoutUnlock` needs no NFT or approval) and hands its ENTIRE
    ///        balance of a currency to any caller, so fees taken there belong to the first sweeper.
    ///      Both are read from the hook's getters. The deploy scripts create this controller BEFORE
    ///      the hook, at the hook's predicted address, so the constructor cannot rely on those calls:
    ///      they are tolerant staticcalls (no code / no such getter = skip that check) and the
    ///      rejections are guaranteed only on setProtocolFeeRecipient, and only for the getters the
    ///      hook actually exposes.
    function _validateProtocolFeeRecipient(address newProtocolFeeRecipient) internal view {
        if (
            newProtocolFeeRecipient == address(0) || newProtocolFeeRecipient == hook
                || newProtocolFeeRecipient == address(this)
                || newProtocolFeeRecipient == _hookAddressGetter(IHookSystemContractGetters.poolManager.selector)
                || newProtocolFeeRecipient == _hookAddressGetter(IHookSystemContractGetters.positionManager.selector)
        ) {
            revert InvalidConfig();
        }
    }

    /// @dev Tolerant read of an address-returning, argument-less getter on the hook: address(0)
    ///      when the hook has no code, lacks the getter or returns anything else (a recipient of
    ///      address(0) is rejected before these comparisons, so 0 can never match).
    function _hookAddressGetter(bytes4 selector) internal view returns (address) {
        (bool ok, bytes memory ret) = hook.staticcall(abi.encodeWithSelector(selector));
        if (!ok || ret.length != 32) {
            return address(0);
        }
        uint256 word = abi.decode(ret, (uint256));
        return word <= type(uint160).max ? address(uint160(word)) : address(0);
    }

    function _isSupportedSwapMode(uint8 mode) internal pure returns (bool) {
        return mode == uint8(RevertHookState.Mode.AUTO_COLLECT) || mode == uint8(RevertHookState.Mode.AUTO_RANGE)
            || mode == uint8(RevertHookState.Mode.AUTO_EXIT) || mode == uint8(RevertHookState.Mode.AUTO_LEVERAGE);
    }
}
