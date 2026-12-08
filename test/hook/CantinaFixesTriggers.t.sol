// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import {NativeWrapper} from "@uniswap/v4-periphery/src/base/NativeWrapper.sol";
import {Vm} from "forge-std/Vm.sol";

import {EasyPosm} from "test/utils/libraries/EasyPosm.sol";
import {RevertHookTest} from "test/hook/RevertHook.t.sol";
import {RevertHookState} from "src/hook/RevertHookState.sol";
import {PositionModeFlags} from "src/hook/lib/PositionModeFlags.sol";
import {IVault} from "src/vault/interfaces/IVault.sol";
import {V4Vault} from "src/vault/V4Vault.sol";
import {InterestRateModel} from "src/vault/InterestRateModel.sol";

/// @dev Unprivileged swapper: an exact-input swap that ends exactly at a chosen sqrtPriceLimitX96,
///      which the router helpers of the base fixture cannot express. Settles against the caller.
contract LimitSwapper {
    IPoolManager immutable poolManager;

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    function swapToLimit(PoolKey memory key, bool zeroForOne, uint256 amountIn, uint160 limit) external {
        poolManager.unlock(abi.encode(key, zeroForOne, amountIn, limit, msg.sender));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "not pool manager");
        (PoolKey memory key, bool zeroForOne, uint256 amountIn, uint160 limit, address payer) =
            abi.decode(data, (PoolKey, bool, uint256, uint160, address));
        BalanceDelta delta = poolManager.swap(key, SwapParams(zeroForOne, -int256(amountIn), limit), "");
        _settle(key.currency0, delta.amount0(), payer);
        _settle(key.currency1, delta.amount1(), payer);
        return "";
    }

    function _settle(Currency currency, int128 amount, address payer) internal {
        if (amount < 0) {
            poolManager.sync(currency);
            IERC20(Currency.unwrap(currency)).transferFrom(payer, address(poolManager), uint256(uint128(-amount)));
            poolManager.settle();
        } else if (amount > 0) {
            poolManager.take(currency, payer, uint256(uint128(amount)));
        }
    }
}

/// @notice Regressions for the Cantina competition findings of the trigger-semantics workstream
///         (V4LE-961, V4LE-1424, V4LE-6441, V4LE-2047, V4LE-551) that the first integration pass
///         left uncovered at the hook level.
contract CantinaFixesTriggersTest is RevertHookTest {
    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    LimitSwapper internal limitSwapper;

    function _limitSwapper() internal returns (LimitSwapper) {
        if (address(limitSwapper) == address(0)) {
            limitSwapper = new LimitSwapper(poolManager);
            IERC20(Currency.unwrap(currency0)).approve(address(limitSwapper), type(uint256).max);
            IERC20(Currency.unwrap(currency1)).approve(address(limitSwapper), type(uint256).max);
        }
        return limitSwapper;
    }

    function _currentTick() internal view returns (int24 tick) {
        (, tick,,) = poolManager.getSlot0(poolId);
    }

    /// @dev Swaps the hooked pool up to `sqrtPriceX96` in a fresh block (newly armed nodes are live).
    ///      The pool lands exactly on the limit unless a fired action's own swap moves it further.
    function _swapToPrice(uint160 sqrtPriceX96) internal {
        (uint160 current,,,) = poolManager.getSlot0(poolId);
        if (current == sqrtPriceX96) return;
        vm.roll(vm.getBlockNumber() + 1);
        _limitSwapper().swapToLimit(poolKey, sqrtPriceX96 < current, 1e24, sqrtPriceX96);
    }

    /// @dev Swaps to `tick` (getTickAtSqrtPrice(getSqrtPriceAtTick(t)) == t) and, when no action is
    ///      expected to fire, checks that the pool rests exactly there.
    function _swapToTick(int24 tick, bool expectQuiet) internal {
        _swapToPrice(TickMath.getSqrtPriceAtTick(tick));
        if (expectQuiet) assertEq(_currentTick(), tick, "quiet swap must land on the requested tick");
    }

    function _mintAt(int24 lower, int24 upper, uint128 liquidity) internal returns (uint256 id) {
        (id,) = positionManager.mint(
            poolKey, lower, upper, liquidity, type(uint256).max, type(uint256).max, address(this), block.timestamp,
            Constants.ZERO_BYTES
        );
    }

    function _emptyConfig() internal pure returns (RevertHookState.PositionConfig memory config) {
        config = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_NONE,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: type(int24).min,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: type(int24).min,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });
    }

    // ==================== V4LE-961: lower nodes fire strictly below the threshold ====================

    /// @dev `tickLower - limit` is the threshold: the lower AUTO_RANGE node (or the relative exit with
    ///      offset `limit`) must stay silent for every price at or above it, including the whole
    ///      lowest in-range bucket `[threshold, threshold + spacing)`, and fire once `tick < threshold`.
    ///      The audited code armed the node on the threshold bucket, which the walk evaluates on the
    ///      floored live bucket, so it already fired at `threshold + spacing - 1`.
    function _assertLowerThresholdSemantics(bool relativeExit, int24 posLower, int24 posUpper, int24 limit)
        internal
    {
        hook.setMaxTicksFromOracle(1000);
        int24 spacing = poolKey.tickSpacing;
        int24 threshold = posLower - limit;

        _swapToTick((posLower + posUpper) / 2, true);
        uint256 id = _mintAt(posLower, posUpper, 1e18);
        uint128 liquidity = positionManager.getPositionLiquidity(id);
        (uint32 lowerBefore,) = _getTriggerListSizes();

        RevertHookState.PositionConfig memory config = _emptyConfig();
        if (relativeExit) {
            config.modeFlags = PositionModeFlags.MODE_AUTO_EXIT;
            config.autoExitIsRelative = true;
            config.autoExitTickLower = limit;
        } else {
            config.modeFlags = PositionModeFlags.MODE_AUTO_RANGE;
            config.autoRangeLowerLimit = limit;
            config.autoRangeLowerDelta = -spacing;
            config.autoRangeUpperDelta = spacing;
        }
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        hook.setPositionConfig(id, config);
        uint256 nextTokenId = positionManager.nextTokenId();
        {
            (uint32 lowerArmed,) = _lowerList();
            assertEq(lowerArmed, lowerBefore + 1, "one lower node armed");
        }
        int24 armedAt;
        (, armedAt) = _lowerList();

        // Top of the lowest in-range bucket: nothing may fire.
        _swapToTick(threshold + spacing - 1, false);
        _assertUntouched(id, liquidity, nextTokenId, config.modeFlags, threshold + spacing - 1, "top of the lowest bucket at/above the limit");
        // On the threshold tick itself (one sqrt-price unit above its boundary, which an initialised
        // tick would otherwise report as `threshold - 1`): still at-or-above, nothing may fire.
        _swapToPrice(TickMath.getSqrtPriceAtTick(threshold) + 1);
        _assertUntouched(id, liquidity, nextTokenId, config.modeFlags, threshold, "on the threshold tick");

        // One tick further: strictly below the threshold, the action fires.
        _swapToTick(threshold - 1, false);
        assertLt(_currentTick(), threshold, "price strictly below the threshold");
        assertEq(positionManager.getPositionLiquidity(id), 0, "action fires once tick < tickLower - limit");
        if (relativeExit) {
            assertEq(positionManager.nextTokenId(), nextTokenId, "exit mints nothing");
            (uint8 flags,,,,,,,,,,,,) = hook.positionConfigs(id);
            assertEq(flags, PositionModeFlags.MODE_NONE, "exit disables the position");
        } else {
            assertEq(positionManager.nextTokenId(), nextTokenId + 1, "range action mints one replacement");
            assertGt(positionManager.getPositionLiquidity(nextTokenId), 0, "replacement holds liquidity");
        }
        _verifyNoLeftoverBalances("lower threshold crossing");
        // Placement, checked last so a regression shows up as the premature action above first: the
        // node the walk evaluates on the floored live bucket sits strictly below the threshold bucket.
        assertLt(armedAt, threshold, "the lower node sits strictly below the threshold bucket");
    }

    function _assertUntouched(
        uint256 id,
        uint128 liquidity,
        uint256 nextTokenId,
        uint8 flags,
        int24 tick,
        string memory where
    ) internal view {
        assertEq(
            positionManager.getPositionLiquidity(id),
            liquidity,
            string.concat("lower node must not fire ", where)
        );
        assertEq(positionManager.nextTokenId(), nextTokenId, string.concat("no remint ", where));
        (uint8 liveFlags,,,,,,,,,,,,) = hook.positionConfigs(id);
        assertEq(liveFlags, flags, string.concat("config untouched ", where));
        // an action's own swap would have carried the pool past the limit
        assertEq(_currentTick(), tick, string.concat("no action moved the price ", where));
    }

    function _lowerList() internal view returns (uint32 size, int24 head) {
        (, size, head) = hook.lowerTriggerAfterSwap(poolId);
    }

    function testV4LE961_LowerRangeTriggerFiresStrictlyBelowLimit_PositiveTicks() public {
        _assertLowerThresholdSemantics(false, 120, 240, 0);
    }

    function testV4LE961_LowerRangeTriggerFiresStrictlyBelowLimit_NegativeTicks() public {
        _assertLowerThresholdSemantics(false, -240, -120, 0);
    }

    function testV4LE961_LowerRangeTriggerFiresStrictlyBelowNonZeroLimit() public {
        _assertLowerThresholdSemantics(false, 120, 240, poolKey.tickSpacing);
    }

    function testV4LE961_RelativeExitFiresStrictlyBelowOffset_PositiveTicks() public {
        _assertLowerThresholdSemantics(true, 120, 240, 0);
    }

    function testV4LE961_RelativeExitFiresStrictlyBelowOffset_NegativeTicks() public {
        _assertLowerThresholdSemantics(true, -240, -120, 0);
    }

    function testV4LE961_RelativeExitFiresStrictlyBelowNonZeroOffset() public {
        _assertLowerThresholdSemantics(true, -240, -120, poolKey.tickSpacing);
    }

    /// @notice The config-time immediate check uses the same threshold: a position whose price sits in
    ///         its lowest in-range bucket is armed, not reminted; one bucket lower it remints at once.
    function testV4LE961_ConfigInLowestInRangeBucketArmsInsteadOfReminting() public {
        hook.setMaxTicksFromOracle(1000);
        int24 spacing = poolKey.tickSpacing;
        int24 posLower = 120;
        int24 posUpper = 240;

        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        _swapToTick(posLower + spacing / 2, true); // lowest in-range bucket
        uint256 id = _mintAt(posLower, posUpper, 1e18);
        uint128 liquidity = positionManager.getPositionLiquidity(id);
        uint256 nextTokenId = positionManager.nextTokenId();

        RevertHookState.PositionConfig memory config = _emptyConfig();
        config.modeFlags = PositionModeFlags.MODE_AUTO_RANGE;
        config.autoRangeLowerLimit = 0;
        config.autoRangeLowerDelta = -spacing;
        config.autoRangeUpperDelta = spacing;
        hook.setPositionConfig(id, config);
        assertEq(positionManager.getPositionLiquidity(id), liquidity, "in range at config time: no immediate remint");
        assertEq(positionManager.nextTokenId(), nextTokenId, "in range at config time: nothing minted");
        (,, uint32 activated,,,,,) = hook.positionStates(id);
        assertGt(activated, 0, "armed instead");

        // Strictly below the range at config time: the immediate execution remints.
        hook.setPositionConfig(id, _emptyConfig());
        _swapToTick(posLower - 1, true);
        uint256 other = _mintAt(posLower, posUpper, 1e18);
        nextTokenId = positionManager.nextTokenId();
        hook.setPositionConfig(other, config);
        assertEq(positionManager.getPositionLiquidity(other), 0, "below the range at config time: immediate remint");
        assertEq(positionManager.nextTokenId(), nextTokenId + 1, "replacement minted");
    }

    // ==================== V4LE-1424: a boundary-pinned crossing keeps the co-armed exit ====================

    uint256 internal constant ONE_TICK = type(uint256).max;

    /// @dev The crossing swap ends `offset` sqrt-price units above the replacement's lower bound
    ///      (`autoRangeLowerDelta == 0`, so the replacement starts on the fired bucket). The withdrawn
    ///      holdings are 100% token0 while the price is strictly inside the new range, so the plan has
    ///      to buy a sliver of token1 through the fee-bearing same-pool bisection. The audited solve
    ///      returned 0 input there, the mint produced no liquidity and the restore branch stripped every
    ///      node of the position, the stop-loss included. The remint must go through (V4LE-1181 minimal
    ///      input that buys output) and the exit must follow the replacement. A failure is only
    ///      acceptable as an atomic revert that leaves the exit armed on the old token (V4LE-6543):
    ///      that is what happens one sqrt-price unit inside the bound, where any 1-wei input would
    ///      already carry the same-pool swap past the range bound the plan stops at (V4LE-6441), so
    ///      no balancing swap exists and the one-sided mint yields no liquidity.
    function _assertPinnedCrossingKeepsExit(uint256 offset, bool expectRemint) internal {
        hook.setMaxTicksFromOracle(1000);
        // the attacked path is the fee-bearing same-pool bisection, not the analytic planner
        feeController.setDefaultSwapFeeBps(uint8(RevertHookState.Mode.AUTO_RANGE), 100);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        int24 spacing = poolKey.tickSpacing;
        (uint32 lowerInitial, uint32 upperInitial) = _getTriggerListSizes();
        assertEq(lowerInitial, 0, "fixture starts without lower nodes");

        RevertHookState.PositionConfig memory config = _emptyConfig();
        config.modeFlags = PositionModeFlags.MODE_AUTO_RANGE | PositionModeFlags.MODE_AUTO_EXIT;
        config.autoExitTickUpper = tickUpper3 + spacing; // co-armed stop on the upper list
        config.autoRangeLowerLimit = spacing;
        config.autoRangeLowerDelta = 0; // replacement starts on the fired bucket's boundary
        config.autoRangeUpperDelta = 2 * spacing;
        hook.setPositionConfig(token3Id, config);
        (uint32 lowerArmed, uint32 upperArmed) = _getTriggerListSizes();
        assertEq(lowerArmed, 1, "range node armed");
        assertEq(upperArmed, upperInitial + 1, "exit node armed");
        (, int24 firedBucket) = _lowerList(); // the first bucket the range node fires in
        uint160 bound = TickMath.getSqrtPriceAtTick(firedBucket); // the replacement's lower bound
        uint160 pin = offset == ONE_TICK ? TickMath.getSqrtPriceAtTick(firedBucket + 1) : uint160(bound + offset);
        uint256 nextTokenId = positionManager.nextTokenId();
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);

        vm.recordLogs();
        _swapToPrice(pin);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(upperAfter, upperInitial + 1, "the co-armed exit survives the crossing");
        bool failed = _sawHookActionFailed(logs, token3Id, RevertHookState.Mode.AUTO_RANGE);
        if (!expectRemint) {
            // atomic failure: nothing minted, nothing withdrawn, exit still armed on the old token
            assertTrue(failed, "the pinned remint is expected to fail atomically here");
            assertEq(positionManager.nextTokenId(), nextTokenId, "failed remint mints nothing");
            assertEq(positionManager.getPositionLiquidity(token3Id), liquidityBefore, "failed remint rolls back");
            (uint8 oldFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
            assertEq(oldFlags, config.modeFlags, "failed remint keeps the config");
            _verifyNoLeftoverBalances("pinned crossing rollback");
            return;
        }
        assertFalse(failed, "the pinned remint must succeed");
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "old position emptied");
        assertEq(positionManager.nextTokenId(), nextTokenId + 1, "replacement minted");
        assertGt(positionManager.getPositionLiquidity(nextTokenId), 0, "replacement holds liquidity");
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(nextTokenId);
        assertEq(info.tickLower(), firedBucket, "replacement starts on the fired bucket");
        (uint8 flags,,,,,,,,,,,,) = hook.positionConfigs(nextTokenId);
        assertEq(flags, config.modeFlags, "replacement carries range and exit");
        _verifyNoLeftoverBalances("pinned crossing");
    }

    function testV4LE1424_CrossingPinnedOnTheNewBoundKeepsExit() public {
        _assertPinnedCrossingKeepsExit(0, true);
    }

    function testV4LE1424_CrossingPinnedOneUnitInsideTheNewBoundFailsAtomicallyAndKeepsExit() public {
        _assertPinnedCrossingKeepsExit(1, false);
    }

    function testV4LE1424_CrossingPinned1e13InsideTheNewBoundKeepsExit() public {
        _assertPinnedCrossingKeepsExit(1e13, true);
    }

    function testV4LE1424_CrossingPinnedOneTickInsideTheNewBoundKeepsExit() public {
        _assertPinnedCrossingKeepsExit(ONE_TICK, true);
    }

    // ==================== V4LE-6441: the plan observes the owner's price limit ====================

    /// @dev The auditors' route: 70 thin ranges, so a quote for the full balancing swap runs past the
    ///      planner's step cap, while the owner's one-bp swap protection stops the real swap inside the
    ///      first range. The audited planner never saw the limit, reverted Quote_Truncated, failed the
    ///      action and consumed the node. The plan now stops where the swap stops, so the remint goes
    ///      through and the route never moves past the owner's limit.
    function testV4LE6441_RoutedAutoRangeHonoursSwapProtectionStop() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        int24 spacing = poolKey.tickSpacing;
        PoolKey memory route = PoolKey(currency0, currency1, 0, spacing, IHooks(address(0)));
        poolManager.initialize(route, Constants.SQRT_PRICE_1_1);
        for (uint256 i; i < 70; ++i) {
            int24 lower = int24(int256(i)) * spacing;
            positionManager.mint(
                route, lower, lower + spacing, 1e15, type(uint256).max, type(uint256).max, address(this),
                block.timestamp, Constants.ZERO_BYTES
            );
        }
        _setBidirectionalRoute(route);

        RevertHookState.PositionConfig memory config = _emptyConfig();
        config.modeFlags = PositionModeFlags.MODE_AUTO_RANGE;
        config.autoRangeLowerLimit = 0;
        config.autoRangeUpperLimit = 0;
        config.autoRangeLowerDelta = -spacing;
        config.autoRangeUpperDelta = spacing;
        hook.setPositionConfig(token3Id, config);
        hook.setSwapProtectionConfig(token3Id, 1, 1);
        (, uint128 multiplier1) = hook.swapProtectionConfigs(token3Id);
        (uint160 routePriceBefore,,,) = poolManager.getSlot0(route.toId());
        uint160 limit = uint160(FullMath.mulDiv(routePriceBefore, multiplier1, Q64_TEST));
        uint256 nextTokenId = positionManager.nextTokenId();

        vm.recordLogs();
        // token3 leaves [-60, 60] upwards: all token1, the replacement needs a 1->0 swap on the route
        _swapToTick(tickUpper3 + spacing / 2, false);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertFalse(
            _sawHookActionFailed(logs, token3Id, RevertHookState.Mode.AUTO_RANGE), "routed auto range must succeed"
        );
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "old position emptied");
        assertEq(positionManager.nextTokenId(), nextTokenId + 1, "replacement minted");
        assertGt(positionManager.getPositionLiquidity(nextTokenId), 0, "replacement holds liquidity");
        (uint160 routePriceAfter,,,) = poolManager.getSlot0(route.toId());
        assertGt(routePriceAfter, routePriceBefore, "the balancing swap ran on the route");
        assertLe(routePriceAfter, limit, "the route stops at the owner's price limit");
        _verifyNoLeftoverBalances("routed auto range");
    }

    // ==================== V4LE-2047: the hook's own remint keeps the leverage checkpoint ====================

    function _deployLocalVault() internal returns (V4Vault vault) {
        vault = new V4Vault(
            "Local", "LOCAL", Currency.unwrap(currency0), positionManager, new InterestRateModel(0, 0, 0, 0), v4Oracle,
            NativeWrapper(payable(address(positionManager))).WETH9()
        );
        vault.setHookAllowList(address(hook), true);
        vault.setTransformer(address(hook), true);
        hook.setVault(address(vault));
    }

    function _leverageConfig(bool withRange) internal view returns (RevertHookState.PositionConfig memory config) {
        config = _emptyConfig();
        config.modeFlags = PositionModeFlags.MODE_AUTO_LEVERAGE;
        config.autoLeverageTargetBps = 5000;
        if (withRange) {
            config.modeFlags |= PositionModeFlags.MODE_AUTO_RANGE;
            config.autoRangeLowerLimit = 0;
            config.autoRangeLowerDelta = -poolKey.tickSpacing;
            config.autoRangeUpperDelta = poolKey.tickSpacing;
        }
    }

    /// @dev AUTO_RANGE|AUTO_LEVERAGE on a vault position: the range node (one spacing out) fires long
    ///      before the leverage checkpoint (ten spacings from the base). The audited copy recentred
    ///      `autoLeverageBaseTick` on the fired bucket, so every remint pushed the checkpoint away and
    ///      leverage never ran. The hook's own remint now carries the base; with the loan exactly on
    ///      target nothing is due, so the carried checkpoint is all that keeps the replacement's leverage
    ///      armed from where it was.
    function testV4LE2047_HookRemintCarriesLeverageBaseTick() public {
        hook.setMaxTicksFromOracle(1000);
        int24 spacing = poolKey.tickSpacing;
        V4Vault vault = _deployLocalVault();
        IERC721(address(positionManager)).approve(address(vault), token3Id);
        vault.create(token3Id, address(this));
        vault.approveTransform(token3Id, address(hook), true);
        hook.setPositionConfig(token3Id, _leverageConfig(true));
        (,,,,,,, int24 baseBefore) = hook.positionStates(token3Id);
        assertEq(baseBefore, _getTickLower(_currentTick(), spacing), "base starts on the config bucket");

        uint256 replacement = positionManager.nextTokenId();
        // the loan sits exactly on target after the remint: no catch-up is due, the carried base holds
        vm.mockCall(
            address(vault),
            abi.encodeCall(IVault.loanInfo, (replacement)),
            abi.encode(uint256(5000), uint256(10000), uint256(10000), uint256(0), uint256(0))
        );

        int24 firedBucket = _getTickLower(tickLower3 - 1, spacing);
        vm.recordLogs();
        _swapToTick(tickLower3 - 1, false); // leaves the range downward: the range node fires
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(positionManager.nextTokenId(), replacement + 1, "replacement minted");
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "old position emptied");
        (uint8 flags,,,,,,,,,,,,) = hook.positionConfigs(replacement);
        assertEq(
            flags, PositionModeFlags.MODE_AUTO_RANGE | PositionModeFlags.MODE_AUTO_LEVERAGE, "config follows the remint"
        );
        (,,,,,,, int24 baseAfter) = hook.positionStates(replacement);
        assertTrue(baseAfter != firedBucket, "the checkpoint must not be recentred on the fired bucket");
        assertEq(baseAfter, baseBefore, "the hook's own remint carries the leverage checkpoint");
        assertFalse(
            _sawIndexedTokenEvent(logs, RevertHookState.AutoLeverage.selector, replacement),
            "on target: no leverage action ran"
        );
        assertFalse(hook.autoLeverageNeedsAttention(replacement), "nothing is pending");
        vm.clearMockedCalls();
    }

    /// @dev Decision 20: a vault-driven remint (migrateVaultPosition inside the vault's transform) still
    ///      recentres the checkpoint on the live bucket; only the hook's own remint carries it. The
    ///      vault is stood in for by a registered address with the transform views mocked, as the
    ///      existing migrateVaultPosition tests do.
    function testV4LE2047_VaultDrivenRemintRecentersLeverageBaseTick() public {
        hook.setMaxTicksFromOracle(1000);
        int24 spacing = poolKey.tickSpacing;
        address fakeVault = makeAddr("fakeVault");
        hook.setVault(fakeVault);
        vm.mockCall(fakeVault, abi.encodeWithSignature("asset()"), abi.encode(Currency.unwrap(currency0)));
        vm.mockCall(fakeVault, abi.encodeWithSignature("ownerOf(uint256)"), abi.encode(address(this)));
        // loan on target: the config-time and migration-time leverage checks find nothing due
        vm.mockCall(
            fakeVault,
            abi.encodeWithSignature("loanInfo(uint256)"),
            abi.encode(uint256(5e17), uint256(1e18), uint256(1e18), uint256(0), uint256(0))
        );

        uint256 oldId = _mintAt(tickLower3, tickUpper3, 1e18);
        IERC721(address(positionManager)).transferFrom(address(this), fakeVault, oldId);
        hook.setPositionConfig(oldId, _leverageConfig(false));
        (,,,,,,, int24 baseBefore) = hook.positionStates(oldId);
        assertEq(baseBefore, _getTickLower(_currentTick(), spacing), "base starts on the config bucket");

        // two buckets down: well inside the ten-spacing band, nothing fires
        _swapToTick(tickLower3 - spacing - 1, true);
        int24 liveBucket = _getTickLower(_currentTick(), spacing);
        assertTrue(liveBucket != baseBefore, "the price left the config bucket");

        uint256 newId = _mintAt(tickLower3 - 2 * spacing, tickUpper3 - 2 * spacing, 1e18);
        IERC721(address(positionManager)).transferFrom(address(this), fakeVault, newId);
        vm.mockCall(fakeVault, abi.encodeWithSignature("transformedTokenId()"), abi.encode(newId));
        vm.mockCall(fakeVault, abi.encodeWithSignature("transformOriginTokenId()"), abi.encode(oldId));
        vm.prank(fakeVault);
        hook.migrateVaultPosition(oldId, newId);

        (uint8 flags,,,,,,,,,,,,) = hook.positionConfigs(newId);
        assertEq(flags, PositionModeFlags.MODE_AUTO_LEVERAGE, "config follows the vault remint");
        (,,,,,,, int24 baseAfter) = hook.positionStates(newId);
        assertEq(baseAfter, liveBucket, "a vault-driven remint recentres the checkpoint on the live bucket");
        vm.clearMockedCalls();
    }

    // ==================== V4LE-551: reminting modes need durable operator approval ====================

    /// @dev AUTO_RANGE on a directly owned position mints the replacement to the owner, and a per-token
    ///      approval does not follow it. The audited config accepted the per-token approval and the
    ///      first remint produced an armed replacement the hook could never act on. The config now
    ///      needs setApprovalForAll, while an exit-only config (never remints) keeps working with the
    ///      per-token approval alone.
    function testV4LE551_DirectRangeRequiresDurableOperatorApproval() public {
        int24 spacing = poolKey.tickSpacing;
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        IERC721(address(positionManager)).approve(address(hook), token3Id);
        RevertHookState.PositionConfig memory rangeConfig =
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_RANGE, true, false, type(int24).min, type(int24).max);
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        hook.setPositionConfig(token3Id, rangeConfig);

        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(
                PositionModeFlags.MODE_AUTO_EXIT, false, true, tickLower3 - spacing, tickUpper3 + spacing
            )
        );
        (uint8 exitFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(exitFlags, PositionModeFlags.MODE_AUTO_EXIT, "exit-only automation needs no durable approval");

        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        hook.setPositionConfig(token3Id, rangeConfig);
        (uint8 rangeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(rangeFlags, PositionModeFlags.MODE_AUTO_RANGE, "the durable approval makes AUTO_RANGE configurable");
    }
}
