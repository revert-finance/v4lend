// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {ISubscriber} from "@uniswap/v4-periphery/src/interfaces/ISubscriber.sol";
import {INotifier} from "@uniswap/v4-periphery/src/interfaces/INotifier.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";

import {RevertHookState} from "src/hook/RevertHookState.sol";
import {PositionModeFlags} from "src/hook/lib/PositionModeFlags.sol";
import {RevertHookTest, StaleTickFixture} from "test/hook/RevertHook.t.sol";
import {EasyPosm} from "test/utils/libraries/EasyPosm.sol";

/// @dev Reads the struct slot of a PositionState through the hook's own storage layout, so a
///      packed field the public getter does not expose can be read without a hard-coded slot.
contract PositionStateSlotProbe is RevertHookState {
    function stateSlot(uint256 id) external view returns (bytes32 slot) {
        PositionState storage state = _positionStates[id];
        assembly ("memory-safe") {
            slot := state.slot
        }
    }
}

/// @dev Vault stand-in for the hook's vault-held paths. Mirrors what V4Vault.transform does
///      around the transformer call: the mutex, the ERC721 approval, wrapping the transformer's
///      revert as TransformFailed, learning a reminted token through notifyERC721Received and
///      handing the replacement to migrateVaultPosition afterwards. Loan data is scripted.
contract MockRemintVault {
    error Reentrancy();
    error TransformFailed();
    error MigrationFailed();

    IPositionManager internal immutable positionManager;
    address public immutable asset;
    address internal immutable loanOwner;

    uint256 public transformedTokenId;
    uint256 public transformOriginTokenId;
    uint256 public transforms;
    uint256 internal debt;
    uint256 internal collateral;

    constructor(IPositionManager _positionManager, address _asset, address _loanOwner) {
        positionManager = _positionManager;
        asset = _asset;
        loanOwner = _loanOwner;
    }

    function setLoan(uint256 _debt, uint256 _collateral) external {
        debt = _debt;
        collateral = _collateral;
    }

    /// @dev Pretend a borrower-driven transform is replacing `origin` with `current`.
    function setTransformState(uint256 origin, uint256 current) external {
        transformOriginTokenId = origin;
        transformedTokenId = current;
    }

    function ownerOf(uint256) external view returns (address) {
        return loanOwner;
    }

    function loans(uint256) external pure returns (uint256) {
        return 0;
    }

    function loanInfo(uint256) external view returns (uint256, uint256, uint256, uint256, uint256) {
        return (debt, 0, collateral, 0, 0);
    }

    function notifyERC721Received(uint256 tokenId, address) external {
        transformedTokenId = tokenId;
    }

    function transform(uint256 tokenId, address transformer, bytes calldata data) external returns (uint256 newTokenId) {
        if (transformedTokenId != 0) revert Reentrancy();
        transformedTokenId = tokenId;
        transformOriginTokenId = tokenId;
        ++transforms;
        IERC721(address(positionManager)).approve(transformer, tokenId);
        (bool ok,) = transformer.call(data);
        if (!ok) revert TransformFailed();
        newTokenId = transformedTokenId;
        if (newTokenId != tokenId) {
            (ok,) = transformer.call(abi.encodeWithSignature("migrateVaultPosition(uint256,uint256)", tokenId, newTokenId));
            if (!ok) revert MigrationFailed();
        }
        transformedTokenId = 0;
        transformOriginTokenId = 0;
    }
}

/// @dev The auditors' V4LE-3810 subscriber: accepts the subscription, then burns every gas unit
///      it is handed on any liquidity notification.
contract BurningSubscriber is ISubscriber {
    function notifySubscribe(uint256, bytes memory) external {}

    function notifyUnsubscribe(uint256) external {}

    function notifyModifyLiquidity(uint256, int256, BalanceDelta) external pure {
        assembly {
            invalid()
        }
    }

    function notifyBurn(uint256, address, PositionInfo, uint256, BalanceDelta) external pure {
        assembly {
            invalid()
        }
    }
}

/// @dev Direct PoolManager locker: one or two swaps inside its own unlock, optionally with a gas
///      limit on the swap call (V4LE-392) or a 1-wei PositionManager debit left open across the
///      crossing swap (V4LE-236). Settles whatever net delta the unlock leaves it with.
contract UnlockSwapper is IUnlockCallback {
    enum Kind {
        PLAIN,
        FOREIGN_DELTA,
        ROUND_TRIP
    }

    IPoolManager internal immutable poolManager;
    IPositionManager internal immutable positionManager;

    constructor(IPoolManager _poolManager, IPositionManager _positionManager) {
        poolManager = _poolManager;
        positionManager = _positionManager;
    }

    /// @return ok Whether the swap call itself succeeded (a failed swap leaves nothing to settle).
    function swap(PoolKey memory key, bool zeroForOne, uint256 amountIn, uint256 gas) external returns (bool ok) {
        return abi.decode(poolManager.unlock(abi.encode(Kind.PLAIN, key, zeroForOne, amountIn, gas)), (bool));
    }

    function swapWithForeignDelta(PoolKey memory key, bool zeroForOne, uint256 amountIn) external {
        poolManager.unlock(abi.encode(Kind.FOREIGN_DELTA, key, zeroForOne, amountIn, uint256(0)));
    }

    function roundTrip(PoolKey memory key, uint256 amountDown, uint256 amountUp) external {
        poolManager.unlock(abi.encode(Kind.ROUND_TRIP, key, true, amountDown, amountUp));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "not pm");
        (Kind kind, PoolKey memory key, bool zeroForOne, uint256 amountIn, uint256 extra) =
            abi.decode(data, (Kind, PoolKey, bool, uint256, uint256));
        bool ok = true;
        if (kind == Kind.ROUND_TRIP) {
            _swap(key, true, amountIn, gasleft());
            _swap(key, false, extra, gasleft());
        } else {
            if (kind == Kind.FOREIGN_DELTA) {
                // The auditors' shape: a bare TAKE through the shared PositionManager leaves it
                // one wei in debt while the crossing swap runs.
                bytes[] memory params = new bytes[](1);
                params[0] = abi.encode(key.currency0, address(this), uint256(1));
                positionManager.modifyLiquiditiesWithoutUnlock(abi.encodePacked(uint8(Actions.TAKE)), params);
            }
            ok = _swap(key, zeroForOne, amountIn, extra == 0 ? gasleft() : extra);
            if (kind == Kind.FOREIGN_DELTA) {
                poolManager.sync(key.currency0);
                IERC20(Currency.unwrap(key.currency0)).transfer(address(poolManager), 1);
                poolManager.settleFor(address(positionManager));
            }
        }
        _settle(key.currency0);
        _settle(key.currency1);
        return abi.encode(ok);
    }

    function _swap(PoolKey memory key, bool zeroForOne, uint256 amountIn, uint256 gas) internal returns (bool ok) {
        SwapParams memory params = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: -int256(amountIn),
            sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        (ok,) = address(poolManager).call{gas: gas}(abi.encodeCall(IPoolManager.swap, (key, params, "")));
    }

    function _settle(Currency currency) internal {
        int256 delta = TransientStateLibrary.currencyDelta(poolManager, address(this), currency);
        if (delta < 0) {
            poolManager.sync(currency);
            IERC20(Currency.unwrap(currency)).transfer(address(poolManager), uint256(-delta));
            poolManager.settle();
        } else if (delta > 0) {
            poolManager.take(currency, address(this), uint256(delta));
        }
    }
}

/// @notice Regression tests for the dispatch / walk items of the Cantina remediation review
///         (reviews walk.md, gate.md, triggers.md). Fixtures from test/hook/RevertHook.t.sol:
///         token2Id and token3Id are two-tick positions around the start price; a 7e17 swap
///         crosses one bucket below their lower edge, which is where the exit triggers sit.
contract CantinaFixesDispatchTest is RevertHookTest {
    using StateLibrary for IPoolManager;
    using EasyPosm for IPositionManager;

    bytes32 internal constant DISARMED_TOPIC = keccak256("AutomationDisarmed(uint256)");
    bytes32 internal constant FAILED_TOPIC = keccak256("HookActionFailed(uint256,uint8)");
    bytes32 internal constant FAILED_DETAIL_TOPIC = keccak256("HookActionFailed(uint256,uint8,bool,int24)");

    uint256 internal constant GAS_BUDGET = 3_000_000;
    uint256 internal constant GAS_FLOOR = GAS_BUDGET * 64 * 64 / (63 * 63) + 350_000;

    // ==================== helpers ====================

    function _exitConfig(int24 lower, int24 upper) internal view returns (RevertHookState.PositionConfig memory) {
        return _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_EXIT, false, true, lower, upper);
    }

    function _rangeConfig() internal view returns (RevertHookState.PositionConfig memory) {
        return _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_RANGE, true, false, type(int24).min, type(int24).max);
    }

    function _rangeLeverageConfig(uint16 targetBps) internal view returns (RevertHookState.PositionConfig memory config) {
        config = _rangeConfig();
        config.modeFlags = PositionModeFlags.MODE_AUTO_RANGE | PositionModeFlags.MODE_AUTO_LEVERAGE;
        config.autoLeverageTargetBps = targetBps;
    }

    function _leverageConfig(uint16 targetBps) internal pure returns (RevertHookState.PositionConfig memory config) {
        config = RevertHookState.PositionConfig({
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

    function _noneConfig() internal pure returns (RevertHookState.PositionConfig memory config) {
        config = _leverageConfig(0);
        config.modeFlags = PositionModeFlags.MODE_NONE;
    }

    /// @dev The lower exit tick every position in these tests shares: one bucket below the
    ///      two-tick fixtures, crossed by a 7e17 swap from the start price.
    function _lowerExit() internal view returns (int24) {
        return tickLower2 - poolKey.tickSpacing;
    }

    function _swap(bool zeroForOne, uint256 amountIn) internal {
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp);
    }

    function _swapWithGas(bool zeroForOne, uint256 amountIn, uint256 gas) internal returns (bool ok) {
        vm.roll(vm.getBlockNumber() + 1);
        (ok,) = address(swapRouter).call{gas: gas}(
            abi.encodeWithSignature(
                "swapExactTokensForTokens(uint256,uint256,bool,(address,address,uint24,int24,address),bytes,address,uint256)",
                amountIn,
                0,
                zeroForOne,
                poolKey,
                Constants.ZERO_BYTES,
                address(this),
                block.timestamp
            )
        );
    }

    function _liquidity(uint256 id) internal view returns (uint128) {
        return positionManager.getPositionLiquidity(id);
    }

    function _lastActivated(uint256 id) internal view returns (uint32 activated) {
        (,, activated,,,,,) = hook.positionStates(id);
    }

    function _baseTick(uint256 id) internal view returns (int24 base) {
        (,,,,,,, base) = hook.positionStates(id);
    }

    function _modeFlags(uint256 id) internal view returns (uint8 flags) {
        (flags,,,,,,,,,,,,) = hook.positionConfigs(id);
    }

    function _bucket() internal view returns (int24) {
        (, int24 tick,,) = StateLibrary.getSlot0(poolManager, poolId);
        return _getTickLower(tick, poolKey.tickSpacing);
    }

    function _deferrals(uint256 id) internal returns (uint8) {
        bytes memory code = address(hook).code;
        vm.etch(address(hook), type(PositionStateSlotProbe).runtimeCode);
        bytes32 base = PositionStateSlotProbe(address(hook)).stateSlot(id);
        vm.etch(address(hook), code);
        // slot 3 packs autoLendVault (20 B) | autoLeverageBaseTick (3 B) | deferrals (1 B) | lastArmedBlock (6 B)
        return uint8(uint256(vm.load(address(hook), bytes32(uint256(base) + 3))) >> 184);
    }

    function _count(Vm.Log[] memory logs, bytes32 topic, uint256 id) internal view returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(hook) && logs[i].topics.length > 1 && logs[i].topics[0] == topic
                && uint256(logs[i].topics[1]) == id) ++n;
        }
    }

    function _mintTwoTick(uint128 liquidity, address recipient) internal returns (uint256 id) {
        (id,) = positionManager.mint(
            poolKey, tickLower2, tickUpper2, liquidity, type(uint256).max, type(uint256).max, recipient, block.timestamp,
            Constants.ZERO_BYTES
        );
    }

    /// @dev A hook-registered vault that holds `id` for address(this) with its loan exactly on a
    ///      50% target, so configuring AUTO_LEVERAGE runs nothing immediately.
    function _vaultHeld(uint256 id) internal returns (MockRemintVault vault) {
        vault = new MockRemintVault(positionManager, Currency.unwrap(currency0), address(this));
        hook.setVault(address(vault));
        IERC721(address(positionManager)).transferFrom(address(this), address(vault), id);
        vault.setLoan(5000, 10000);
    }

    /// @dev A hook-registered vault address whose `transform` is mocked to revert with `reason`
    ///      (the V4LE-6531 fixture shape); token2Id is reported as held by it.
    function _mockedVaultExit(bytes memory reason) internal returns (address vault) {
        hook.setMaxTicksFromOracle(1000);
        hook.setPositionConfig(token2Id, _exitConfig(_lowerExit(), type(int24).max));
        vault = makeAddr("mocked vault");
        hook.setVault(vault);
        vm.mockCall(address(positionManager), abi.encodeCall(IERC721.ownerOf, (token2Id)), abi.encode(vault));
        vm.mockCall(vault, abi.encodeWithSignature("transformedTokenId()"), abi.encode(uint256(0)));
        if (reason.length != 0) {
            vm.mockCallRevert(vault, abi.encodePacked(bytes4(keccak256("transform(uint256,address,bytes)"))), reason);
        }
    }

    // ==================== item 1: the leverage catch-up never reverts a completed range action ====================

    // one action budget plus the floor: enough for the range action, not for a second dispatch
    uint256 internal constant ONE_BUDGET_GAS = 4_000_000;

    /// @dev Before the fix, _catchUpLeverage reverted InsufficientGasForAutomation after the
    ///      range action had executed, failing the swap: the whole-swap revert is what the
    ///      reviewers flagged (walk.md problem 4, gate.md 392/2, triggers.md 2047/1).
    function testV4LE2047_ShortCatchUpBudgetFlagsTheReplacementInsteadOfRevertingTheSwap() public {
        hook.setMaxTicksFromOracle(1000);
        MockRemintVault vault = _vaultHeld(token3Id);
        hook.setPositionConfig(token3Id, _rangeLeverageConfig(5000));
        vault.setLoan(4000, 10000); // off target: the catch-up is due after the remint
        uint256 replacement = positionManager.nextTokenId();

        assertTrue(_swapWithGas(true, 7e17, ONE_BUDGET_GAS), "the swap lands with one budget");

        assertEq(_liquidity(token3Id), 0, "the range action executed");
        assertGt(_liquidity(replacement), 0, "the replacement was minted");
        assertEq(vault.transforms(), 1, "no second transform without a second budget");
        assertTrue(hook.autoLeverageNeedsAttention(replacement), "the replacement is flagged for attention");
        assertEq(_modeFlags(replacement), PositionModeFlags.MODE_AUTO_RANGE | PositionModeFlags.MODE_AUTO_LEVERAGE);
        assertGt(_lastActivated(replacement), 0, "the replacement stays active");
    }

    /// @dev Control: with two budgets the catch-up is attempted through a second transform.
    function testV4LE2047_CatchUpRunsWhenASecondBudgetIsAvailable() public {
        hook.setMaxTicksFromOracle(1000);
        MockRemintVault vault = _vaultHeld(token3Id);
        hook.setPositionConfig(token3Id, _rangeLeverageConfig(5000));
        vault.setLoan(4000, 10000);
        uint256 replacement = positionManager.nextTokenId();

        _swap(true, 7e17);

        assertGt(_liquidity(replacement), 0, "the replacement was minted");
        assertEq(vault.transforms(), 2, "the leverage catch-up ran through the vault");
        // the stand-in vault cannot borrow, so the attempt failed and left the attention flag
        assertTrue(hook.autoLeverageNeedsAttention(replacement));
    }

    // ==================== item 3: the vault's health check after a deferred action ====================

    /// @dev V4Vault.transform runs _requireLoanIsHealthy after the transformer returns. When the
    ///      action deferred (environmental, loan unchanged) on a loan that is already unhealthy,
    ///      that check reverts CollateralFail and, before the fix, turned the deferral into a
    ///      consumption (walk.md new bug 1). The node must survive and fire once the vault lets
    ///      the exit through.
    function testVaultHealthCheckRevertAfterADeferredActionKeepsTheTrigger() public {
        _mockedVaultExit(abi.encodeWithSignature("CollateralFail()"));
        _swap(true, 7e17);
        assertGt(_liquidity(token2Id), 0, "deferred: liquidity untouched");
        assertGt(_lastActivated(token2Id), 0, "deferred: position still active");
        assertEq(_deferrals(token2Id), 1, "an attempted action counts one deferral");

        vm.clearMockedCalls();
        _swap(true, 2e16);
        assertEq(_liquidity(token2Id), 0, "the exit fires on the next swap");
    }

    // ==================== item 5 / 16: the deferral budget ====================

    /// @dev V4LE-14: the vault-mutex pre-check attempts nothing and costs the attacker nothing,
    ///      so it must not spend the budget: ten busy-vault crossings leave the node armed with
    ///      a zero counter, and the exit fires once the vault is free.
    function testV4LE14_MutexDeferralsNeverSpendTheDeferralBudget() public {
        address vault = _mockedVaultExit("");
        vm.mockCall(vault, abi.encodeWithSignature("transformedTokenId()"), abi.encode(uint256(1)));

        _swap(true, 7e17);
        for (uint256 i; i < 9; ++i) {
            _swap(true, 1e16);
        }
        assertGt(_liquidity(token2Id), 0, "ten busy-vault crossings: liquidity untouched");
        assertGt(_lastActivated(token2Id), 0, "still active");
        assertEq(_deferrals(token2Id), 0, "mutex deferrals are not counted");

        vm.clearMockedCalls();
        _swap(true, 1e16);
        assertEq(_liquidity(token2Id), 0, "the exit fires once the vault is free");
    }

    /// @dev V4LE-6531 budget: a deferral from an attempted action counts; the fourth consecutive
    ///      one consumes the node with the detailed failure event and disarms the position.
    function testV4LE6531_FourConsecutiveLimitDeferralsConsumeTheNode() public {
        _mockedVaultExit(abi.encodeWithSignature("DailyDebtIncreaseLimit()"));

        _swap(true, 7e17);
        for (uint256 i = 1; i < 3; ++i) {
            assertEq(_deferrals(token2Id), uint8(i), "deferral counted");
            assertGt(_lastActivated(token2Id), 0, "still active");
            _swap(true, 1e16);
        }
        assertEq(_deferrals(token2Id), 3);
        assertGt(_lastActivated(token2Id), 0, "three deferrals: still active");

        vm.recordLogs();
        _swap(true, 1e16);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, FAILED_DETAIL_TOPIC, token2Id), 1, "the fourth deferral consumes the node");
        assertEq(_count(logs, DISARMED_TOPIC, token2Id), 1, "and disarms the position");
        assertEq(_lastActivated(token2Id), 0);
        assertEq(_deferrals(token2Id), 0, "counter cleared on consumption");

        vm.clearMockedCalls();
        _swap(true, 1e16);
        assertGt(_liquidity(token2Id), 0, "nothing is armed any more");
    }

    function testV4LE6531_SuccessfulExecutionResetsTheDeferralCounter() public {
        _mockedVaultExit(abi.encodeWithSignature("GlobalDebtLimit()"));
        _swap(true, 7e17);
        _swap(true, 1e16);
        assertEq(_deferrals(token2Id), 2);

        vm.clearMockedCalls();
        _swap(true, 1e16);
        assertEq(_liquidity(token2Id), 0, "the exit executed");
        assertEq(_deferrals(token2Id), 0, "counter reset by the execution");
    }

    // ==================== item 6: one failure event per consumption ====================

    function testConsumedDispatchEmitsASingleFailureEvent() public {
        _mockedVaultExit(abi.encodeWithSignature("TransformFailed()"));
        vm.recordLogs();
        _swap(true, 7e17);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, FAILED_DETAIL_TOPIC, token2Id), 1, "the detailed form is emitted once");
        assertEq(_count(logs, FAILED_TOPIC, token2Id), 0, "the action-level form is not duplicated");
        assertEq(_lastActivated(token2Id), 0, "consumed and disarmed");
    }

    // ==================== item 7: the stale-node gate runs the activation tail ====================

    /// @dev A popped node that no longer matches the position's live triggers (V4LE-4099) is
    ///      consumed; when no live node is armed the position must be deactivated like every
    ///      other consumption, otherwise the fee clock keeps running on a dead position.
    function testStaleNodeConsumptionDeactivatesAnUnarmedPosition() public {
        hook.setMaxTicksFromOracle(1000);
        int24 lower = _lowerExit();
        hook.setPositionConfig(token2Id, _exitConfig(lower, type(int24).max));
        bytes memory code = address(hook).code;
        vm.etch(address(hook), type(StaleTickFixture).runtimeCode);
        StaleTickFixture(address(hook)).moveConfig(token2Id, lower - 6 * poolKey.tickSpacing);
        vm.etch(address(hook), code);

        vm.recordLogs();
        _moveTickDownUntil(lower, 2e16, 160);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertGt(_liquidity(token2Id), 0, "the stale node did not dispatch");
        assertEq(_count(logs, FAILED_DETAIL_TOPIC, token2Id), 1, "consumed with the detailed event");
        assertEq(_count(logs, DISARMED_TOPIC, token2Id), 1, "no live node is armed: disarmed");
        assertEq(_lastActivated(token2Id), 0);
    }

    function _swapper() internal returns (UnlockSwapper swapper) {
        swapper = new UnlockSwapper(poolManager, positionManager);
        IERC20(Currency.unwrap(currency0)).transfer(address(swapper), 20e18);
        IERC20(Currency.unwrap(currency1)).transfer(address(swapper), 20e18);
    }

    // ==================== item 2 (V4LE-236): a foreign PositionManager delta skips the walk ====================

    /// @dev The auditors' PoC shape: a locker leaves the PositionManager 1 wei in debt, then
    ///      swaps across the victim's trigger. The V4LE-236 refusal in modifyLiquiditiesWithPair
    ///      made the action fail and the node be consumed; the walk must instead pop nothing and
    ///      resume on the next clean swap.
    function testV4LE236_ForeignPositionManagerDeltaLeavesTheTriggerArmed() public {
        hook.setMaxTicksFromOracle(1000);
        hook.setPositionConfig(token2Id, _exitConfig(_lowerExit(), type(int24).max));
        UnlockSwapper swapper = _swapper();
        (, uint32 lowerTicks,) = hook.lowerTriggerAfterSwap(poolId);

        vm.roll(vm.getBlockNumber() + 1);
        vm.recordLogs();
        swapper.swapWithForeignDelta(poolKey, true, 7e17);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertLe(_bucket(), _lowerExit(), "the attacker's swap reached the trigger bucket (fires at-or-below)");
        assertGt(_liquidity(token2Id), 0, "liquidity untouched");
        assertEq(_count(logs, FAILED_TOPIC, token2Id) + _count(logs, FAILED_DETAIL_TOPIC, token2Id), 0, "nothing consumed");
        (, uint32 lowerTicksAfter,) = hook.lowerTriggerAfterSwap(poolId);
        assertEq(lowerTicksAfter, lowerTicks, "the node stays armed");
        assertGt(_lastActivated(token2Id), 0);

        _swap(true, 2e16);
        assertEq(_liquidity(token2Id), 0, "the exit fires on the next clean swap");
    }

    // ==================== item 8: a newly armed id is requeued alone ====================

    /// @dev Two exits at one tick; one armed in the crossing block. Only that id waits for the
    ///      next block, the other still runs in this swap.
    function testV4LE2347_NewlyArmedIdIsRequeuedAloneAndTheRestOfTheTickRuns() public {
        hook.setMaxTicksFromOracle(1000);
        int24 lower = _lowerExit();
        hook.setPositionConfig(token2Id, _exitConfig(lower, type(int24).max));
        vm.roll(vm.getBlockNumber() + 1);
        // armed in the crossing block; LIFO pop hands it to the walk first
        hook.setPositionConfig(token3Id, _exitConfig(lower, type(int24).max));
        swapRouter.swapExactTokensForTokens(7e17, 0, true, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp);

        assertEq(_liquidity(token2Id), 0, "the older exit ran in the same swap");
        assertGt(_liquidity(token3Id), 0, "the newly armed exit waits");
        assertGt(_lastActivated(token3Id), 0, "and stays armed");

        _swap(true, 2e16);
        assertEq(_liquidity(token3Id), 0, "it fires in the next block");
    }

    // ==================== item 4: the cursor guard ====================

    /// @dev A DEFERRED stop leaves the cursors on both sides of the live bucket, a state the walk
    ///      fully covers. Arming in the pool must stay available (walk.md new bug 2), and the new
    ///      node must be reachable.
    function testV4LE14_ArmingStaysAvailableWhileAVaultActionIsDeferred() public {
        address vault = _mockedVaultExit("");
        vm.mockCall(vault, abi.encodeWithSignature("transformedTokenId()"), abi.encode(uint256(1)));
        _swap(true, 7e17);
        assertGt(_liquidity(token2Id), 0, "token2Id deferred");
        assertTrue(hook.tickLowerLasts(poolId) != _bucket(), "the cursor lags the live bucket");

        int24 farExit = tickLower3 - 20 * poolKey.tickSpacing;
        hook.setPositionConfig(token3Id, _exitConfig(farExit, type(int24).max));
        assertGt(_lastActivated(token3Id), 0, "the new trigger was accepted while the vault action is pending");

        vm.clearMockedCalls();
        _swap(true, 1e16);
        assertEq(_liquidity(token2Id), 0, "the deferred exit fires");
        _moveTickDownUntil(farExit, 2e17, 200);
        assertEq(_liquidity(token3Id), 0, "the trigger armed during the deferral is reachable");
    }

    /// @dev The state the guard exists for: a walk that stopped before popping anything (pool
    ///      outside the oracle window) leaves both cursors strictly above the live bucket, where an
    ///      upper node placed between them would be crossed by the move back and never visited.
    function testTriggerRegistrationStillRefusedWhileBothCursorsLagOnOneSide() public {
        hook.setPositionConfig(token2Id, _exitConfig(_lowerExit(), type(int24).max));
        // oracle pinned to the hookless twin so the hooked pool can leave the window on its own
        v4Oracle.setPoolKey(Currency.unwrap(currency0), Currency.unwrap(currency1), nonHookedPoolKey);
        _swap(true, 25e18);
        int24 cursor = hook.tickLowerLasts(poolId);
        assertGt(cursor, _bucket(), "both cursors sit above the live bucket");
        assertGt(_liquidity(token2Id), 0, "nothing dispatched off-window");

        // an upper exit between the live bucket and the cursor: unsatisfied now, unreachable later
        vm.expectRevert(abi.encodeWithSignature("TriggerCursorStale()"));
        hook.setPositionConfig(token3Id, _exitConfig(type(int24).min, cursor - poolKey.tickSpacing));
        // the refusal is pool-wide in this state, as before
        vm.expectRevert(abi.encodeWithSignature("TriggerCursorStale()"));
        hook.setPositionConfig(token3Id, _exitConfig(tickLower3 - 100 * poolKey.tickSpacing, type(int24).max));
    }

    // ==================== item 11 (V4LE-2347): remint-then-recross whipsaw ====================

    /// @dev The auditors' cycle: swap down across the range trigger (remint), swap back up across
    ///      the replacement's trigger in the same unlock. The replacement was armed in this block,
    ///      so it must not fire until the next block. On f6d0fb4 both legs reminted.
    function testV4LE2347_RemintThenRecrossInOneBlockRemintsOnce() public {
        hook.setMaxTicksFromOracle(1000);
        hook.setPositionConfig(token3Id, _rangeConfig());
        UnlockSwapper swapper = _swapper();
        uint256 first = positionManager.nextTokenId();

        vm.roll(vm.getBlockNumber() + 1);
        swapper.roundTrip(poolKey, 7e17, 15e17);

        assertEq(positionManager.nextTokenId(), first + 1, "exactly one remint in the whipsaw block");
        assertEq(_liquidity(token3Id), 0);
        assertGt(_liquidity(first), 0, "the replacement is untouched");
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(first);
        assertGt(_bucket(), info.tickUpper(), "the price sits past the replacement's upper trigger");
        assertGt(_lastActivated(first), 0, "the replacement stays armed");

        _swap(false, 1e15);
        assertEq(positionManager.nextTokenId(), first + 2, "the replacement fires in the next block");
        assertEq(_liquidity(first), 0);
    }

    // ==================== item 13 (V4LE-3810): subscriber attached after configuration ====================

    /// @dev Three dust exits whose NFTs carry a gas-burning subscriber (subscribed after
    ///      configuration, so the config-time refusal cannot see it) and one honest exit at the
    ///      same tick. The crossing swap must land: the subscribed nodes are consumed and disabled
    ///      before any PositionManager call, the honest exit runs. On f6d0fb4 the three burners
    ///      ran out the swap's gas.
    function testV4LE3810_SubscribedPositionsAreDisabledBeforeAnyPositionManagerCall() public {
        hook.setMaxTicksFromOracle(1000);
        int24 lower = _lowerExit();
        uint256 honest = _mintTwoTick(10e18, address(this));
        uint256[3] memory traps = [token2Id, token3Id, _mintTwoTick(1e18, address(this))];
        hook.setPositionConfig(honest, _exitConfig(lower, type(int24).max));
        BurningSubscriber subscriber = new BurningSubscriber();
        for (uint256 i; i < 3; ++i) {
            hook.setPositionConfig(traps[i], _exitConfig(lower, type(int24).max));
            INotifier(address(positionManager)).subscribe(traps[i], address(subscriber), "");
        }
        uint128[3] memory liquidityBefore = [_liquidity(traps[0]), _liquidity(traps[1]), _liquidity(traps[2])];

        vm.recordLogs();
        assertTrue(_swapWithGas(true, 7e17, 30_000_000), "the crossing swap lands");
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_liquidity(honest), 0, "the honest exit at the same tick ran");
        for (uint256 i; i < 3; ++i) {
            assertEq(_liquidity(traps[i]), liquidityBefore[i], "subscribed liquidity untouched");
            assertEq(_modeFlags(traps[i]), PositionModeFlags.MODE_NONE, "subscribed position disabled");
            assertEq(_lastActivated(traps[i]), 0);
            assertEq(_count(logs, DISARMED_TOPIC, traps[i]), 1, "disarmed event");
        }
    }

    // ==================== item 14 (V4LE-392): requeue at the gas floor ====================

    // enough for exactly one exit: above the floor at the first dispatch, below it after
    uint256 internal constant ONE_EXIT_GAS = 3_850_000;

    /// @dev Two exits at one tick and gas for one: the first executes, the second is requeued
    ///      with the cursor before the tick and executes on the next swap. On f6d0fb4 both ran
    ///      (an exit costs ~0.5M); the second one being left armed is the fix.
    function testV4LE392_RequeueAtTheFloorKeepsTheSecondExitArmed() public {
        hook.setMaxTicksFromOracle(1000);
        int24 lower = _lowerExit();
        hook.setPositionConfig(token2Id, _exitConfig(lower, type(int24).max));
        hook.setPositionConfig(token3Id, _exitConfig(lower, type(int24).max));
        vm.roll(vm.getBlockNumber() + 1);

        assertTrue(_swapWithGas(true, 7e17, ONE_EXIT_GAS), "the swap lands");
        bool firstRan = _liquidity(token3Id) == 0;
        bool secondRan = _liquidity(token2Id) == 0;
        assertTrue(firstRan != secondRan, "exactly one exit ran with one budget");
        uint256 waiting = firstRan ? token2Id : token3Id;
        assertGt(_lastActivated(waiting), 0, "the other stays armed");
        assertTrue(hook.tickLowerLasts(poolId) > lower, "the cursor rests before the tick");

        _swap(true, 2e16);
        assertEq(_liquidity(waiting), 0, "the requeued exit fires on the next swap");
    }

    /// @dev Vault-backed stop-loss across a sweep of swap gas limits: the crossing either reverts
    ///      (nothing consumed) or executes; it is never voided (node gone, liquidity intact). On
    ///      f6d0fb4 the fail-open transform forwarded all gas and a limit sized to starve the
    ///      action left the swap landing with the node consumed.
    function testV4LE392_VaultStopLossIsNeverVoidedAcrossGasLimits() public {
        hook.setMaxTicksFromOracle(1000);
        MockRemintVault vault = _vaultHeld(token2Id);
        hook.setPositionConfig(token2Id, _exitConfig(_lowerExit(), type(int24).max));
        UnlockSwapper swapper = _swapper();
        uint128 liquidity = _liquidity(token2Id);
        (, uint32 lowerTicks,) = hook.lowerTriggerAfterSwap(poolId);
        vm.roll(vm.getBlockNumber() + 1);

        bool executedOnce;
        for (uint256 gas = 1_500_000; gas <= 4_500_000; gas += 50_000) {
            uint256 snapshot = vm.snapshotState();
            bool ok = swapper.swap(poolKey, true, 7e17, gas);
            if (!ok) {
                assertEq(_liquidity(token2Id), liquidity, "a reverted swap consumes nothing");
            } else if (_liquidity(token2Id) == liquidity) {
                (, uint32 lowerTicksAfter,) = hook.lowerTriggerAfterSwap(poolId);
                assertEq(lowerTicksAfter, lowerTicks, "a swap that lands without executing leaves the node armed");
                assertGt(_lastActivated(token2Id), 0);
            } else {
                assertEq(_liquidity(token2Id), 0, "executed");
                assertEq(vault.transforms(), 1);
                executedOnce = true;
            }
            vm.revertToState(snapshot);
        }
        assertTrue(executedOnce, "the sweep reaches a funded crossing");
    }
}
