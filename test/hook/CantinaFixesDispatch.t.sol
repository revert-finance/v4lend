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
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

import {RevertHookState} from "src/hook/RevertHookState.sol";
import {PositionModeFlags} from "src/hook/lib/PositionModeFlags.sol";
import {RevertHookTest, StaleTickFixture} from "test/hook/RevertHook.t.sol";
import {EasyPosm} from "test/utils/libraries/EasyPosm.sol";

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

/// @dev Runs a swap with a specified gas budget and settles the resulting deltas.
contract UnlockSwapper is IUnlockCallback {
    IPoolManager internal immutable poolManager;

    constructor(IPoolManager manager) {
        poolManager = manager;
    }

    /// @return ok Whether the swap call itself succeeded (a failed swap leaves nothing to settle).
    function swap(PoolKey memory key, bool zeroForOne, uint256 amountIn, uint256 gas) external returns (bool ok) {
        return abi.decode(poolManager.unlock(abi.encode(key, zeroForOne, amountIn, gas)), (bool));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "not pm");
        (PoolKey memory key, bool zeroForOne, uint256 amountIn, uint256 budget) =
            abi.decode(data, (PoolKey, bool, uint256, uint256));
        bool ok = _swap(key, zeroForOne, amountIn, budget);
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

    function _modeFlags(uint256 id) internal view returns (uint8 flags) {
        (flags,,,,,,,,,,,,) = hook.positionConfigs(id);
    }

    function _count(Vm.Log[] memory logs, bytes32 topic, uint256 id) internal view returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(hook) && logs[i].topics.length > 1 && logs[i].topics[0] == topic
                && uint256(logs[i].topics[1]) == id) ++n;
        }
    }

    /// @dev A hook-registered vault that holds `id` for address(this) with its loan exactly on a
    ///      50% target, so configuring AUTO_LEVERAGE runs nothing immediately.
    function _vaultHeld(uint256 id) internal returns (MockRemintVault vault) {
        vault = new MockRemintVault(positionManager, Currency.unwrap(currency0), address(this));
        hook.setVault(address(vault));
        IERC721(address(positionManager)).transferFrom(address(this), address(vault), id);
        vault.setLoan(5000, 10000);
    }

    // one action budget plus the floor: enough for the range action, not for a second dispatch
    uint256 internal constant ONE_BUDGET_GAS = 4_000_000;

    /// @dev Before the fix, _catchUpLeverage reverted InsufficientGasForAutomation after the
    ///      range action had executed, failing the swap: the whole-swap revert is what the
    ///      reviewers flagged (walk.md problem 4, gate.md 392/2, triggers.md 2047/1).
    function testV4LE2047_ShortCatchUpBudgetFlagsTheReplacementInsteadOfRevertingTheSwap() public {
        hook.setMaxTicksFromOracle(2000);
        MockRemintVault vault = _vaultHeld(token3Id);
        hook.setPositionConfig(token3Id, _rangeLeverageConfig(5000));
        vault.setLoan(4000, 10000);
        uint256 replacement = positionManager.nextTokenId();

        // Swap far enough to cross both the range edge and the carried 10-spacing leverage trigger.
        assertTrue(_swapWithGas(true, 7e18, ONE_BUDGET_GAS), "the swap lands with one budget");

        assertEq(_liquidity(token3Id), 0, "the range action executed");
        assertGt(_liquidity(replacement), 0, "the replacement was minted");
        assertEq(vault.transforms(), 1, "no second transform without a second budget");
        assertTrue(hook.autoLeverageNeedsAttention(replacement), "the replacement is flagged for attention");
        assertEq(_modeFlags(replacement), PositionModeFlags.MODE_AUTO_RANGE | PositionModeFlags.MODE_AUTO_LEVERAGE);
        assertGt(_lastActivated(replacement), 0, "the replacement stays active");
    }

    /// @dev Control: with two budgets the catch-up is attempted through a second transform.
    function testV4LE2047_CatchUpRunsWhenASecondBudgetIsAvailable() public {
        hook.setMaxTicksFromOracle(2000);
        MockRemintVault vault = _vaultHeld(token3Id);
        hook.setPositionConfig(token3Id, _rangeLeverageConfig(5000));
        vault.setLoan(4000, 10000);
        uint256 replacement = positionManager.nextTokenId();

        _swap(true, 7e18);

        assertGt(_liquidity(replacement), 0, "the replacement was minted");
        assertGe(vault.transforms(), 2, "the leverage catch-up ran through the vault");
        // the stand-in vault cannot borrow, so the attempt failed and left the attention flag
        assertTrue(hook.autoLeverageNeedsAttention(replacement));
    }

    /// @dev V4LE-2047: a range remint whose carried leverage trigger (lower, upper) was NOT crossed
    ///      must not run catch-up leverage or flag attention just because ratio drifted by a few bps.
    function testV4LE2047_UncrossedCarriedLeverageTriggerDoesNotRunCatchUpOnMinorDrift() public {
        hook.setMaxTicksFromOracle(1000);
        MockRemintVault vault = _vaultHeld(token3Id);
        hook.setPositionConfig(token3Id, _rangeLeverageConfig(5000));
        vault.setLoan(4990, 10000); // 10 bps drift inside the 10-spacing hysteresis band
        uint256 replacement = positionManager.nextTokenId();

        _swap(true, 7e17);

        assertEq(_liquidity(token3Id), 0, "the range action executed");
        assertGt(_liquidity(replacement), 0, "the replacement was minted");
        assertEq(vault.transforms(), 1, "no spurious leverage catch-up when trigger not crossed");
        assertFalse(hook.autoLeverageNeedsAttention(replacement), "attention must not be flagged");
    }

    /// @dev V4LE-14: a swap executed while a vault is busy transforming another loan must requeue
    ///      crossed victim triggers (REMINT_WAIT) rather than consuming and disarming them.
    function testV4LE14_BusyVaultTransformRequeuesVictimTriggerInsteadOfConsuming() public {
        hook.setMaxTicksFromOracle(1000);
        MockRemintVault vault = _vaultHeld(token2Id);
        int24 lower = _lowerExit();
        hook.setPositionConfig(token2Id, _exitConfig(lower, type(int24).max));

        // Simulate another loan's active transform on the same vault during the crossing swap.
        vault.setTransformState(999_999, 999_999);
        _swap(true, 7e17);

        assertGt(_liquidity(token2Id), 0, "victim position untouched while vault is busy");
        assertEq(_modeFlags(token2Id), PositionModeFlags.MODE_AUTO_EXIT, "victim stop remains armed");
        assertGt(_lastActivated(token2Id), 0, "victim stays active");

        // Once the vault transform finishes, the next swap executes the requeued victim stop.
        vault.setTransformState(0, 0);
        _swap(true, 1e16);

        assertEq(_liquidity(token2Id), 0, "requeued victim stop executed on the next clean swap");
        assertEq(_modeFlags(token2Id), PositionModeFlags.MODE_NONE, "stop cleared after execution");
    }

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
        swapper = new UnlockSwapper(poolManager);
        IERC20(Currency.unwrap(currency0)).transfer(address(swapper), 20e18);
        IERC20(Currency.unwrap(currency1)).transfer(address(swapper), 20e18);
    }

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

    function testMixedVaultRangeAndDirectExitResumeWithinRouterBudget() public {
        hook.setMaxTicksFromOracle(1000);
        MockRemintVault vault = _vaultHeld(token3Id);
        hook.setPositionConfig(token2Id, _exitConfig(_lowerExit(), type(int24).max));
        hook.setPositionConfig(token3Id, _rangeConfig());
        uint256 replacement = positionManager.nextTokenId();
        uint128 exitLiquidity = _liquidity(token2Id);

        vm.recordLogs();
        assertTrue(_swapWithGas(true, 7e17, ONE_BUDGET_GAS));
        assertEq(vault.transforms(), 1);
        assertEq(_liquidity(token3Id), 0);
        assertGt(_liquidity(replacement), 0);
        assertEq(_liquidity(token2Id), exitLiquidity);
        assertGt(_lastActivated(token2Id), 0);
        assertGt(hook.tickLowerLasts(poolId), _lowerExit());

        assertTrue(_swapWithGas(true, 2e16, ONE_BUDGET_GAS));
        assertEq(_liquidity(token2Id), 0);
        assertEq(_lastActivated(token2Id), 0);
        assertEq(vault.transforms(), 1);
        assertGt(_liquidity(replacement), 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(hook) && logs[i].topics.length != 0) {
                assertFalse(_isActionFailure(logs[i].topics[0]), "mixed batch action failed");
            }
        }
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
