// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {NativeWrapper} from "@uniswap/v4-periphery/src/base/NativeWrapper.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {EasyPosm} from "test/utils/libraries/EasyPosm.sol";
import {RevertHookTest} from "test/hook/RevertHook.t.sol";
import {HookLeaseControllerTest} from "test/hook/HookLeaseController.t.sol";
import {LimitedRedeemERC4626Vault} from "test/automators/utils/LimitedRedeemERC4626Vault.sol";
import {RevertHookState} from "src/hook/RevertHookState.sol";
import {RevertHookSwapActions} from "src/hook/RevertHookSwapActions.sol";
import {HookLeaseController} from "src/hook/HookLeaseController.sol";
import {PositionModeFlags} from "src/hook/lib/PositionModeFlags.sol";
import {V4Vault} from "src/vault/V4Vault.sol";
import {InterestRateModel} from "src/vault/InterestRateModel.sol";

/// @dev Donates LP fees to a pool's in-range liquidity (settles from its own balance).
contract FeeSeeder is IUnlockCallback {
    IPoolManager internal immutable poolManager;

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    function donate(PoolKey memory key, uint256 amount0, uint256 amount1) external {
        poolManager.unlock(abi.encode(key, amount0, amount1));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "FeeSeeder: not poolManager");
        (PoolKey memory key, uint256 amount0, uint256 amount1) = abi.decode(data, (PoolKey, uint256, uint256));
        poolManager.donate(key, amount0, amount1, "");
        if (amount0 > 0) _pay(key.currency0, amount0);
        if (amount1 > 0) _pay(key.currency1, amount1);
        return "";
    }

    function _pay(Currency currency, uint256 amount) internal {
        poolManager.sync(currency);
        IERC20(Currency.unwrap(currency)).transfer(address(poolManager), amount);
        poolManager.settle();
    }
}

/// @dev Exact-input swap with a caller-chosen price limit: moves the pool to an exact price.
contract LimitSwapper is IUnlockCallback {
    IPoolManager internal immutable poolManager;

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    function swapToLimit(PoolKey memory key, bool zeroForOne, uint256 amountIn, uint160 sqrtPriceLimitX96) external {
        poolManager.unlock(abi.encode(key, zeroForOne, amountIn, sqrtPriceLimitX96));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "LimitSwapper: not poolManager");
        (PoolKey memory key, bool zeroForOne, uint256 amountIn, uint160 limit) =
            abi.decode(data, (PoolKey, bool, uint256, uint160));
        BalanceDelta delta = poolManager.swap(
            key, SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: limit}), ""
        );
        Currency inCurrency = zeroForOne ? key.currency0 : key.currency1;
        Currency outCurrency = zeroForOne ? key.currency1 : key.currency0;
        uint256 owed = uint256(uint128(-(zeroForOne ? delta.amount0() : delta.amount1())));
        uint256 received = uint256(uint128(zeroForOne ? delta.amount1() : delta.amount0()));
        poolManager.sync(inCurrency);
        IERC20(Currency.unwrap(inCurrency)).transfer(address(poolManager), owed);
        poolManager.settle();
        if (received > 0) poolManager.take(outCurrency, address(this), received);
        return "";
    }
}

/// @notice Regression tests for the Cantina remediation review of the hook action sidecars
///         (collect, swap, auto-lend, auto-leverage, debt exit).
contract CantinaFixesActionsTest is RevertHookTest {
    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 internal constant POSITION_STATES_SLOT = 4;

    // ==================== setPositionConfig(MODE_NONE) never reverts ====================

    /// @dev The owner revoked the hook's approval, so the fee-only collect on disable cannot run.
    ///      MODE_NONE must still succeed: the fee clock stops and the accrued share is crystallised
    ///      into the carried fee, paid by the next fee-paying liquidity operation.
    function testDisableSucceedsWithoutHookApproval() public {
        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKENS);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        IERC721(address(positionManager)).approve(address(0), token2Id);
        vm.warp(block.timestamp + 1 days);

        uint256 recipient0Before = currency0.balanceOf(protocolFeeRecipient);
        uint256 recipient1Before = currency1.balanceOf(protocolFeeRecipient);
        hook.setPositionConfig(token2Id, _modeNoneConfig());

        (,, uint32 lastActivated,,,,,) = hook.positionStates(token2Id);
        assertEq(lastActivated, 0, "deactivated");
        (uint128 pending0, uint128 pending1) = hook.pendingProtocolFees(token2Id);
        assertGt(uint256(pending0) + pending1, 0, "the accrued fee share is crystallised, not dropped");
        assertEq(currency0.balanceOf(protocolFeeRecipient), recipient0Before, "nothing collected on disable");
        assertEq(currency1.balanceOf(protocolFeeRecipient), recipient1Before);

        // the clock is stopped: later fees earn the protocol nothing beyond the crystallised amount
        _swapHookedPoolBothWays(1e17);
        vm.warp(block.timestamp + 1 days);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        _collectNetFees(token2Id);
        assertEq(currency0.balanceOf(protocolFeeRecipient) - recipient0Before, pending0, "carried fee paid, no more");
        assertEq(currency1.balanceOf(protocolFeeRecipient) - recipient1Before, pending1);
        (pending0, pending1) = hook.pendingProtocolFees(token2Id);
        assertEq(uint256(pending0) + pending1, 0, "carried fee settled");
    }

    function testV4LE238_DisableCheckpointsOnceWhenOwnerPayoutFails() public {
        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKENS);
        vm.warp(block.timestamp + 1 days);
        uint256 before0 = currency0.balanceOf(protocolFeeRecipient);
        uint256 before1 = currency1.balanceOf(protocolFeeRecipient);
        uint256 owner0 = currency0.balanceOf(address(this));
        uint256 owner1 = currency1.balanceOf(address(this));

        // Measure the fee owed and ensure both legs would pay out in this exact state.
        uint256 snapshot = vm.snapshotState();
        hook.setPositionConfig(token2Id, _modeNoneConfig());
        uint256 expected0 = currency0.balanceOf(protocolFeeRecipient) - before0;
        uint256 expected1 = currency1.balanceOf(protocolFeeRecipient) - before1;
        assertGt(expected0, 0);
        assertGt(expected1, 0);
        assertGt(currency0.balanceOf(address(this)), owner0);
        uint256 net1 = currency1.balanceOf(address(this)) - owner1;
        assertGt(net1, 0);
        assertTrue(vm.revertToState(snapshot));

        bytes memory payout = abi.encodeCall(IERC20.transfer, (address(this), net1));
        vm.mockCallRevert(Currency.unwrap(currency1), payout, "recipient refused");
        vm.expectCall(Currency.unwrap(currency1), payout);
        hook.setPositionConfig(token2Id, _modeNoneConfig());
        (,, uint32 activeSince,,,,,) = hook.positionStates(token2Id);
        assertEq(activeSince, 0);
        assertEq(currency0.balanceOf(address(this)), owner0);
        assertEq(currency1.balanceOf(address(this)), owner1);
        assertEq(currency0.balanceOf(protocolFeeRecipient), before0);
        assertEq(currency1.balanceOf(protocolFeeRecipient), before1);
        (uint128 pending0, uint128 pending1) = hook.pendingProtocolFees(token2Id);
        assertEq(pending0, expected0);
        assertEq(pending1, expected1);

        vm.clearMockedCalls();
        _collectNetFees(token2Id);
        assertEq(currency0.balanceOf(protocolFeeRecipient) - before0, expected0);
        assertEq(currency1.balanceOf(protocolFeeRecipient) - before1, expected1);
        (pending0, pending1) = hook.pendingProtocolFees(token2Id);
        assertEq(uint256(pending0) + pending1, 0);
    }

    /// @dev A carried fee larger than the uncollected fees makes the fee-only collect's TAKE_PAIR
    ///      fail (DeltaNotPositive). MODE_NONE must still succeed and crystallise the fee share.
    function testDisableSucceedsWhenCarriedFeeExceedsUncollected() public {
        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKENS);
        _seedLegacyFees(token2Id, 1e18, 1e18);
        vm.warp(block.timestamp + 1 days);

        uint256 recipient0Before = currency0.balanceOf(protocolFeeRecipient);
        uint256 recipient1Before = currency1.balanceOf(protocolFeeRecipient);
        hook.setPositionConfig(token2Id, _modeNoneConfig());

        (,, uint32 lastActivated,,,,,) = hook.positionStates(token2Id);
        assertEq(lastActivated, 0, "deactivated");
        (uint128 pending0, uint128 pending1) = hook.pendingProtocolFees(token2Id);
        assertGe(pending0, 1e18, "legacy carry kept");
        assertGe(pending1, 1e18);
        assertGt(uint256(pending0) + pending1, 2e18, "the accrued fee share is crystallised on top");
        assertEq(currency0.balanceOf(protocolFeeRecipient), recipient0Before, "nothing collected on disable");
        assertEq(currency1.balanceOf(protocolFeeRecipient), recipient1Before);
    }

    // ==================== V4LE-259: hook-owned swaps vs armed peer buckets ====================

    /// @dev The pool price rests exactly on the edge of an armed peer bucket, so the harvest swap
    ///      cannot move at all without crossing it. The harvest must say so (HookSwapFailed with
    ///      SwapBlockedByArmedTrigger) instead of silently paying out both tokens.
    ///      Fails on f6d0fb4: the hook-owned swap ran unlimited through the peer's bucket.
    function testV4LE259_HarvestAtPeerEdgeIsBlockedAndReported() public {
        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKEN_1);

        // pin the price exactly on the lower edge of the live bucket
        _swap(false, 2e17);
        LimitSwapper swapper = new LimitSwapper(poolManager);
        currency0.transfer(address(swapper), 1e18);
        vm.roll(vm.getBlockNumber() + 1);
        // (one wei above the edge: a price exactly on a tick boundary reads as the tick below)
        uint160 edge = TickMath.getSqrtPriceAtTick(0) + 1;
        swapper.swapToLimit(poolKey, true, 1e18, edge);
        (uint160 sqrtPriceBefore, int24 tickBefore,,) = poolManager.getSlot0(poolId);
        assertEq(sqrtPriceBefore, edge, "price on the bucket edge");
        assertEq(tickBefore, 0);

        // a peer stop-loss one bucket below: any downward movement would cross it
        hook.setPositionConfig(token3Id, _exitConfig(-poolKey.tickSpacing, type(int24).max));
        (, uint32 lowerSizeBefore,) = hook.lowerTriggerAfterSwap(poolId);
        uint128 peerLiquidity = positionManager.getPositionLiquidity(token3Id);

        uint256 owner0Before = currency0.balanceOf(address(this));
        uint256 owner1Before = currency1.balanceOf(address(this));
        uint256[] memory ids = new uint256[](1);
        ids[0] = token2Id;
        vm.recordLogs();
        vm.prank(makeAddr("keeper"));
        hook.autoCollect(ids);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (bool failed, bytes memory reason) = _findSwapFailed(logs);
        assertTrue(failed, "the blocked swap is reported");
        assertEq(bytes4(reason), RevertHookSwapActions.SwapBlockedByArmedTrigger.selector, "with its reason");
        (uint160 sqrtPriceAfter, int24 tickAfter,,) = poolManager.getSlot0(poolId);
        assertEq(sqrtPriceAfter, sqrtPriceBefore, "no movement");
        assertEq(tickAfter, 0);
        (, uint32 lowerSizeAfter,) = hook.lowerTriggerAfterSwap(poolId);
        assertEq(lowerSizeAfter, lowerSizeBefore, "peer still armed");
        assertEq(positionManager.getPositionLiquidity(token3Id), peerLiquidity, "peer untouched");
        assertGt(currency0.balanceOf(address(this)) - owner0Before, 0, "harvest downgraded: token0 paid out");
        assertGt(currency1.balanceOf(address(this)) - owner1Before, 0, "and token1");
    }

    /// @dev A harvest sale large enough to carry the price through an armed peer bucket stops one
    ///      wei inside the live bucket instead: the peer stays armed, the remainder is paid out
    ///      unswapped (HookSwapPartial). Fails on f6d0fb4: the hook-owned swap ran unlimited through
    ///      the peer's bucket without dispatching its trigger.
    function testV4LE259_HarvestStopsAtArmedPeerBucket() public {
        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKEN_1);
        hook.setPositionConfig(token3Id, _exitConfig(-poolKey.tickSpacing, type(int24).max));
        (, uint32 lowerSizeBefore,) = hook.lowerTriggerAfterSwap(poolId);
        uint128 peerLiquidity = positionManager.getPositionLiquidity(token3Id);

        // seed enough token0 fees that an unlimited sale would cross the peer's bucket
        FeeSeeder seeder = new FeeSeeder(poolManager);
        currency0.transfer(address(seeder), 3e18);
        seeder.donate(poolKey, 3e18, 0);
        (, int24 tickBefore,,) = poolManager.getSlot0(poolId);
        assertGe(tickBefore, 0, "price in the live bucket");

        uint256 owner0Before = currency0.balanceOf(address(this));
        uint256 owner1Before = currency1.balanceOf(address(this));
        uint256[] memory ids = new uint256[](1);
        ids[0] = token2Id;
        vm.recordLogs();
        vm.prank(makeAddr("keeper"));
        hook.autoCollect(ids);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (, int24 tickAfter,,) = poolManager.getSlot0(poolId);
        assertLt(tickAfter, tickBefore, "the harvest sold token0");
        assertGe(tickAfter, 0, "but stopped inside the live bucket");
        (, uint32 lowerSizeAfter,) = hook.lowerTriggerAfterSwap(poolId);
        assertEq(lowerSizeAfter, lowerSizeBefore, "peer still armed");
        assertEq(positionManager.getPositionLiquidity(token3Id), peerLiquidity, "peer not exited");
        (bool partialFill, uint256 requested, uint256 swapped) = _findSwapPartial(logs, token2Id);
        assertTrue(partialFill, "partial fill reported");
        assertGt(swapped, 0);
        assertLt(swapped, requested);
        assertGt(currency0.balanceOf(address(this)) - owner0Before, 0, "unswapped token0 paid out");
        assertGt(currency1.balanceOf(address(this)) - owner1Before, 0, "harvested token1 paid out");
    }

    // ==================== V4LE-740: collect on an inactive position ====================

    /// @dev The auditors' scenario: AUTO_COLLECT|AUTO_EXIT position deactivated by a partial removal
    ///      below the value minimum (config kept, no node), fees accrue, the price crosses the exit.
    ///      autoCollect must not compound and re-arm the exit behind the cursor; the owner's own add
    ///      is refused while the exit is satisfied. Fails on f6d0fb4: autoCollect compounded the
    ///      fees, reactivated the position and armed a dormant exit node.
    function testV4LE740_InactiveCollectDoesNotRearmCrossedExit() public {
        int24 s = poolKey.tickSpacing;
        hook.setPositionConfig(
            token2Id,
            _buildNonVaultModeConfig(
                PositionModeFlags.MODE_AUTO_COLLECT | PositionModeFlags.MODE_AUTO_EXIT,
                false,
                true,
                tickLower2 - s,
                type(int24).max
            )
        );
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        (, uint32 lowerBefore,) = hook.lowerTriggerAfterSwap(poolId);

        v4Oracle.setMockPositionValue(0.001 ether);
        uint128 step = positionManager.getPositionLiquidity(token2Id) / 20;
        positionManager.decreaseLiquidity(token2Id, step, 0, 0, address(this), block.timestamp, "");
        (,, uint32 lastActivated,,,,,) = hook.positionStates(token2Id);
        assertEq(lastActivated, 0, "deactivated below the value minimum");
        (, uint32 lowerInactive,) = hook.lowerTriggerAfterSwap(poolId);
        assertEq(lowerInactive, lowerBefore - 1, "exit node removed while inactive");

        // fees accrue while inactive, then the price crosses the exit
        _swapHookedPoolBothWays(1e17);
        _swap(true, 12e17);
        assertLt(_currentTick(), tickLower2 - s, "price past the exit");
        v4Oracle.setMockPositionValue(1 ether);

        uint128 liquidityBefore = positionManager.getPositionLiquidity(token2Id);
        uint256[] memory ids = new uint256[](1);
        ids[0] = token2Id;
        vm.prank(makeAddr("keeper"));
        hook.autoCollect(ids);

        assertEq(positionManager.getPositionLiquidity(token2Id), liquidityBefore, "nothing compounded");
        (,, lastActivated,,,,,) = hook.positionStates(token2Id);
        assertEq(lastActivated, 0, "still inactive");
        (, uint32 lowerAfter,) = hook.lowerTriggerAfterSwap(poolId);
        assertEq(lowerAfter, lowerInactive, "no dormant exit node armed");

        vm.expectRevert(_afterAddLiquidityRevert(abi.encodeWithSignature("TriggerAlreadySatisfied()")));
        _increaseRaw(token2Id, step);
    }

    /// @dev Positive control for the dispatch-scope half of the fix: an add the hook performs inside
    ///      its own dispatch (the restore after a failed lend deposit) passes the satisfied-trigger
    ///      refusal, which only applies to external arming. Passes on f6d0fb4 by construction (no
    ///      refusal existed); it pins the exemption's scope.
    function testV4LE740_InWalkRestoreAddKeepsExemption() public {
        uint256 id = _mintAutoLendPosition(60);
        uint128 liquidityBefore = positionManager.getPositionLiquidity(id);
        (, uint32 upperBefore,) = hook.upperTriggerAfterSwap(poolId);
        vm.mockCallRevert(address(vault0), abi.encodeWithSelector(IERC4626.deposit.selector), "paused");

        vm.recordLogs();
        _swap(true, 20e17); // crosses the token0 deposit trigger
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(_sawTopic(logs, RevertHookState.HookAutoLendFailed.selector, 0), "deposit failed");
        assertTrue(_sawActionFailed(logs, id), "action reported failed");
        uint128 liquidityAfter = positionManager.getPositionLiquidity(id);
        assertGe(liquidityAfter, liquidityBefore, "liquidity restored in-walk (plus the swap's fees)");
        assertApproxEqRel(liquidityAfter, liquidityBefore, 1e16);
        (,, uint32 lastActivated, , uint256 shares,,,) = hook.positionStates(id);
        assertGt(lastActivated, 0, "still active");
        assertEq(shares, 0);
        (, uint32 upperAfter,) = hook.upperTriggerAfterSwap(poolId);
        assertEq(upperAfter, upperBefore, "the opposite deposit trigger stays armed");
    }

    // ==================== V4LE-3: force exit and automatic partial redeem ====================

    /// @dev AutoLendForceExit reports the shares actually redeemed, not the recorded total: the
    ///      unhonoured remainder is handed to the depositor as shares. Fails on f6d0fb4: the event
    ///      carried the full recorded amount for a half-honoured redeem.
    function testV4LE3_ForceExitEventReportsRedeemedShares() public {
        uint256 id = _createActiveAutoLendPosition();
        (,,,, uint256 shares,, address lendVault,) = hook.positionStates(id);
        vm.mockCall(lendVault, abi.encodeCall(IERC4626.maxRedeem, (address(hook))), abi.encode(shares / 2));
        uint256 shareBalanceBefore = IERC20(lendVault).balanceOf(address(this));

        vm.recordLogs();
        hook.autoLendForceExit(id);
        (bool found, uint256 amount, uint256 reportedShares) = _findForceExit(vm.getRecordedLogs(), id);

        assertTrue(found);
        assertEq(reportedShares, shares / 2, "the event reports the shares actually redeemed");
        assertEq(amount, IERC4626(lendVault).previewRedeem(shares / 2), "and their assets");
        assertEq(IERC20(lendVault).balanceOf(address(this)) - shareBalanceBefore, shares - shares / 2);
    }

    /// @dev The lend vault honours only half the shares. The first withdraw re-enters what it got,
    ///      reports DEFERRED (node kept, deferral counted) and the next swap redeems the rest.
    ///      Fails on f6d0fb4: the residual stayed lent with its node re-armed on the bucket the walk
    ///      had just passed, unreachable until a full recross.
    function testV4LE3_PartialAutomaticRedeemRetriesResidual() public {
        LimitedRedeemERC4626Vault limited =
            new LimitedRedeemERC4626Vault(IERC20(Currency.unwrap(currency1)), "Limited Vault Token1", "lvT1");
        hook.setAutoLendVault(Currency.unwrap(currency1), limited);
        uint256 id = _createActiveAutoLendPositionToken1();
        (,,,, uint256 shares,, address lendVault,) = hook.positionStates(id);
        assertEq(lendVault, address(limited));
        limited.setRedeemLimit(shares / 2);
        (, uint32 lowerBefore,) = hook.lowerTriggerAfterSwap(poolId);

        vm.recordLogs();
        _moveTickDownUntil(tickUpper2 + 2 * poolKey.tickSpacing - 1, 2e16, 100); // below the withdraw threshold
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertFalse(_sawActionFailed(logs, id), "a partial redeem is not a failure");
        (,,,, uint256 sharesAfter,,,) = hook.positionStates(id);
        assertEq(sharesAfter, shares - shares / 2, "the honoured half was redeemed");
        assertGt(positionManager.getPositionLiquidity(id), 0, "and re-entered");
        assertEq(_deferrals(id), 1, "retry counted against the deferral budget");
        (, uint32 lowerAfter,) = hook.lowerTriggerAfterSwap(poolId);
        assertEq(lowerAfter, lowerBefore, "withdraw node kept for the residual");

        // the next swap retries and redeems the residual
        _swap(true, 2e16);
        uint32 lastActivated;
        (,, lastActivated,, sharesAfter,,,) = hook.positionStates(id);
        assertEq(sharesAfter, 0, "residual redeemed on retry");
        assertEq(_deferrals(id), 0, "budget reset after the completed action");
        assertGt(lastActivated, 0, "position stays automated");
    }

    /// @dev The vault keeps honouring only an eighth: four deferred retries spend the budget, the
    ///      position is disarmed (HookActionFailed + AutomationDisarmed) with the residual still
    ///      recorded, and the depositor's force exit redeems what the vault allows and hands over
    ///      the rest as shares. AutoLendForceExit reports the shares actually redeemed.
    function testV4LE3_ResidualDisarmsAfterDeferralBudgetThenForceExitRecovers() public {
        LimitedRedeemERC4626Vault limited =
            new LimitedRedeemERC4626Vault(IERC20(Currency.unwrap(currency1)), "Limited Vault Token1", "lvT1");
        hook.setAutoLendVault(Currency.unwrap(currency1), limited);
        uint256 id = _createActiveAutoLendPositionToken1();
        (,,,, uint256 shares,,,) = hook.positionStates(id);
        uint256 slice = shares / 8;
        limited.setRedeemLimit(slice);

        _moveTickDownUntil(tickUpper2 + 2 * poolKey.tickSpacing - 1, 2e16, 100);
        _swap(true, 2e16);
        _swap(true, 2e16);
        assertEq(_deferrals(id), 3, "three deferrals so far");
        vm.recordLogs();
        _swap(true, 2e16);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(_sawActionFailed(logs, id), "budget spent: the node is consumed");
        assertTrue(_sawTopic(logs, RevertHookState.AutomationDisarmed.selector, id), "and the position disarmed");
        (,, uint32 lastActivated,, uint256 residual,,,) = hook.positionStates(id);
        assertEq(lastActivated, 0, "deactivated");
        assertEq(residual, shares - 4 * slice, "every retry redeemed a slice; the residual is still recorded");
        assertEq(_deferrals(id), 0);

        // the depositor recovers: one more slice redeemed, the rest returned as shares
        uint256 shareBalanceBefore = limited.balanceOf(address(this));
        uint256 token1Before = currency1.balanceOf(address(this));
        vm.recordLogs();
        hook.autoLendForceExit(id);
        logs = vm.getRecordedLogs();
        (bool found, uint256 amount, uint256 reportedShares) = _findForceExit(logs, id);
        assertTrue(found);
        assertEq(reportedShares, slice, "the event reports the shares actually redeemed");
        assertEq(amount, limited.previewRedeem(slice), "and the assets they returned");
        assertEq(limited.balanceOf(address(this)) - shareBalanceBefore, residual - slice, "unhonoured shares handed over");
        assertGt(currency1.balanceOf(address(this)) - token1Before, 0, "redeemed assets paid out");
        (,,,, uint256 sharesAfter,,,) = hook.positionStates(id);
        assertEq(sharesAfter, 0);
    }

    // ==================== V4LE-2999: custody change during the walk ====================

    /// @dev The NFT changed hands after the deposit (an intermediary's custody window). At zero
    ///      tolerance the withdraw re-enters by remint, which needs no approval on the old NFT: it
    ///      must not run and mint the principal to the current holder. The action is deferred
    ///      (node kept, nothing redeemed, no replacement NFT) and the recorded depositor withdraws
    ///      afterwards. Fails on f6d0fb4: the withdraw ran and the replacement NFT holding the
    ///      principal was minted to the custodian.
    function testV4LE2999_CustodyChangeDefersAndDepositorRecovers() public {
        uint256 id = _mintAutoLendPosition(0);
        _swap(true, 20e17); // the token0 deposit trigger fires
        (,,,, uint256 shares,,,) = hook.positionStates(id);
        assertGt(shares, 0, "lent");
        address custodian = makeAddr("custodian");
        IERC721(address(positionManager)).transferFrom(address(this), custodian, id);
        (, uint32 upperBefore,) = hook.upperTriggerAfterSwap(poolId);
        uint256 nextTokenId = positionManager.nextTokenId();

        vm.recordLogs();
        _moveTickUpUntil(tickLower2, 5e16, 100); // back at the range: the withdraw fires
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertFalse(_sawActionFailed(logs, id), "deferred, not consumed");
        (,,,, uint256 sharesAfter,,,) = hook.positionStates(id);
        assertEq(sharesAfter, shares, "nothing redeemed while the NFT is in foreign custody");
        assertEq(positionManager.nextTokenId(), nextTokenId, "no replacement NFT minted to the holder");
        assertEq(_deferrals(id), 1);
        (, uint32 upperAfter,) = hook.upperTriggerAfterSwap(poolId);
        assertEq(upperAfter, upperBefore, "withdraw node kept");
        assertEq(currency0.balanceOf(custodian), 0, "holder received nothing");

        uint256 depositor0Before = currency0.balanceOf(address(this));
        hook.autoLendForceExit(id);
        (,,,, sharesAfter,,,) = hook.positionStates(id);
        assertEq(sharesAfter, 0, "depositor withdrew");
        assertGt(currency0.balanceOf(address(this)) - depositor0Before, 0, "and was paid");
        assertEq(currency0.balanceOf(custodian), 0);
    }

    // ==================== V4LE-829: partial repayment vs minLoanSize ====================

    /// @dev A deleverage whose planned repayment would leave 0 < debt < minLoanSize is clamped to
    ///      land exactly on the minimum. Fails on f6d0fb4: the vault refused the repayment and the
    ///      action failed with the debt untouched.
    function testV4LE829_DeleverageLandsOnMinimumLoanSize() public {
        V4Vault lendVault = _deployLendVault(currency0, 0.05 ether);
        IERC20(Currency.unwrap(currency0)).approve(address(lendVault), 1e18);
        lendVault.deposit(1e18, address(this));
        IERC721(address(positionManager)).approve(address(lendVault), token2Id);
        lendVault.create(token2Id, address(this));
        lendVault.approveTransform(token2Id, address(hook), true);
        v4Oracle.setMockPositionValue(0.6 ether);
        lendVault.borrow(token2Id, 0.1 ether);
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token2Id);

        vm.recordLogs();
        hook.setPositionConfig(token2Id, _autoLeverageConfig(500)); // target far below the current ratio
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertFalse(_sawActionFailed(logs, token2Id));
        assertTrue(_sawTopic(logs, RevertHookState.AutoLeverage.selector, token2Id), "deleveraged");
        (uint256 debt,,,,) = lendVault.loanInfo(token2Id);
        assertEq(debt, lendVault.minLoanSize(), "repayment clamped onto the minimum loan size");
        assertLt(positionManager.getPositionLiquidity(token2Id), liquidityBefore, "collateral reduced");
        assertFalse(hook.autoLeverageNeedsAttention(token2Id));
    }

    // ==================== V4LE-1479: price-limited debt exit ====================

    /// @dev With a real price limit the first repayment swap fills only partially; the consolidation
    ///      swap is partial too and its proceeds must repay the rest before the exit reports success.
    ///      Fails on f6d0fb4: no second repayment, the exit succeeded with debt left in the vault.
    function testV4LE1479_PriceLimitedExitRepaysFromConsolidation() public {
        V4Vault lendVault = _deployLendVault(currency1, 0.005 ether);
        IERC20(Currency.unwrap(currency1)).approve(address(lendVault), 1e18);
        lendVault.deposit(1e18, address(this));
        IERC721(address(positionManager)).approve(address(lendVault), token2Id);
        lendVault.create(token2Id, address(this));
        lendVault.approveTransform(token2Id, address(hook), true);
        lendVault.borrow(token2Id, 0.08 ether);
        hook.setSwapProtectionConfig(token2Id, 10, 10);
        uint256 vaultBalanceBefore = currency1.balanceOf(address(lendVault));

        RevertHookState.PositionConfig memory config = _exitConfig(tickLower2, type(int24).max);
        hook.setPositionConfig(token2Id, config);

        vm.recordLogs();
        _swap(true, 1e18); // crosses the exit
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(_sawTopic(logs, RevertHookState.AutoExit.selector, token2Id), "exit reported");
        assertFalse(_sawActionFailed(logs, token2Id));
        (bool partialFill,,) = _findSwapPartial(logs, token2Id);
        assertTrue(partialFill, "the consolidation swap was price-limited");
        assertEq(positionManager.getPositionLiquidity(token2Id), 0, "position exited");
        (uint256 debt,,,,) = lendVault.loanInfo(token2Id);
        assertEq(debt, 0, "no debt left behind a successful exit");
        assertEq(currency1.balanceOf(address(lendVault)) - vaultBalanceBefore, 0.08 ether, "vault repaid in full");
        assertEq(currency0.balanceOf(address(hook)) + currency1.balanceOf(address(hook)), 0, "no stranded tokens");
    }

    // ==================== helpers ====================

    function _modeNoneConfig() internal pure returns (RevertHookState.PositionConfig memory config) {}

    function _exitConfig(int24 lower, int24 upper) internal pure returns (RevertHookState.PositionConfig memory) {
        return RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: lower,
            autoExitTickUpper: upper,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: 0,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });
    }

    function _autoLeverageConfig(uint16 targetBps) internal pure returns (RevertHookState.PositionConfig memory) {
        return RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_LEVERAGE,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: type(int24).min,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: 0,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: targetBps
        });
    }

    /// @dev A configured, not yet lent AUTO_LEND position on [tickLower2, tickUpper2].
    function _mintAutoLendPosition(int24 tolerance) internal returns (uint256 id) {
        hook.setMaxTicksFromOracle(1000);
        (id,) = positionManager.mint(
            poolKey, tickLower2, tickUpper2, 50e18, type(uint256).max, type(uint256).max, address(this),
            block.timestamp, Constants.ZERO_BYTES
        );
        RevertHookState.PositionConfig memory config = _modeNoneConfig();
        config.modeFlags = PositionModeFlags.MODE_AUTO_LEND;
        config.autoExitTickLower = type(int24).min;
        config.autoExitTickUpper = type(int24).max;
        config.autoLendToleranceTick = tolerance;
        hook.setPositionConfig(id, config);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
    }

    function _deployLendVault(Currency lendCurrency, uint256 minLoanSize) internal returns (V4Vault lendVault) {
        InterestRateModel interestRateModel = new InterestRateModel(0, 0, 0, 0);
        lendVault = new V4Vault(
            "Local lending vault",
            "lLOCAL",
            Currency.unwrap(lendCurrency),
            positionManager,
            interestRateModel,
            v4Oracle,
            NativeWrapper(payable(address(positionManager))).WETH9()
        );
        uint32 collateralFactor = uint32(uint256(2 ** 32) * 9 / 10);
        lendVault.setTokenConfig(Currency.unwrap(currency0), collateralFactor, type(uint32).max);
        lendVault.setTokenConfig(Currency.unwrap(currency1), collateralFactor, type(uint32).max);
        lendVault.setHookAllowList(address(hook), true);
        lendVault.setTransformer(address(hook), true);
        lendVault.setLimits(minLoanSize, 10e18, 10e18, 10e18, 10e18);
        hook.setVault(address(lendVault));
    }

    function _swap(bool zeroForOne, uint256 amountIn) internal {
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: zeroForOne,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });
    }

    function _currentTick() internal view returns (int24 tick) {
        (, tick,,) = poolManager.getSlot0(poolId);
    }

    function _increaseRaw(uint256 id, uint128 liquidity) internal {
        bytes memory actions = abi.encodePacked(uint8(Actions.INCREASE_LIQUIDITY), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(id, liquidity, type(uint128).max, type(uint128).max, bytes(""));
        params[1] = abi.encode(poolKey.currency0, poolKey.currency1);
        positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);
    }

    /// @dev PositionState.deferrals: slot 3 of the struct, byte 23 (after autoLendVault and
    ///      autoLeverageBaseTick). Not exposed by a view.
    function _deferrals(uint256 id) internal view returns (uint8) {
        bytes32 base = keccak256(abi.encode(id, POSITION_STATES_SLOT));
        uint256 word = uint256(vm.load(address(hook), bytes32(uint256(base) + 3)));
        return uint8(word >> (23 * 8));
    }

    function _sawTopic(Vm.Log[] memory logs, bytes32 topic, uint256 forTokenId) internal pure returns (bool) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != topic) continue;
            if (forTokenId == 0 || (logs[i].topics.length > 1 && uint256(logs[i].topics[1]) == forTokenId)) return true;
        }
        return false;
    }

    function _sawActionFailed(Vm.Log[] memory logs, uint256 forTokenId) internal pure returns (bool) {
        return _sawTopic(logs, keccak256("HookActionFailed(uint256,uint8)"), forTokenId)
            || _sawTopic(logs, keccak256("HookActionFailed(uint256,uint8,bool,int24)"), forTokenId);
    }

    function _findSwapFailed(Vm.Log[] memory logs) internal pure returns (bool found, bytes memory reason) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != RevertHookState.HookSwapFailed.selector) continue;
            (,, reason) = abi.decode(logs[i].data, (PoolKey, SwapParams, bytes));
            return (true, reason);
        }
    }

    function _findSwapPartial(Vm.Log[] memory logs, uint256 forTokenId)
        internal
        pure
        returns (bool found, uint256 requested, uint256 swapped)
    {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != RevertHookState.HookSwapPartial.selector) continue;
            if (uint256(logs[i].topics[1]) != forTokenId) continue;
            (, requested, swapped) = abi.decode(logs[i].data, (bool, uint256, uint256));
            return (true, requested, swapped);
        }
    }

    function _findForceExit(Vm.Log[] memory logs, uint256 forTokenId)
        internal
        pure
        returns (bool found, uint256 amount, uint256 shares)
    {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != RevertHookState.AutoLendForceExit.selector) continue;
            if (uint256(logs[i].topics[1]) != forTokenId) continue;
            (, amount, shares) = abi.decode(logs[i].data, (address, uint256, uint256));
            return (true, amount, shares);
        }
    }
}

/// @notice V4LE-783, lease-controller twin: the rent accrued while an LP was in range is dripped to
///         that LP before a hook-owned swap moves the price, not to whoever is in range afterwards.
contract CantinaFixesActionsLeaseTest is HookLeaseControllerTest {
    using EasyPosm for IPositionManager;
    using StateLibrary for IPoolManager;

    /// @dev Inverts the auditors' PoC: incumbent LP in range, a staged range just above it, and a
    ///      config-time AUTO_LEVERAGE whose same-pool swap carries the price into the staged range
    ///      before any liquidity touch. Fails on f6d0fb4: the first checkpoint was the leverage's
    ///      liquidity add, after the swap, so the staged range took the incumbent's rent.
    function testV4LE783_LeaseDripPaysIncumbentBeforeHookOwnedSwap() public {
        // zero LP fee: the only token1 the ranges can earn is the lease rent
        HookLeaseController.PoolLeaseConfig memory config = _defaultConfig();
        config.normalLpFee = 0;
        leaseController.configurePool(leasePoolKey, config);
        v4Oracle.setPoolKey(Currency.unwrap(currency0), Currency.unwrap(currency1), leasePoolKey);

        (uint256 incumbentId,) = _mintRange(-60, 60, 200e18); // in range at tick 0, with the fixture's full range
        (uint256 stagedId,) = _mintRange(60, 600, 1000e18); // out of range until the price rises past 60
        (uint256 collateralId,) = _mintRange(600, 1200, 100e18); // pure token0 wherever the swap lands

        V4Vault lendVault = new V4Vault(
            "Local lending vault",
            "lLOCAL",
            address(token1),
            positionManager,
            new InterestRateModel(0, 0, 0, 0),
            v4Oracle,
            NativeWrapper(payable(address(positionManager))).WETH9()
        );
        uint32 collateralFactor = uint32(uint256(2 ** 32) * 9 / 10);
        lendVault.setTokenConfig(address(token0), collateralFactor, type(uint32).max);
        lendVault.setTokenConfig(address(token1), collateralFactor, type(uint32).max);
        lendVault.setHookAllowList(address(hook), true);
        lendVault.setTransformer(address(hook), true);
        lendVault.setLimits(0, 100e18, 100e18, 100e18, 100e18);
        hook.setVault(address(lendVault));
        token1.approve(address(lendVault), 10e18);
        lendVault.deposit(10e18, address(this));
        IERC721(address(positionManager)).approve(address(lendVault), collateralId);
        lendVault.create(collateralId, address(this));
        lendVault.approveTransform(collateralId, address(hook), true);
        v4Oracle.setMockPositionValue(1000e18);

        // rent accrues with the incumbent in range and no pool touch in between
        _startLease(lesseeA, address(lesseeSwapper), 1e18, 0.2e18);
        uint256 rentPerSecond = leaseController.rentPerSecond(leasePoolId);
        vm.warp(block.timestamp + 1800);
        uint256 rent = rentPerSecond * 1800;
        uint256 net = rent - rent * PROTOCOL_FEE_BPS / 10_000;

        // config-time leverage: borrow token1, sell it for token0 in this pool, add to the collateral
        RevertHookState.PositionConfig memory leverage;
        leverage.modeFlags = PositionModeFlags.MODE_AUTO_LEVERAGE;
        leverage.autoExitTickLower = type(int24).min;
        leverage.autoExitTickUpper = type(int24).max;
        leverage.autoLeverageTargetBps = 50;
        uint256 poolManagerBefore = token1.balanceOf(address(poolManager));
        hook.setPositionConfig(collateralId, leverage);

        (, int24 tick,,) = poolManager.getSlot0(leasePoolId);
        assertGt(tick, 60, "the hook-owned swap carried the price into the staged range");
        (uint256 debt,,,,) = lendVault.loanInfo(collateralId);
        assertGt(debt, 0, "levered");
        (,,,,,, uint256 pending) = leaseController.getPoolLeaseState(leasePoolId);
        assertEq(pending, 0, "the whole accrual dripped");

        // the drip went to the set in range while the rent accrued
        uint256 incumbentRent = _collectToken1(incumbentId);
        uint256 stagedRent = _collectToken1(stagedId);
        assertApproxEqRel(incumbentRent, net * 2 / 3, 1e14, "incumbent paid its share (200 of 300 in range)");
        assertEq(stagedRent, 0, "the staged range earned nothing");
        assertGe(token1.balanceOf(address(poolManager)) + incumbentRent, poolManagerBefore + net - debt, "rent donated");
    }

    function _mintRange(int24 lower, int24 upper, uint128 liquidity) internal returns (uint256 id, BalanceDelta delta) {
        return positionManager.mint(
            leasePoolKey, lower, upper, liquidity, type(uint256).max, type(uint256).max, address(this),
            block.timestamp, Constants.ZERO_BYTES
        );
    }

    function _collectToken1(uint256 id) internal returns (uint256 amount) {
        uint256 before = token1.balanceOf(address(this));
        positionManager.decreaseLiquidity(id, 0, 0, 0, address(this), block.timestamp, Constants.ZERO_BYTES);
        return token1.balanceOf(address(this)) - before;
    }
}
