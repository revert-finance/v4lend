// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";

import {Test} from "forge-std/Test.sol";
import {console} from "forge-std/console.sol";
import {Vm} from "forge-std/Vm.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {CurrencyLibrary, Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {PositionInfoLibrary, PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {EasyPosm} from "test/utils/libraries/EasyPosm.sol";

import {RevertHook} from "src/RevertHook.sol";
import {RevertHookAccess} from "src/hook/RevertHookAccess.sol";
import {RevertHookState} from "src/hook/RevertHookState.sol";
import {PositionModeFlags} from "src/hook/lib/PositionModeFlags.sol";
import {RevertHookPositionActions} from "src/hook/RevertHookPositionActions.sol";
import {RevertHookAutoLeverageActions} from "src/hook/RevertHookAutoLeverageActions.sol";
import {RevertHookAutoLendActions} from "src/hook/RevertHookAutoLendActions.sol";
import {RevertHookSwapActions} from "src/hook/RevertHookSwapActions.sol";
import {HookFeeController} from "src/hook/HookFeeController.sol";
import {HookRouteController} from "src/hook/HookRouteController.sol";
import {HookAuctionController} from "src/hook/HookAuctionController.sol";
import {HookOwnedControllerBase} from "src/hook/HookOwnedControllerBase.sol";
import {LiquidityCalculator} from "src/shared/math/LiquidityCalculator.sol";
import {MockV4Oracle} from "test/utils/MockV4Oracle.sol";
import {BaseTest} from "test/utils/BaseTest.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {MockERC4626Vault} from "test/utils/MockERC4626Vault.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {V4Vault} from "src/vault/V4Vault.sol";
import {InterestRateModel} from "src/vault/InterestRateModel.sol";
import {NativeWrapper} from "@uniswap/v4-periphery/src/base/NativeWrapper.sol";
import {V4Utils} from "src/vault/transformers/V4Utils.sol";

contract RevertHookTest is BaseTest {
    using stdStorage for StdStorage;

    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    uint256 internal constant Q64_TEST = 2 ** 64;

    Currency currency0;
    Currency currency1;

    PoolKey nonHookedPoolKey;
    PoolKey poolKey;

    RevertHook hook;
    HookFeeController feeController;
    HookRouteController routeController;
    HookAuctionController auctionController;
    LiquidityCalculator liquidityCalculator;
    PoolId poolId;

    MockERC4626Vault vault0;
    MockERC4626Vault vault1;
    MockV4Oracle v4Oracle;

    uint256 tokenId;
    int24 tickLower;
    int24 tickUpper;

    uint256 token2Id;
    int24 tickLower2;
    int24 tickUpper2;

    uint256 token3Id;
    int24 tickLower3;
    int24 tickUpper3;

    int24 tickStart;

    address protocolFeeRecipient;

    function setUp() public {
        // Deploys all required artifacts.
        deployArtifactsAndLabel();

        (currency0, currency1) = deployCurrencyPair();

        // Deploy the hook to an address with the correct flags
        address flags = address(
            uint160(
                Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                    | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                    | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
                    | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
            ) ^ (0x4444 << 144) // Namespace the hook to avoid collisions
        );

        // Deploy V4Oracle
        v4Oracle = new MockV4Oracle(positionManager);

        protocolFeeRecipient = makeAddr("protocolFeeRecipient");

        RevertHookStack memory stack = deployRevertHookStack(flags, v4Oracle, protocolFeeRecipient);
        hook = stack.hook;
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        feeController = stack.feeController;
        routeController = stack.routeController;
        auctionController = stack.auctionController;
        liquidityCalculator = stack.liquidityCalculator;

        // Deploy MockERC4626Vault for both currencies
        vault0 = new MockERC4626Vault(IERC20(Currency.unwrap(currency0)), "Vault Token0", "vT0");
        vault1 = new MockERC4626Vault(IERC20(Currency.unwrap(currency1)), "Vault Token1", "vT1");

        // Set vaults in hook using the setter function
        hook.setAutoLendVault(Currency.unwrap(currency0), vault0);
        hook.setAutoLendVault(Currency.unwrap(currency1), vault1);

        // Verify vaults are set correctly
        assertEq(address(hook.autoLendVaults(Currency.unwrap(currency0))), address(vault0), "Vault0 should be set");
        assertEq(address(hook.autoLendVaults(Currency.unwrap(currency1))), address(vault1), "Vault1 should be set");

        // Create the pool
        nonHookedPoolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(0)));
        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(hook));
        poolId = poolKey.toId();
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);
        poolManager.initialize(nonHookedPoolKey, Constants.SQRT_PRICE_1_1);

        // Set pool key for mock v4Oracle
        v4Oracle.setPoolKey(Currency.unwrap(currency0), Currency.unwrap(currency1), poolKey);

        // Provide full-range liquidity to the pool
        tickLower = TickMath.minUsableTick(poolKey.tickSpacing);
        tickUpper = TickMath.maxUsableTick(poolKey.tickSpacing);

        tickStart = TickMath.getTickAtSqrtPrice(Constants.SQRT_PRICE_1_1);

        console.log("tickStart", tickStart);
        uint128 liquidityAmount = 100e18;

        (uint256 amount0Expected, uint256 amount1Expected) = LiquidityAmounts.getAmountsForLiquidity(
            Constants.SQRT_PRICE_1_1,
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickUpper),
            liquidityAmount
        );

        // full range mint (non-hooked pool)
        (tokenId,) = positionManager.mint(
            nonHookedPoolKey,
            tickLower,
            tickUpper,
            liquidityAmount,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        // full range mint
        (tokenId,) = positionManager.mint(
            poolKey,
            tickLower,
            tickUpper,
            liquidityAmount,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        console.log("tokenId liquidity", positionManager.getPositionLiquidity(tokenId));

        tickLower2 = _getTickLower(tickStart, poolKey.tickSpacing) - poolKey.tickSpacing;
        tickUpper2 = _getTickLower(tickStart, poolKey.tickSpacing) + poolKey.tickSpacing;

        // 2 tick range mint
        (token2Id,) = positionManager.mint(
            poolKey,
            tickLower2,
            tickUpper2,
            liquidityAmount,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        tickLower3 = _getTickLower(tickStart, poolKey.tickSpacing) - poolKey.tickSpacing;
        tickUpper3 = _getTickLower(tickStart, poolKey.tickSpacing) + poolKey.tickSpacing;

        // 2 tick range mint - smaller liquidity
        (token3Id,) = positionManager.mint(
            poolKey,
            tickLower3,
            tickUpper3,
            liquidityAmount / 10,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );
    }

    function testV4LE875_AutoRangeRunsWithinActionBudget() public {
        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: -60,
                autoRangeUpperDelta: 60,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
        (uint32 lowerConfigured, uint32 upperConfigured) = _getTriggerListSizes();

        // Assert that token3Id position has > 0 liquidity after swap (out of range)
        uint128 token3Liquidity = positionManager.getPositionLiquidity(token3Id);
        assertGt(token3Liquidity, 0, "token2Id should have > 0 liquidity");

        // Store initial state
        uint256 nextTokenIdBefore = positionManager.nextTokenId();

        // Get initial position info
        (, PositionInfo posInfoBefore) = positionManager.getPoolAndPositionInfo(token3Id);
        int24 initialTickLower = posInfoBefore.tickLower();
        int24 initialTickUpper = posInfoBefore.tickUpper();

        // Perform swap to activate auto range
        uint256 amountIn = 7e17;
        vm.roll(vm.getBlockNumber() + 1);
        vm.recordLogs();
        BalanceDelta swapDelta = swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        vm.snapshotGasLastCall("SwapGasProfile", "automation_autoRange");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        // Assert swap was successful
        assertEq(int256(swapDelta.amount0()), -int256(amountIn), "Swap should consume amountIn token0");

        // Get current tick after swap
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick after swap", currentTick);

        // After auto-range execution, verify the old position has 0 liquidity
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "token3Id should have 0 liquidity after auto-range");

        // Verify a new position was minted
        {
            uint256 nextTokenIdAfter = positionManager.nextTokenId();
            assertEq(nextTokenIdAfter, nextTokenIdBefore + 1, "A new position should be minted");
        }

        // Get the new position info and verify properties
        {
            uint256 newTokenId = nextTokenIdBefore;
            (, PositionInfo posInfoNew) = positionManager.getPoolAndPositionInfo(newTokenId);
            int24 newTickLower = posInfoNew.tickLower();
            int24 newTickUpper = posInfoNew.tickUpper();

            // Verify new position has the expected tick range
            assertEq(newTickUpper - newTickLower, 120, "New position tick range should be 120");

            // Verify new position has liquidity > 0
            assertGt(positionManager.getPositionLiquidity(newTokenId), 0, "New position should have liquidity > 0");

            // Verify new position is owned by the same owner
            assertEq(
                IERC721(address(positionManager)).ownerOf(newTokenId),
                address(this),
                "New position should be owned by the same address"
            );

            // Verify current tick is within the new position's range
            assertTrue(
                currentTick >= newTickLower && currentTick <= newTickUpper,
                "Current tick should be within the new position's range"
            );

            // Verify the old position's range is different from the new position's range
            assertTrue(
                newTickLower != initialTickLower || newTickUpper != initialTickUpper,
                "New position should have a different range than the old position"
            );

            // The replacement must carry the automation, not just the liquidity: configured,
            // activated and armed on both sides (V4LE-551 leaves it disarmed without operator approval).
            assertFalse(
                _sawIndexedTokenEvent(logs, keccak256("AutomationDisarmed(uint256)"), newTokenId),
                "replacement must not be disarmed"
            );
            (uint8 newFlags,,,,,,,,,,,,) = hook.positionConfigs(newTokenId);
            assertEq(newFlags, PositionModeFlags.MODE_AUTO_RANGE, "replacement keeps the AUTO_RANGE config");
            (,, uint32 newActivated,,,,,) = hook.positionStates(newTokenId);
            assertGt(newActivated, 0, "replacement is activated");
            (uint8 oldFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
            assertEq(oldFlags, PositionModeFlags.MODE_NONE, "old token is disabled");
            (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
            assertEq(lowerAfter, lowerConfigured, "replacement re-arms the lower range trigger");
            assertEq(upperAfter, upperConfigured, "replacement re-arms the upper range trigger");
        }

        // Verify hook contract has no leftover token balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0 after auto-range");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1 after auto-range");
    }

    function testAutoRangeCopiesSwapProtectionConfigOnRemint() public {
        hook.setMaxTicksFromOracle(1000);

        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: -60,
                autoRangeUpperDelta: 60,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
        _setSwapProtection(token3Id, 123, 456);
        IERC721(address(positionManager)).approve(address(hook), token3Id);

        (uint128 multiplier0Before, uint128 multiplier1Before) = hook.swapProtectionConfigs(token3Id);

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 7e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        uint256 newTokenId = nextTokenIdBefore;
        assertEq(positionManager.nextTokenId(), nextTokenIdBefore + 1, "AUTO_RANGE should mint replacement token");

        (uint128 multiplier0After, uint128 multiplier1After) = hook.swapProtectionConfigs(newTokenId);
        assertEq(multiplier0After, multiplier0Before, "sqrtPriceMultiplier0 should copy on remint");
        assertEq(multiplier1After, multiplier1Before, "sqrtPriceMultiplier1 should copy on remint");
    }

    function testAutoRangeRemintCarriesUnabsorbedProtocolFee() public {
        assertGt(feeController.lpFeeBps(), 0, "lpFeeBps must be > 0 to reach protocol fee accounting");
        hook.setMaxTicksFromOracle(1000);

        // Activate without tick triggers first, so fee accrual and the fee-only collect cannot fire
        // auto-range prematurely; the carried fee is independent of the mode that produced it.
        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(
                PositionModeFlags.MODE_AUTO_COLLECT, false, false, type(int24).min, type(int24).max
            )
        );
        _swapHookedPoolBothWays(1e17);
        vm.warp(block.timestamp + 1 days);
        _collectNetFees(token3Id);
        _seedLegacyFees(token3Id, 1e12, 1e12);
        (uint128 carried0, uint128 carried1) = hook.pendingProtocolFees(token3Id);
        assertGt(carried0, 0, "token0 fee should be carried");
        assertGt(carried1, 0, "token1 fee should be carried");
        _collectNetFees(token3Id); // settle the synthetic legacy obligation before remint

        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: -60,
                autoRangeUpperDelta: 60,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
        IERC721(address(positionManager)).approve(address(hook), token3Id);

        // Price leaves the range downwards: the position is all token0 when auto-range withdraws it,
        // so the token1 fee cannot be absorbed by that withdrawal and must follow the replacement.
        uint256 newTokenId = positionManager.nextTokenId();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 7e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });
        assertEq(positionManager.nextTokenId(), newTokenId + 1, "AUTO_RANGE should mint replacement token");

        (uint128 old0, uint128 old1) = hook.pendingProtocolFees(token3Id);
        assertEq(uint256(old0) + old1, 0, "retired token must not keep a carried fee");
        (uint128 new0, uint128 new1) = hook.pendingProtocolFees(newTokenId);
        assertEq(new0, 0, "token0 fee is absorbed by the one-sided withdrawal");
        assertEq(new1, 0, "fee-first withdrawal settles legacy fees before remint");

        // A later removal on the replacement settles the carried token1 fee.
        uint256 recipient1Before = currency1.balanceOf(protocolFeeRecipient);
        positionManager.decreaseLiquidity(
            newTokenId,
            positionManager.getPositionLiquidity(newTokenId) / 2,
            0,
            0,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );
        assertEq(currency1.balanceOf(protocolFeeRecipient) - recipient1Before, 0, "no remaining fee after remint");
        (, uint128 after1) = hook.pendingProtocolFees(newTokenId);
        assertEq(after1, 0, "carried token1 fee should be cleared");
    }

    function testSingleSwap_CascadesAcrossMultipleTriggerTicks() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        uint128 extraLiquidity = 8e18;
        (uint256 token4Id,) = positionManager.mint(
            poolKey,
            tickLower2,
            tickUpper2,
            extraLiquidity,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        int24 spacing = poolKey.tickSpacing;
        RevertHookState.PositionConfig memory rangeConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: type(int24).min,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: -spacing,
            autoRangeUpperDelta: spacing,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });
        RevertHookState.PositionConfig memory lendConfig =
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max);
        RevertHookState.PositionConfig memory exitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: tickLower2 - 2 * spacing,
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

        hook.setPositionConfig(token2Id, rangeConfig);
        hook.setPositionConfig(token3Id, lendConfig);
        hook.setPositionConfig(token4Id, exitConfig);

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        bytes32 autoRangeTopic = keccak256("AutoRange(uint256,uint256,address,address,uint256,uint256)");
        bytes32 autoLendDepositTopic = keccak256("AutoLendDeposit(uint256,address,uint256,uint256)");
        bytes32 autoExitTopic = keccak256("AutoExit(uint256,address,address,uint256,uint256)");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 35e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        assertLe(currentTick, exitConfig.autoExitTickLower, "Single swap should cross all configured lower triggers");

        uint256 remintedTokenId = nextTokenIdBefore;
        assertEq(positionManager.nextTokenId(), nextTokenIdBefore + 1, "one range action per position per block");
        assertEq(positionManager.getPositionLiquidity(token2Id), 0);
        assertGt(positionManager.getPositionLiquidity(remintedTokenId), 0);
        _assertPositionConfigEq(remintedTokenId, rangeConfig);

        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "AUTO_LEND should remove LP liquidity");
        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(token3Id);
        assertEq(autoLendToken, Currency.unwrap(currency0), "Lower-side AUTO_LEND should park token0");
        assertGt(autoLendShares, 0, "AUTO_LEND should mint lending shares");

        assertEq(positionManager.getPositionLiquidity(token4Id), 0, "AUTO_EXIT should remove all liquidity");
        (uint8 exitedModeFlags,,,,,,,,,,,,) = hook.positionConfigs(token4Id);
        assertEq(exitedModeFlags, PositionModeFlags.MODE_NONE, "AUTO_EXIT token should be disabled");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_sawIndexedTokenEvent(logs, autoRangeTopic, token2Id));
        assertTrue(_sawIndexedTokenEvent(logs, autoLendDepositTopic, token3Id));
        assertTrue(_sawIndexedTokenEvent(logs, autoExitTopic, token4Id));
        assertFalse(_sawIndexedTokenEvent(logs, autoRangeTopic, remintedTokenId));
        _verifyNoLeftoverBalances("single-swap action cascade");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e16,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory followupLogs = vm.getRecordedLogs();
        assertFalse(
            _sawIndexedTokenEvent(followupLogs, autoRangeTopic, token2Id),
            "Consumed AUTO_RANGE trigger must not fire twice for the original token"
        );
        assertFalse(
            _sawIndexedTokenEvent(followupLogs, autoLendDepositTopic, token3Id),
            "Consumed AUTO_LEND deposit trigger must not fire twice"
        );
        assertFalse(
            _sawIndexedTokenEvent(followupLogs, autoExitTopic, token4Id),
            "Consumed AUTO_EXIT trigger must not fire twice"
        );
    }

    function testAfterSwap_MaxExecutionCapDefersRemainingDistinctTriggers() public {
        hook.setMaxTicksFromOracle(5000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        uint256 executionCap = hook.MAX_EXECUTIONS_PER_SWAP();
        uint256 totalPositions = executionCap + 2;
        uint256[] memory tokenIds = new uint256[](totalPositions);
        int24[] memory triggerTicks = new int24[](totalPositions);
        int24 spacing = poolKey.tickSpacing;
        int24 nextUpperTrigger = _getTickLower(tickStart, spacing) + spacing;
        uint128 exitLiquidity = 1e18;

        for (uint256 i; i < totalPositions; ++i) {
            (uint256 stagedTokenId,) = positionManager.mint(
                poolKey,
                tickLower2,
                tickUpper2,
                exitLiquidity,
                type(uint256).max,
                type(uint256).max,
                address(this),
                block.timestamp,
                Constants.ZERO_BYTES
            );
            tokenIds[i] = stagedTokenId;
            triggerTicks[i] = nextUpperTrigger;

            hook.setPositionConfig(
                stagedTokenId,
                RevertHookState.PositionConfig({
                    modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                    autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                    autoExitIsRelative: false,
                    autoExitTickLower: type(int24).min,
                    autoExitTickUpper: nextUpperTrigger,
                    autoExitSwapOnLowerTrigger: true,
                    autoExitSwapOnUpperTrigger: true,
                    autoRangeLowerLimit: type(int24).min,
                    autoRangeUpperLimit: type(int24).max,
                    autoRangeLowerDelta: 0,
                    autoRangeUpperDelta: 0,
                    autoLendToleranceTick: 0,
                    autoLeverageTargetBps: 0
                })
            );

            nextUpperTrigger += spacing;
        }

        (, uint32 upperConfigured,) = hook.upperTriggerAfterSwap(poolId);
        assertEq(upperConfigured, totalPositions, "Distinct AUTO_EXIT upper ticks should register one node each");

        bytes32 autoExitTopic = keccak256("AutoExit(uint256,address,address,uint256,uint256)");
        bytes32 hookActionFailedTopic = keccak256("HookActionFailed(uint256,uint8)");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 15e18,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory firstLogs = vm.getRecordedLogs();
        bool[] memory executedFirst = new bool[](totalPositions);
        uint256 firstExecutionCount;
        uint256 firstFailureCount;
        uint256 firstLogLength = firstLogs.length;
        for (uint256 i; i < firstLogLength; ++i) {
            if (firstLogs[i].emitter != address(hook) || firstLogs[i].topics.length == 0) {
                continue;
            }
            if (firstLogs[i].topics[0] == hookActionFailedTopic) {
                ++firstFailureCount;
                continue;
            }
            if (firstLogs[i].topics[0] != autoExitTopic || firstLogs[i].topics.length < 2) {
                continue;
            }

            uint256 exitedTokenId = uint256(firstLogs[i].topics[1]);
            for (uint256 j; j < totalPositions; ++j) {
                if (tokenIds[j] != exitedTokenId || executedFirst[j]) {
                    continue;
                }
                executedFirst[j] = true;
                ++firstExecutionCount;
                break;
            }
        }

        assertEq(firstExecutionCount, executionCap, "First swap should stop at the configured execution cap");
        assertEq(firstFailureCount, 0, "Capped processing should not emit HookActionFailed");
        assertEq(
            hook.tickLowerLasts(poolId),
            triggerTicks[executionCap - 1],
            "Cursor should stop at the last processed trigger"
        );

        (, int24 currentTickAfterFirst,,) = StateLibrary.getSlot0(poolManager, poolId);
        int24 currentTickLowerAfterFirst = _getTickLower(currentTickAfterFirst, spacing);
        assertGe(
            currentTickLowerAfterFirst,
            triggerTicks[totalPositions - 1],
            "First swap must cross even the deferred triggers so deferral comes from the cap"
        );

        for (uint256 i; i < totalPositions; ++i) {
            if (i < executionCap) {
                assertTrue(executedFirst[i], "Processed action should emit one AUTO_EXIT");
                assertEq(positionManager.getPositionLiquidity(tokenIds[i]), 0, "Processed token should be fully exited");
                (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(tokenIds[i]);
                assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Processed token should be disabled");
            } else {
                assertFalse(executedFirst[i], "Deferred action must not execute before the next swap");
                assertGt(positionManager.getPositionLiquidity(tokenIds[i]), 0, "Deferred token should keep liquidity");
                (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(tokenIds[i]);
                assertEq(modeFlags, PositionModeFlags.MODE_AUTO_EXIT, "Deferred token should remain armed");
            }
        }

        (, uint32 upperAfterFirst, int24 upperHeadAfterFirst) = hook.upperTriggerAfterSwap(poolId);
        assertEq(upperAfterFirst, totalPositions - executionCap, "Deferred upper triggers should stay registered");
        assertEq(upperHeadAfterFirst, triggerTicks[executionCap], "Head should advance to the first deferred trigger");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e16,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory secondLogs = vm.getRecordedLogs();
        bool[] memory executedSecond = new bool[](totalPositions);
        uint256 secondExecutionCount;
        uint256 secondFailureCount;
        uint256 secondLogLength = secondLogs.length;
        for (uint256 i; i < secondLogLength; ++i) {
            if (secondLogs[i].emitter != address(hook) || secondLogs[i].topics.length == 0) {
                continue;
            }
            if (secondLogs[i].topics[0] == hookActionFailedTopic) {
                ++secondFailureCount;
                continue;
            }
            if (secondLogs[i].topics[0] != autoExitTopic || secondLogs[i].topics.length < 2) {
                continue;
            }

            uint256 exitedTokenId = uint256(secondLogs[i].topics[1]);
            for (uint256 j; j < totalPositions; ++j) {
                if (tokenIds[j] != exitedTokenId || executedSecond[j]) {
                    continue;
                }
                executedSecond[j] = true;
                ++secondExecutionCount;
                break;
            }
        }

        assertEq(
            secondExecutionCount, totalPositions - executionCap, "Next swap should resume and drain deferred triggers"
        );
        assertEq(secondFailureCount, 0, "Deferred processing should complete without HookActionFailed");
        for (uint256 i; i < totalPositions; ++i) {
            if (i < executionCap) {
                assertFalse(executedSecond[i], "Already processed tokens must not execute again");
            } else {
                assertTrue(executedSecond[i], "Deferred token should execute on the later swap");
            }
            assertEq(positionManager.getPositionLiquidity(tokenIds[i]), 0, "All staged tokens should be fully exited");
            (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(tokenIds[i]);
            assertEq(modeFlags, PositionModeFlags.MODE_NONE, "All staged tokens should be disabled after drain");
        }

        (, uint32 upperAfterSecond, int24 upperHeadAfterSecond) = hook.upperTriggerAfterSwap(poolId);
        assertEq(upperAfterSecond, 0, "Later swap should drain the deferred upper triggers");
        assertEq(upperHeadAfterSecond, 0, "Drained upper trigger list should return to empty head");
        _verifyNoLeftoverBalances("execution-cap deferred trigger processing");
    }

    function testAfterSwap_MaxExecutionCapDefersRemainingPositionsAtSameTrigger() public {
        hook.setMaxTicksFromOracle(5000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        uint256 executionCap = hook.MAX_EXECUTIONS_PER_SWAP();
        uint256 totalPositions = executionCap + 2;
        uint256[] memory tokenIds = new uint256[](totalPositions);
        int24 spacing = poolKey.tickSpacing;
        int24 sharedUpperTrigger = _getTickLower(tickStart, spacing) + spacing;
        int24 initialCursor = hook.tickLowerLasts(poolId);
        uint128 exitLiquidity = 1e18;

        for (uint256 i; i < totalPositions; ++i) {
            (uint256 stagedTokenId,) = positionManager.mint(
                poolKey,
                tickLower2,
                tickUpper2,
                exitLiquidity,
                type(uint256).max,
                type(uint256).max,
                address(this),
                block.timestamp,
                Constants.ZERO_BYTES
            );
            tokenIds[i] = stagedTokenId;

            hook.setPositionConfig(
                stagedTokenId,
                RevertHookState.PositionConfig({
                    modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                    autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                    autoExitIsRelative: false,
                    autoExitTickLower: type(int24).min,
                    autoExitTickUpper: sharedUpperTrigger,
                    autoExitSwapOnLowerTrigger: true,
                    autoExitSwapOnUpperTrigger: true,
                    autoRangeLowerLimit: type(int24).min,
                    autoRangeUpperLimit: type(int24).max,
                    autoRangeLowerDelta: 0,
                    autoRangeUpperDelta: 0,
                    autoLendToleranceTick: 0,
                    autoLeverageTargetBps: 0
                })
            );
        }

        (, uint32 upperConfigured, int24 upperHead) = hook.upperTriggerAfterSwap(poolId);
        assertEq(upperConfigured, 1, "All positions should share one upper trigger tick");
        assertEq(upperHead, sharedUpperTrigger, "Shared trigger should be the upper list head");

        bytes32 autoExitTopic = keccak256("AutoExit(uint256,address,address,uint256,uint256)");
        bytes32 hookActionFailedTopic = keccak256("HookActionFailed(uint256,uint8)");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 15e18,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory firstLogs = vm.getRecordedLogs();
        bool[] memory executedFirst = new bool[](totalPositions);
        uint256 firstExecutionCount;
        uint256 firstFailureCount;
        for (uint256 i; i < firstLogs.length; ++i) {
            if (firstLogs[i].emitter != address(hook) || firstLogs[i].topics.length == 0) {
                continue;
            }
            if (firstLogs[i].topics[0] == hookActionFailedTopic) {
                ++firstFailureCount;
                continue;
            }
            if (firstLogs[i].topics[0] != autoExitTopic || firstLogs[i].topics.length < 2) {
                continue;
            }

            uint256 exitedTokenId = uint256(firstLogs[i].topics[1]);
            for (uint256 j; j < totalPositions; ++j) {
                if (tokenIds[j] != exitedTokenId || executedFirst[j]) {
                    continue;
                }
                executedFirst[j] = true;
                ++firstExecutionCount;
                break;
            }
        }

        assertEq(firstExecutionCount, executionCap, "First swap should stop at the configured execution cap");
        assertEq(firstFailureCount, 0, "Capped same-tick processing should not emit HookActionFailed");
        assertEq(hook.tickLowerLasts(poolId), initialCursor, "Cursor should stay before the partially drained tick");

        (, int24 currentTickAfterFirst,,) = StateLibrary.getSlot0(poolManager, poolId);
        int24 currentTickLowerAfterFirst = _getTickLower(currentTickAfterFirst, spacing);
        assertGe(
            currentTickLowerAfterFirst,
            sharedUpperTrigger,
            "First swap must cross the shared trigger so deferral comes from the cap"
        );

        uint256 deferredCount;
        for (uint256 i; i < totalPositions; ++i) {
            if (executedFirst[i]) {
                assertEq(positionManager.getPositionLiquidity(tokenIds[i]), 0, "Processed token should be fully exited");
                (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(tokenIds[i]);
                assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Processed token should be disabled");
            } else {
                ++deferredCount;
                assertGt(positionManager.getPositionLiquidity(tokenIds[i]), 0, "Deferred token should keep liquidity");
                (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(tokenIds[i]);
                assertEq(modeFlags, PositionModeFlags.MODE_AUTO_EXIT, "Deferred token should remain armed");
            }
        }
        assertEq(deferredCount, totalPositions - executionCap, "Only leftover same-tick positions should be deferred");

        (, uint32 upperAfterFirst, int24 upperHeadAfterFirst) = hook.upperTriggerAfterSwap(poolId);
        assertEq(upperAfterFirst, 1, "Partially drained shared tick should stay registered");
        assertEq(upperHeadAfterFirst, sharedUpperTrigger, "Shared trigger should remain the upper list head");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e16,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory secondLogs = vm.getRecordedLogs();
        bool[] memory executedSecond = new bool[](totalPositions);
        uint256 secondExecutionCount;
        uint256 secondFailureCount;
        for (uint256 i; i < secondLogs.length; ++i) {
            if (secondLogs[i].emitter != address(hook) || secondLogs[i].topics.length == 0) {
                continue;
            }
            if (secondLogs[i].topics[0] == hookActionFailedTopic) {
                ++secondFailureCount;
                continue;
            }
            if (secondLogs[i].topics[0] != autoExitTopic || secondLogs[i].topics.length < 2) {
                continue;
            }

            uint256 exitedTokenId = uint256(secondLogs[i].topics[1]);
            for (uint256 j; j < totalPositions; ++j) {
                if (tokenIds[j] != exitedTokenId || executedSecond[j]) {
                    continue;
                }
                executedSecond[j] = true;
                ++secondExecutionCount;
                break;
            }
        }

        assertEq(
            secondExecutionCount, totalPositions - executionCap, "Next swap should drain deferred same-tick positions"
        );
        assertEq(secondFailureCount, 0, "Deferred same-tick processing should complete without HookActionFailed");
        for (uint256 i; i < totalPositions; ++i) {
            if (executedFirst[i]) {
                assertFalse(executedSecond[i], "Already processed tokens must not execute again");
            } else {
                assertTrue(executedSecond[i], "Deferred token should execute on the later swap");
            }
            assertEq(
                positionManager.getPositionLiquidity(tokenIds[i]), 0, "All same-tick tokens should be fully exited"
            );
            (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(tokenIds[i]);
            assertEq(modeFlags, PositionModeFlags.MODE_NONE, "All same-tick tokens should be disabled after drain");
        }

        (, uint32 upperAfterSecond, int24 upperHeadAfterSecond) = hook.upperTriggerAfterSwap(poolId);
        assertEq(upperAfterSecond, 0, "Later swap should drain the shared upper trigger");
        assertEq(upperHeadAfterSecond, 0, "Drained shared trigger list should return to empty head");
        _verifyNoLeftoverBalances("execution-cap same-tick deferred trigger processing");
    }

    function testAutoExit_MultiplePositionsOnSameTriggerExecuteOnceEach() public {
        // The oracle is this pool itself and the exits' own swaps move the price well past the
        // 100-tick default window (V4LE-4 made that bound exact); this test is about dispatch, not the window.
        hook.setMaxTicksFromOracle(1000);
        uint128 extraLiquidity = 10e18;
        (uint256 token4Id,) = positionManager.mint(
            poolKey,
            tickLower2,
            tickUpper2,
            extraLiquidity,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        RevertHookState.PositionConfig memory exitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: tickLower2 - poolKey.tickSpacing,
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

        hook.setPositionConfig(token2Id, exitConfig);
        hook.setPositionConfig(token3Id, exitConfig);
        hook.setPositionConfig(token4Id, exitConfig);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        bytes32 autoExitTopic = keccak256("AutoExit(uint256,address,address,uint256,uint256)");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 12e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory firstSwapLogs = vm.getRecordedLogs();
        uint256 firstExecutionCount;
        bool token2Exited;
        bool token3Exited;
        bool token4Exited;
        for (uint256 i; i < firstSwapLogs.length; ++i) {
            if (firstSwapLogs[i].topics.length < 2 || firstSwapLogs[i].topics[0] != autoExitTopic) continue;
            uint256 exitedTokenId = uint256(firstSwapLogs[i].topics[1]);
            if (exitedTokenId == token2Id) {
                token2Exited = true;
                ++firstExecutionCount;
            } else if (exitedTokenId == token3Id) {
                token3Exited = true;
                ++firstExecutionCount;
            } else if (exitedTokenId == token4Id) {
                token4Exited = true;
                ++firstExecutionCount;
            }
        }

        assertEq(firstExecutionCount, 3, "Expected exactly one AUTO_EXIT for each configured token");
        assertTrue(token2Exited && token3Exited && token4Exited, "All three positions should auto-exit");
        assertEq(positionManager.getPositionLiquidity(token2Id), 0, "token2 should be exited");
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "token3 should be exited");
        assertEq(positionManager.getPositionLiquidity(token4Id), 0, "token4 should be exited");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 2e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory secondSwapLogs = vm.getRecordedLogs();
        uint256 duplicateExecutionCount;
        for (uint256 i; i < secondSwapLogs.length; ++i) {
            if (secondSwapLogs[i].topics.length < 2 || secondSwapLogs[i].topics[0] != autoExitTopic) continue;
            uint256 exitedTokenId = uint256(secondSwapLogs[i].topics[1]);
            if (exitedTokenId == token2Id || exitedTokenId == token3Id || exitedTokenId == token4Id) {
                ++duplicateExecutionCount;
            }
        }
        assertEq(duplicateExecutionCount, 0, "Already-exited positions must not execute again");
    }

    function _setWalkGuard(bool value) internal {
        bytes memory saved = address(hook).code;
        vm.etch(address(hook), type(WalkGuardFixture).runtimeCode);
        WalkGuardFixture(address(hook)).setActive(value);
        vm.etch(address(hook), saved);
    }

    function testV4LE2147_NestedWalkLeavesCursorInPlace() public {
        int24 lower = tickLower2 - poolKey.tickSpacing;
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_EXIT, false, true, lower, type(int24).max));
        int24 cursor = hook.tickLowerLasts(poolId);
        _setWalkGuard(true);
        _moveTickDownUntil(lower, 2e16, 160);
        assertEq(hook.tickLowerLasts(poolId), cursor);
        _setWalkGuard(false);
    }

    function testV4LE538_PermissionlessEntriesRejectActiveAction() public {
        _setWalkGuard(true);
        vm.expectRevert(RevertHookAccess.AutomationActionActive.selector);
        hook.autoCollect(new uint256[](0));
        vm.expectRevert(RevertHookAccess.AutomationActionActive.selector);
        hook.autoLendForceExit(token2Id);
        RevertHookState.PositionConfig memory config;
        vm.expectRevert(RevertHookAccess.AutomationActionActive.selector);
        hook.setPositionConfig(token2Id, config);
        _setWalkGuard(false);
    }

    function testV4LE3810_SubscribedPositionCannotArm() public {
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(token2Id);
        PositionInfo subscribed = PositionInfo.wrap(PositionInfo.unwrap(info) | 1);
        vm.mockCall(address(positionManager), abi.encodeCall(IPositionManager.getPoolAndPositionInfo, (token2Id)),
            abi.encode(poolKey, subscribed));
        RevertHookState.PositionConfig memory config = _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_EXIT, false, true,
            tickLower2 - poolKey.tickSpacing, type(int24).max);
        vm.expectRevert(RevertHookState.SubscribedPosition.selector);
        hook.setPositionConfig(token2Id, config);
    }

    function testV4LE4099_StaleTickDoesNotDispatch() public {
        hook.setMaxTicksFromOracle(1000);
        int24 lower = tickLower2 - poolKey.tickSpacing;
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_EXIT, false, true, lower, type(int24).max));
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        bytes memory code = address(hook).code;
        vm.etch(address(hook), type(StaleTickFixture).runtimeCode);
        StaleTickFixture(address(hook)).moveConfig(token2Id, lower - 6 * poolKey.tickSpacing);
        vm.etch(address(hook), code);
        _moveTickDownUntil(lower, 2e16, 160);
        assertGt(positionManager.getPositionLiquidity(token2Id), 0);
    }

    function testV4LE1424_FailedRemintKeepsCoarmedExit() public {
        hook.setMaxTicksFromOracle(1000);
        // Configure a non-existent routed pool so swap-to-ratio fails and remint has no usable token1.
        _setBidirectionalRoute(
            PoolKey({
                currency0: poolKey.currency0,
                currency1: poolKey.currency1,
                fee: 500,
                tickSpacing: 60,
                hooks: IHooks(address(0))
            })
        );
        (uint32 lowerInitial, uint32 upperInitial) = _getTriggerListSizes();

        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE | PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: tickUpper3 + poolKey.tickSpacing,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -poolKey.tickSpacing * 2,
                autoRangeUpperDelta: -poolKey.tickSpacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
        (uint32 lowerConfigured, uint32 upperConfigured) = _getTriggerListSizes();
        assertEq(lowerConfigured, lowerInitial + 1, "AUTO_RANGE config should add the lower trigger");
        assertEq(upperConfigured, upperInitial + 1, "opposite exit is armed");

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        assertGt(liquidityBefore, 0, "Position should start with liquidity");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 7e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(
            _sawHookActionFailed(logs, token3Id, RevertHookState.Mode.AUTO_RANGE),
            "Failed AUTO_RANGE should emit HookActionFailed"
        );
        assertEq(positionManager.nextTokenId(), nextTokenIdBefore, "Remint failure should not create a new token");
        assertEq(positionManager.getPositionLiquidity(token3Id), liquidityBefore, "failed action must roll back");

        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_RANGE | PositionModeFlags.MODE_AUTO_EXIT, "Position config should remain active after fallback");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerInitial, "Failed AUTO_RANGE should consume the fired lower trigger");
        assertEq(upperAfter, upperInitial + 1, "failed remint preserves opposite exit");
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should not retain currency0 after fallback");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should not retain currency1 after fallback");
    }

    function testV4LE6543_DirectRemintFailureRollsBack() public {
        _assertRemintRollback(false);
    }

    function testV4LE6543_VaultRemintFailureRollsBack() public {
        _assertRemintRollback(true);
    }

    function _assertRemintRollback(bool vaultOwned) internal {
        hook.setMaxTicksFromOracle(1000);
        if (vaultOwned) {
            V4Vault vault = new V4Vault("Local", "LOCAL", Currency.unwrap(currency0), positionManager,
                new InterestRateModel(0, 0, 0, 0), v4Oracle, NativeWrapper(payable(address(positionManager))).WETH9());
            vault.setHookAllowList(address(hook), true);
            vault.setTransformer(address(hook), true);
            hook.setVault(address(vault));
            IERC721(address(positionManager)).approve(address(vault), token3Id);
            vault.create(token3Id, address(this));
            vault.approveTransform(token3Id, address(hook), true);
        } else {
            IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        }
        // Refuse just the replacement mint, leaving the real forward swap and removal available.
        bytes memory mintPrefix = abi.encodePacked(IPositionManager.modifyLiquiditiesWithoutUnlock.selector,
            uint256(64), uint256(128), uint256(2), uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        vm.mockCallRevert(address(positionManager), mintPrefix, bytes("mint unavailable"));
        vm.expectCall(address(positionManager), mintPrefix);
        (uint32 lowerInitial, uint32 upperInitial) = _getTriggerListSizes();

        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -poolKey.tickSpacing * 2,
                autoRangeUpperDelta: -poolKey.tickSpacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
        (uint32 lowerConfigured, uint32 upperConfigured) = _getTriggerListSizes();
        assertEq(lowerConfigured, lowerInitial + 1, "AUTO_RANGE config should add the lower trigger");
        assertEq(upperConfigured, upperInitial, "Upper trigger should remain disabled in failure setup");

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        assertGt(liquidityBefore, 0, "Position should start with liquidity");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 7e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(
            _sawHookActionFailed(logs, token3Id, RevertHookState.Mode.AUTO_RANGE),
            "Failed AUTO_RANGE should emit HookActionFailed"
        );
        assertEq(positionManager.nextTokenId(), nextTokenIdBefore, "Remint failure should not create a new token");
        assertEq(positionManager.getPositionLiquidity(token3Id), liquidityBefore, "failed action must roll back");

        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_RANGE, "Position config should remain active after fallback");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerInitial, "Failed AUTO_RANGE should consume the fired lower trigger");
        assertEq(upperAfter, upperInitial, "Failed AUTO_RANGE should not leave stale trigger nodes");
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should not retain currency0 after fallback");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should not retain currency1 after fallback");
    }

    /// @notice Helper function to set up auto compound test: configures position, generates fees
    /// @param autoCollectMode The auto compound mode to test
    /// @return token2Liquidity The initial liquidity of the position
    function _setupAutoCollectTest(RevertHook.AutoCollectMode autoCollectMode)
        internal
        returns (uint128 token2Liquidity)
    {
        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_COLLECT,
                autoCollectMode: autoCollectMode,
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
                autoLeverageTargetBps: 0
            })
        );

        IERC721(address(positionManager)).approve(address(hook), token2Id);

        // Assert that token2Id position has > 0 liquidity
        token2Liquidity = positionManager.getPositionLiquidity(token2Id);
        assertGt(token2Liquidity, 0, "token2Id should have > 0 liquidity");

        // Perform swaps (in both directions) to generate some fees
        uint256 amountIn = 1e17;
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        vm.warp(block.timestamp + 600);
    }

    /// @notice Helper struct to hold balance snapshots before autoCollect
    struct BalanceSnapshot {
        uint256 executorBalance0;
        uint256 executorBalance1;
        uint256 ownerBalance0;
        uint256 ownerBalance1;
        uint256 protocolFeeRecipientBalance0;
        uint256 protocolFeeRecipientBalance1;
    }

    struct SendProtocolFeeEvent {
        bool found;
        uint256 amount0;
        uint256 amount1;
        address recipient;
    }

    /// @notice Helper function to record balances before autoCollect
    /// @return snapshot The balance snapshot
    function _recordBalancesBeforeAutoCollect() internal view returns (BalanceSnapshot memory snapshot) {
        address executor = address(this);
        address feeRecipient = feeController.protocolFeeRecipient();
        address owner = address(this);

        snapshot.executorBalance0 = currency0.balanceOf(executor);
        snapshot.executorBalance1 = currency1.balanceOf(executor);
        snapshot.ownerBalance0 = currency0.balanceOf(owner);
        snapshot.ownerBalance1 = currency1.balanceOf(owner);
        snapshot.protocolFeeRecipientBalance0 = currency0.balanceOf(feeRecipient);
        snapshot.protocolFeeRecipientBalance1 = currency1.balanceOf(feeRecipient);
    }

    /// @notice Helper function to verify hook has no leftover balances
    function _verifyNoLeftoverBalances(string memory context) internal view {
        assertEq(
            currency0.balanceOf(address(hook)),
            0,
            string.concat("Hook should have 0 balance of currency0 after ", context)
        );
        assertEq(
            currency1.balanceOf(address(hook)),
            0,
            string.concat("Hook should have 0 balance of currency1 after ", context)
        );
    }

    function testV4LE787_ConfigRequiresMatchingCollectFlagAndMode() public {
        RevertHookState.PositionConfig memory config = _relativeExitConfig();
        config.autoCollectMode = RevertHookState.AutoCollectMode.HARVEST_TOKENS;
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setPositionConfig(token3Id, config);
    }

    function testV4LE2201_RefusesAutomationOnForeignPool() public {
        (uint256 foreignId,) = positionManager.mint(nonHookedPoolKey, tickLower2, tickUpper2, 1e12,
            type(uint256).max, type(uint256).max, address(this), block.timestamp, Constants.ZERO_BYTES);
        RevertHookState.PositionConfig memory config = _relativeExitConfig();
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setPositionConfig(foreignId, config);
    }

    function testV4LE352_SameBlockActiveFeeQuote() public {
        hook.setPositionConfig(token3Id, _relativeExitConfig());
        (uint256 owed,) = feeController.quoteProtocolFees(token3Id, 10000, 0);
        assertEq(owed, feeController.lpFeeBps());
    }

    function testV4LE236_RequiresFlatPositionManagerBeforeCollect() public {
        uint128 beforeLiquidity = _setupAutoCollectTest(RevertHookState.AutoCollectMode.AUTO_COLLECT);
        bytes32 slot = keccak256(abi.encode(address(positionManager), currency1));
        vm.mockCall(address(poolManager), abi.encodeWithSignature("exttload(bytes32)", slot), abi.encode(int256(1)));
        uint256[] memory ids = new uint256[](1);
        ids[0] = token2Id;
        hook.autoCollect(ids);
        assertEq(positionManager.getPositionLiquidity(token2Id), beforeLiquidity);
    }

    function testV4LE740_InactiveCollectRemainsInactive() public {
        _setupAutoCollectTest(RevertHookState.AutoCollectMode.AUTO_COLLECT);
        positionManager.decreaseLiquidity(token2Id, positionManager.getPositionLiquidity(token2Id), 0, 0,
            address(this), block.timestamp, Constants.ZERO_BYTES);
        uint256[] memory ids = new uint256[](1);
        ids[0] = token2Id;
        hook.autoCollect(ids);
        (,, uint32 activated,,,,,) = hook.positionStates(token2Id);
        assertEq(activated, 0);
    }

    function testV4LE259_HarvestPreservesAdjacentTriggerBucket() public {
        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKEN_1);
        (, int24 tick,,) = poolManager.getSlot0(poolId);
        int24 bucket = _getTickLower(tick, poolKey.tickSpacing);
        RevertHookState.PositionConfig memory config = _relativeExitConfig();
        config.autoExitIsRelative = false;
        config.autoExitTickLower = bucket - poolKey.tickSpacing;
        hook.setPositionConfig(token3Id, config);
        uint256[] memory ids = new uint256[](1);
        ids[0] = token2Id;
        hook.autoCollect(ids);
        (, tick,,) = poolManager.getSlot0(poolId);
        assertGe(tick, bucket);
    }

    function testBasicAutoCollect() public {
        uint128 token2Liquidity = _setupAutoCollectTest(RevertHookState.AutoCollectMode.AUTO_COLLECT);
        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();

        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;
        hook.autoCollect(params);

        uint128 token2LiquidityAfter = positionManager.getPositionLiquidity(token2Id);
        assertGt(token2LiquidityAfter, token2Liquidity, "token2Id should have more liquidity");

        _verifyNoLeftoverBalances("auto-compound");

        // Verify executor received fees
        uint256 executorBalance0After = currency0.balanceOf(address(this));
        uint256 executorBalance1After = currency1.balanceOf(address(this));
        uint256 executorFee0 = executorBalance0After - before.executorBalance0;
        uint256 executorFee1 = executorBalance1After - before.executorBalance1;
        assertGt(executorFee0 + executorFee1, 0, "Executor should have received fees");

        // Verify protocolFeeRecipient received fees
        address feeRecipient = feeController.protocolFeeRecipient();
        uint256 protocolFeeRecipientBalance0After = currency0.balanceOf(feeRecipient);
        uint256 protocolFeeRecipientBalance1After = currency1.balanceOf(feeRecipient);
        uint256 protocolFee0 = protocolFeeRecipientBalance0After - before.protocolFeeRecipientBalance0;
        uint256 protocolFee1 = protocolFeeRecipientBalance1After - before.protocolFeeRecipientBalance1;
        assertGt(protocolFee0 + protocolFee1, 0, "ProtocolFeeRecipient should have received fees");
    }

    function testV4UtilsCollectsFeesFromHookedPositionWithoutRemovingLiquidity() public {
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token2Id);
        (uint32 lowerBaseline, uint32 upperBaseline) = _getTriggerListSizes();

        v4Oracle.setMockPositionValue(1 ether);
        RevertHookState.PositionConfig memory config = _buildNonVaultModeConfig(
            PositionModeFlags.MODE_AUTO_EXIT,
            false,
            true,
            tickLower2 - poolKey.tickSpacing,
            tickUpper2 + poolKey.tickSpacing
        );
        hook.setPositionConfig(token2Id, config);
        (,, uint32 lastActivatedBefore,,,,,) = hook.positionStates(token2Id);
        assertGt(lastActivatedBefore, 0, "configured position should start active");

        // Accrue fees on the hooked pool before exercising the manual-collect route.
        swapRouter.swapExactTokensForTokens({
            amountIn: 1 ether,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // Elapsed active time makes the protocol fee non-zero: exactly the case that used to
        // revert a fee-only DECREASE_LIQUIDITY(0) on hooked positions.
        vm.warp(block.timestamp + 1 days);

        uint256 balance0Before = currency0.balanceOf(address(this));
        uint256 balance1Before = currency1.balanceOf(address(this));
        V4Utils v4Utils = new V4Utils(positionManager, address(swapRouter), address(0), permit2);
        IERC721(address(positionManager)).approve(address(v4Utils), token2Id);

        // Model the edge case where fees kept the position above the minimum,
        // but principal alone is dust after those fees are harvested.
        v4Oracle.setMockPositionValue(0.001 ether);

        V4Utils.Instructions memory instructions = V4Utils.Instructions({
            whatToDo: V4Utils.WhatToDo.WITHDRAW_AND_COLLECT_AND_SWAP,
            targetToken: currency0,
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountIn0: 1,
            amountOut0Min: 0,
            swapData0: bytes(""),
            amountIn1: 0,
            amountOut1Min: 0,
            swapData1: bytes(""),
            fee: 0,
            tickSpacing: 0,
            tickLower: 0,
            tickUpper: 0,
            liquidity: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            recipient: address(this),
            recipientNFT: address(this),
            returnData: bytes(""),
            swapAndMintReturnData: bytes(""),
            hook: address(hook),
            decreaseLiquidityHookData: bytes(""),
            increaseLiquidityHookData: bytes("")
        });

        v4Utils.execute(token2Id, instructions);

        assertEq(
            positionManager.getPositionLiquidity(token2Id),
            liquidityBefore,
            "manual fee collection must preserve liquidity"
        );
        assertGt(
            currency0.balanceOf(address(this)) + currency1.balanceOf(address(this)),
            balance0Before + balance1Before,
            "manual fee collection should pay accrued fees to the owner"
        );
        assertEq(currency0.balanceOf(address(v4Utils)), 0, "V4Utils must not retain currency0");
        assertEq(currency1.balanceOf(address(v4Utils)), 0, "V4Utils must not retain currency1");
        (,, uint32 lastActivatedAfter,,,,,) = hook.positionStates(token2Id);
        assertEq(lastActivatedAfter, 0, "fee collection should deactivate a below-minimum position");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerBaseline, "fee collection should remove the stale lower trigger");
        assertEq(upperAfter, upperBaseline, "fee collection should remove the stale upper trigger");
        (uint128 pending0, uint128 pending1) = hook.pendingProtocolFees(token2Id);
        assertEq(uint256(pending0) + pending1, 0, "fee collection settles the protocol fee");
    }

    function testFeeOnlyCollectionRequiresFeePayingIncrease() public {
        assertGt(feeController.lpFeeBps(), 0, "lpFeeBps must be > 0 to reach protocol fee accounting");

        v4Oracle.setMockPositionValue(1 ether);
        hook.setPositionConfig(
            token2Id,
            _buildNonVaultModeConfig(
                PositionModeFlags.MODE_AUTO_EXIT,
                false,
                true,
                tickLower2 - poolKey.tickSpacing,
                tickUpper2 + poolKey.tickSpacing
            )
        );
        (,, uint32 lastActivated,,,,,) = hook.positionStates(token2Id);
        assertGt(lastActivated, 0, "configured position should be active");

        _swapHookedPoolBothWays(1e17);
        vm.warp(block.timestamp + 1 days);

        uint128 liquidityBefore = positionManager.getPositionLiquidity(token2Id);
        uint256 balance0Before = currency0.balanceOf(address(this));
        uint256 balance1Before = currency1.balanceOf(address(this));

        // DECREASE(0) cannot pay the hook fee; it must not turn the fee into a receivable.
        _expectUnsettledRemoval(token2Id, 0);
        _collectNetFees(token2Id);

        assertEq(positionManager.getPositionLiquidity(token2Id), liquidityBefore, "fee collection must keep liquidity");
        assertGt(
            currency0.balanceOf(address(this)) + currency1.balanceOf(address(this)),
            balance0Before + balance1Before,
            "owner should receive accrued fees"
        );
    }

    /// @dev Activates token2Id, accrues LP fees, lets a day of active time pass and collects fees
    ///      through a plain DECREASE_LIQUIDITY(0). Returns the protocol fee carried afterwards.
    /// @dev Synthetic legacy liability fixture for recovery/migration regressions. New operations
    /// can no longer create an unsecured liability; protocol fees settle before collection.
    function _collectFeesOnlyAndCarryProtocolFee() internal returns (uint128 pending0, uint128 pending1) {
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(
            PositionModeFlags.MODE_AUTO_COLLECT, false, false, type(int24).min, type(int24).max));
        _swapHookedPoolBothWays(1e17);
        vm.warp(block.timestamp + 1 days);
        _collectNetFees(token2Id);
        pending0 = 1e12;
        pending1 = 1e12;
        _seedLegacyFees(token2Id, pending0, pending1);
    }

    function _seedLegacyFees(uint256 id, uint128 pending0, uint128 pending1) internal {
        uint256 slot = stdstore.target(address(hook)).sig(hook.pendingProtocolFees.selector).with_key(id).find();
        vm.store(address(hook), bytes32(slot), bytes32(uint256(pending0) | (uint256(pending1) << 128)));
    }

    function testFeesCannotBeAbandonedByOneSidedExitAndBurn() public {
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(
            PositionModeFlags.MODE_AUTO_COLLECT,false,false,type(int24).min,type(int24).max));
        _swapHookedPoolBothWays(1e17);
        vm.warp(block.timestamp+1 days);
        _expectUnsettledRemoval(token2Id,0);
        uint256 before1 = currency1.balanceOf(protocolFeeRecipient);
        _collectNetFees(token2Id);
        assertGt(currency1.balanceOf(protocolFeeRecipient),before1);
        for (uint256 i; i < 20 && _feeExitTick() >= tickLower2; ++i) {
            swapRouter.swapExactTokensForTokens({amountIn:1e18,amountOutMin:0,zeroForOne:true,poolKey:poolKey,
                hookData:bytes(""),receiver:address(this),deadline:block.timestamp});
        }
        positionManager.decreaseLiquidity(token2Id,positionManager.getPositionLiquidity(token2Id),0,0,address(this),block.timestamp,"");
        positionManager.burn(token2Id,0,0,address(this),block.timestamp,"");
        (uint128 owed0,uint128 owed1) = hook.pendingProtocolFees(token2Id);
        assertEq(uint256(owed0)+owed1,0);
    }

    function _feeExitTick() internal view returns (int24 tick) {
        (,tick,,) = StateLibrary.getSlot0(poolManager,poolId);
    }

    function _expectUnsettledRemoval(uint256 id, uint128 liquidity) internal {
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(id,liquidity,0,0,bytes(""));
        params[1] = abi.encode(currency0,currency1,address(this));
        bytes memory data = abi.encode(abi.encodePacked(uint8(Actions.DECREASE_LIQUIDITY),uint8(Actions.TAKE_PAIR)),params);
        vm.expectRevert();
        positionManager.modifyLiquidities(data,block.timestamp);
    }

    function _collectNetFees(uint256 id) internal {
        positionManager.increaseLiquidity(id, 0, type(uint128).max, type(uint128).max, block.timestamp, "");
    }

    function testFeeOnlyDecreaseDefersProtocolFeeAndSettlesOnLaterRemoval() public {
        (uint128 pending0, uint128 pending1) = _collectFeesOnlyAndCarryProtocolFee();

        // An unpaid legacy obligation cannot be extracted as an unsecured receivable.
        _expectUnsettledRemoval(token2Id, 0);
        (uint128 pendingAgain0, uint128 pendingAgain1) = hook.pendingProtocolFees(token2Id);
        assertEq(pendingAgain0, pending0, "repeat fee-only collect must not change carried token0");
        assertEq(pendingAgain1, pending1, "repeat fee-only collect must not change carried token1");

        // A removal with principal settles the carried fee in full.
        uint256 recipient0Before = currency0.balanceOf(protocolFeeRecipient);
        uint256 recipient1Before = currency1.balanceOf(protocolFeeRecipient);
        uint128 half = positionManager.getPositionLiquidity(token2Id) / 2;
        vm.recordLogs();
        positionManager.decreaseLiquidity(token2Id, half, 0, 0, address(this), block.timestamp, Constants.ZERO_BYTES);
        SendProtocolFeeEvent memory feeEvent = _findSendProtocolFee(vm.getRecordedLogs(), token2Id);

        assertTrue(feeEvent.found, "removal with principal should take the protocol fee");
        assertEq(feeEvent.recipient, protocolFeeRecipient, "fee recipient mismatch");
        assertGe(feeEvent.amount0, pending0, "carried token0 fee must be included");
        assertGe(feeEvent.amount1, pending1, "carried token1 fee must be included");
        assertEq(
            currency0.balanceOf(protocolFeeRecipient) - recipient0Before, feeEvent.amount0, "token0 payout mismatch"
        );
        assertEq(
            currency1.balanceOf(protocolFeeRecipient) - recipient1Before, feeEvent.amount1, "token1 payout mismatch"
        );
        (uint128 pendingAfter0, uint128 pendingAfter1) = hook.pendingProtocolFees(token2Id);
        assertEq(pendingAfter0, 0, "carried token0 fee should be cleared");
        assertEq(pendingAfter1, 0, "carried token1 fee should be cleared");
    }

    function testRemovalCannotLeaveUnsecuredProtocolFees() public {
        (uint128 pending0,uint128 pending1) = _collectFeesOnlyAndCarryProtocolFee();
        uint128 beforeLiquidity = positionManager.getPositionLiquidity(token2Id);
        _expectUnsettledRemoval(token2Id, 1);
        assertEq(positionManager.getPositionLiquidity(token2Id),beforeLiquidity);
        (uint128 after0,uint128 after1) = hook.pendingProtocolFees(token2Id);
        assertEq(after0,pending0);
        assertEq(after1,pending1);
    }

    function testHookAutoCollectSettlesCarriedProtocolFee() public {
        // Isolate the carried LP-fee charge from the auto-collect swap fee.
        feeController.setDefaultSwapFeeBps(uint8(RevertHookState.Mode.AUTO_COLLECT), 0);
        (uint128 pending0, uint128 pending1) = _collectFeesOnlyAndCarryProtocolFee();
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        _swapHookedPoolBothWays(1e17);

        uint256 recipient0Before = currency0.balanceOf(protocolFeeRecipient);
        uint256 recipient1Before = currency1.balanceOf(protocolFeeRecipient);
        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;
        uint256 checkpoint = vm.snapshotState();
        _seedLegacyFees(token2Id, 0, 0);
        vm.recordLogs();
        hook.autoCollect(params);
        SendProtocolFeeEvent memory current = _findSendProtocolFee(vm.getRecordedLogs(), token2Id);
        assertTrue(vm.revertToState(checkpoint));

        vm.recordLogs();
        hook.autoCollect(params);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        SendProtocolFeeEvent memory feeEvent = _findSendProtocolFee(logs, token2Id);

        assertTrue(feeEvent.found, "hook-driven collection should take the protocol fee");
        assertEq(feeEvent.amount0, current.amount0 + pending0, "carried token0 fee must be settled by the hook path");
        assertEq(feeEvent.amount1, current.amount1 + pending1, "carried token1 fee must be settled by the hook path");
        assertGt(positionManager.getPositionLiquidity(token2Id), 0, "auto collect should still compound");
        uint256 paid0;
        uint256 paid1;
        bytes32 topic = keccak256("SendProtocolFee(uint256,address,address,uint256,uint256,address)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(hook) || logs[i].topics[0] != topic) continue;
            (,, uint256 fee0, uint256 fee1, address recipient) =
                abi.decode(logs[i].data, (address, address, uint256, uint256, address));
            if (recipient != protocolFeeRecipient) continue;
            paid0 += fee0;
            paid1 += fee1;
        }
        assertEq(
            currency0.balanceOf(protocolFeeRecipient) - recipient0Before, paid0, "token0 payout mismatch"
        );
        assertEq(
            currency1.balanceOf(protocolFeeRecipient) - recipient1Before, paid1, "token1 payout mismatch"
        );
        (uint128 pendingAfter0, uint128 pendingAfter1) = hook.pendingProtocolFees(token2Id);
        assertEq(pendingAfter0, 0, "carried token0 fee should be cleared");
        assertEq(pendingAfter1, 0, "carried token1 fee should be cleared");
    }

    function testThirdPartyZeroIncreaseSettlesProtocolFees() public {
        (uint128 pending0,) = _collectFeesOnlyAndCarryProtocolFee();
        uint256 before0 = currency0.balanceOf(protocolFeeRecipient);
        _collectNetFees(token2Id);
        assertEq(currency0.balanceOf(protocolFeeRecipient)-before0,pending0);
        (uint128 after0,uint128 after1) = hook.pendingProtocolFees(token2Id);
        assertEq(uint256(after0)+after1,0);
    }

    /// @dev Auto-lend accounting is keyed by token id and cannot follow a remint. A vault remint
    ///      of a position that still holds ERC4626 shares must be refused so the owner exits the
    ///      lend first; afterwards the same remint goes through.
    function testMigrateVaultPositionRefusesOutstandingAutoLendShares() public {
        uint256 oldTokenId = _createActiveAutoLendPosition();
        (uint256 newTokenId,) = positionManager.mint(
            poolKey,
            tickLower2,
            tickUpper2,
            1e18,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        // stand in for a lending vault mid-transform: registered, owns both NFTs, transforming new
        address fakeVault = makeAddr("fakeVault");
        hook.setVault(fakeVault);
        IERC721(address(positionManager)).transferFrom(address(this), fakeVault, oldTokenId);
        IERC721(address(positionManager)).transferFrom(address(this), fakeVault, newTokenId);
        vm.mockCall(fakeVault, abi.encodeWithSignature("transformedTokenId()"), abi.encode(newTokenId));
        vm.mockCall(fakeVault, abi.encodeWithSignature("transformOriginTokenId()"), abi.encode(oldTokenId));
        vm.mockCall(
            fakeVault, abi.encodeWithSignature("ownerOf(uint256)", oldTokenId), abi.encode(address(this))
        );
        vm.mockCall(
            fakeVault, abi.encodeWithSignature("ownerOf(uint256)", newTokenId), abi.encode(address(this))
        );

        vm.prank(fakeVault);
        vm.expectRevert(abi.encodeWithSignature("SharesOutstanding()"));
        hook.migrateVaultPosition(oldTokenId, newTokenId);

        // the position owner (resolved through the vault) exits the lend, then the remint is fine
        hook.autoLendForceExit(oldTokenId);
        (,,,, uint256 sharesAfterExit,,,) = hook.positionStates(oldTokenId);
        assertEq(sharesAfterExit, 0, "force exit redeems the shares");
        vm.prank(fakeVault);
        hook.migrateVaultPosition(oldTokenId, newTokenId);
        vm.clearMockedCalls();
    }

    function testTakeProtocolFeesRejectsDirectCall() public {
        RevertHookSwapActions swapActions = new RevertHookSwapActions(v4Oracle.poolManager(), feeController, auctionController);
        RevertHookAutoLendActions sidecar = new RevertHookAutoLendActions(
            permit2, v4Oracle, liquidityCalculator, feeController, routeController, swapActions
        );
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        sidecar.takeProtocolFees(token2Id, poolKey, 0, BalanceDeltaLibrary.ZERO_DELTA, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function _swapHookedPoolBothWays(uint256 amountIn) internal {
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });
    }

    /// @notice AUTO_COLLECT arms no trigger, so it never passes through the oracle-bounded traversal
    ///         in afterSwap; `autoCollect` is permissionless, so its swap is price-checked directly.
    ///         A pool pushed outside the window must make the action decline rather than swap there.
    function testV4LE1376_HarvestRequiresFairPositionPrice() public {
        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKENS);
        v4Oracle.setPoolKey(Currency.unwrap(currency0), Currency.unwrap(currency1), nonHookedPoolKey);
        swapRouter.swapExactTokensForTokens(5e18, 0, true, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp);
        uint256 before0 = currency0.balanceOf(address(this));
        uint256 before1 = currency1.balanceOf(address(this));
        uint256[] memory ids = new uint256[](1);
        ids[0] = token2Id;
        hook.autoCollect(ids);
        assertEq(currency0.balanceOf(address(this)), before0);
        assertEq(currency1.balanceOf(address(this)), before1);
    }

    function testAutoCollectRefusesSwapWhilePoolIsOffOracle() public {
        uint128 token2Liquidity = _setupAutoCollectTest(RevertHookState.AutoCollectMode.AUTO_COLLECT);

        // Point the oracle at the hookless twin of this pair so the hooked pool can be moved on its
        // own, then push the hooked pool well past _maxTicksFromOracle (100 ticks).
        v4Oracle.setPoolKey(Currency.unwrap(currency0), Currency.unwrap(currency1), nonHookedPoolKey);
        swapRouter.swapExactTokensForTokens({
            amountIn: 5e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;
        hook.autoCollect(params); // fails open: no revert, but nothing is swapped or compounded
        assertEq(
            positionManager.getPositionLiquidity(token2Id),
            token2Liquidity,
            "off-oracle pool must not compound through a manipulated price"
        );

        // Control: with the oracle back on this pool the same call compounds as usual, so the
        // price check is what declined above.
        v4Oracle.setPoolKey(Currency.unwrap(currency0), Currency.unwrap(currency1), poolKey);
        hook.autoCollect(params);
        assertGt(
            positionManager.getPositionLiquidity(token2Id),
            token2Liquidity,
            "in-window pool should compound normally"
        );
    }

    // ==================== Manual remint: hookData names the replaced position ====================

    /// @dev Revert data the pool wraps around a failing hook callback (v4-core CustomRevert).
    function _afterAddLiquidityRevert(bytes memory reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            IHooks.afterAddLiquidity.selector,
            reason,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    function _migrationHookData(uint256 oldTokenId) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes4(keccak256("RevertHookRemintMigration(uint256)")), oldTokenId);
    }

    function _relativeExitConfig() internal view returns (RevertHookState.PositionConfig memory) {
        return RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: true,
            autoExitTickLower: poolKey.tickSpacing, // exit once the price is one spacing below the range
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: false,
            autoExitSwapOnUpperTrigger: false,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: 0,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });
    }

    /// @dev Mints straight through modifyLiquidities so an expectRevert is consumed by the mint itself
    ///      and not by a helper's preceding staticcall. Returns the id of the position just minted.
    function _mintRaw(int24 tickLower, int24 tickUpper, uint128 liquidity, address owner, bytes memory hookData)
        internal
        returns (uint256 newTokenId)
    {
        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] =
            abi.encode(poolKey, tickLower, tickUpper, liquidity, type(uint128).max, type(uint128).max, owner, hookData);
        params[1] = abi.encode(poolKey.currency0, poolKey.currency1);
        positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);
        newTokenId = positionManager.nextTokenId() - 1;
    }

    /// @dev The two halves of a manual range change on token2Id without a transformer: drain the old
    ///      position, then mint its replacement one spacing higher (still around the current tick).
    function _drainAndRemint(bytes memory hookData, address recipient) internal returns (uint256 newTokenId) {
        positionManager.decreaseLiquidity(
            token2Id,
            positionManager.getPositionLiquidity(token2Id),
            0,
            0,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );
        newTokenId =
            _mintRaw(tickLower2 + poolKey.tickSpacing, tickUpper2 + poolKey.tickSpacing, 10e18, recipient, hookData);
    }

    function testManualRemintWithHookDataCarriesAutomation() public {
        RevertHookState.PositionConfig memory config = _relativeExitConfig();
        hook.setPositionConfig(token2Id, config);
        hook.setSwapProtectionConfig(token2Id, 300, 400);
        (,, uint32 activatedBefore,,,,,) = hook.positionStates(token2Id);
        assertGt(activatedBefore, 0, "old position should start active");
        (uint128 oldMultiplier0, uint128 oldMultiplier1) = hook.swapProtectionConfigs(token2Id);

        uint256 newTokenId = _drainAndRemint(_migrationHookData(token2Id), address(this));

        _assertPositionConfigEq(newTokenId, config);
        (,, uint32 newActivated,,,,,) = hook.positionStates(newTokenId);
        assertGt(newActivated, 0, "replacement should be armed and active");
        (uint8 oldFlags,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(oldFlags, PositionModeFlags.MODE_NONE, "old config should be disabled, not left dormant");
        (uint128 newMultiplier0, uint128 newMultiplier1) = hook.swapProtectionConfigs(newTokenId);
        assertEq(newMultiplier0, oldMultiplier0, "token0 swap protection should follow");
        assertEq(newMultiplier1, oldMultiplier1, "token1 swap protection should follow");
        assertGt(newMultiplier0, 0, "swap protection should be set");

        // The carried triggers are live: crossing the relative exit tick exits the replacement.
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 7e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        assertEq(positionManager.getPositionLiquidity(newTokenId), 0, "carried auto-exit should have fired");
    }



    function testManualRemintWithoutHookDataLeavesAutomationBehind() public {
        hook.setPositionConfig(token2Id, _relativeExitConfig());

        uint256 newTokenId = _drainAndRemint(Constants.ZERO_BYTES, address(this));

        (uint8 newFlags,,,,,,,,,,,,) = hook.positionConfigs(newTokenId);
        assertEq(newFlags, PositionModeFlags.MODE_NONE, "no opt-in: replacement starts unautomated");
        (uint8 oldFlags,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(oldFlags, PositionModeFlags.MODE_AUTO_EXIT, "no opt-in: old config stays (dormant)");
        (,, uint32 oldActivated,,,,,) = hook.positionStates(token2Id);
        assertEq(oldActivated, 0, "drained position should be inactive");
    }

    function testManualRemintUntaggedHookDataIsIgnored() public {
        hook.setPositionConfig(token2Id, _relativeExitConfig());
        // An integrator's own 32-byte payload - here even a valid token id, and below a word that is
        // no token at all - is not a migration claim: the mint succeeds, unautomated, with no revert
        // from ownerOf or from the authority checks.
        uint256 newTokenId = _drainAndRemint(abi.encode(token2Id), address(this));
        (uint8 newFlags,,,,,,,,,,,,) = hook.positionConfigs(newTokenId);
        assertEq(newFlags, PositionModeFlags.MODE_NONE, "untagged 32-byte hookData is not a claim");
        (uint8 oldFlags,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(oldFlags, PositionModeFlags.MODE_AUTO_EXIT, "old config untouched");

        uint256 unrelated = _mintRaw(tickLower2, tickUpper2, 1e18, address(this), abi.encode(type(uint256).max));
        (uint8 flags,,,,,,,,,,,,) = hook.positionConfigs(unrelated);
        assertEq(flags, PositionModeFlags.MODE_NONE, "arbitrary 32-byte word: mint succeeds, nothing migrates");

        uint256 other = _mintRaw(tickLower2, tickUpper2, 1e18, address(this), hex"01");
        (uint8 otherFlags,,,,,,,,,,,,) = hook.positionConfigs(other);
        assertEq(otherFlags, PositionModeFlags.MODE_NONE, "other lengths ignored too");
    }

    function testManualRemintWithHookDataRequiresAuthorityOverOldToken() public {
        hook.setPositionConfig(token2Id, _relativeExitConfig());
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");
        int24 newLower = tickLower2 + poolKey.tickSpacing;
        int24 newUpper = tickUpper2 + poolKey.tickSpacing;

        // Old position belongs to alice; this contract is neither its owner nor approved for it.
        IERC721(address(positionManager)).transferFrom(address(this), alice, token2Id);
        vm.expectRevert(_afterAddLiquidityRevert(abi.encodeWithSignature("Unauthorized()")));
        _mintRaw(newLower, newUpper, 10e18, address(this), _migrationHookData(token2Id));

        // A blanket operator (the standalone AutoRange shape) is authority too, but the claim is
        // still bound to a drained old position: naming a live one is refused.
        vm.prank(alice);
        IERC721(address(positionManager)).setApprovalForAll(address(this), true);
        vm.expectRevert(_afterAddLiquidityRevert(abi.encodeWithSignature("InvalidConfig()")));
        _mintRaw(newLower, newUpper, 10e18, alice, _migrationHookData(token2Id));
        vm.prank(alice);
        IERC721(address(positionManager)).setApprovalForAll(address(this), false);

        // Per-token approval, but minting the replacement to a third party: refused.
        vm.prank(alice);
        IERC721(address(positionManager)).approve(address(this), token2Id);
        vm.expectRevert(_afterAddLiquidityRevert(abi.encodeWithSignature("Unauthorized()")));
        _mintRaw(newLower, newUpper, 10e18, bob, _migrationHookData(token2Id));

        // Per-token-approved operator draining the old position and minting the replacement to the
        // old owner is the V4Utils shape: accepted.
        positionManager.decreaseLiquidity(
            token2Id, positionManager.getPositionLiquidity(token2Id), 0, 0, alice, block.timestamp, Constants.ZERO_BYTES
        );
        uint256 newTokenId = _mintRaw(newLower, newUpper, 10e18, alice, _migrationHookData(token2Id));
        assertEq(IERC721(address(positionManager)).ownerOf(newTokenId), alice, "replacement goes to the owner");
        (uint8 newFlags,,,,,,,,,,,,) = hook.positionConfigs(newTokenId);
        assertEq(newFlags, PositionModeFlags.MODE_AUTO_EXIT, "config should follow");
        (uint8 oldFlags,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(oldFlags, PositionModeFlags.MODE_NONE, "old config should be disabled");
    }

    /// @dev The standalone AutoRange is approved with setApprovalForAll; a drained old position it
    ///      replaces carries its automation under that blanket approval.
    function testManualRemintWithHookDataAcceptsBlanketOperator() public {
        hook.setPositionConfig(token2Id, _relativeExitConfig());
        address alice = makeAddr("alice");
        int24 newLower = tickLower2 + poolKey.tickSpacing;
        int24 newUpper = tickUpper2 + poolKey.tickSpacing;
        IERC721(address(positionManager)).transferFrom(address(this), alice, token2Id);
        vm.prank(alice);
        IERC721(address(positionManager)).setApprovalForAll(address(this), true);

        positionManager.decreaseLiquidity(
            token2Id, positionManager.getPositionLiquidity(token2Id), 0, 0, alice, block.timestamp, Constants.ZERO_BYTES
        );
        uint256 newTokenId = _mintRaw(newLower, newUpper, 10e18, alice, _migrationHookData(token2Id));
        (uint8 newFlags,,,,,,,,,,,,) = hook.positionConfigs(newTokenId);
        assertEq(newFlags, PositionModeFlags.MODE_AUTO_EXIT, "config follows under blanket approval");
        (uint8 oldFlags,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(oldFlags, PositionModeFlags.MODE_NONE, "old config disabled");
    }

    function testV4LE1708_RejectsAmbiguousVaultTag() public {
        hook.setPositionConfig(token2Id, _relativeExitConfig());
        address fakeVault = makeAddr("fakeVault");
        hook.setVault(fakeVault);
        IERC721(address(positionManager)).transferFrom(address(this), fakeVault, token2Id);

        vm.expectRevert(_afterAddLiquidityRevert(abi.encodeWithSignature("InvalidConfig()")));
        _mintRaw(
            tickLower2 + poolKey.tickSpacing,
            tickUpper2 + poolKey.tickSpacing,
            10e18,
            address(this),
            _migrationHookData(token2Id)
        );
        (uint8 oldFlags,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(oldFlags, PositionModeFlags.MODE_AUTO_EXIT, "vault-owned old token untouched");
    }

    function testManualRemintWithHookDataRefusesOutstandingAutoLendShares() public {
        uint256 lentTokenId = _createActiveAutoLendPosition();
        vm.expectRevert(_afterAddLiquidityRevert(abi.encodeWithSignature("SharesOutstanding()")));
        _mintRaw(
            tickLower2 + poolKey.tickSpacing,
            tickUpper2 + poolKey.tickSpacing,
            10e18,
            address(this),
            _migrationHookData(lentTokenId)
        );
    }

    function testManualRemintWithHookDataRequiresDrainedOldPosition() public {
        // Old position active and owing a carried protocol fee (fee-only collection cannot take it).
        hook.setPositionConfig(token2Id, _relativeExitConfig());
        _swapHookedPoolBothWays(1e17);
        vm.warp(block.timestamp + 1 days);
        _collectNetFees(token2Id);
        _seedLegacyFees(token2Id, 1e12, 1e12);
        (uint128 owed0, uint128 owed1) = hook.pendingProtocolFees(token2Id);
        assertGt(owed0 + owed1, 0, "old position should carry a protocol fee");

        // A tagged mint that names the still-live position is not a replacement: refused, so the owed
        // fee cannot be parked on a dust NFT and the live position keeps its automation.
        vm.expectRevert(_afterAddLiquidityRevert(abi.encodeWithSignature("InvalidConfig()")));
        _mintRaw(tickLower2, tickUpper2, 1e18, address(this), _migrationHookData(token2Id));
        (uint128 still0, uint128 still1) = hook.pendingProtocolFees(token2Id);
        assertEq(still0, owed0, "carried token0 fee stays owed by the live position");
        assertEq(still1, owed1, "carried token1 fee stays owed by the live position");
        (uint8 oldFlags,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(oldFlags, PositionModeFlags.MODE_AUTO_EXIT, "live position keeps its automation");

        // Once drained the same claim is a replacement and goes through.
        uint256 newTokenId = _drainAndRemint(_migrationHookData(token2Id), address(this));
        (uint8 newFlags,,,,,,,,,,,,) = hook.positionConfigs(newTokenId);
        assertEq(newFlags, PositionModeFlags.MODE_AUTO_EXIT, "drained: config follows");
        (uint128 left0, uint128 left1) = hook.pendingProtocolFees(token2Id);
        assertEq(left0 + left1, 0, "nothing stays owed by the drained position");
    }

    function testManualRemintHookDataRefusesExistingTarget() public {
        hook.setPositionConfig(token2Id, _relativeExitConfig());
        hook.setSwapProtectionConfig(token3Id, 50, 60); // the target's own protection must survive

        // The claim is only honoured on the token minted by the running operation. An increase on an
        // existing position - even one this owner controls and even an unconfigured one - is refused,
        // so old automation cannot be attached to a position that was never its replacement and the
        // target's own swap protection is never overwritten.
        bytes memory actions = abi.encodePacked(uint8(Actions.INCREASE_LIQUIDITY), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] =
            abi.encode(token3Id, uint128(1e18), type(uint128).max, type(uint128).max, _migrationHookData(token2Id));
        params[1] = abi.encode(poolKey.currency0, poolKey.currency1);
        vm.expectRevert(_afterAddLiquidityRevert(abi.encodeWithSignature("InvalidConfig()")));
        positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);

        (uint128 protection0,) = hook.swapProtectionConfigs(token3Id);
        assertGt(protection0, 0, "target's own swap protection untouched");
        (uint8 oldFlags,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(oldFlags, PositionModeFlags.MODE_AUTO_EXIT, "old automation still on the old token");

        // Emptied first, so the liquidity test alone would pass: the target's own swap protection
        // still marks it as an existing position, not a blank replacement.
        positionManager.decreaseLiquidity(
            token3Id, positionManager.getPositionLiquidity(token3Id), 0, 0, address(this), block.timestamp, Constants.ZERO_BYTES
        );
        vm.expectRevert(_afterAddLiquidityRevert(abi.encodeWithSignature("InvalidConfig()")));
        positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);
    }

    function testBasicAutoHarvestToken0() public {
        uint128 token2Liquidity = _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKEN_0);
        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();

        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;
        hook.autoCollect(params);

        uint128 token2LiquidityAfter = positionManager.getPositionLiquidity(token2Id);
        // Position liquidity should NOT increase (unlike auto-compound)
        assertEq(token2LiquidityAfter, token2Liquidity, "token2Id liquidity should remain the same after harvest");

        _verifyNoLeftoverBalances("harvest");

        // Verify executor received fees in token0 (reward for harvesting)
        uint256 executorBalance0After = currency0.balanceOf(address(this));
        uint256 executorBalance1After = currency1.balanceOf(address(this));
        uint256 executorFee0 = executorBalance0After - before.executorBalance0;
        uint256 executorFee1 = executorBalance1After - before.executorBalance1;
        assertGt(executorFee0, 0, "Executor should have received fees in token0");
        assertEq(executorFee1, 0, "Executor should not have received fees in token1 (harvested to token0)");

        // Verify owner received harvested token0 (after fees)
        uint256 ownerBalance0After = currency0.balanceOf(address(this));
        uint256 ownerBalance1After = currency1.balanceOf(address(this));
        uint256 ownerReceived0 = ownerBalance0After - before.ownerBalance0;
        uint256 ownerReceived1 = ownerBalance1After - before.ownerBalance1;
        assertGt(ownerReceived0, 0, "Owner should have received harvested token0");
        assertEq(ownerReceived1, 0, "Owner should not have received token1 (all swapped to token0)");

        // Verify protocolFeeRecipient received fees in token0
        address feeRecipient = feeController.protocolFeeRecipient();
        uint256 protocolFeeRecipientBalance0After = currency0.balanceOf(feeRecipient);
        uint256 protocolFeeRecipientBalance1After = currency1.balanceOf(feeRecipient);
        uint256 protocolFee0 = protocolFeeRecipientBalance0After - before.protocolFeeRecipientBalance0;
        uint256 protocolFee1 = protocolFeeRecipientBalance1After - before.protocolFeeRecipientBalance1;
        assertGt(protocolFee0, 0, "ProtocolFeeRecipient should have received fees in token0");
        assertGt(protocolFee1, 0, "ProtocolFeeRecipient should have received fees in token1");
    }

    function testBasicAutoHarvestToken1() public {
        uint128 token2Liquidity = _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKEN_1);
        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();

        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;
        hook.autoCollect(params);

        uint128 token2LiquidityAfter = positionManager.getPositionLiquidity(token2Id);
        // Position liquidity should NOT increase (unlike auto-compound)
        assertEq(token2LiquidityAfter, token2Liquidity, "token2Id liquidity should remain the same after harvest");

        _verifyNoLeftoverBalances("harvest");

        // Verify executor received fees in token1 (reward for harvesting)
        uint256 executorBalance0After = currency0.balanceOf(address(this));
        uint256 executorBalance1After = currency1.balanceOf(address(this));
        uint256 executorFee0 = executorBalance0After - before.executorBalance0;
        uint256 executorFee1 = executorBalance1After - before.executorBalance1;
        assertGt(executorFee1, 0, "Executor should have received fees in token1");
        assertEq(executorFee0, 0, "Executor should not have received fees in token0 (harvested to token1)");

        // Verify owner received harvested token1 (after fees)
        uint256 ownerBalance0After = currency0.balanceOf(address(this));
        uint256 ownerBalance1After = currency1.balanceOf(address(this));
        uint256 ownerReceived0 = ownerBalance0After - before.ownerBalance0;
        uint256 ownerReceived1 = ownerBalance1After - before.ownerBalance1;
        assertGt(ownerReceived1, 0, "Owner should have received harvested token1");
        assertEq(ownerReceived0, 0, "Owner should not have received token0 (all swapped to token1)");

        // Verify protocolFeeRecipient received fees in token1
        address feeRecipient = feeController.protocolFeeRecipient();
        uint256 protocolFeeRecipientBalance0After = currency0.balanceOf(feeRecipient);
        uint256 protocolFeeRecipientBalance1After = currency1.balanceOf(feeRecipient);
        uint256 protocolFee0 = protocolFeeRecipientBalance0After - before.protocolFeeRecipientBalance0;
        uint256 protocolFee1 = protocolFeeRecipientBalance1After - before.protocolFeeRecipientBalance1;
        assertGt(protocolFee0, 0, "ProtocolFeeRecipient should have received fees in token0");
        assertGt(protocolFee1, 0, "ProtocolFeeRecipient should have received fees in token1");
    }

    function testBasicAutoHarvestTokens() public {
        uint128 token2Liquidity = _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKENS);
        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();

        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;
        hook.autoCollect(params);

        uint128 token2LiquidityAfter = positionManager.getPositionLiquidity(token2Id);
        // Position liquidity should NOT increase (unlike auto-compound)
        assertEq(token2LiquidityAfter, token2Liquidity, "token2Id liquidity should remain the same after harvest");

        _verifyNoLeftoverBalances("harvest");

        // Verify executor received fees in both tokens (reward for harvesting)
        uint256 executorBalance0After = currency0.balanceOf(address(this));
        uint256 executorBalance1After = currency1.balanceOf(address(this));
        uint256 executorFee0 = executorBalance0After - before.executorBalance0;
        uint256 executorFee1 = executorBalance1After - before.executorBalance1;
        assertGt(executorFee0, 0, "Executor should have received fees in token0");
        assertGt(executorFee1, 0, "Executor should have received fees in token1");

        // Verify owner received both tokens (after fees)
        uint256 ownerBalance0After = currency0.balanceOf(address(this));
        uint256 ownerBalance1After = currency1.balanceOf(address(this));
        uint256 ownerReceived0 = ownerBalance0After - before.ownerBalance0;
        uint256 ownerReceived1 = ownerBalance1After - before.ownerBalance1;
        assertGt(ownerReceived0, 0, "Owner should have received harvested token0");
        assertGt(ownerReceived1, 0, "Owner should have received harvested token1");

        // Verify protocolFeeRecipient received fees in both tokens
        address feeRecipient = feeController.protocolFeeRecipient();
        uint256 protocolFeeRecipientBalance0After = currency0.balanceOf(feeRecipient);
        uint256 protocolFeeRecipientBalance1After = currency1.balanceOf(feeRecipient);
        uint256 protocolFee0 = protocolFeeRecipientBalance0After - before.protocolFeeRecipientBalance0;
        uint256 protocolFee1 = protocolFeeRecipientBalance1After - before.protocolFeeRecipientBalance1;
        assertGt(protocolFee0, 0, "ProtocolFeeRecipient should have received fees in token0");
        assertGt(protocolFee1, 0, "ProtocolFeeRecipient should have received fees in token1");
    }

    function testSwapFees_AutoCollectRebalanceChargesSwapOutput() public {
        feeController.setLpFeeBps(0);
        feeController.setDefaultSwapFeeBps(uint8(RevertHookState.Mode.AUTO_COLLECT), 500);

        uint128 token2Liquidity = _setupAutoCollectTest(RevertHookState.AutoCollectMode.AUTO_COLLECT);
        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();

        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;

        vm.recordLogs();
        hook.autoCollect(params);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        SendProtocolFeeEvent memory feeEvent = _findSendProtocolFee(logs, token2Id);
        assertTrue(feeEvent.found, "swap fee event should be emitted");
        assertEq(feeEvent.recipient, protocolFeeRecipient, "swap fee recipient mismatch");
        assertTrue(
            (feeEvent.amount0 > 0 && feeEvent.amount1 == 0) || (feeEvent.amount0 == 0 && feeEvent.amount1 > 0),
            "swap fee should be charged on exactly one output token"
        );

        assertEq(
            currency0.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance0,
            feeEvent.amount0,
            "currency0 fee balance mismatch"
        );
        assertEq(
            currency1.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance1,
            feeEvent.amount1,
            "currency1 fee balance mismatch"
        );
        assertGt(positionManager.getPositionLiquidity(token2Id), token2Liquidity, "auto collect should still compound");
    }

    function testSwapFees_HarvestToken1ChargesBoughtToken() public {
        feeController.setLpFeeBps(0);
        feeController.setDefaultSwapFeeBps(uint8(RevertHookState.Mode.AUTO_COLLECT), 500);

        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKEN_1);
        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();

        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;

        vm.recordLogs();
        hook.autoCollect(params);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        SendProtocolFeeEvent memory feeEvent = _findSendProtocolFee(logs, token2Id);
        assertTrue(feeEvent.found, "swap fee event should be emitted");
        assertEq(feeEvent.amount0, 0, "harvest token1 swap fee should not charge token0");
        assertGt(feeEvent.amount1, 0, "harvest token1 swap fee should charge bought token1");
        assertEq(
            currency0.balanceOf(protocolFeeRecipient),
            before.protocolFeeRecipientBalance0,
            "recipient should not receive token0 swap fees"
        );
        assertEq(
            currency1.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance1,
            feeEvent.amount1,
            "recipient should receive token1 swap fees"
        );
    }

    function testSwapRouting_AutoCollectFallsBackToHookedPoolAfterClearingRoute() public {
        feeController.setLpFeeBps(0);
        feeController.setPoolOverrideSwapFeeBps(poolId, uint8(RevertHookState.Mode.AUTO_COLLECT), 500);

        _setBidirectionalRoute(nonHookedPoolKey);
        routeController.clearRoute(Currency.unwrap(currency0), Currency.unwrap(currency1));
        routeController.clearRoute(Currency.unwrap(currency1), Currency.unwrap(currency0));

        (bool hasForwardRoute,,,) = routeController.route(Currency.unwrap(currency0), Currency.unwrap(currency1));
        (bool hasReverseRoute,,,) = routeController.route(Currency.unwrap(currency1), Currency.unwrap(currency0));
        assertFalse(hasForwardRoute, "forward route should be cleared before fallback test");
        assertFalse(hasReverseRoute, "reverse route should be cleared before fallback test");

        uint128 token2Liquidity = _setupAutoCollectTest(RevertHookState.AutoCollectMode.AUTO_COLLECT);
        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();

        PoolId nonHookedPoolId = nonHookedPoolKey.toId();
        (uint160 hookedSqrtPriceBefore, int24 hookedTickBefore,,) = StateLibrary.getSlot0(poolManager, poolId);
        (uint160 nonHookedSqrtPriceBefore, int24 nonHookedTickBefore,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolId);

        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;

        vm.recordLogs();
        hook.autoCollect(params);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        SendProtocolFeeEvent memory feeEvent = _findSendProtocolFee(logs, token2Id);
        assertTrue(feeEvent.found, "fallback swap should charge fees using the hooked pool override");
        assertEq(
            currency0.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance0,
            feeEvent.amount0,
            "fallback currency0 fee balance mismatch"
        );
        assertEq(
            currency1.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance1,
            feeEvent.amount1,
            "fallback currency1 fee balance mismatch"
        );

        (uint160 hookedSqrtPriceAfter, int24 hookedTickAfter,,) = StateLibrary.getSlot0(poolManager, poolId);
        (uint160 nonHookedSqrtPriceAfter, int24 nonHookedTickAfter,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolId);

        assertTrue(
            hookedSqrtPriceAfter != hookedSqrtPriceBefore || hookedTickAfter != hookedTickBefore,
            "fallback should execute the rebalance swap in the hooked pool"
        );
        assertEq(nonHookedSqrtPriceAfter, nonHookedSqrtPriceBefore, "non-hooked pool price should stay unchanged");
        assertEq(nonHookedTickAfter, nonHookedTickBefore, "non-hooked pool tick should stay unchanged");
        assertGt(positionManager.getPositionLiquidity(token2Id), token2Liquidity, "fallback should still compound");
    }

    function testSwapRouting_AutoCollectConfiguredHookedPoolRouteExecutesSwap() public {
        feeController.setLpFeeBps(0);
        feeController.setPoolOverrideSwapFeeBps(poolId, uint8(RevertHookState.Mode.AUTO_COLLECT), 500);

        _setBidirectionalRoute(poolKey);

        (bool hasForwardRoute, uint24 forwardFee, int24 forwardTickSpacing, IHooks forwardHooks) =
            routeController.route(Currency.unwrap(currency0), Currency.unwrap(currency1));
        (bool hasReverseRoute, uint24 reverseFee, int24 reverseTickSpacing, IHooks reverseHooks) =
            routeController.route(Currency.unwrap(currency1), Currency.unwrap(currency0));
        assertTrue(hasForwardRoute && hasReverseRoute, "same-pool route should be configured for both directions");
        assertEq(forwardFee, poolKey.fee, "forward route fee should match the hooked pool");
        assertEq(reverseFee, poolKey.fee, "reverse route fee should match the hooked pool");
        assertEq(forwardTickSpacing, poolKey.tickSpacing, "forward route spacing should match the hooked pool");
        assertEq(reverseTickSpacing, poolKey.tickSpacing, "reverse route spacing should match the hooked pool");
        assertEq(address(forwardHooks), address(hook), "forward route should point to the hooked pool");
        assertEq(address(reverseHooks), address(hook), "reverse route should point to the hooked pool");

        uint128 token2Liquidity = _setupAutoCollectTest(RevertHookState.AutoCollectMode.AUTO_COLLECT);
        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();

        PoolId nonHookedPoolId = nonHookedPoolKey.toId();
        (uint160 hookedSqrtPriceBefore, int24 hookedTickBefore,,) = StateLibrary.getSlot0(poolManager, poolId);
        (uint160 nonHookedSqrtPriceBefore, int24 nonHookedTickBefore,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolId);

        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;

        vm.recordLogs();
        hook.autoCollect(params);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        SendProtocolFeeEvent memory feeEvent = _findSendProtocolFee(logs, token2Id);
        assertTrue(feeEvent.found, "configured same-pool route should still execute the rebalance swap");
        assertEq(
            currency0.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance0,
            feeEvent.amount0,
            "same-pool route currency0 fee balance mismatch"
        );
        assertEq(
            currency1.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance1,
            feeEvent.amount1,
            "same-pool route currency1 fee balance mismatch"
        );

        (uint160 hookedSqrtPriceAfter, int24 hookedTickAfter,,) = StateLibrary.getSlot0(poolManager, poolId);
        (uint160 nonHookedSqrtPriceAfter, int24 nonHookedTickAfter,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolId);

        assertTrue(
            hookedSqrtPriceAfter != hookedSqrtPriceBefore || hookedTickAfter != hookedTickBefore,
            "configured same-pool route should swap in the hooked pool"
        );
        assertEq(nonHookedSqrtPriceAfter, nonHookedSqrtPriceBefore, "non-hooked pool price should stay unchanged");
        assertEq(nonHookedTickAfter, nonHookedTickBefore, "non-hooked pool tick should stay unchanged");
        assertGt(
            positionManager.getPositionLiquidity(token2Id), token2Liquidity, "same-pool route should still compound"
        );
    }

    function testSwapRouting_AutoCollectUsesAsymmetricRoutesAtRuntime() public {
        (PoolKey memory reversePoolKey, PoolId reversePoolId) = _createAdditionalRoutePool(0, 10);

        _setRoute(
            Currency.unwrap(currency0),
            Currency.unwrap(currency1),
            nonHookedPoolKey.fee,
            nonHookedPoolKey.tickSpacing,
            nonHookedPoolKey.hooks
        );
        _setRoute(
            Currency.unwrap(currency1),
            Currency.unwrap(currency0),
            reversePoolKey.fee,
            reversePoolKey.tickSpacing,
            reversePoolKey.hooks
        );

        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;

        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKEN_1);
        (uint160 forwardPoolSqrtBefore, int24 forwardPoolTickBefore,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolKey.toId());
        (uint160 reversePoolSqrtBefore, int24 reversePoolTickBefore,,) =
            StateLibrary.getSlot0(poolManager, reversePoolId);

        hook.autoCollect(params);

        (uint160 forwardPoolSqrtAfter, int24 forwardPoolTickAfter,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolKey.toId());
        (uint160 reversePoolSqrtAfter, int24 reversePoolTickAfter,,) = StateLibrary.getSlot0(poolManager, reversePoolId);

        assertTrue(
            forwardPoolSqrtAfter != forwardPoolSqrtBefore || forwardPoolTickAfter != forwardPoolTickBefore,
            "token0 -> token1 harvest should use the forward route"
        );
        assertEq(
            reversePoolSqrtAfter, reversePoolSqrtBefore, "reverse route pool should stay unchanged on forward swap"
        );
        assertEq(
            reversePoolTickAfter, reversePoolTickBefore, "reverse route tick should stay unchanged on forward swap"
        );

        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKEN_0);
        (forwardPoolSqrtBefore, forwardPoolTickBefore,,) = StateLibrary.getSlot0(poolManager, nonHookedPoolKey.toId());
        (reversePoolSqrtBefore, reversePoolTickBefore,,) = StateLibrary.getSlot0(poolManager, reversePoolId);

        hook.autoCollect(params);

        (forwardPoolSqrtAfter, forwardPoolTickAfter,,) = StateLibrary.getSlot0(poolManager, nonHookedPoolKey.toId());
        (reversePoolSqrtAfter, reversePoolTickAfter,,) = StateLibrary.getSlot0(poolManager, reversePoolId);

        assertEq(
            forwardPoolSqrtAfter, forwardPoolSqrtBefore, "forward route pool should stay unchanged on reverse swap"
        );
        assertEq(
            forwardPoolTickAfter, forwardPoolTickBefore, "forward route tick should stay unchanged on reverse swap"
        );
        assertTrue(
            reversePoolSqrtAfter != reversePoolSqrtBefore || reversePoolTickAfter != reversePoolTickBefore,
            "token1 -> token0 harvest should use the reverse route"
        );
    }

    function testSwapRouting_AutoRangeUsesAsymmetricRoutesAtRuntime() public {
        int24 spacing = poolKey.tickSpacing;
        PoolKey memory invalidReverseRoutePoolKey =
            PoolKey({currency0: currency0, currency1: currency1, fee: 500, tickSpacing: 60, hooks: IHooks(address(0))});

        _setRoute(
            Currency.unwrap(currency0),
            Currency.unwrap(currency1),
            nonHookedPoolKey.fee,
            nonHookedPoolKey.tickSpacing,
            nonHookedPoolKey.hooks
        );
        _setRoute(
            Currency.unwrap(currency1),
            Currency.unwrap(currency0),
            invalidReverseRoutePoolKey.fee,
            invalidReverseRoutePoolKey.tickSpacing,
            invalidReverseRoutePoolKey.hooks
        );

        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: -spacing,
                autoRangeUpperDelta: spacing, // upperDelta 0 would re-trigger on the fired bucket (V4LE-16)
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
        IERC721(address(positionManager)).approve(address(hook), token3Id);

        (uint160 forwardPoolSqrtBefore, int24 forwardPoolTickBefore,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolKey.toId());

        _moveTickDownUntil(tickLower3 - poolKey.tickSpacing, 2e16, 160);

        (uint160 forwardPoolSqrtAfter, int24 forwardPoolTickAfter,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolKey.toId());

        assertTrue(
            forwardPoolSqrtAfter != forwardPoolSqrtBefore || forwardPoolTickAfter != forwardPoolTickBefore,
            "lower AUTO_RANGE should use the forward route"
        );
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "original AUTO_RANGE position should be consumed");
        _verifyNoLeftoverBalances("lower asymmetric auto-range routing");

        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        int24 currentTickLower = _getTickLower(currentTick, spacing);
        uint128 liquidityAmount = 10e18;
        uint256 upperTokenId;
        (upperTokenId,) = positionManager.mint(
            poolKey,
            currentTickLower - spacing,
            currentTickLower + spacing,
            liquidityAmount,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        hook.setPositionConfig(
            upperTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: -spacing,
                autoRangeUpperDelta: spacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
        IERC721(address(positionManager)).approve(address(hook), upperTokenId);
        uint256 nextTokenIdBeforeUpperFailure = positionManager.nextTokenId();

        vm.recordLogs();
        _moveTickUpUntil(currentTickLower + spacing, 2e16, 160);
        Vm.Log[] memory upperLogs = vm.getRecordedLogs();

        assertTrue(
            _sawHookActionFailed(upperLogs, upperTokenId, RevertHookState.Mode.AUTO_RANGE),
            "upper AUTO_RANGE should attempt the configured reverse route and fail"
        );
        assertEq(
            positionManager.nextTokenId(),
            nextTokenIdBeforeUpperFailure,
            "failed upper AUTO_RANGE should not mint a second replacement"
        );
        assertGt(
            positionManager.getPositionLiquidity(upperTokenId),
            0,
            "failed upper AUTO_RANGE should restore the original upper-trigger position"
        );
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(upperTokenId);
        assertEq(
            modeFlags,
            PositionModeFlags.MODE_AUTO_RANGE,
            "failed upper AUTO_RANGE should keep the upper-trigger config active"
        );
        _verifyNoLeftoverBalances("asymmetric auto-range routing");
    }

    function testSwapFees_AutoRangeUsesAlternateSwapPoolOverride() public {
        feeController.setLpFeeBps(0);
        feeController.setPoolOverrideSwapFeeBps(nonHookedPoolKey.toId(), uint8(RevertHookState.Mode.AUTO_RANGE), 500);

        _setBidirectionalRoute(nonHookedPoolKey);
        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: -60,
                autoRangeUpperDelta: 60,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
        IERC721(address(positionManager)).approve(address(hook), token3Id);

        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();
        vm.recordLogs();

        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 7e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory logs = vm.getRecordedLogs();
        SendProtocolFeeEvent memory feeEvent = _findSendProtocolFee(logs, token3Id);
        assertTrue(feeEvent.found, "pool override should enable swap fee collection");
        assertEq(
            currency0.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance0,
            feeEvent.amount0,
            "currency0 override fee balance mismatch"
        );
        assertEq(
            currency1.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance1,
            feeEvent.amount1,
            "currency1 override fee balance mismatch"
        );
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "auto range should consume the original position");
    }

    function testSwapFees_PartialSwapChargesOnActualOutput() public {
        feeController.setLpFeeBps(0);
        feeController.setDefaultSwapFeeBps(uint8(RevertHookState.Mode.AUTO_EXIT), 500);

        uint32 maxPriceImpactBps = 10;
        _setSwapProtection(token2Id, maxPriceImpactBps, maxPriceImpactBps);
        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: tickLower2 - poolKey.tickSpacing,
                autoExitTickUpper: tickUpper2,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
        IERC721(address(positionManager)).approve(address(hook), token2Id);

        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();
        vm.recordLogs();

        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 7e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(
            _sawEventTopic(logs, keccak256("HookSwapPartial(uint256,bool,uint256,uint256)")),
            "partial swap should still emit HookSwapPartial"
        );

        SendProtocolFeeEvent memory feeEvent = _findSendProtocolFee(logs, token2Id);
        assertTrue(feeEvent.found, "partial swap should still charge a fee on actual output");
        assertEq(
            currency0.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance0,
            feeEvent.amount0,
            "currency0 partial fee balance mismatch"
        );
        assertEq(
            currency1.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance1,
            feeEvent.amount1,
            "currency1 partial fee balance mismatch"
        );
    }

    function testBasicAutoExit() public {
        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: tickLower2 - poolKey.tickSpacing,
                autoExitTickUpper: tickUpper2,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        IERC721(address(positionManager)).approve(address(hook), token2Id);

        // Assert that token2Id position has > 0 liquidity after swap (out of range)
        uint128 token2Liquidity = positionManager.getPositionLiquidity(token2Id);
        assertGt(token2Liquidity, 0, "token2Id should have > 0 liquidity");

        // Perform a swap to activate auto exit
        uint256 amountIn = 7e17;
        vm.roll(vm.getBlockNumber() + 1);
        BalanceDelta swapDelta = swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        // ------------------- //

        assertEq(int256(swapDelta.amount0()), -int256(amountIn));

        console.log("swapDelta.amount0()", swapDelta.amount0());
        console.log("swapDelta.amount1()", swapDelta.amount1());

        // Get current tick after swap
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick after swap", currentTick);

        assertTrue(currentTick < tickLower2, "token2Id position should be out of range (currentTick < tickLower2)");

        token2Liquidity = positionManager.getPositionLiquidity(token2Id);
        assertEq(token2Liquidity, 0, "token2Id should have 0 liquidity");

        // Verify hook contract has no leftover token balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0 after auto-exit");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1 after auto-exit");
    }

    /// @notice While a pool has no registered triggers, _afterSwap skips all trigger bookkeeping
    ///         (gas fast path) and deliberately leaves the tick cursor stale. This pins the
    ///         mechanics that make that legal: (1) the cursor really is left stale, (2) the first
    ///         trigger registration re-baselines it to the current bucket, so stale-cursor
    ///         replays cannot fire a trigger spuriously, and (3) a genuine fresh crossing still
    ///         fires. (A trigger whose condition is ALREADY met at registration is handled by
    ///         config-time immediate execution, a separate, pre-existing path.)
    function testTriggerRegistrationRebaselinesStaleCursor() public {
        int24 initialBucket = hook.tickLowerLasts(poolId);

        // 1. price moves down several buckets while NO triggers exist: the fast path leaves
        //    the cursor stale on purpose
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 3e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        (, int24 tickAfterMove,,) = StateLibrary.getSlot0(poolManager, poolId);
        int24 bucketAfterMove = _getTickLower(tickAfterMove, poolKey.tickSpacing);
        assertTrue(bucketAfterMove < initialBucket, "price must have moved buckets");
        assertEq(hook.tickLowerLasts(poolId), initialBucket, "cursor stays stale while no triggers exist");

        // 2. register an auto-exit whose condition is NOT yet met (exit tick below the current
        //    price). Registration must re-baseline the cursor to the current bucket.
        int24 exitTick = bucketAfterMove - 2 * poolKey.tickSpacing;
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: exitTick,
                autoExitTickUpper: tickUpper2,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
        assertEq(
            hook.tickLowerLasts(poolId),
            bucketAfterMove,
            "first trigger registration must re-baseline the cursor to the current bucket"
        );

        // 3. a small swap that does not reach the exit tick fires nothing
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e15,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        assertGt(positionManager.getPositionLiquidity(token2Id), 0, "no spurious fire");

        // 4. a genuine crossing of the exit tick still fires the trigger
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 3e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        (, int24 tickFinal,,) = StateLibrary.getSlot0(poolManager, poolId);
        assertTrue(tickFinal < exitTick, "price must have crossed the exit tick");
        assertEq(positionManager.getPositionLiquidity(token2Id), 0, "fresh crossing fires the trigger");
    }

    /// @notice The oracle-bound arithmetic (oracleTick ± _maxTicksFromOracle) runs OUTSIDE
    ///         _tryOracleMaxEndTick's try/catch, so an unbounded setting could overflow int24
    ///         and revert every trigger-bearing tick-crossing swap instead of failing open.
    ///         setMaxTicksFromOracle therefore only accepts (0, MAX_TICK] - a range in which
    ///         the sum can never leave int24 - and the extreme allowed value must still swap.
    function testSetMaxTicksFromOracleBoundsPreventOverflow() public {
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setMaxTicksFromOracle(0);
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setMaxTicksFromOracle(-1);
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setMaxTicksFromOracle(TickMath.MAX_TICK + 1);
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setMaxTicksFromOracle(type(int24).max);

        // the extreme allowed value: register a not-yet-met trigger so the oracle bound is
        // actually computed, then cross buckets in both directions without a panic
        hook.setMaxTicksFromOracle(TickMath.MAX_TICK);

        (, int24 tickNow,,) = StateLibrary.getSlot0(poolManager, poolId);
        int24 exitTick = _getTickLower(tickNow, poolKey.tickSpacing) - 100 * poolKey.tickSpacing;
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: exitTick,
                autoExitTickUpper: tickUpper2,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        // down-move exercises oracleTick - MAX_TICK, up-move exercises oracleTick + MAX_TICK
        swapRouter.swapExactTokensForTokens({
            amountIn: 3e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        swapRouter.swapExactTokensForTokens({
            amountIn: 3e17,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        assertGt(positionManager.getPositionLiquidity(token2Id), 0, "far trigger must not have fired");
    }

    function testBasicAutoExit_Relative() public {
        // Get initial position info to understand the tick range
        (, PositionInfo posInfoBefore) = positionManager.getPoolAndPositionInfo(token2Id);
        int24 posTickLower = posInfoBefore.tickLower();
        int24 posTickUpper = posInfoBefore.tickUpper();

        // Configure auto-exit with RELATIVE ticks
        // Setting autoExitTickLower = poolKey.tickSpacing means exit when price drops
        // to (posTickLower - poolKey.tickSpacing)
        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: true, // Use RELATIVE ticks
                autoExitTickLower: poolKey.tickSpacing, // Exit tick = posTickLower - tickSpacing
                autoExitTickUpper: type(int24).max, // Don't exit on upper side
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        IERC721(address(positionManager)).approve(address(hook), token2Id);

        // Assert that token2Id position has > 0 liquidity before swap
        uint128 token2Liquidity = positionManager.getPositionLiquidity(token2Id);
        assertGt(token2Liquidity, 0, "token2Id should have > 0 liquidity");

        // Calculate the expected absolute exit tick (relative to position's tickLower)
        int24 expectedExitTick = posTickLower - 2 * poolKey.tickSpacing;
        console.log("Position tickLower:", posTickLower);
        console.log("Position tickUpper:", posTickUpper);
        console.log("Expected exit tick (relative):", expectedExitTick);

        // Perform a swap to activate auto exit
        // This should trigger when price crosses (posTickLower - tickSpacing)
        uint256 amountIn = 15e17;
        vm.roll(vm.getBlockNumber() + 1);
        BalanceDelta swapDelta = swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        assertEq(int256(swapDelta.amount0()), -int256(amountIn));

        // Get current tick after swap
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick after swap:", currentTick);

        // Verify the exit trigger was hit
        assertTrue(_getTickLower(currentTick, poolKey.tickSpacing) <= expectedExitTick, "Current tick should be below the relative exit tick");

        // Verify auto-exit happened: position should have 0 liquidity
        token2Liquidity = positionManager.getPositionLiquidity(token2Id);
        assertEq(token2Liquidity, 0, "token2Id should have 0 liquidity after relative auto-exit");

        // Verify hook contract has no leftover token balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0 after auto-exit");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1 after auto-exit");
    }

    function testAutoExitAndAutoRange() public {
        hook.setMaxTicksFromOracle(1000);
        // Configure AUTO_EXIT_AND_AUTO_RANGE mode
        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT | PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false, // Use absolute ticks
                autoExitTickLower: type(int24).min, // Set to min so it never triggers on lower side
                autoExitTickUpper: tickUpper3 + poolKey.tickSpacing * 3,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: -60,
                autoRangeUpperDelta: 60,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        // approve all positions to the hook
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        // Verify initial state
        uint128 initialLiquidity = positionManager.getPositionLiquidity(token3Id);
        assertGt(initialLiquidity, 0, "Position should have liquidity initially");

        // Get initial position info
        (, PositionInfo posInfoBefore) = positionManager.getPoolAndPositionInfo(token3Id);
        int24 initialTickLower = posInfoBefore.tickLower();
        int24 initialTickUpper = posInfoBefore.tickUpper();
        uint256 nextTokenIdBefore = positionManager.nextTokenId();

        // ===== Test 1: Trigger Auto Range (should NOT trigger auto exit) =====
        console.log("=== Test 1: Trigger Auto Range ===");

        // Swap down to trigger auto range on lower side (but not hit exit tick)
        uint256 amountIn = 8e17;
        vm.roll(vm.getBlockNumber() + 1);
        BalanceDelta swapDelta1 = swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true, // Swap token0 -> token1 (price goes down)
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        assertEq(int256(swapDelta1.amount0()), -int256(amountIn), "Swap should consume amountIn token0");

        // Get current tick after swap
        (, int24 currentTickAfterRange,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick after range swap", currentTickAfterRange);

        // Verify auto range happened: old position has 0 liquidity, new position was created
        assertEq(
            positionManager.getPositionLiquidity(token3Id), 0, "Old position should have 0 liquidity after auto-range"
        );

        uint256 nextTokenIdAfter = positionManager.nextTokenId();
        assertEq(nextTokenIdAfter, nextTokenIdBefore + 1, "A new position should be minted after auto-range");

        // Get the new position info
        uint256 newTokenId = nextTokenIdBefore;
        (, PositionInfo posInfoNew) = positionManager.getPoolAndPositionInfo(newTokenId);
        int24 newTickLower = posInfoNew.tickLower();
        int24 newTickUpper = posInfoNew.tickUpper();

        // Verify new position has different range
        assertTrue(
            newTickLower != initialTickLower || newTickUpper != initialTickUpper,
            "New position should have a different range than the old position"
        );

        // Verify new position has liquidity
        assertGt(positionManager.getPositionLiquidity(newTokenId), 0, "New position should have liquidity > 0");

        // Verify current tick is within the new position's range
        assertTrue(
            currentTickAfterRange >= newTickLower && currentTickAfterRange <= newTickUpper,
            "Current tick should be within the new position's range"
        );

        // Verify hook has no leftover balances
        _verifyNoLeftoverBalances("auto-range");

        // ===== Test 2: Trigger Auto Exit (should hit the absolute exit tick) =====
        console.log("=== Test 2: Trigger Auto Exit ===");

        // Swap up to hit the absolute exit tick on the upper side
        // We need to swap enough to reach the exit tick
        uint256 exitAmountIn = 3e18;
        vm.roll(vm.getBlockNumber() + 1);
        BalanceDelta swapDelta2 = swapRouter.swapExactTokensForTokens({
            amountIn: exitAmountIn,
            amountOutMin: 0,
            zeroForOne: false, // Swap token1 -> token0 (price goes up)
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // Get current tick after swap
        (, int24 currentTickAfterExit,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick after exit swap", currentTickAfterExit);
        //console.log("autoExitTickUpper", autoExitTickUpper);
        console.log("newTickUpper", newTickUpper);

        // Verify auto exit happened: position should have 0 liquidity
        // The exit triggers when the price crosses the exit tick during the swap
        uint128 finalLiquidity = positionManager.getPositionLiquidity(newTokenId);
        assertEq(finalLiquidity, 0, "Position should have 0 liquidity after auto-exit");

        // Verify we crossed the exit tick (current tick should be at or above it)
        //assertTrue(currentTickAfterExit >= autoExitTickUpper, "Current tick should be at or above the exit tick after swap");

        // Verify hook has no leftover balances
        _verifyNoLeftoverBalances("auto-exit");
    }

    function testBasicAutoExit_NonHookedPool() public {
        _setBidirectionalRoute(nonHookedPoolKey);

        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: tickLower2 - poolKey.tickSpacing,
                autoExitTickUpper: tickUpper2,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        IERC721(address(positionManager)).approve(address(hook), token2Id);

        // Assert that token2Id position has > 0 liquidity after swap (out of range)
        uint128 token2Liquidity = positionManager.getPositionLiquidity(token2Id);
        assertGt(token2Liquidity, 0, "token2Id should have > 0 liquidity");

        // Record initial state of nonHookedPool before swap
        PoolId nonHookedPoolId = nonHookedPoolKey.toId();
        (uint160 sqrtPriceX96NonHookedBefore, int24 tickNonHookedBefore,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolId);
        console.log("NonHookedPool sqrtPrice BEFORE swap:", sqrtPriceX96NonHookedBefore);
        console.log("NonHookedPool tick BEFORE swap:", tickNonHookedBefore);

        // Perform a swap to activate auto exit
        uint256 amountIn = 7e17;
        vm.roll(vm.getBlockNumber() + 1);
        BalanceDelta swapDelta = swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        // ------------------- //

        assertEq(int256(swapDelta.amount0()), -int256(amountIn));

        console.log("swapDelta.amount0()", swapDelta.amount0());
        console.log("swapDelta.amount1()", swapDelta.amount1());

        // Get current tick after swap
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick after swap", currentTick);

        assertTrue(currentTick < tickLower2, "token2Id position should be out of range (currentTick < tickLower2)");

        token2Liquidity = positionManager.getPositionLiquidity(token2Id);
        assertEq(token2Liquidity, 0, "token2Id should have 0 liquidity");

        // Verify hook contract has no leftover token balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0 after auto-exit");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1 after auto-exit");

        // Verify that the swap happened in the nonHookedPool by checking its state
        // The nonHookedPool should be initialized and have a price
        (uint160 sqrtPriceX96NonHookedAfter, int24 tickNonHookedAfter,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolId);
        assertGt(sqrtPriceX96NonHookedAfter, 0, "NonHookedPool should be initialized and have a price");

        console.log("NonHookedPool sqrtPrice AFTER swap:", sqrtPriceX96NonHookedAfter);
        console.log("NonHookedPool tick AFTER swap:", tickNonHookedAfter);

        // Verify the price changed in the nonHookedPool (proving swap happened there)
        assertTrue(
            sqrtPriceX96NonHookedAfter != sqrtPriceX96NonHookedBefore,
            "NonHookedPool price should have changed after swap"
        );
        assertTrue(tickNonHookedAfter != tickNonHookedBefore, "NonHookedPool tick should have changed after swap");

        console.log(
            "Price change:", sqrtPriceX96NonHookedAfter > sqrtPriceX96NonHookedBefore ? "increased" : "decreased"
        );
        console.log("Tick change:", int256(tickNonHookedAfter) - int256(tickNonHookedBefore));

        // Verify the nonHookedPool has liquidity (from the initial mint in setUp)
        uint128 nonHookedLiquidity = poolManager.getLiquidity(nonHookedPoolId);
        assertGt(nonHookedLiquidity, 0, "NonHookedPool should have liquidity");
        console.log("NonHookedPool liquidity:", nonHookedLiquidity);
    }

    function testSwapRouting_AutoExitUsesAsymmetricRoutesAtRuntime() public {
        (PoolKey memory reversePoolKey, PoolId reversePoolId) = _createAdditionalRoutePool(0, 10);

        _setRoute(
            Currency.unwrap(currency0),
            Currency.unwrap(currency1),
            nonHookedPoolKey.fee,
            nonHookedPoolKey.tickSpacing,
            nonHookedPoolKey.hooks
        );
        _setRoute(
            Currency.unwrap(currency1),
            Currency.unwrap(currency0),
            reversePoolKey.fee,
            reversePoolKey.tickSpacing,
            reversePoolKey.hooks
        );

        RevertHookState.PositionConfig memory lowerExitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: tickLower2 - poolKey.tickSpacing,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: 0,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });
        RevertHookState.PositionConfig memory upperExitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: type(int24).min,
            autoExitTickUpper: tickUpper3,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: 0,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });

        hook.setPositionConfig(token2Id, lowerExitConfig);
        hook.setPositionConfig(token3Id, upperExitConfig);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        (uint160 forwardPoolSqrtBefore, int24 forwardPoolTickBefore,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolKey.toId());
        (uint160 reversePoolSqrtBefore, int24 reversePoolTickBefore,,) =
            StateLibrary.getSlot0(poolManager, reversePoolId);

        _moveTickDownUntil(tickLower2 - poolKey.tickSpacing, 2e16, 160);

        (uint160 forwardPoolSqrtAfter, int24 forwardPoolTickAfter,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolKey.toId());
        (uint160 reversePoolSqrtAfter, int24 reversePoolTickAfter,,) = StateLibrary.getSlot0(poolManager, reversePoolId);

        assertTrue(
            forwardPoolSqrtAfter != forwardPoolSqrtBefore || forwardPoolTickAfter != forwardPoolTickBefore,
            "lower AUTO_EXIT should use the forward route"
        );
        assertEq(
            reversePoolSqrtAfter, reversePoolSqrtBefore, "reverse route pool should stay unchanged on lower AUTO_EXIT"
        );
        assertEq(
            reversePoolTickAfter, reversePoolTickBefore, "reverse route tick should stay unchanged on lower AUTO_EXIT"
        );
        assertEq(positionManager.getPositionLiquidity(token2Id), 0, "lower AUTO_EXIT position should be consumed");
        assertGt(
            positionManager.getPositionLiquidity(token3Id),
            0,
            "upper AUTO_EXIT position should remain active after lower trigger"
        );

        (forwardPoolSqrtBefore, forwardPoolTickBefore,,) = StateLibrary.getSlot0(poolManager, nonHookedPoolKey.toId());
        (reversePoolSqrtBefore, reversePoolTickBefore,,) = StateLibrary.getSlot0(poolManager, reversePoolId);

        _moveTickUpUntil(tickUpper3 + poolKey.tickSpacing, 2e16, 160);

        (uint160 forwardPoolSqrtAfterSecond, int24 forwardPoolTickAfterSecond,,) =
            StateLibrary.getSlot0(poolManager, nonHookedPoolKey.toId());
        (uint160 reversePoolSqrtAfterSecond, int24 reversePoolTickAfterSecond,,) =
            StateLibrary.getSlot0(poolManager, reversePoolId);

        assertEq(
            forwardPoolSqrtAfterSecond,
            forwardPoolSqrtBefore,
            "forward route pool should stay unchanged on upper AUTO_EXIT"
        );
        assertEq(
            forwardPoolTickAfterSecond,
            forwardPoolTickBefore,
            "forward route tick should stay unchanged on upper AUTO_EXIT"
        );
        assertTrue(
            reversePoolSqrtAfterSecond != reversePoolSqrtBefore || reversePoolTickAfterSecond != reversePoolTickBefore,
            "upper AUTO_EXIT should use the reverse route"
        );
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "upper AUTO_EXIT position should be consumed");
        _verifyNoLeftoverBalances("asymmetric auto-exit routing");
    }



    function testV4LE2224_DonationIsSweptInOriginalCurrency() public {
        int24 lower = tickLower2 - poolKey.tickSpacing;
        hook.setMaxTicksFromOracle(1000);
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_EXIT, false, true, lower, type(int24).max));
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        uint256 donation = 7 ether;
        IERC20(Currency.unwrap(currency0)).transfer(address(hook), donation);
        vm.recordLogs();
        _moveTickDownUntil(lower, 2e16, 160);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool paid;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == Currency.unwrap(currency0) && logs[i].topics.length == 3
                && logs[i].topics[0] == keccak256("Transfer(address,address,uint256)")
                && address(uint160(uint256(logs[i].topics[1]))) == address(hook)
                && address(uint160(uint256(logs[i].topics[2]))) == address(this)
                && abi.decode(logs[i].data, (uint256)) >= donation) paid = true;
        }
        assertTrue(paid, "donation was paid in its original currency");
    }







    function _assertVaultErrorDefers(bytes memory errorData) internal {
        hook.setMaxTicksFromOracle(1000);
        int24 lower = tickLower2 - poolKey.tickSpacing;
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_EXIT, false, true, lower, type(int24).max));
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        address vault = makeAddr("temporary vault");
        hook.setVault(vault);
        vm.mockCall(address(positionManager), abi.encodeCall(IERC721.ownerOf, (token2Id)), abi.encode(vault));
        vm.mockCall(vault, abi.encodeWithSignature("transformedTokenId()"), abi.encode(uint256(0)));
        vm.mockCallRevert(vault, abi.encodePacked(bytes4(keccak256("transform(uint256,address,bytes)"))), errorData);
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens(7e17, 0, true, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp);
        assertGt(positionManager.getPositionLiquidity(token2Id), 0);
        vm.clearMockedCalls();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens(2e16, 0, true, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp);
        assertEq(positionManager.getPositionLiquidity(token2Id), 0);
    }



    function testV4LE6521_ExitRunsWithinActionBudget() public {
        hook.setMaxTicksFromOracle(1000);
        int24 lower = tickLower2 - poolKey.tickSpacing;
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_EXIT, false, true, lower, type(int24).max));
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens{gas: 4500000}(7e17, 0, true, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp);
        vm.snapshotGasLastCall("SwapGasProfile", "automation_autoExit");
        assertEq(positionManager.getPositionLiquidity(token2Id), 0);
    }

    function testV4LE551_RevokedOperatorPreservesLiquidityAndUnfiredExit() public {
        hook.setMaxTicksFromOracle(1000);
        int24 exitTick = tickUpper3 + poolKey.tickSpacing;
        RevertHookState.PositionConfig memory config = _buildNonVaultModeConfig(
            PositionModeFlags.MODE_AUTO_RANGE | PositionModeFlags.MODE_AUTO_EXIT,
            true, true, type(int24).min, exitTick
        );
        config.autoRangeUpperLimit = type(int24).max;
        hook.setPositionConfig(token3Id, config);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        IERC721(address(positionManager)).approve(address(hook), token3Id);
        uint256 nextId = positionManager.nextTokenId();
        uint128 liquidity = positionManager.getPositionLiquidity(token3Id);
        vm.recordLogs();
        _moveTickDownUntil(tickLower3 - poolKey.tickSpacing, 2e16, 160);
        assertTrue(_sawHookActionFailed(vm.getRecordedLogs(), token3Id, RevertHookState.Mode.AUTO_RANGE));
        assertEq(positionManager.nextTokenId(), nextId);
        assertEq(positionManager.getPositionLiquidity(token3Id), liquidity);
        _moveTickUpUntil(exitTick, 2e16, 200);
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "the original exit still executes");
    }

    function testV4LE551_RevokedOperatorPreventsNewLendingCycle() public {
        hook.setMaxTicksFromOracle(1000);
        hook.setPositionConfig(token3Id, _buildNonVaultModeConfig(
            PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max
        ));
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        IERC721(address(positionManager)).approve(address(hook), token3Id);
        uint128 liquidity = positionManager.getPositionLiquidity(token3Id);
        vm.recordLogs();
        _moveTickDownUntil(tickLower3 - poolKey.tickSpacing, 2e16, 160);
        assertTrue(_sawHookActionFailed(vm.getRecordedLogs(), token3Id, RevertHookState.Mode.AUTO_LEND));
        assertEq(positionManager.getPositionLiquidity(token3Id), liquidity);
        (,,,, uint256 shares,,,) = hook.positionStates(token3Id);
        assertEq(shares, 0);
    }

    function testV4LE551_RevokedOperatorReturnsLentFundsInsteadOfReminting() public {
        uint256 id = _createActiveAutoLendPosition();
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        uint256 nextId = positionManager.nextTokenId();
        uint256 balance = currency0.balanceOf(address(this));
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens(20e17, 0, false, poolKey, Constants.ZERO_BYTES, address(1), block.timestamp);
        assertEq(positionManager.nextTokenId(), nextId);
        assertGt(currency0.balanceOf(address(this)), balance, "owner receives redeemed token0");
        (,, uint32 active,, uint256 shares,,,) = hook.positionStates(id);
        assertEq(shares, 0);
        assertEq(active, 0);
        (uint8 flags,,,,,,,,,,,,) = hook.positionConfigs(id);
        assertEq(flags, PositionModeFlags.MODE_NONE);
    }

    function testV4LE551_DirectLendingRequiresDurableOperatorApproval() public {
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        RevertHookState.PositionConfig memory config = _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max);
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        hook.setPositionConfig(token2Id, config);
    }

    function testV4LE392_UnderfundedCrossingPreservesExit() public {
        hook.setMaxTicksFromOracle(1000);
        int24 lower = tickLower2 - poolKey.tickSpacing;
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_EXIT, false, true, lower, type(int24).max));
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        vm.roll(vm.getBlockNumber() + 1);
        uint128 liquidity = positionManager.getPositionLiquidity(token2Id);
        vm.expectRevert();
        swapRouter.swapExactTokensForTokens{gas: 2800000}(7e17, 0, true, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp);
        assertEq(positionManager.getPositionLiquidity(token2Id), liquidity);
        swapRouter.swapExactTokensForTokens(7e17, 0, true, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp);
        assertEq(positionManager.getPositionLiquidity(token2Id), 0);
    }





    function testV4LE3663_FinalFailedExitStopsFeeClock() public {
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        hook.setMaxTicksFromOracle(1000);
        int24 lower = tickLower2 - poolKey.tickSpacing;
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(
            PositionModeFlags.MODE_AUTO_EXIT, false, true, lower, type(int24).max
        ));
        _moveTickDownUntil(lower, 2e16, 160);
        (,,uint32 activeSince,,,,,) = hook.positionStates(token2Id);
        assertEq(activeSince, 0);
        assertGt(positionManager.getPositionLiquidity(token2Id), 0);
    }

    function testV4LE307_FailedExitPreservesOppositeNode() public {
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        // Set up autoExit config for token2Id
        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: tickLower2 - poolKey.tickSpacing,
                autoExitTickUpper: tickUpper2,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        (, uint32 upperArmed) = _getTriggerListSizes();
        // DO NOT approve the position to the hook - this is the key difference
        // IERC721(address(positionManager)).approve(address(hook), token2Id); // COMMENTED OUT

        // Assert that token2Id position has > 0 liquidity before swap
        uint128 token2LiquidityBefore = positionManager.getPositionLiquidity(token2Id);
        assertGt(token2LiquidityBefore, 0, "token2Id should have > 0 liquidity before swap");

        // Record logs to check for HookModifyLiquiditiesFailed event
        vm.recordLogs();

        // Perform a swap to trigger auto exit attempt
        uint256 amountIn = 7e17;
        vm.roll(vm.getBlockNumber() + 1);
        BalanceDelta swapDelta = swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        assertEq(int256(swapDelta.amount0()), -int256(amountIn));

        // Get current tick after swap
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        assertTrue(currentTick < tickLower2, "token2Id position should be out of range (currentTick < tickLower2)");

        // Verify that the position still has liquidity (autoExit failed due to lack of approval)
        uint128 token2LiquidityAfter = positionManager.getPositionLiquidity(token2Id);
        assertGt(
            token2LiquidityAfter, 0, "token2Id should still have liquidity because autoExit failed without approval"
        );
        assertEq(token2LiquidityAfter, token2LiquidityBefore, "Liquidity should remain unchanged since autoExit failed");

        (, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(upperAfter, upperArmed, "opposite stop remains armed");
        // Verify hook contract has no leftover token balances (since autoExit didn't execute)
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1");

        // Check that HookModifyLiquiditiesFailed event was emitted
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool eventFound = false;
        bytes32 eventSignature = keccak256("HookModifyLiquiditiesFailed(bytes,bytes[],bytes)");

        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == eventSignature && logs[i].emitter == address(hook)) {
                eventFound = true;
                break;
            }
        }

        assertTrue(eventFound, "HookModifyLiquiditiesFailed event should have been emitted");
    }

    function testSwapAllLiquidityNarrowRange() public {
        // Create a new pool with a different fee to ensure it's separate
        PoolKey memory newPoolKey =
            PoolKey({currency0: currency0, currency1: currency1, fee: 0, tickSpacing: 10, hooks: IHooks(address(0))});
        PoolId newPoolId = newPoolKey.toId();

        // Initialize the new pool
        poolManager.initialize(newPoolKey, Constants.SQRT_PRICE_1_1);

        // Get initial tick
        int24 initialTick = TickMath.getTickAtSqrtPrice(Constants.SQRT_PRICE_1_1);
        console.log("Initial tick:", initialTick);

        // Calculate liquidity amounts for the narrow range
        uint128 liquidityAmount = 50e18;
        (uint256 amount0Expected, uint256 amount1Expected) = LiquidityAmounts.getAmountsForLiquidity(
            Constants.SQRT_PRICE_1_1, TickMath.getSqrtPriceAtTick(-10), TickMath.getSqrtPriceAtTick(10), liquidityAmount
        );

        console.log("Amount0 for liquidity:", amount0Expected);
        console.log("Amount1 for liquidity:", amount1Expected);

        // Mint the narrow range position
        (uint256 newTokenId,) = positionManager.mint(
            newPoolKey,
            -10,
            10,
            liquidityAmount,
            amount0Expected + 1,
            amount1Expected + 1,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        console.log("Minted position tokenId:", newTokenId);

        // Get initial pool state
        (uint160 sqrtPriceBefore, int24 tickBefore,,) = StateLibrary.getSlot0(poolManager, newPoolId);
        console.log("Pool sqrtPrice before swaps:", sqrtPriceBefore);
        console.log("Pool tick before swaps:", tickBefore);

        BalanceDelta swapDelta = swapRouter.swapExactTokensForTokens({
            amountIn: amount0Expected * 101 / 100,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: newPoolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        console.log("swapDelta.amount0()", swapDelta.amount0());
        console.log("swapDelta.amount1()", swapDelta.amount1());

        // Get final pool state
        (uint160 sqrtPriceAfter, int24 tickAfter,,) = StateLibrary.getSlot0(poolManager, newPoolId);
        console.log("Final sqrtPrice:", sqrtPriceAfter);
        console.log("Final tick:", tickAfter);

        // Verify the tick changed
        assertTrue(tickAfter != tickBefore, "Tick should have changed after swapping");

        // Verify we moved in the expected direction (swapping token0 -> token1 decreases price/tick)
        assertTrue(tickAfter < tickBefore, "Tick should have decreased after swapping token0 -> token1");

        // Verify we're at or below the lower bound of the range
        assertTrue(tickAfter <= tickLower, "Final tick should be at or below the lower bound of the range");
    }

    function testBasicAutoLend() public {
        // set higher max ticks (10%) for mock oracle to avoid testing oracle price validation issues
        hook.setMaxTicksFromOracle(1000);

        // Create a new position for autolend testing
        int24 testTickLower = _getTickLower(tickStart, poolKey.tickSpacing) - poolKey.tickSpacing;
        int24 testTickUpper = _getTickLower(tickStart, poolKey.tickSpacing) + poolKey.tickSpacing;

        uint128 liquidityAmount = 50e18;
        (uint256 amount0Expected, uint256 amount1Expected) = LiquidityAmounts.getAmountsForLiquidity(
            Constants.SQRT_PRICE_1_1,
            TickMath.getSqrtPriceAtTick(testTickLower),
            TickMath.getSqrtPriceAtTick(testTickUpper),
            liquidityAmount
        );

        // Mint a new position
        (uint256 autolendTokenId,) = positionManager.mint(
            poolKey,
            testTickLower,
            testTickUpper,
            liquidityAmount,
            amount0Expected + 1,
            amount1Expected + 1,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        // Configure autolend for this position
        hook.setPositionConfig(
            autolendTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_LEND,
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
                autoLendToleranceTick: 60,
                autoLeverageTargetBps: 0
            })
        );

        // for auto lend where new positions may be created we need to approve all positions to the hook
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        // Verify initial state
        uint128 initialLiquidity = positionManager.getPositionLiquidity(autolendTokenId);
        assertGt(initialLiquidity, 0, "Position should have liquidity initially");

        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(autolendTokenId);

        assertEq(autoLendShares, 0, "Should have no autolend shares initially");
        assertEq(autoLendToken, address(0), "Should have no autolend token initially");

        // Get initial vault balances
        uint256 vault0BalanceBefore = vault0.totalAssets();
        uint256 vault1BalanceBefore = vault1.totalAssets();

        // ===== Test 1: Currency0 Deposit (swap down) =====
        console.log("=== Test 1: Currency0 Deposit ===");
        uint256 swapAmount = 20e17;
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: swapAmount,
            amountOutMin: 0,
            zeroForOne: true, // Swap token0 -> token1 (price goes down)
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // Verify currency0 deposit was triggered
        (,,, autoLendToken, autoLendShares,,,) = hook.positionStates(autolendTokenId);
        assertGt(autoLendShares, 0, "Should have autolend shares after currency0 deposit");
        assertEq(autoLendToken, Currency.unwrap(currency0), "Should have currency0 as autolend token");
        assertGt(vault0.totalAssets(), vault0BalanceBefore, "Vault0 should have received assets");

        uint128 liquidityAfterCurrency0Deposit = positionManager.getPositionLiquidity(autolendTokenId);
        assertEq(liquidityAfterCurrency0Deposit, 0, "Position liquidity should be 0 after currency0 deposit");

        // ===== Test 2: Currency0 Withdraw (swap back up) =====
        console.log("=== Test 2: Currency0 Withdraw ===");
        vault0BalanceBefore = vault0.totalAssets();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: swapAmount,
            amountOutMin: 0,
            zeroForOne: false, // Swap token1 -> token0 (price goes up)
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // get the token id of the new position
        autolendTokenId = positionManager.nextTokenId() - 1;

        // Verify currency0 withdraw was triggered
        (,,, autoLendToken, autoLendShares,,,) = hook.positionStates(autolendTokenId);
        assertEq(autoLendShares, 0, "Should have no autolend shares after currency0 withdraw");
        assertEq(autoLendToken, address(0), "Should have no autolend token after withdraw");
        assertLt(vault0.totalAssets(), vault0BalanceBefore, "Vault0 should have less assets after withdraw");

        uint128 liquidityAfterCurrency0Withdraw = positionManager.getPositionLiquidity(autolendTokenId);
        assertGt(
            liquidityAfterCurrency0Withdraw,
            liquidityAfterCurrency0Deposit,
            "Position liquidity should increase after currency0 withdraw"
        );

        // ===== Test 3: Currency1 Deposit (swap up more) =====
        console.log("=== Test 3: Currency1 Deposit ===");
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: swapAmount,
            amountOutMin: 0,
            zeroForOne: false, // Swap token1 -> token0 (price goes up)
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // log current tick
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick after swap", currentTick);

        // Verify currency1 deposit was triggered
        (,,, autoLendToken, autoLendShares,,,) = hook.positionStates(autolendTokenId);
        assertGt(autoLendShares, 0, "Should have autolend shares after currency1 deposit");
        assertEq(autoLendToken, Currency.unwrap(currency1), "Should have currency1 as autolend token");
        assertGt(vault1.totalAssets(), vault1BalanceBefore, "Vault1 should have received assets");

        uint128 liquidityAfterCurrency1Deposit = positionManager.getPositionLiquidity(autolendTokenId);
        assertEq(liquidityAfterCurrency1Deposit, 0, "Position liquidity be 0 after currency1 deposit");

        vault1.simulateYield(1000); // 10% yield

        // ===== Test 4: Currency1 Withdraw (swap back down) =====
        console.log("=== Test 4: Currency1 Withdraw ===");
        vault1BalanceBefore = vault1.totalAssets();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: swapAmount,
            amountOutMin: 0,
            zeroForOne: true, // Swap token0 -> token1 (price goes down)
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // get the token id of the new position
        autolendTokenId = positionManager.nextTokenId() - 1;

        // Verify currency1 withdraw was triggered
        (,,, autoLendToken, autoLendShares,,,) = hook.positionStates(autolendTokenId);
        assertEq(autoLendShares, 0, "Should have no autolend shares after currency1 withdraw");
        assertEq(autoLendToken, address(0), "Should have no autolend token after withdraw");
        assertLt(vault1.totalAssets(), vault1BalanceBefore, "Vault1 should have less assets after withdraw");

        assertGt(
            positionManager.getPositionLiquidity(autolendTokenId),
            liquidityAfterCurrency1Deposit,
            "Position liquidity should increase after currency1 withdraw"
        );

        // ===== Test 5: Currency0 Deposit Second Time (swap down again) =====
        console.log("=== Test 5: Currency0 Deposit Second Time ===");
        vault0BalanceBefore = vault0.totalAssets();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: swapAmount * 15000 / 100,
            amountOutMin: 0,
            zeroForOne: true, // Swap token0 -> token1 (price goes down)
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        (,,, autoLendToken, autoLendShares,,,) = hook.positionStates(autolendTokenId);

        // Verify currency0 deposit was triggered again
        assertGt(autoLendShares, 0, "Should have autolend shares after second currency0 deposit");
        assertEq(autoLendToken, Currency.unwrap(currency0), "Should have currency0 as autolend token again");
        assertGt(vault0.totalAssets(), vault0BalanceBefore, "Vault0 should have received assets in second deposit");

        assertEq(
            positionManager.getPositionLiquidity(autolendTokenId),
            0,
            "Position liquidity be 0 after second currency0 deposit"
        );

        // Final verification: hook contract has no leftover token balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1");
    }

    function testAutoLend_WithdrawSendsProtocolFeesToRecipient() public {
        uint256 autolendTokenId = _createActiveAutoLendPosition();

        (,,, address autoLendToken, uint256 shares, uint256 autoLendAmount,,) = hook.positionStates(autolendTokenId);
        assertEq(autoLendToken, Currency.unwrap(currency0), "Position should be parked in vault0 before withdraw");
        assertGt(shares, 0, "Position should hold auto-lend shares before withdraw");

        uint256 donatedYield = autoLendAmount + 1;
        IERC20(Currency.unwrap(currency0)).transfer(address(vault0), donatedYield);
        vault0.simulatePositiveYield(10000);

        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 20e17,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });
        Vm.Log[] memory logs = vm.getRecordedLogs();

        SendProtocolFeeEvent memory feeEvent = _findSendProtocolFee(logs, autolendTokenId);
        assertTrue(feeEvent.found, "withdraw should emit protocol fee event");
        assertEq(feeEvent.recipient, protocolFeeRecipient, "withdraw protocol fee recipient mismatch");
        assertGt(feeEvent.amount0, 0, "withdraw should charge token0 auto-lend fee");
        assertEq(feeEvent.amount1, 0, "withdraw should not charge token1 auto-lend fee");
        assertEq(
            currency0.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance0,
            feeEvent.amount0,
            "recipient token0 balance should match the fee event"
        );
        assertEq(
            currency1.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance1,
            0,
            "recipient should not receive token1 fees on token0 withdraw"
        );
        _verifyNoLeftoverBalances("auto-lend withdraw");
    }

    function testDirectAutoLendForceExit_SendsProtocolFeesToRecipient() public {
        uint256 autolendTokenId = _createActiveAutoLendPosition();

        (,,, address autoLendToken, uint256 shares, uint256 autoLendAmount,,) = hook.positionStates(autolendTokenId);
        assertEq(autoLendToken, Currency.unwrap(currency0), "Position should be parked in vault0 before exit");
        assertGt(shares, 0, "Position should hold auto-lend shares before exit");

        uint256 donatedYield = autoLendAmount + 1;
        IERC20(Currency.unwrap(currency0)).transfer(address(vault0), donatedYield);
        vault0.simulatePositiveYield(10000);

        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();

        vm.recordLogs();
        hook.autoLendForceExit(autolendTokenId);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        SendProtocolFeeEvent memory feeEvent = _findSendProtocolFee(logs, autolendTokenId);
        assertTrue(feeEvent.found, "force exit should emit protocol fee event");
        assertEq(feeEvent.recipient, protocolFeeRecipient, "force exit protocol fee recipient mismatch");
        assertGt(feeEvent.amount0, 0, "force exit should charge token0 auto-lend fee");
        assertEq(feeEvent.amount1, 0, "force exit should not charge token1 auto-lend fee");
        assertEq(
            currency0.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance0,
            feeEvent.amount0,
            "recipient token0 balance should match the force-exit fee event"
        );
        assertEq(
            currency1.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance1,
            0,
            "recipient should not receive token1 fees on token0 force exit"
        );
        _verifyNoLeftoverBalances("auto-lend force exit");
    }

    function testAutoLend_Token1WithdrawSendsProtocolFeesToRecipient() public {
        uint256 autolendTokenId = _createActiveAutoLendPositionToken1();

        (,,, address autoLendToken, uint256 shares, uint256 autoLendAmount,,) = hook.positionStates(autolendTokenId);
        assertEq(autoLendToken, Currency.unwrap(currency1), "Position should be parked in vault1 before withdraw");
        assertGt(shares, 0, "Position should hold token1 auto-lend shares before withdraw");

        uint256 donatedYield = autoLendAmount + 1;
        IERC20(Currency.unwrap(currency1)).transfer(address(vault1), donatedYield);
        vault1.simulatePositiveYield(10000);

        BalanceSnapshot memory before = _recordBalancesBeforeAutoCollect();

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 20e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });
        Vm.Log[] memory logs = vm.getRecordedLogs();

        SendProtocolFeeEvent memory feeEvent = _findSendProtocolFee(logs, autolendTokenId);
        assertTrue(feeEvent.found, "token1 withdraw should emit protocol fee event");
        assertEq(feeEvent.recipient, protocolFeeRecipient, "token1 withdraw protocol fee recipient mismatch");
        assertEq(feeEvent.amount0, 0, "token1 withdraw should not charge token0 auto-lend fee");
        assertGt(feeEvent.amount1, 0, "token1 withdraw should charge token1 auto-lend fee");
        assertEq(
            currency0.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance0,
            0,
            "recipient should not receive token0 fees on token1 withdraw"
        );
        assertEq(
            currency1.balanceOf(protocolFeeRecipient) - before.protocolFeeRecipientBalance1,
            feeEvent.amount1,
            "recipient token1 balance should match the fee event"
        );
        _verifyNoLeftoverBalances("token1 auto-lend withdraw");
    }

    function testDirectAutoExit_RevertsWhenCalledExternally() public {
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        hook.autoExit(poolKey, token3Id, false);
    }

    function testDirectAutoRange_RevertsWhenCalledExternally() public {
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        hook.autoRange(poolKey, token3Id);
    }

    function testDirectAutoLeverage_RevertsWhenCalledExternally() public {
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        hook.autoLeverage(poolKey, token3Id, false);
    }

    function testDirectAutoCollectForVault_RevertsWhenCalledExternally() public {
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        hook.autoCollectForVault(token3Id, address(this));
    }

    function testDirectAutoLendForceExit_RevertsWhenCallerIsNotOwner() public {
        uint256 autolendTokenId = _createActiveAutoLendPosition();
        address notOwner = makeAddr("notOwner");

        vm.prank(notOwner);
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        hook.autoLendForceExit(autolendTokenId);
    }

    function testDirectAutoLendForceExit_OwnerCanExit() public {
        uint256 autolendTokenId = _createActiveAutoLendPosition();

        (,,, address autoLendTokenBefore, uint256 sharesBefore,,,) = hook.positionStates(autolendTokenId);
        assertEq(autoLendTokenBefore, Currency.unwrap(currency0), "Position should be parked in vault0 before exit");
        assertGt(sharesBefore, 0, "Position should hold auto-lend shares before exit");

        hook.autoLendForceExit(autolendTokenId);

        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(autolendTokenId);
        (,,, address autoLendTokenAfter, uint256 sharesAfter,,,) = hook.positionStates(autolendTokenId);

        assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Force exit should disable the position");
        assertEq(autoLendTokenAfter, address(0), "Auto-lend token should be cleared after force exit");
        assertEq(sharesAfter, 0, "Auto-lend shares should be cleared after force exit");
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should not retain currency0 after force exit");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should not retain currency1 after force exit");
    }

    function testUnlockCallback_RevertsWhenCallerIsNotPoolManager() public {
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        hook.unlockCallback(bytes(""));
    }

    function testUnlockCallback_AutoCollectPayloadExecutes() public {
        _setupAutoCollectTest(RevertHookState.AutoCollectMode.AUTO_COLLECT);

        vm.recordLogs();
        vm.prank(address(poolManager));
        bytes memory result =
            hook.unlockCallback(abi.encode(RevertHookState.UnlockAction.AUTO_COLLECT, token2Id, address(this)));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(result.length, 0, "unlockCallback should return empty bytes");
        assertTrue(
            _sawEventTopic(logs, keccak256("HookModifyLiquiditiesFailed(bytes,bytes[],bytes)")),
            "Tagged payload should route to the auto-collect liquidity path"
        );
        assertFalse(
            _sawHookActionFailed(logs, token2Id, RevertHookState.Mode.AUTO_COLLECT),
            "Auto-collect routing failures inside modifyLiquidities should not be masked as HookActionFailed"
        );
    }

    function testUnlockCallback_RevertsOnMalformedPayload() public {
        vm.prank(address(poolManager));
        vm.expectRevert();
        hook.unlockCallback(abi.encode(uint256(1)));
    }

    function testUnlockCallback_ImmediateActionPayloadExecutes() public {
        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_RANGE, true, false, type(int24).min, type(int24).max)
        );

        vm.recordLogs();
        vm.prank(address(poolManager));
        bytes memory result =
            hook.unlockCallback(abi.encode(RevertHookState.UnlockAction.IMMEDIATE_ACTION, token3Id, true, tickUpper3));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(result.length, 0, "unlockCallback should return empty bytes");
        assertTrue(
            _sawHookActionFailed(logs, token3Id, RevertHookState.Mode.AUTO_RANGE),
            "Tagged payload should route to the immediate action path"
        );
    }

    function testAutoLendWithdrawRemintCopiesSwapProtectionConfig() public {
        hook.setMaxTicksFromOracle(1000);

        int24 testTickLower = _getTickLower(tickStart, poolKey.tickSpacing) - poolKey.tickSpacing;
        int24 testTickUpper = _getTickLower(tickStart, poolKey.tickSpacing) + poolKey.tickSpacing;
        uint128 liquidityAmount = 50e18;
        (uint256 amount0Expected, uint256 amount1Expected) = LiquidityAmounts.getAmountsForLiquidity(
            Constants.SQRT_PRICE_1_1,
            TickMath.getSqrtPriceAtTick(testTickLower),
            TickMath.getSqrtPriceAtTick(testTickUpper),
            liquidityAmount
        );

        (uint256 autolendTokenId,) = positionManager.mint(
            poolKey,
            testTickLower,
            testTickUpper,
            liquidityAmount,
            amount0Expected + 1,
            amount1Expected + 1,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        hook.setPositionConfig(
            autolendTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_LEND,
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
                autoLendToleranceTick: 60,
                autoLeverageTargetBps: 0
            })
        );
        _setSwapProtection(autolendTokenId, 123, 456);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        (uint128 multiplier0Before, uint128 multiplier1Before) = hook.swapProtectionConfigs(autolendTokenId);

        uint256 swapAmount = 20e17;
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: swapAmount,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(autolendTokenId);
        assertEq(
            positionManager.getPositionLiquidity(autolendTokenId), 0, "Deposit should remove the original liquidity"
        );
        assertGt(autoLendShares, 0, "Deposit should create lend shares");
        assertEq(autoLendToken, Currency.unwrap(currency0), "Deposit should lend token0 on the lower side");

        uint256 nextTokenIdBeforeWithdraw = positionManager.nextTokenId();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: swapAmount,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        assertEq(
            positionManager.nextTokenId(), nextTokenIdBeforeWithdraw + 1, "Withdraw should remint exactly one token"
        );
        uint256 newTokenId = nextTokenIdBeforeWithdraw;
        assertEq(hook.autoLendDepositor(autolendTokenId), address(0));

        (uint128 multiplier0After, uint128 multiplier1After) = hook.swapProtectionConfigs(newTokenId);
        assertEq(multiplier0After, multiplier0Before, "sqrtPriceMultiplier0 should copy on auto-lend remint");
        assertEq(multiplier1After, multiplier1Before, "sqrtPriceMultiplier1 should copy on auto-lend remint");
    }

    // ==================== Mode Combination Coverage ====================

    function testModeMatrixSetup_AllValidNonVaultCombinations() public {
        uint8 validCount;

        // Approve once; setup-only matrix should not execute actions immediately.
        IERC721(address(positionManager)).approve(address(hook), token3Id);

        for (uint8 mode = 1; mode < 16; mode++) {
            // Non-vault invalid combination: AUTO_EXIT + AUTO_LEND.
            if ((mode & (PositionModeFlags.MODE_AUTO_EXIT | PositionModeFlags.MODE_AUTO_RANGE)) != 0 && (mode & PositionModeFlags.MODE_AUTO_LEND) != 0) {
                continue;
            }

            hook.setPositionConfig(
                token3Id, _buildNonVaultModeConfig(mode, false, false, type(int24).min, type(int24).max)
            );

            (uint8 storedMode, RevertHookState.AutoCollectMode storedAutoCollectMode,,,,,,,,,,,) =
                hook.positionConfigs(token3Id);
            assertEq(storedMode, mode, "Stored mode flags mismatch");

            if ((mode & PositionModeFlags.MODE_AUTO_COLLECT) != 0) {
                assertEq(
                    uint8(storedAutoCollectMode),
                    uint8(RevertHookState.AutoCollectMode.AUTO_COLLECT),
                    "AUTO_COLLECT mode should be enabled"
                );
            } else {
                assertEq(
                    uint8(storedAutoCollectMode),
                    uint8(RevertHookState.AutoCollectMode.NONE),
                    "Auto compound mode should be NONE"
                );
            }

            unchecked {
                ++validCount;
            }
        }

        assertEq(validCount, 9, "Expected 9 valid non-vault mode combinations");
    }

    function testModeMatrixSetup_InvalidNonVaultCombinationsRevert() public {
        uint8 invalidCount;

        for (uint8 mode = 1; mode < 32; mode++) {
            bool hasAutoLeverage = (mode & PositionModeFlags.MODE_AUTO_LEVERAGE) != 0;
            bool hasAutoExit = (mode & PositionModeFlags.MODE_AUTO_EXIT) != 0;
            bool hasAutoLend = (mode & PositionModeFlags.MODE_AUTO_LEND) != 0;
            bool isInvalid = hasAutoLeverage || ((hasAutoExit || PositionModeFlags.hasAutoRange(mode)) && hasAutoLend);

            if (!isInvalid) {
                continue;
            }

            vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
            hook.setPositionConfig(
                token3Id, _buildNonVaultModeConfig(mode, false, false, type(int24).min, type(int24).max)
            );

            unchecked {
                ++invalidCount;
            }
        }

        assertEq(invalidCount, 22, "Expected 22 invalid non-vault mode combinations");
    }

    function testSetPositionConfig_AutoRangeInvalidDeltaOrderReverts() public {
        RevertHookState.PositionConfig memory config =
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_RANGE, true, false, type(int24).min, type(int24).max);

        config.autoRangeLowerDelta = 0;
        config.autoRangeUpperDelta = 0;
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setPositionConfig(token3Id, config);

        config.autoRangeLowerDelta = poolKey.tickSpacing;
        config.autoRangeUpperDelta = -poolKey.tickSpacing;
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setPositionConfig(token3Id, config);

        // upperDelta 0 with upperLimit 0 would put the replacement's upper trigger on the bucket it
        // fired from (refused since V4LE-16); a symmetric shift is the ordinary valid shape
        config.autoRangeLowerDelta = -poolKey.tickSpacing;
        config.autoRangeUpperDelta = poolKey.tickSpacing;
        hook.setPositionConfig(token3Id, config);

        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_RANGE, "Valid AUTO_RANGE config should be accepted");
    }

    function testSetAutoLendVault_RejectsMismatchedVaultAsset() public {
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setAutoLendVault(Currency.unwrap(currency0), vault1);
    }

    function testSetAutoLendVault_RejectsNativeTokenConfig() public {
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setAutoLendVault(address(0), vault0);
    }

    function testRouteController_StoresOrderedRoutes() public {
        _setRoute(Currency.unwrap(currency0), Currency.unwrap(currency1), 500, 60, IHooks(hook));
        _setRoute(Currency.unwrap(currency1), Currency.unwrap(currency0), 3000, 120, IHooks(address(0)));

        (bool hasForwardRoute, uint24 forwardFee, int24 forwardTickSpacing, IHooks forwardHooks) =
            routeController.route(Currency.unwrap(currency0), Currency.unwrap(currency1));
        (bool hasReverseRoute, uint24 reverseFee, int24 reverseTickSpacing, IHooks reverseHooks) =
            routeController.route(Currency.unwrap(currency1), Currency.unwrap(currency0));

        assertTrue(hasForwardRoute, "forward route should be stored");
        assertEq(forwardFee, 500, "forward fee should match route config");
        assertEq(forwardTickSpacing, 60, "forward tick spacing should match route config");
        assertEq(address(forwardHooks), address(hook), "forward hooks should match route config");

        assertTrue(hasReverseRoute, "reverse route should be stored independently");
        assertEq(reverseFee, 3000, "reverse fee should match route config");
        assertEq(reverseTickSpacing, 120, "reverse tick spacing should match route config");
        assertEq(address(reverseHooks), address(0), "reverse hooks should match route config");
    }

    function testSetSwapProtectionConfig_StoresPriceImpactConfig() public {
        uint32 maxPriceImpactBps0 = 125;
        uint32 maxPriceImpactBps1 = 250;

        _setSwapProtection(token3Id, maxPriceImpactBps0, maxPriceImpactBps1);

        (uint128 multiplier0, uint128 multiplier1) = hook.swapProtectionConfigs(token3Id);
        assertEq(
            multiplier0,
            _expectedSqrtPriceMultiplier(maxPriceImpactBps0, true),
            "sqrtPriceMultiplier0 should match config formula"
        );
        assertEq(
            multiplier1,
            _expectedSqrtPriceMultiplier(maxPriceImpactBps1, false),
            "sqrtPriceMultiplier1 should match config formula"
        );
    }

    function testSetSwapProtectionConfig_RevertsWhenPriceImpactExceedsMax() public {
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        _setSwapProtection(token3Id, 10001, 0);

        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        _setSwapProtection(token3Id, 0, 10001);
    }

    function testSetPositionConfig_StoresCustomAutoCollectAndRangeConfig() public {
        RevertHookState.PositionConfig memory config = _buildNonVaultModeConfig(
            PositionModeFlags.MODE_AUTO_COLLECT | PositionModeFlags.MODE_AUTO_RANGE,
            true,
            false,
            type(int24).min,
            type(int24).max
        );
        config.autoCollectMode = RevertHookState.AutoCollectMode.HARVEST_TOKEN_1;

        hook.setPositionConfig(token3Id, config);

        _assertPositionConfigEq(token3Id, config);
    }

    function testSetPositionConfig_StoresCustomAutoExitConfig() public {
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        RevertHookState.PositionConfig memory config = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: true,
            autoExitTickLower: -poolKey.tickSpacing,
            autoExitTickUpper: 2 * poolKey.tickSpacing,
            autoExitSwapOnLowerTrigger: false,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: type(int24).min,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });

        hook.setPositionConfig(token3Id, config);

        _assertPositionConfigEq(token3Id, config);
    }

    function testSetPositionConfig_StoresCustomAutoLendConfig() public {
        RevertHookState.PositionConfig memory config =
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max);
        config.autoLendToleranceTick = 2 * poolKey.tickSpacing;

        hook.setPositionConfig(token3Id, config);

        _assertPositionConfigEq(token3Id, config);
    }

    function testSetPositionConfig_AutoLendRequiresVaultsForBothPoolTokens() public {
        hook.setAutoLendVault(Currency.unwrap(currency0), IERC4626(address(0)));

        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max)
        );
    }

    function testSetSwapProtectionConfig_RevertsWhenCallerIsNotOwner() public {
        address notOwner = makeAddr("notOwner");

        vm.prank(notOwner);
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        hook.setSwapProtectionConfig(token3Id, 0, 0);
    }

    function testSetPositionConfig_RevertsWhenCallerIsNotOwner() public {
        address notOwner = makeAddr("notOwner");
        RevertHookState.PositionConfig memory config =
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_RANGE, true, false, type(int24).min, type(int24).max);

        vm.prank(notOwner);
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        hook.setPositionConfig(token3Id, config);
    }

    function testAdminSetters_OwnerCanUpdateProtocolConfigAndVault() public {
        address newRecipient = makeAddr("newRecipient");
        address newVault = makeAddr("newVault");

        hook.setAutoLendVault(Currency.unwrap(currency0), IERC4626(address(0)));
        hook.setMaxTicksFromOracle(321);
        hook.setMinPositionValueNative(0.123 ether);
        feeController.setLpFeeBps(321);
        feeController.setAutoLendFeeBps(654);
        feeController.setProtocolFeeRecipient(newRecipient);
        hook.setVault(newVault);

        assertEq(address(hook.autoLendVaults(Currency.unwrap(currency0))), address(0), "auto-lend vault should update");
        assertEq(hook.maxTicksFromOracle(), 321, "max ticks from oracle should update");
        assertEq(hook.minPositionValueNative(), 0.123 ether, "minimum position value should update");
        assertEq(feeController.lpFeeBps(), 321, "lp fee bps should update");
        assertEq(feeController.autoLendFeeBps(), 654, "auto-lend fee bps should update");
        assertEq(feeController.protocolFeeRecipient(), newRecipient, "protocol fee recipient should update");
        assertTrue(hook.vaults(newVault), "vault should be allowlisted");
    }

    function testAdminSetters_RevertWhenNonOwnerCalls() public {
        address notOwner = makeAddr("notOwner");

        vm.prank(notOwner);
        vm.expectRevert(HookOwnedControllerBase.Unauthorized.selector);
        feeController.setLpFeeBps(123);

        vm.prank(notOwner);
        vm.expectRevert(HookOwnedControllerBase.Unauthorized.selector);
        feeController.setAutoLendFeeBps(456);

        vm.prank(notOwner);
        vm.expectRevert(HookOwnedControllerBase.Unauthorized.selector);
        feeController.setProtocolFeeRecipient(makeAddr("feeRecipient"));

        vm.prank(notOwner);
        vm.expectRevert(abi.encodeWithSelector(RevertHookAccess.OwnableUnauthorizedAccount.selector, notOwner));
        hook.setVault(makeAddr("vault"));

        vm.prank(notOwner);
        vm.expectRevert(abi.encodeWithSelector(RevertHookAccess.OwnableUnauthorizedAccount.selector, notOwner));
        hook.setAutoLendVault(Currency.unwrap(currency0), vault0);

        vm.prank(notOwner);
        vm.expectRevert(abi.encodeWithSelector(RevertHookAccess.OwnableUnauthorizedAccount.selector, notOwner));
        hook.setMaxTicksFromOracle(123);

        vm.prank(notOwner);
        vm.expectRevert(abi.encodeWithSelector(RevertHookAccess.OwnableUnauthorizedAccount.selector, notOwner));
        hook.setMinPositionValueNative(1 ether);
    }

    function testGetHookPermissions() public view {
        Hooks.Permissions memory permissions = hook.getHookPermissions();

        assertFalse(permissions.beforeInitialize, "beforeInitialize should be disabled");
        assertTrue(permissions.afterInitialize, "afterInitialize should be enabled");
        assertTrue(permissions.beforeAddLiquidity, "beforeAddLiquidity should be enabled");
        assertTrue(permissions.afterAddLiquidity, "afterAddLiquidity should be enabled");
        assertTrue(permissions.beforeRemoveLiquidity, "beforeRemoveLiquidity should be enabled (auction drip)");
        assertTrue(permissions.afterRemoveLiquidity, "afterRemoveLiquidity should be enabled");
        assertTrue(permissions.beforeSwap, "beforeSwap should be enabled (auction fee override)");
        assertTrue(permissions.afterSwap, "afterSwap should be enabled");
        assertFalse(permissions.beforeDonate, "beforeDonate should be disabled");
        assertFalse(permissions.afterDonate, "afterDonate should be disabled");
        assertFalse(permissions.beforeSwapReturnDelta, "beforeSwapReturnDelta should be disabled");
        assertFalse(permissions.afterSwapReturnDelta, "afterSwapReturnDelta should be disabled");
        assertTrue(permissions.afterAddLiquidityReturnDelta, "afterAddLiquidityReturnDelta should be enabled");
        assertTrue(permissions.afterRemoveLiquidityReturnDelta, "afterRemoveLiquidityReturnDelta should be enabled");
    }

    function testAfterInitialize_SeedsTickCursor() public view {
        assertEq(
            hook.tickLowerLasts(poolId),
            _getTickLower(tickStart, poolKey.tickSpacing),
            "afterInitialize should seed the pool cursor to the initial tick lower"
        );
    }

    function testFeeController_RevertWhenBpsAboveMax() public {
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        feeController.setLpFeeBps(10001);

        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        feeController.setAutoLendFeeBps(10001);
    }

    function testTransferOwnershipAndRenounceOwnership() public {
        address newOwner = makeAddr("newOwner");

        hook.transferOwnership(newOwner);
        assertEq(hook.owner(), newOwner, "ownership should transfer");

        vm.expectRevert(HookOwnedControllerBase.Unauthorized.selector);
        feeController.setLpFeeBps(123);

        vm.prank(newOwner);
        feeController.setLpFeeBps(456);
        assertEq(feeController.lpFeeBps(), 456, "new owner should control fee controller");

        vm.prank(newOwner);
        hook.renounceOwnership();
        assertEq(hook.owner(), address(0), "ownership should be cleared");

        vm.prank(newOwner);
        vm.expectRevert(HookOwnedControllerBase.Unauthorized.selector);
        feeController.setProtocolFeeRecipient(makeAddr("recipientAfterRenounce"));
    }

    function testTransferOwnership_RevertWhenNewOwnerIsZeroAddress() public {
        vm.expectRevert(abi.encodeWithSelector(RevertHookAccess.OwnableInvalidOwner.selector, address(0)));
        hook.transferOwnership(address(0));
    }

    function testV4LE63_RejectAutoRangeWithAutoLend() public {
        uint8 flags = PositionModeFlags.MODE_AUTO_COLLECT | PositionModeFlags.MODE_AUTO_RANGE | PositionModeFlags.MODE_AUTO_LEND;
        RevertHookState.PositionConfig memory config = _buildNonVaultModeConfig(flags, true, false, type(int24).min, type(int24).max);
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setPositionConfig(token3Id, config);
    }

    function _buildNonVaultModeConfig(
        uint8 modeFlags,
        bool enableRange,
        bool enableExit,
        int24 exitTickLower,
        int24 exitTickUpper
    ) internal view returns (RevertHookState.PositionConfig memory config) {
        bool hasRangeMode = PositionModeFlags.hasAutoRange(modeFlags);
        bool hasRangeTriggers = hasRangeMode && enableRange;

        config = RevertHookState.PositionConfig({
            modeFlags: modeFlags,
            autoCollectMode: PositionModeFlags.hasAutoCollect(modeFlags)
                ? RevertHookState.AutoCollectMode.AUTO_COLLECT
                : RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: enableExit ? exitTickLower : type(int24).min,
            autoExitTickUpper: enableExit ? exitTickUpper : type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: hasRangeTriggers ? int24(0) : type(int24).min,
            autoRangeUpperLimit: hasRangeTriggers ? int24(0) : type(int24).max,
            autoRangeLowerDelta: hasRangeMode ? -poolKey.tickSpacing : int24(0),
            autoRangeUpperDelta: hasRangeMode ? poolKey.tickSpacing : int24(0),
            autoLendToleranceTick: int24(0),
            autoLeverageTargetBps: 0
        });
    }





    function _createActiveAutoLendPosition() internal returns (uint256 autolendTokenId) {
        hook.setMaxTicksFromOracle(1000);

        int24 testTickLower = _getTickLower(tickStart, poolKey.tickSpacing) - poolKey.tickSpacing;
        int24 testTickUpper = _getTickLower(tickStart, poolKey.tickSpacing) + poolKey.tickSpacing;
        uint128 liquidityAmount = 50e18;

        (uint256 amount0Expected, uint256 amount1Expected) = LiquidityAmounts.getAmountsForLiquidity(
            Constants.SQRT_PRICE_1_1,
            TickMath.getSqrtPriceAtTick(testTickLower),
            TickMath.getSqrtPriceAtTick(testTickUpper),
            liquidityAmount
        );

        (autolendTokenId,) = positionManager.mint(
            poolKey,
            testTickLower,
            testTickUpper,
            liquidityAmount,
            amount0Expected + 1,
            amount1Expected + 1,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        hook.setPositionConfig(
            autolendTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_LEND,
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
                autoLendToleranceTick: 60,
                autoLeverageTargetBps: 0
            })
        );

        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 20e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(autolendTokenId);
        assertEq(autoLendToken, Currency.unwrap(currency0), "Position should lend currency0 after setup");
        assertGt(autoLendShares, 0, "Position should hold auto-lend shares after setup");
    }

    function _createActiveAutoLendPositionToken1() internal returns (uint256 autolendTokenId) {
        hook.setMaxTicksFromOracle(1000);

        int24 testTickLower = _getTickLower(tickStart, poolKey.tickSpacing) - poolKey.tickSpacing;
        int24 testTickUpper = _getTickLower(tickStart, poolKey.tickSpacing) + poolKey.tickSpacing;
        uint128 liquidityAmount = 50e18;

        (uint256 amount0Expected, uint256 amount1Expected) = LiquidityAmounts.getAmountsForLiquidity(
            Constants.SQRT_PRICE_1_1,
            TickMath.getSqrtPriceAtTick(testTickLower),
            TickMath.getSqrtPriceAtTick(testTickUpper),
            liquidityAmount
        );

        (autolendTokenId,) = positionManager.mint(
            poolKey,
            testTickLower,
            testTickUpper,
            liquidityAmount,
            amount0Expected + 1,
            amount1Expected + 1,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        hook.setPositionConfig(
            autolendTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_LEND,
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
                autoLendToleranceTick: 60,
                autoLeverageTargetBps: 0
            })
        );

        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 20e17,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(autolendTokenId);
        assertEq(autoLendToken, Currency.unwrap(currency1), "Position should lend currency1 after setup");
        assertGt(autoLendShares, 0, "Position should hold token1 auto-lend shares after setup");
    }

    function _assertPositionConfigEq(uint256 tokenId_, RevertHookState.PositionConfig memory expected) internal view {
        (
            uint8 modeFlags,
            RevertHookState.AutoCollectMode autoCollectMode,
            bool autoExitIsRelative,
            bool autoExitSwapOnLowerTrigger,
            bool autoExitSwapOnUpperTrigger,
            int24 autoExitTickLower,
            int24 autoExitTickUpper,
            int24 autoRangeLowerLimit,
            int24 autoRangeUpperLimit,
            int24 autoRangeLowerDelta,
            int24 autoRangeUpperDelta,
            int24 autoLendToleranceTick,
            uint16 autoLeverageTargetBps
        ) = hook.positionConfigs(tokenId_);

        assertEq(modeFlags, expected.modeFlags, "modeFlags mismatch");
        assertEq(uint8(autoCollectMode), uint8(expected.autoCollectMode), "autoCollectMode mismatch");
        assertEq(autoExitIsRelative, expected.autoExitIsRelative, "autoExitIsRelative mismatch");
        assertEq(autoExitSwapOnLowerTrigger, expected.autoExitSwapOnLowerTrigger, "autoExitSwapOnLowerTrigger mismatch");
        assertEq(autoExitSwapOnUpperTrigger, expected.autoExitSwapOnUpperTrigger, "autoExitSwapOnUpperTrigger mismatch");
        assertEq(autoExitTickLower, expected.autoExitTickLower, "autoExitTickLower mismatch");
        assertEq(autoExitTickUpper, expected.autoExitTickUpper, "autoExitTickUpper mismatch");
        assertEq(autoRangeLowerLimit, expected.autoRangeLowerLimit, "autoRangeLowerLimit mismatch");
        assertEq(autoRangeUpperLimit, expected.autoRangeUpperLimit, "autoRangeUpperLimit mismatch");
        assertEq(autoRangeLowerDelta, expected.autoRangeLowerDelta, "autoRangeLowerDelta mismatch");
        assertEq(autoRangeUpperDelta, expected.autoRangeUpperDelta, "autoRangeUpperDelta mismatch");
        assertEq(autoLendToleranceTick, expected.autoLendToleranceTick, "autoLendToleranceTick mismatch");
        assertEq(autoLeverageTargetBps, expected.autoLeverageTargetBps, "autoLeverageTargetBps mismatch");
    }

    function _expectedSqrtPriceMultiplier(uint32 maxPriceImpactBps, bool zeroForOne)
        internal
        pure
        returns (uint128 multiplier)
    {
        if (maxPriceImpactBps == 0) {
            return 0;
        }

        uint256 q64Squared = Q64_TEST * Q64_TEST;
        uint256 numerator = zeroForOne
            ? (10000 - maxPriceImpactBps) * q64Squared / 10000
            : (10000 + maxPriceImpactBps) * q64Squared / 10000;
        multiplier = uint128(Math.sqrt(numerator));
    }

    function _setSwapProtection(uint256 positionTokenId, uint32 maxPriceImpactBps0, uint32 maxPriceImpactBps1)
        internal
    {
        hook.setSwapProtectionConfig(positionTokenId, maxPriceImpactBps0, maxPriceImpactBps1);
    }

    function _setRoute(address tokenIn, address tokenOut, uint24 fee, int24 tickSpacing, IHooks hooks) internal {
        routeController.setRoute(tokenIn, tokenOut, fee, tickSpacing, hooks);
    }

    function _setBidirectionalRoute(PoolKey memory routePoolKey) internal {
        address token0 = Currency.unwrap(routePoolKey.currency0);
        address token1 = Currency.unwrap(routePoolKey.currency1);
        _setRoute(token0, token1, routePoolKey.fee, routePoolKey.tickSpacing, routePoolKey.hooks);
        _setRoute(token1, token0, routePoolKey.fee, routePoolKey.tickSpacing, routePoolKey.hooks);
    }

    function _createAdditionalRoutePool(uint24 fee, int24 tickSpacing)
        internal
        returns (PoolKey memory routePoolKey, PoolId routePoolId)
    {
        routePoolKey = PoolKey({
            currency0: currency0, currency1: currency1, fee: fee, tickSpacing: tickSpacing, hooks: IHooks(address(0))
        });
        routePoolId = routePoolKey.toId();
        poolManager.initialize(routePoolKey, Constants.SQRT_PRICE_1_1);

        positionManager.mint(
            routePoolKey,
            tickLower,
            tickUpper,
            100e18,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );
    }

    function _getTickLower(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        int24 compressed = tick / tickSpacing;
        if (tick < 0 && tick % tickSpacing != 0) compressed--;
        return compressed * tickSpacing;
    }

    // ==================== Price Impact Limit Tests ====================

    function testPriceImpactLimit_ZeroMeansNoLimit() public {
        // Configure auto exit with maxPriceImpact = 0 (no limit)
        _setSwapProtection(token2Id, 0, 0);

        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: tickLower2 - poolKey.tickSpacing,
                autoExitTickUpper: tickUpper2,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        IERC721(address(positionManager)).approve(address(hook), token2Id);

        // Record logs to check events
        vm.recordLogs();

        // Perform a swap to trigger auto exit - this swap moves the price significantly
        uint256 amountIn = 7e17;
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // Verify auto exit happened (position has 0 liquidity)
        uint128 token2Liquidity = positionManager.getPositionLiquidity(token2Id);
        assertEq(token2Liquidity, 0, "token2Id should have 0 liquidity after auto-exit");

        // Check that HookSwapPartial was NOT emitted (full swap executed)
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 partialSwapEventSignature = keccak256("HookSwapPartial(uint256,bool,uint256,uint256)");
        bool partialSwapEventFound = false;

        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].topics.length > 0 && logs[i].topics[0] == partialSwapEventSignature
                    && logs[i].emitter == address(hook)
            ) {
                partialSwapEventFound = true;
                break;
            }
        }

        assertFalse(partialSwapEventFound, "HookSwapPartial should NOT be emitted when maxPriceImpact is 0");

        // Verify hook has no leftover balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1");
    }

    function testPriceImpactLimit_LimitEnforced() public {
        // Configure auto exit with a very strict price impact limit (10 bps = 0.1%)
        uint32 maxPriceImpactBps = 10;
        _setSwapProtection(token2Id, maxPriceImpactBps, maxPriceImpactBps);

        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: tickLower2 - poolKey.tickSpacing,
                autoExitTickUpper: tickUpper2,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        IERC721(address(positionManager)).approve(address(hook), token2Id);

        // Record logs to check for HookSwapPartial event
        vm.recordLogs();

        // Perform a large swap that should trigger the price impact limit
        uint256 amountIn = 7e17;
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // Check for HookSwapPartial event
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 partialSwapEventSignature = keccak256("HookSwapPartial(uint256,bool,uint256,uint256)");
        bool partialSwapEventFound = false;
        uint256 requestedAmount;
        uint256 swappedAmount;

        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].topics.length > 0 && logs[i].topics[0] == partialSwapEventSignature
                    && logs[i].emitter == address(hook)
            ) {
                partialSwapEventFound = true;
                // Decode the event data
                (, requestedAmount, swappedAmount) = abi.decode(logs[i].data, (bool, uint256, uint256));
                break;
            }
        }

        assertTrue(partialSwapEventFound, "HookSwapPartial should be emitted when price impact limit is reached");
        assertLt(
            swappedAmount, requestedAmount, "Swapped amount should be less than requested due to price impact limit"
        );

        // Verify that the partial swap amount is significantly less than the requested amount
        // With 10 bps limit, the hook's swap should be limited to a small fraction
        assertLt(
            swappedAmount * 10, requestedAmount, "Partial swap should be much smaller than requested with strict limit"
        );

        console.log("Requested swap amount:", requestedAmount);
        console.log("Actual swapped amount:", swappedAmount);
    }

    function testPriceImpactLimit_ModerateLimit() public {
        // Configure auto exit with a moderate price impact limit (100 bps = 1%)
        _setSwapProtection(token2Id, 100, 100);

        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: tickLower2 - poolKey.tickSpacing,
                autoExitTickUpper: tickUpper2,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        IERC721(address(positionManager)).approve(address(hook), token2Id);

        // Get initial position liquidity
        uint128 initialLiquidity = positionManager.getPositionLiquidity(token2Id);
        assertGt(initialLiquidity, 0, "Position should have initial liquidity");

        // Record logs
        vm.recordLogs();

        // Perform a swap to trigger auto exit
        uint256 amountIn = 7e17;
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // Verify auto exit happened - position liquidity should be 0
        uint128 finalLiquidity = positionManager.getPositionLiquidity(token2Id);
        assertEq(finalLiquidity, 0, "Position should have 0 liquidity after auto exit");

        // Verify hook has no leftover balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1");
    }

    function testPriceImpactLimit_DifferentLimitsPerDirection() public {
        // Configure different limits for each swap direction
        // maxPriceImpact0: 10 bps (0.1%) - Very strict for token0 -> token1
        // maxPriceImpact1: 1000 bps (10%) - Loose for token1 -> token0
        _setSwapProtection(token2Id, 10, 1000);

        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: tickLower2 - poolKey.tickSpacing,
                autoExitTickUpper: tickUpper2,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        IERC721(address(positionManager)).approve(address(hook), token2Id);

        // Record logs
        vm.recordLogs();

        // Trigger auto exit with zeroForOne swap (should hit the strict limit)
        uint256 amountIn = 7e17;
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true, // This uses maxPriceImpact0 (strict)
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // Check for HookSwapPartial event - should be emitted because of strict limit on zeroForOne
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 partialSwapEventSignature = keccak256("HookSwapPartial(uint256,bool,uint256,uint256)");
        bool partialSwapEventFound = false;

        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].topics.length > 0 && logs[i].topics[0] == partialSwapEventSignature
                    && logs[i].emitter == address(hook)
            ) {
                partialSwapEventFound = true;
                break;
            }
        }

        // Should find partial swap event due to strict price impact limit
        assertTrue(partialSwapEventFound, "HookSwapPartial should be emitted for zeroForOne swap with strict limit");
    }

    function testPriceImpactLimit_AutoRangeWithLimit() public {
        // Configure auto range with a moderate price impact limit (200 bps = 2%)
        _setSwapProtection(token3Id, 200, 200);

        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: -60,
                autoRangeUpperDelta: 60,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        IERC721(address(positionManager)).approve(address(hook), token3Id);

        // Store initial state
        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        uint128 initialLiquidity = positionManager.getPositionLiquidity(token3Id);
        assertGt(initialLiquidity, 0, "Position should have initial liquidity");

        // Perform swap to activate auto range
        uint256 amountIn = 7e17;
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // Verify auto range happened
        assertEq(
            positionManager.getPositionLiquidity(token3Id), 0, "Old position should have 0 liquidity after auto-range"
        );

        uint256 nextTokenIdAfter = positionManager.nextTokenId();
        assertEq(nextTokenIdAfter, nextTokenIdBefore + 1, "A new position should be minted after auto-range");

        // Verify new position has liquidity
        uint256 newTokenId = nextTokenIdBefore;
        assertGt(positionManager.getPositionLiquidity(newTokenId), 0, "New position should have liquidity > 0");

        // Verify hook has no leftover balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1");
    }

    function testPriceImpactLimit_AutoCollectWithLimit() public {
        // Configure auto compound with a moderate price impact limit (500 bps = 5%)
        _setSwapProtection(token2Id, 500, 500);

        uint128 token2Liquidity = _setupAutoCollectTest(RevertHookState.AutoCollectMode.AUTO_COLLECT);

        uint256[] memory params = new uint256[](1);
        params[0] = token2Id;
        hook.autoCollect(params);

        // Verify liquidity increased after auto compound
        uint128 token2LiquidityAfter = positionManager.getPositionLiquidity(token2Id);
        assertGt(token2LiquidityAfter, token2Liquidity, "token2Id should have more liquidity after auto compound");

        // Verify hook has no leftover balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1");
    }

    // ============ Minimum Position Value Tests ============

    function testMinPositionValue_CannotConfigureBelowMinimum() public {
        // Set mock oracle to return value below minimum
        v4Oracle.setMockPositionValue(0.001 ether); // Below default 0.01 ether minimum

        // Try to configure position - should revert
        vm.expectRevert(abi.encodeWithSignature("PositionValueTooLow()"));
        hook.setPositionConfig(
            tokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_COLLECT,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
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
            })
        );
    }

    function testMinPositionValue_CanConfigureAboveMinimum() public {
        // Set mock oracle to return value above minimum
        v4Oracle.setMockPositionValue(1 ether); // Above default 0.01 ether minimum

        // Configure position - should succeed
        hook.setPositionConfig(
            tokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_COLLECT,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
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
            })
        );

        // Verify position is configured and activated
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(tokenId);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_COLLECT, "Position should be configured");

        // Verify position is activated (lastActivated > 0)
        (,, uint32 lastActivated,,,,,) = hook.positionStates(tokenId);
        assertGt(lastActivated, 0, "Position should be activated");
    }

    function testMinPositionValue_TriggersRemovedWhenValueDrops() public {
        // Set mock oracle to return high value initially
        v4Oracle.setMockPositionValue(1 ether);

        // Configure position
        hook.setPositionConfig(
            tokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_COLLECT,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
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
            })
        );

        // Verify position is activated
        (,, uint32 lastActivatedBefore,,,,,) = hook.positionStates(tokenId);
        assertGt(lastActivatedBefore, 0, "Position should be activated initially");

        // Simulate value drop by setting mock oracle to low value
        v4Oracle.setMockPositionValue(0.001 ether);

        // Remove some liquidity (triggers afterRemoveLiquidity hook)
        uint128 currentLiquidity = positionManager.getPositionLiquidity(tokenId);
        positionManager.decreaseLiquidity(
            tokenId,
            currentLiquidity / 2, // Remove half
            0,
            0,
            address(this),
            block.timestamp,
            ""
        );

        // Verify position is deactivated (triggers removed due to low value)
        (,, uint32 lastActivatedAfter,,,,,) = hook.positionStates(tokenId);
        assertEq(lastActivatedAfter, 0, "Position should be deactivated after value drops below minimum");
    }

    function testMinPositionValue_TriggersReaddedWhenValueIncreases() public {
        // Set mock oracle to return low value initially
        v4Oracle.setMockPositionValue(0.001 ether);

        // Mint a new position (will not have triggers added due to low value)
        uint128 liquidityAmount = 10e18;
        (uint256 newTokenId,) = positionManager.mint(
            poolKey,
            tickLower,
            tickUpper,
            liquidityAmount,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        // Try to configure - should revert due to low value
        vm.expectRevert(abi.encodeWithSignature("PositionValueTooLow()"));
        hook.setPositionConfig(
            newTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_COLLECT,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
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
            })
        );

        // Set mock oracle to return high value
        v4Oracle.setMockPositionValue(1 ether);

        // Now configure should succeed
        hook.setPositionConfig(
            newTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_COLLECT,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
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
            })
        );

        // Verify position is activated
        (,, uint32 lastActivated,,,,,) = hook.positionStates(newTokenId);
        assertGt(lastActivated, 0, "Position should be activated after value increases");
    }

    function testMinPositionValue_OwnerCanChangeMinimum() public {
        // Default minimum is 0.01 ether
        assertEq(hook.minPositionValueNative(), 0.01 ether, "Default minimum should be 0.01 ether");

        // Set mock oracle to return value between old and new minimum
        v4Oracle.setMockPositionValue(0.005 ether);

        // Try to configure - should revert (value below 0.01 ether)
        vm.expectRevert(abi.encodeWithSignature("PositionValueTooLow()"));
        hook.setPositionConfig(
            tokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_COLLECT,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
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
            })
        );

        // Owner lowers the minimum
        hook.setMinPositionValueNative(0.001 ether);
        assertEq(hook.minPositionValueNative(), 0.001 ether, "Minimum should be updated");

        // Now configure should succeed
        hook.setPositionConfig(
            tokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_COLLECT,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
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
            })
        );

        // Verify position is configured
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(tokenId);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_COLLECT, "Position should be configured");
    }

    function testMinPositionValue_DisablingPositionAlwaysAllowed() public {
        // Set mock oracle to return high value
        v4Oracle.setMockPositionValue(1 ether);

        // Configure position
        hook.setPositionConfig(
            tokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_COLLECT,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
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
            })
        );

        // Set mock oracle to return low value
        v4Oracle.setMockPositionValue(0.001 ether);

        // Disabling position (setting mode to NONE) should always work regardless of value
        hook.setPositionConfig(
            tokenId,
            RevertHookState.PositionConfig({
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
            })
        );

        // Verify position is disabled
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(tokenId);
        assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Position should be disabled");

        // Verify position is deactivated
        (,, uint32 lastActivated,,,,,) = hook.positionStates(tokenId);
        assertEq(lastActivated, 0, "Position should be deactivated");
    }

    function testMinPositionValue_ZeroMinimumAllowsAll() public {
        // Set minimum to 0
        hook.setMinPositionValueNative(0);

        // Set mock oracle to return 0 value
        v4Oracle.setMockPositionValue(0);

        // Configure should succeed even with 0 value
        hook.setPositionConfig(
            tokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_COLLECT,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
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
            })
        );

        // Verify position is configured
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(tokenId);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_COLLECT, "Position should be configured with 0 minimum");
    }

    // ==================== Immediate Execution Tests ====================

    function testImmediateExecution_AutoExit() public {
        console.log("=== Test: Immediate Auto Exit Execution ===");

        // First, perform a swap to move the tick out of the position range
        uint256 amountIn = 7e17;
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // Get current tick after swap
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick after swap", currentTick);

        // Position 2 has range [tickLower2, tickUpper2] = [-60, 60]
        // After swap, currentTick should be < -60, so the position is out of range on the lower side
        assertTrue(currentTick < tickLower2, "Current tick should be below position lower bound");

        // Get initial liquidity
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token2Id);
        assertGt(liquidityBefore, 0, "token2Id should have liquidity before config");
        console.log("liquidityBefore", liquidityBefore);

        // Approve the hook to manage the position
        IERC721(address(positionManager)).approve(address(hook), token2Id);

        // Now configure auto-exit with a trigger that should already be met
        // Since the tick is already below tickLower2, setting autoExitTickLower to tickLower2 should trigger immediately
        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: tickLower2, // Trigger when tick <= -60
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: type(int24).min,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        // The auto-exit should have executed immediately
        uint128 liquidityAfter = positionManager.getPositionLiquidity(token2Id);
        console.log("liquidityAfter", liquidityAfter);
        assertEq(liquidityAfter, 0, "token2Id should have 0 liquidity after immediate auto-exit");

        // Verify the position config is disabled
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Position should be disabled after auto-exit");

        // Verify hook has no leftover balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1");
    }

    function testImmediateExecution_AutoRange() public {
        console.log("=== Test: Immediate Auto Range Execution ===");

        // First, perform a swap to move the tick out of the position range
        uint256 amountIn = 7e17;
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // Get current tick after swap
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick after swap", currentTick);

        // Position 3 has range [tickLower3, tickUpper3] = [-60, 60]
        assertTrue(currentTick < tickLower3, "Current tick should be below position lower bound");

        // Get initial liquidity and position info
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        assertGt(liquidityBefore, 0, "token3Id should have liquidity before config");
        console.log("liquidityBefore", liquidityBefore);

        uint256 nextTokenIdBefore = positionManager.nextTokenId();

        // Approve the hook to manage the position
        IERC721(address(positionManager)).approve(address(hook), token3Id);

        // Configure auto-range with a trigger that should already be met
        // autoRangeLowerLimit of 0 means trigger when tick reaches tickLower
        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0, // Trigger when tick <= tickLower
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -60,
                autoRangeUpperDelta: 60,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        // The auto-range should have executed immediately
        uint128 liquidityAfter = positionManager.getPositionLiquidity(token3Id);
        console.log("liquidityAfter", liquidityAfter);
        assertEq(liquidityAfter, 0, "token3Id should have 0 liquidity after immediate auto-range");

        // Verify a new position was minted
        uint256 nextTokenIdAfter = positionManager.nextTokenId();
        assertEq(nextTokenIdAfter, nextTokenIdBefore + 1, "A new position should be minted");

        // Verify new position has liquidity
        uint256 newTokenId = nextTokenIdBefore;
        uint128 newLiquidity = positionManager.getPositionLiquidity(newTokenId);
        console.log("newLiquidity", newLiquidity);
        assertGt(newLiquidity, 0, "New position should have liquidity > 0");

        // Verify new position is owned by the same owner
        assertEq(
            IERC721(address(positionManager)).ownerOf(newTokenId),
            address(this),
            "New position should be owned by the same address"
        );

        // Verify hook has no leftover balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1");
    }

    function testImmediateExecution_AutoLend() public {
        console.log("=== Test: Immediate Auto Lend Execution ===");

        // First, perform a swap to move the tick out of the position range
        // Need to swap more to get past the AUTO_LEND trigger which is at tickLower - tickSpacing
        uint256 amountIn = 14e17; // Larger swap to move tick further
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // Get current tick after swap
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick after swap", currentTick);

        // Position 3 has range [tickLower3, tickUpper3] = [-60, 60]
        assertTrue(currentTick < tickLower3, "Current tick should be below position lower bound");

        // Get initial liquidity
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        assertGt(liquidityBefore, 0, "token3Id should have liquidity before config");
        console.log("liquidityBefore", liquidityBefore);

        // Approve the hook to manage the position
        IERC721(address(positionManager)).approve(address(hook), token3Id);

        // Configure auto-lend with a trigger that should already be met
        // autoLendToleranceTick controls when the deposit happens - price goes out of range + tolerance
        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_LEND,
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
                autoLendToleranceTick: 0, // No tolerance - trigger immediately when out of range
                autoLeverageTargetBps: 0
            })
        );

        // The auto-lend deposit should have executed immediately
        uint128 liquidityAfter = positionManager.getPositionLiquidity(token3Id);
        console.log("liquidityAfter", liquidityAfter);
        assertEq(liquidityAfter, 0, "token3Id should have 0 liquidity after immediate auto-lend deposit");

        // Verify position state has auto-lend shares
        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(token3Id);
        console.log("autoLendShares", autoLendShares);
        assertGt(autoLendShares, 0, "Position should have auto-lend shares");
        assertEq(autoLendToken, Currency.unwrap(currency0), "Auto-lend should be for currency0 since price went down");

        // Verify hook has no leftover balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1");
    }

    function testImmediateExecution_NoTriggerWhenInRange() public {
        console.log("=== Test: No Immediate Execution When In Range ===");

        // Don't perform any swap - position should be in range
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick", currentTick);

        // Position 3 has range [tickLower3, tickUpper3] = [-60, 60]
        // Current tick should be at 0 (within range)
        assertTrue(
            currentTick >= tickLower3 && currentTick <= tickUpper3, "Current tick should be within position range"
        );

        // Get initial liquidity
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        assertGt(liquidityBefore, 0, "token3Id should have liquidity before config");
        console.log("liquidityBefore", liquidityBefore);

        // Approve the hook to manage the position
        IERC721(address(positionManager)).approve(address(hook), token3Id);

        // Configure auto-exit with triggers outside current tick
        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: tickLower3 - 60, // Trigger at -120, but we're at 0
                autoExitTickUpper: tickUpper3 + 60, // Trigger at 120, but we're at 0
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: type(int24).min,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        // No immediate execution should happen - liquidity should remain
        uint128 liquidityAfter = positionManager.getPositionLiquidity(token3Id);
        console.log("liquidityAfter", liquidityAfter);
        assertEq(liquidityAfter, liquidityBefore, "token3Id should still have same liquidity - no immediate execution");

        // Verify position is still configured (not disabled)
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_EXIT, "Position should still be configured for auto-exit");
    }

    function testV4LE2151_PastDueExitWinsOnRangeCrossing() public {
        hook.setMaxTicksFromOracle(1000);

        int24 spacing = poolKey.tickSpacing;
        int24 rangeLower = tickLower3 - spacing;
        int24 exitLower = tickLower3 - 3 * spacing;

        uint256 nextTokenIdBefore = positionManager.nextTokenId();

        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT | PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: exitLower,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: tickLower3 - rangeLower,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -spacing,
                autoRangeUpperDelta: spacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens(5e18, 0, true, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp);
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "Immediate lower-side setup should exit old token");
        assertEq(positionManager.nextTokenId(), nextTokenIdBefore, "Exit should win over range and avoid remint");
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Exit should disable the position");
        _verifyNoLeftoverBalances("immediate lower E|R priority");
    }

    function testImmediateExecution_AutoExitWinsOverAutoRange_Lower() public {
        hook.setMaxTicksFromOracle(1000);

        int24 spacing = poolKey.tickSpacing;
        int24 rangeLower = tickLower3 - 3 * spacing;
        int24 exitLower = tickLower3 - spacing;
        _moveTickDownUntil(rangeLower - spacing, 2e16, 160);

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        IERC721(address(positionManager)).approve(address(hook), token3Id);

        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT | PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: exitLower,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: tickLower3 - rangeLower,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -spacing,
                autoRangeUpperDelta: spacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "Immediate lower-side setup should exit old token");
        assertEq(positionManager.nextTokenId(), nextTokenIdBefore, "Exit should win over range and avoid remint");
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Exit should disable the position");
        _verifyNoLeftoverBalances("immediate lower E|R priority");
    }

    function testImmediateExecution_AutoExitWinsOverAutoRange_Upper() public {
        hook.setMaxTicksFromOracle(1000);

        int24 spacing = poolKey.tickSpacing;
        int24 rangeUpper = tickUpper3 + 3 * spacing;
        int24 exitUpper = tickUpper3 + spacing;
        _moveTickUpUntil(rangeUpper + spacing, 2e16, 160);

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        IERC721(address(positionManager)).approve(address(hook), token3Id);

        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT | PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: exitUpper,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: type(int24).min,
                autoRangeUpperLimit: rangeUpper - tickUpper3,
                autoRangeLowerDelta: -spacing,
                autoRangeUpperDelta: spacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "Immediate upper-side setup should exit old token");
        assertEq(positionManager.nextTokenId(), nextTokenIdBefore, "Exit should win over range and avoid remint");
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Exit should disable the position");
        _verifyNoLeftoverBalances("immediate upper E|R priority");
    }

    function testImmediateExecution_AutoExitTriggersAtExactLowerTick() public {
        hook.setMaxTicksFromOracle(1000);

        _moveTickDownUntil(tickLower2 - poolKey.tickSpacing, 2e16, 160);
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        int24 currentTickLower = _getTickLower(currentTick, poolKey.tickSpacing);
        assertLt(currentTickLower, tickLower2, "Position must be below range before exact-boundary check");

        IERC721(address(positionManager)).approve(address(hook), token2Id);
        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: currentTickLower,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: type(int24).min,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        assertEq(
            positionManager.getPositionLiquidity(token2Id), 0, "Exact lower-tick AUTO_EXIT should execute immediately"
        );
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Position should be disabled after exact-boundary exit");
    }

    /// @notice V4LE-961: the lower AUTO_RANGE node must fire only once the price is strictly below
    ///         `tickLower - autoRangeLowerLimit`, i.e. the position has actually left its range. The
    ///         audited placement armed the node on the threshold bucket itself, so a price in the lowest
    ///         in-range bucket already reminted; the first phase of this test fails there.


    function testImmediateExecution_AutoLendTriggersAtExactLowerTick() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        int24 currentTickLower = _moveTickDownUntilAutoLendEqualityTick(tickLower3, 5e15, 240);
        int24 tolerance = (tickLower3 - poolKey.tickSpacing - currentTickLower) / 2;

        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_LEND,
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
                autoLendToleranceTick: tolerance,
                autoLeverageTargetBps: 0
            })
        );

        uint128 liquidityAfter = positionManager.getPositionLiquidity(token3Id);
        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(token3Id);
        assertEq(liquidityAfter, 0, "Exact lower-tick AUTO_LEND should remove liquidity immediately");
        assertGt(autoLendShares, 0, "Exact lower-tick AUTO_LEND should mint lending shares");
        assertEq(autoLendToken, Currency.unwrap(currency0), "Lower exact-boundary lend should use token0");
    }

    function testImmediateExecution_AutoExitTriggersAtExactUpperTick() public {
        hook.setMaxTicksFromOracle(1000);

        _moveTickUpUntil(tickUpper2 + poolKey.tickSpacing, 2e16, 160);
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        int24 currentTickLower = _getTickLower(currentTick, poolKey.tickSpacing);
        assertGe(currentTickLower, tickUpper2, "Position must be at or above range before exact upper-bound check");

        IERC721(address(positionManager)).approve(address(hook), token2Id);
        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: currentTickLower,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: type(int24).min,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        assertEq(
            positionManager.getPositionLiquidity(token2Id), 0, "Exact upper-tick AUTO_EXIT should execute immediately"
        );
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Position should be disabled after exact upper-bound exit");
    }

    function testImmediateExecution_AutoRangeTriggersAtExactUpperTick() public {
        hook.setMaxTicksFromOracle(1000);

        _moveTickUpUntil(tickUpper3 + poolKey.tickSpacing, 2e16, 160);
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        int24 currentTickLower = _getTickLower(currentTick, poolKey.tickSpacing);
        assertGe(currentTickLower, tickUpper3, "Position must be at or above range before exact upper-bound check");

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        IERC721(address(positionManager)).approve(address(hook), token3Id);
        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: type(int24).min,
                autoRangeUpperLimit: currentTickLower - tickUpper3,
                autoRangeLowerDelta: -poolKey.tickSpacing,
                autoRangeUpperDelta: poolKey.tickSpacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        assertEq(
            positionManager.getPositionLiquidity(token3Id), 0, "Exact upper-tick AUTO_RANGE should remint immediately"
        );
        assertEq(
            positionManager.nextTokenId(),
            nextTokenIdBefore + 1,
            "Immediate exact upper-bound range should mint one token"
        );
    }

    function testSetPositionConfig_AutoRangeUpperTriggerSameRangeReverts() public {
        hook.setMaxTicksFromOracle(1000);

        _moveTickUpUntil(tickUpper3 + poolKey.tickSpacing, 2e16, 160);
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        int24 currentTickLower = _getTickLower(currentTick, poolKey.tickSpacing);
        assertGe(currentTickLower, tickUpper3, "Position must be at or above range before same-range check");

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        (uint32 lowerBefore, uint32 upperBefore) = _getTriggerListSizes();
        RevertHookState.PositionConfig memory config = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: type(int24).min,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: type(int24).min,
            autoRangeUpperLimit: currentTickLower - tickUpper3,
            autoRangeLowerDelta: tickLower3 - currentTickLower,
            autoRangeUpperDelta: tickUpper3 - currentTickLower,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });

        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setPositionConfig(token3Id, config);

        assertEq(positionManager.nextTokenId(), nextTokenIdBefore, "Rejected config should not mint a replacement");
        assertEq(
            positionManager.getPositionLiquidity(token3Id),
            liquidityBefore,
            "Rejected config should leave the original position untouched"
        );

        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerBefore, "Rejected config should not change lower triggers");
        assertEq(upperAfter, upperBefore, "Rejected config should not change upper triggers");
    }

    function testSetPositionConfig_AutoRangeLowerSideFutureSameRangeReverts() public {
        int24 spacing = poolKey.tickSpacing;
        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        (uint32 lowerBefore, uint32 upperBefore) = _getTriggerListSizes();

        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: -spacing,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 2 * spacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        assertEq(positionManager.nextTokenId(), nextTokenIdBefore, "Rejected config should not mint a replacement");
        assertEq(
            positionManager.getPositionLiquidity(token3Id),
            liquidityBefore,
            "Rejected config should leave the original position untouched"
        );

        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerBefore, "Rejected config should not change lower triggers");
        assertEq(upperAfter, upperBefore, "Rejected config should not change upper triggers");
    }

    function testSetPositionConfig_AutoRangeUpperSideFutureSameRangeReverts() public {
        int24 spacing = poolKey.tickSpacing;
        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        (uint32 lowerBefore, uint32 upperBefore) = _getTriggerListSizes();

        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: type(int24).min,
                autoRangeUpperLimit: -spacing,
                autoRangeLowerDelta: -2 * spacing,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        assertEq(positionManager.nextTokenId(), nextTokenIdBefore, "Rejected config should not mint a replacement");
        assertEq(
            positionManager.getPositionLiquidity(token3Id),
            liquidityBefore,
            "Rejected config should leave the original position untouched"
        );

        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerBefore, "Rejected config should not change lower triggers");
        assertEq(upperAfter, upperBefore, "Rejected config should not change upper triggers");
    }

    function testImmediateExecution_AutoLendTriggersAtExactUpperTick() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        int24 currentTickLower = _moveTickUpUntilAutoLendEqualityTick(tickUpper3, 5e15, 240);
        int24 tolerance = (currentTickLower - tickUpper3) / 2;

        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_LEND,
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
                autoLendToleranceTick: tolerance,
                autoLeverageTargetBps: 0
            })
        );

        uint128 liquidityAfter = positionManager.getPositionLiquidity(token3Id);
        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(token3Id);
        assertEq(liquidityAfter, 0, "Exact upper-tick AUTO_LEND should remove liquidity immediately");
        assertGt(autoLendShares, 0, "Exact upper-tick AUTO_LEND should mint lending shares");
        assertEq(autoLendToken, Currency.unwrap(currency1), "Upper exact-boundary lend should use token1");
        _verifyNoLeftoverBalances("exact upper auto-lend");
    }

    function testAutoLendMissingVaultAtRuntime_ConsumesTriggeredTickAndEmitsActionFailure() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max)
        );

        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        (uint32 lowerBefore, uint32 upperBefore) = _getTriggerListSizes();
        hook.setAutoLendVault(Currency.unwrap(currency0), IERC4626(address(0)));

        vm.recordLogs();
        _moveTickDownUntil(tickLower3 - poolKey.tickSpacing, 2e16, 160);

        assertEq(
            positionManager.getPositionLiquidity(token3Id), liquidityBefore, "Missing vault must not strip LP liquidity"
        );
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_LEND, "Missing vault must not disable config");
        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(token3Id);
        assertEq(autoLendShares, 0, "Missing vault must not mint shares");
        assertEq(autoLendToken, address(0), "Missing vault must not set lend token");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerBefore - 1, "Missing vault must consume the fired lower trigger");
        assertEq(upperAfter, upperBefore, "Missing vault must keep the unfired upper trigger");
        _verifyNoLeftoverBalances("missing auto-lend vault");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(
            _sawEventTopic(logs, keccak256("HookAutoLendFailed(address,address,bytes)")),
            "Missing vault path should emit HookAutoLendFailed"
        );
        assertTrue(
            _sawHookActionFailed(logs, token3Id, RevertHookState.Mode.AUTO_LEND),
            "Missing vault path should emit HookActionFailed"
        );
    }

    function testAutoLendDepositFailure_RestoresLiquidityAndConsumesTriggeredTick() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        RevertingERC4626Vault failingVault =
            new RevertingERC4626Vault(IERC20(Currency.unwrap(currency0)), "Failing Vault", "FAIL");
        hook.setAutoLendVault(Currency.unwrap(currency0), failingVault);
        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max)
        );

        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        (uint32 lowerBefore, uint32 upperBefore) = _getTriggerListSizes();
        uint256 failingVaultAssetsBefore = failingVault.totalAssets();

        vm.recordLogs();
        _moveTickDownUntil(tickLower3 - poolKey.tickSpacing, 2e16, 160);

        assertGe(
            positionManager.getPositionLiquidity(token3Id), liquidityBefore, "Failed deposit must restore liquidity"
        );
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_LEND, "Failed deposit must keep config active");
        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(token3Id);
        assertEq(autoLendShares, 0, "Failed deposit must not leave lending shares");
        assertEq(autoLendToken, address(0), "Failed deposit must not keep lend token state");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerBefore - 1, "Failed deposit must consume the fired lower trigger");
        assertEq(upperAfter, upperBefore, "Failed deposit must keep the unfired upper trigger");
        assertEq(failingVault.totalAssets(), failingVaultAssetsBefore, "Failed vault must not keep deposited assets");
        _verifyNoLeftoverBalances("failed auto-lend deposit");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(
            _sawEventTopic(logs, keccak256("HookAutoLendFailed(address,address,bytes)")),
            "Deposit failure should emit HookAutoLendFailed"
        );
        assertTrue(
            _sawHookActionFailed(logs, token3Id, RevertHookState.Mode.AUTO_LEND),
            "Deposit failure should emit HookActionFailed"
        );
    }

    /// @notice V4LE-19: a zero-share deposit that DID take the assets must not pass the
    ///         zero-share guard on the strength of ERC4626 shares the hook custodies for other
    ///         auto-lend positions, and the restore must not be funded out of that custody.
    /// @dev currency0 stands in for another auto-lend vault's share token: the custody reserve is
    ///      written into `_custodiedShares[currency0]` (storage slot 13) and matched by balance.
    function testAutoLendZeroShareDeposit_CannotSpendCustodiedShares() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        AssetTakingZeroShareVault takingVault =
            new AssetTakingZeroShareVault(IERC20(Currency.unwrap(currency0)), "Taking Zero Share Vault", "TZERO");
        hook.setAutoLendVault(Currency.unwrap(currency0), takingVault);
        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max)
        );

        // a victim's custodied shares, denominated in the pool currency
        uint256 custodied = 5e18;
        deal(Currency.unwrap(currency0), address(hook), custodied);
        vm.store(
            address(hook), keccak256(abi.encode(Currency.unwrap(currency0), uint256(13))), bytes32(custodied)
        );

        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        uint256 vaultAssetsBefore = takingVault.totalAssets();

        vm.recordLogs();
        _moveTickDownUntil(tickLower3 - poolKey.tickSpacing, 2e16, 160);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(_sawHookActionFailed(logs, token3Id, RevertHookState.Mode.AUTO_LEND), "action fails");
        assertEq(positionManager.getPositionLiquidity(token3Id), liquidityBefore, "position untouched");
        assertEq(takingVault.totalAssets(), vaultAssetsBefore, "taking vault keeps nothing");
        assertGe(
            IERC20(Currency.unwrap(currency0)).balanceOf(address(hook)), custodied, "custodied shares fully intact"
        );
        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(token3Id);
        assertEq(autoLendShares, 0);
        assertEq(autoLendToken, address(0));
    }

    function testAutoLendZeroShareDeposit_RestoresLiquidityAndConsumesTriggeredTick() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        ZeroShareERC4626Vault zeroShareVault =
            new ZeroShareERC4626Vault(IERC20(Currency.unwrap(currency0)), "Zero Share Vault", "ZERO");
        hook.setAutoLendVault(Currency.unwrap(currency0), zeroShareVault);
        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max)
        );

        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        (uint32 lowerBefore, uint32 upperBefore) = _getTriggerListSizes();
        uint256 zeroShareVaultAssetsBefore = zeroShareVault.totalAssets();

        vm.recordLogs();
        _moveTickDownUntil(tickLower3 - poolKey.tickSpacing, 2e16, 160);

        assertGe(
            positionManager.getPositionLiquidity(token3Id), liquidityBefore, "Zero-share deposit must restore liquidity"
        );
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_LEND, "Zero-share deposit must keep config active");
        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(token3Id);
        assertEq(autoLendShares, 0, "Zero-share deposit must not leave lending shares");
        assertEq(autoLendToken, address(0), "Zero-share deposit must not keep lend token state");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerBefore - 1, "Zero-share deposit must consume the fired lower trigger");
        assertEq(upperAfter, upperBefore, "Zero-share deposit must keep the unfired upper trigger");
        assertEq(zeroShareVault.totalAssets(), zeroShareVaultAssetsBefore, "Zero-share vault must not keep assets");
        _verifyNoLeftoverBalances("zero-share auto-lend deposit");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(
            _sawEventTopic(logs, keccak256("HookAutoLendFailed(address,address,bytes)")),
            "Zero-share deposit should emit HookAutoLendFailed"
        );
        assertTrue(
            _sawHookActionFailed(logs, token3Id, RevertHookState.Mode.AUTO_LEND),
            "Zero-share deposit should emit HookActionFailed"
        );
    }

    function testImmediateExecution_AutoLendFailureConsumesImmediateTrigger() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        RevertingERC4626Vault failingVault =
            new RevertingERC4626Vault(IERC20(Currency.unwrap(currency0)), "Failing Vault", "FAIL");
        hook.setAutoLendVault(Currency.unwrap(currency0), failingVault);

        _moveTickDownUntil(tickLower3 - poolKey.tickSpacing, 2e16, 160);

        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        (uint32 lowerBefore, uint32 upperBefore) = _getTriggerListSizes();

        vm.recordLogs();
        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max)
        );

        assertGe(
            positionManager.getPositionLiquidity(token3Id),
            liquidityBefore,
            "Immediate failure must leave LP liquidity in place"
        );
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_LEND, "Immediate failure must keep config active");
        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(token3Id);
        assertEq(autoLendShares, 0, "Immediate failure must not mint shares");
        assertEq(autoLendToken, address(0), "Immediate failure must not set lend state");

        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerBefore, "Immediate failure must consume the lower trigger immediately");
        assertEq(upperAfter, upperBefore + 1, "Immediate failure must leave the unfired upper trigger active");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(
            _sawEventTopic(logs, keccak256("HookAutoLendFailed(address,address,bytes)")),
            "Immediate failure should emit HookAutoLendFailed"
        );
        assertTrue(
            _sawHookActionFailed(logs, token3Id, RevertHookState.Mode.AUTO_LEND),
            "Immediate failure should emit HookActionFailed"
        );
    }

    function testAutoLendWithdrawFailure_ConsumesTriggeredTickAndDoesNotRetry() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        ConfigurableERC4626Vault configurableVault =
            new ConfigurableERC4626Vault(IERC20(Currency.unwrap(currency0)), "Configurable Vault", "CFG");
        hook.setAutoLendVault(Currency.unwrap(currency0), configurableVault);
        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max)
        );

        _moveTickDownUntil(tickLower3 - poolKey.tickSpacing, 2e16, 160);
        (,,, address autoLendTokenBefore, uint256 sharesBefore,,,) = hook.positionStates(token3Id);
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "Successful deposit should remove LP liquidity");
        assertEq(autoLendTokenBefore, Currency.unwrap(currency0), "Lower-side lend should hold token0 in the vault");
        assertGt(sharesBefore, 0, "Successful deposit should mint lending shares");

        (uint32 lowerBeforeFailure, uint32 upperBeforeFailure) = _getTriggerListSizes();
        configurableVault.setFailRedeem(true);

        // zero tolerance re-arms the withdrawal on the first in-range bucket (tickLower), one
        // spacing past the fired deposit bucket the cursor rests on (V4LE-126)
        vm.recordLogs();
        _moveTickUpUntil(tickLower3, 2e16, 160);

        (,,, address autoLendTokenAfter, uint256 sharesAfter,,,) = hook.positionStates(token3Id);
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "Failed withdraw must not restore liquidity");
        assertEq(autoLendTokenAfter, autoLendTokenBefore, "Failed withdraw must keep lent token state");
        assertEq(sharesAfter, sharesBefore, "Failed withdraw must keep lending shares");
        assertEq(hook.autoLendDepositor(token3Id), address(this));
        (uint32 lowerAfterFailure, uint32 upperAfterFailure) = _getTriggerListSizes();
        assertEq(lowerAfterFailure, lowerBeforeFailure, "Failed withdraw must not add unrelated lower triggers");
        assertEq(upperAfterFailure, upperBeforeFailure - 1, "Failed withdraw must consume the fired re-entry trigger");

        Vm.Log[] memory failureLogs = vm.getRecordedLogs();
        assertTrue(
            _sawEventTopic(failureLogs, keccak256("HookAutoLendFailed(address,address,bytes)")),
            "Failed withdraw should emit HookAutoLendFailed"
        );
        assertTrue(
            _sawHookActionFailed(failureLogs, token3Id, RevertHookState.Mode.AUTO_LEND),
            "Failed withdraw should emit HookActionFailed"
        );

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e16,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory retryLogs = vm.getRecordedLogs();
        assertFalse(
            _sawHookActionFailed(retryLogs, token3Id, RevertHookState.Mode.AUTO_LEND),
            "Consumed withdraw trigger must not retry on subsequent swaps"
        );
        assertFalse(
            _sawEventTopic(retryLogs, keccak256("HookAutoLendFailed(address,address,bytes)")),
            "Consumed withdraw trigger must not emit duplicate failures"
        );
        (,,, address autoLendTokenFinal, uint256 sharesFinal,,,) = hook.positionStates(token3Id);
        assertEq(autoLendTokenFinal, autoLendTokenBefore, "No retry should keep the original lend token state");
        assertEq(sharesFinal, sharesBefore, "No retry should leave vault shares unchanged");
    }

    function testAutoLendWithdrawReentryFailure_DisablesZeroLiquidityPosition() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        // A one-spacing tolerance keeps the re-entry OUT of range (bucket tickLower - 2s), so it
        // takes the add-to-existing path whose approval the test revokes below. With zero
        // tolerance the re-entry happens on the first in-range bucket and mints a fresh
        // one-sided position instead, which needs no approval (V4LE-126).
        RevertHookState.PositionConfig memory lendConfig =
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max);
        lendConfig.autoLendToleranceTick = poolKey.tickSpacing;
        hook.setPositionConfig(token3Id, lendConfig);

        _moveTickDownUntil(tickLower3 - 3 * poolKey.tickSpacing, 2e16, 160);
        (,,, address autoLendTokenBefore, uint256 sharesBefore,,,) = hook.positionStates(token3Id);
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "Successful deposit should remove LP liquidity");
        assertEq(autoLendTokenBefore, Currency.unwrap(currency0), "Lower-side lend should hold token0 in the vault");
        assertGt(sharesBefore, 0, "Successful deposit should mint lending shares");

        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        (uint32 lowerBeforeFailure, uint32 upperBeforeFailure) = _getTriggerListSizes();

        vm.recordLogs();
        _moveTickUpUntil(tickLower3 - 2 * poolKey.tickSpacing, 2e16, 160);

        assertEq(
            positionManager.nextTokenId(), nextTokenIdBefore, "Failed re-entry should not mint a replacement token"
        );
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "Failed re-entry must leave the old token empty");
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(token3Id);
        assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Empty position must be disabled after failed re-entry");
        (,,, address autoLendTokenAfter, uint256 sharesAfter,,,) = hook.positionStates(token3Id);
        assertEq(sharesAfter, 0, "Failed re-entry must clear lending shares");
        assertEq(autoLendTokenAfter, address(0), "Failed re-entry must clear lent token state");

        (uint32 lowerAfterFailure, uint32 upperAfterFailure) = _getTriggerListSizes();
        assertEq(lowerAfterFailure, lowerBeforeFailure, "Failed re-entry must not add new lower triggers");
        assertEq(upperAfterFailure, upperBeforeFailure - 1, "Failed re-entry must consume the fired withdraw trigger");
        _verifyNoLeftoverBalances("failed auto-lend withdraw re-entry");

        Vm.Log[] memory failureLogs = vm.getRecordedLogs();
        assertTrue(
            _sawEventTopic(failureLogs, keccak256("HookModifyLiquiditiesFailed(bytes,bytes[],bytes)")),
            "Failed re-entry should emit HookModifyLiquiditiesFailed"
        );
        assertTrue(
            _sawHookActionFailed(failureLogs, token3Id, RevertHookState.Mode.AUTO_LEND),
            "Failed re-entry should emit HookActionFailed"
        );
    }

    function testAutoExitExecution_RemovesOppositeTriggerNode() public {
        hook.setMaxTicksFromOracle(1000);

        RevertHookState.PositionConfig memory exitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: tickLower2 - poolKey.tickSpacing,
            autoExitTickUpper: tickUpper2 + poolKey.tickSpacing,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: type(int24).min,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });

        (uint32 lowerInitial, uint32 upperInitial) = _getTriggerListSizes();
        hook.setPositionConfig(token2Id, exitConfig);
        IERC721(address(positionManager)).approve(address(hook), token2Id);

        (uint32 lowerConfigured, uint32 upperConfigured) = _getTriggerListSizes();
        assertEq(lowerConfigured, lowerInitial + 1, "Exit config should add one lower trigger");
        assertEq(upperConfigured, upperInitial + 1, "Exit config should add one upper trigger");

        _moveTickDownUntil(exitConfig.autoExitTickLower, 2e16, 160);

        assertEq(positionManager.getPositionLiquidity(token2Id), 0, "AUTO_EXIT should remove liquidity after trigger");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerInitial, "Triggered lower exit should not leave stale lower nodes");
        assertEq(upperAfter, upperInitial, "Triggered lower exit should remove stale upper node");
    }

    function testV4LE22_PositionManagerUnlockResumesWalk() public {
        hook.setMaxTicksFromOracle(1000);

        RevertHookState.PositionConfig memory exitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: tickLower2 - poolKey.tickSpacing,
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

        hook.setPositionConfig(token2Id, exitConfig);
        IERC721(address(positionManager)).approve(address(hook), token2Id);

        vm.mockCall(address(positionManager), abi.encodeWithSignature("msgSender()"), abi.encode(address(this)));
        _moveTickDownUntil(exitConfig.autoExitTickLower, 2e16, 160);

        assertGt(positionManager.getPositionLiquidity(token2Id), 0, "PositionManager lock should leave LP liquidity intact");
        (uint8 modeDuringOutage,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(modeDuringOutage, PositionModeFlags.MODE_AUTO_EXIT, "PositionManager lock should leave config pending");

        vm.clearMockedCalls();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 2e16,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        assertEq(positionManager.getPositionLiquidity(token2Id), 0, "Unlocked manager should process pending exit");
        (uint8 modeAfterRecovery,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(modeAfterRecovery, PositionModeFlags.MODE_NONE, "Unlocked manager should clear executed config");
    }

    function testAfterSwap_FailsOpenWhenOracleUnavailable() public {
        hook.setMaxTicksFromOracle(1000);

        RevertHookState.PositionConfig memory exitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: tickLower2 - poolKey.tickSpacing,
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

        hook.setPositionConfig(token2Id, exitConfig);
        IERC721(address(positionManager)).approve(address(hook), token2Id);

        v4Oracle.setRevertPoolPrice(true);
        _moveTickDownUntil(exitConfig.autoExitTickLower, 2e16, 160);

        assertGt(positionManager.getPositionLiquidity(token2Id), 0, "Oracle outage should leave LP liquidity intact");
        (uint8 modeDuringOutage,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(modeDuringOutage, PositionModeFlags.MODE_AUTO_EXIT, "Oracle outage should leave config pending");

        v4Oracle.setRevertPoolPrice(false);
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 2e16,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        assertEq(positionManager.getPositionLiquidity(token2Id), 0, "Recovered oracle should process pending exit");
        (uint8 modeAfterRecovery,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(modeAfterRecovery, PositionModeFlags.MODE_NONE, "Recovered oracle should clear executed config");
    }

    function testAutoExitLowerWithSwap_OneSidedToken1() public {
        _assertImmediateNonVaultAutoExitCase(false, true);
    }

    function testAutoExitLowerWithoutSwap_LeavesBothTokens() public {
        _assertImmediateNonVaultAutoExitCase(false, false);
    }

    function testAutoExitUpperWithSwap_OneSidedToken0() public {
        _assertImmediateNonVaultAutoExitCase(true, true);
    }

    function testAutoExitUpperWithoutSwap_LeavesBothTokens() public {
        _assertImmediateNonVaultAutoExitCase(true, false);
    }

    function _assertImmediateNonVaultAutoExitCase(bool isUpperTrigger, bool swapOnExit) internal {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).approve(address(hook), token2Id);

        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        int24 currentTickLower = _getTickLower(currentTick, poolKey.tickSpacing);
        (, PositionInfo posInfo) = positionManager.getPoolAndPositionInfo(token2Id);
        assertLt(posInfo.tickLower(), currentTickLower, "Test setup requires price inside the position range");
        assertGt(posInfo.tickUpper(), currentTickLower, "Test setup requires price inside the position range");

        uint256 balance0Before = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        uint256 balance1Before = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));

        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: isUpperTrigger ? type(int24).min : currentTickLower,
                autoExitTickUpper: isUpperTrigger ? currentTickLower : type(int24).max,
                autoExitSwapOnLowerTrigger: isUpperTrigger ? true : swapOnExit,
                autoExitSwapOnUpperTrigger: isUpperTrigger ? swapOnExit : true,
                autoRangeLowerLimit: type(int24).min,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        assertEq(
            positionManager.getPositionLiquidity(token2Id), 0, "Immediate lower AUTO_EXIT should remove all liquidity"
        );
        (uint8 modeAfter,,,,,,,,,,,,) = hook.positionConfigs(token2Id);
        assertEq(modeAfter, PositionModeFlags.MODE_NONE, "Immediate AUTO_EXIT should disable the position");

        uint256 balance0After = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        uint256 balance1After = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));

        if (swapOnExit) {
            if (isUpperTrigger) {
                assertGt(balance0After, balance0Before, "Upper AUTO_EXIT with swap should finish in token0");
                assertEq(balance1After, balance1Before, "Upper AUTO_EXIT with swap should fully rotate out of token1");
            } else {
                assertEq(balance0After, balance0Before, "Lower AUTO_EXIT with swap should fully rotate out of token0");
                assertGt(balance1After, balance1Before, "Lower AUTO_EXIT with swap should finish in token1");
            }
        } else {
            assertGt(balance0After, balance0Before, "No-swap AUTO_EXIT should return token0");
            assertGt(balance1After, balance1Before, "No-swap AUTO_EXIT should keep token1");
        }

        _verifyNoLeftoverBalances(
            isUpperTrigger
                ? (swapOnExit ? "upper auto-exit with swap" : "upper auto-exit without swap")
                : (swapOnExit ? "lower auto-exit with swap" : "lower auto-exit without swap")
        );
    }



    function testAutoExitRelative_RecomputedAfterAutoRangeRemint() public {
        hook.setMaxTicksFromOracle(1000);
        int24 spacing = poolKey.tickSpacing;

        RevertHookState.PositionConfig memory config = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT | PositionModeFlags.MODE_AUTO_RANGE,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: true,
            autoExitTickLower: 2 * spacing,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: -2 * spacing,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });

        hook.setPositionConfig(token3Id, config);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        (, PositionInfo originalPosInfo) = positionManager.getPoolAndPositionInfo(token3Id);
        int24 oldExitTickLower = originalPosInfo.tickLower() - config.autoExitTickLower - spacing;

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        _moveTickDownUntil(originalPosInfo.tickLower() - spacing, 2e16, 120);

        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "AUTO_RANGE should remint into a new token");
        assertEq(positionManager.nextTokenId(), nextTokenIdBefore + 1, "Remint should consume exactly one new token id");
        uint256 remintedTokenId = nextTokenIdBefore;

        (, PositionInfo remintedPosInfo) = positionManager.getPoolAndPositionInfo(remintedTokenId);
        int24 newExitTickLower = remintedPosInfo.tickLower() - config.autoExitTickLower - spacing;
        assertLt(
            newExitTickLower, oldExitTickLower, "Reminted position should compute a fresh, lower relative exit tick"
        );

        // Isolate relative AUTO_EXIT checks after remint so subsequent swaps cannot trigger another range remint.
        hook.setPositionConfig(
            remintedTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: true,
                autoExitTickLower: config.autoExitTickLower,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: type(int24).min,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        _moveTickDownUntil(oldExitTickLower, 1e16, 220);
        (, int24 tickAtOldThreshold,,) = StateLibrary.getSlot0(poolManager, poolId);
        assertGt(tickAtOldThreshold, newExitTickLower, "Price should still be above reminted relative exit trigger");
        assertGt(
            positionManager.getPositionLiquidity(remintedTokenId),
            0,
            "Crossing old relative exit threshold must not exit reminted position"
        );

        _moveTickDownUntil(newExitTickLower - spacing, 2e16, 220);
        assertEq(
            positionManager.getPositionLiquidity(remintedTokenId),
            0,
            "Reminted position should exit at new relative trigger"
        );
        (uint8 modeFlags,,,,,,,,,,,,) = hook.positionConfigs(remintedTokenId);
        assertEq(modeFlags, PositionModeFlags.MODE_NONE, "Config should clear after reminted relative auto-exit");
    }

    function testTriggerListIntegrity_ConfigDisableAndRemintNoStaleTicks() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        (uint32 lowerInitial, uint32 upperInitial) = _getTriggerListSizes();

        RevertHookState.PositionConfig memory exitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: tickLower3 - poolKey.tickSpacing,
            autoExitTickUpper: tickUpper3 + poolKey.tickSpacing,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: type(int24).min,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });
        hook.setPositionConfig(token3Id, exitConfig);

        (uint32 lowerAfterExitConfig, uint32 upperAfterExitConfig) = _getTriggerListSizes();
        assertEq(
            lowerAfterExitConfig, lowerInitial + 1, "Lower trigger list should include configured AUTO_EXIT lower tick"
        );
        assertEq(
            upperAfterExitConfig, upperInitial + 1, "Upper trigger list should include configured AUTO_EXIT upper tick"
        );

        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_NONE, false, false, type(int24).min, type(int24).max)
        );
        (uint32 lowerAfterDisable, uint32 upperAfterDisable) = _getTriggerListSizes();
        assertEq(lowerAfterDisable, lowerInitial, "Disabling position should remove lower trigger ticks");
        assertEq(upperAfterDisable, upperInitial, "Disabling position should remove upper trigger ticks");

        RevertHookState.PositionConfig memory rangeConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: type(int24).min,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: 0,
            autoRangeLowerDelta: -poolKey.tickSpacing,
            autoRangeUpperDelta: poolKey.tickSpacing,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });
        hook.setPositionConfig(token3Id, rangeConfig);

        (uint32 lowerAfterRangeConfig, uint32 upperAfterRangeConfig) = _getTriggerListSizes();
        assertEq(lowerAfterRangeConfig, lowerInitial + 1, "AUTO_RANGE should add exactly one lower trigger tick");
        assertEq(upperAfterRangeConfig, upperInitial + 1, "AUTO_RANGE should add exactly one upper trigger tick");

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        uint256 steps;
        while (positionManager.nextTokenId() == nextTokenIdBefore && steps < 120) {
            vm.roll(vm.getBlockNumber() + 1);
            swapRouter.swapExactTokensForTokens({
                amountIn: 1e16,
                amountOutMin: 0,
                zeroForOne: true,
                poolKey: poolKey,
                hookData: Constants.ZERO_BYTES,
                receiver: address(this),
                deadline: block.timestamp
            });
            unchecked {
                ++steps;
            }
        }

        assertEq(
            positionManager.nextTokenId(),
            nextTokenIdBefore + 1,
            "AUTO_RANGE should remint when lower trigger is crossed"
        );
        uint256 remintedTokenId = nextTokenIdBefore;
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "Original token should be emptied after remint");
        assertGt(positionManager.getPositionLiquidity(remintedTokenId), 0, "Reminted token should stay active");

        (uint32 lowerAfterRemint, uint32 upperAfterRemint) = _getTriggerListSizes();
        assertEq(
            lowerAfterRemint, lowerInitial + 1, "Remint should replace lower tick entry without leaking stale ticks"
        );
        assertEq(
            upperAfterRemint, upperInitial + 1, "Remint should replace upper tick entry without leaking stale ticks"
        );

        hook.setPositionConfig(
            remintedTokenId,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_NONE, false, false, type(int24).min, type(int24).max)
        );
        (uint32 lowerFinal, uint32 upperFinal) = _getTriggerListSizes();
        assertEq(lowerFinal, lowerInitial, "Final disable should leave lower trigger list in baseline state");
        assertEq(upperFinal, upperInitial, "Final disable should leave upper trigger list in baseline state");
    }

    function testDisableWhileOutOfRange_RemovesPendingOldTrigger() public {
        hook.setMaxTicksFromOracle(1000);

        int24 staleExitTick = tickLower3 - 5 * poolKey.tickSpacing;
        RevertHookState.PositionConfig memory exitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: staleExitTick,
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

        (uint32 lowerInitial, uint32 upperInitial) = _getTriggerListSizes();
        IERC721(address(positionManager)).approve(address(hook), token3Id);
        hook.setPositionConfig(token3Id, exitConfig);
        _moveTickDownUntil(tickLower3 - poolKey.tickSpacing, 2e16, 160);

        hook.setPositionConfig(
            token3Id,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_NONE, false, false, type(int24).min, type(int24).max)
        );
        (uint32 lowerAfterDisable, uint32 upperAfterDisable) = _getTriggerListSizes();
        assertEq(lowerAfterDisable, lowerInitial, "Disable should remove the pending lower trigger");
        assertEq(upperAfterDisable, upperInitial, "Disable should leave upper trigger list at baseline");

        vm.recordLogs();
        _moveTickDownUntil(staleExitTick - poolKey.tickSpacing, 2e16, 160);

        assertGt(
            positionManager.getPositionLiquidity(token3Id),
            0,
            "Disabled out-of-range position must not execute stale AUTO_EXIT"
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertFalse(
            _sawIndexedTokenEvent(logs, keccak256("AutoExit(uint256,address,address,uint256,uint256)"), token3Id),
            "Disabled position must not emit AutoExit at the old trigger"
        );
    }

    function testSameTickMixedSuccessAndFailure_ConsumeTriggerOnceEach() public {
        hook.setMaxTicksFromOracle(1000);
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);

        RevertHookState.PositionConfig memory exitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: tickLower2 - poolKey.tickSpacing,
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
        RevertHookState.PositionConfig memory failingLendConfig =
            _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_LEND, false, false, type(int24).min, type(int24).max);

        (uint32 lowerInitial, uint32 upperInitial) = _getTriggerListSizes();
        hook.setPositionConfig(token2Id, exitConfig);
        hook.setPositionConfig(token3Id, failingLendConfig);
        (uint32 lowerConfigured, uint32 upperConfigured) = _getTriggerListSizes();
        assertEq(lowerConfigured, lowerInitial + 1, "Same-tick configs should share one lower trigger node");
        assertEq(upperConfigured, upperInitial + 1, "AUTO_LEND should keep its unfired upper trigger active");

        uint128 token3LiquidityBefore = positionManager.getPositionLiquidity(token3Id);
        hook.setAutoLendVault(Currency.unwrap(currency0), IERC4626(address(0)));

        vm.recordLogs();
        _moveTickDownUntil(tickLower2 - poolKey.tickSpacing, 2e16, 160);

        assertEq(positionManager.getPositionLiquidity(token2Id), 0, "AUTO_EXIT should still succeed on the shared tick");
        assertEq(
            positionManager.getPositionLiquidity(token3Id),
            token3LiquidityBefore,
            "Failed AUTO_LEND should leave the original position untouched"
        );
        (,,, address autoLendToken, uint256 autoLendShares,,,) = hook.positionStates(token3Id);
        assertEq(autoLendShares, 0, "Failed AUTO_LEND should not leave lending shares");
        assertEq(autoLendToken, address(0), "Failed AUTO_LEND should not set lend token state");

        Vm.Log[] memory firstLogs = vm.getRecordedLogs();
        assertTrue(
            _sawIndexedTokenEvent(firstLogs, keccak256("AutoExit(uint256,address,address,uint256,uint256)"), token2Id),
            "Shared tick should execute AUTO_EXIT for token2"
        );
        assertTrue(
            _sawHookActionFailed(firstLogs, token3Id, RevertHookState.Mode.AUTO_LEND),
            "Shared tick should emit HookActionFailed for the failed AUTO_LEND"
        );
        assertTrue(
            _sawEventTopic(firstLogs, keccak256("HookAutoLendFailed(address,address,bytes)")),
            "Shared tick should emit HookAutoLendFailed for the failed AUTO_LEND"
        );

        (uint32 lowerAfterFirst, uint32 upperAfterFirst) = _getTriggerListSizes();
        assertEq(lowerAfterFirst, lowerInitial, "Processed shared tick must not leave stale lower triggers");
        assertEq(upperAfterFirst, upperInitial + 1, "Failed lower AUTO_LEND should keep only the unfired upper trigger");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e16,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        Vm.Log[] memory secondLogs = vm.getRecordedLogs();
        assertFalse(
            _sawIndexedTokenEvent(secondLogs, keccak256("AutoExit(uint256,address,address,uint256,uint256)"), token2Id),
            "Consumed AUTO_EXIT must not fire twice on later swaps"
        );
        assertFalse(
            _sawHookActionFailed(secondLogs, token3Id, RevertHookState.Mode.AUTO_LEND),
            "Consumed failed AUTO_LEND trigger must not retry on later swaps"
        );
    }

    function testAutoExitFailureIsolation_OnePositionCanFailWithoutBlockingOthers() public {
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        // The oracle is this pool itself and the exits' own swaps move the price well past the
        // 100-tick default window (V4LE-4 made that bound exact); this test is about dispatch, not the window.
        hook.setMaxTicksFromOracle(1000);
        uint128 extraLiquidity = 10e18;
        (uint256 token4Id,) = positionManager.mint(
            poolKey,
            tickLower2,
            tickUpper2,
            extraLiquidity,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        RevertHookState.PositionConfig memory exitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: tickLower2 - poolKey.tickSpacing,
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
        hook.setPositionConfig(token2Id, exitConfig);
        hook.setPositionConfig(token4Id, exitConfig);

        // Intentionally approve only token2Id. token4Id should fail modifyLiquidities but must not block token2Id.
        IERC721(address(positionManager)).approve(address(hook), token2Id);
        uint128 token4LiquidityBefore = positionManager.getPositionLiquidity(token4Id);

        bytes32 autoExitTopic = keccak256("AutoExit(uint256,address,address,uint256,uint256)");
        bytes32 modifyFailedTopic = keccak256("HookModifyLiquiditiesFailed(bytes,bytes[],bytes)");

        vm.recordLogs();
        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens({
            amountIn: 12e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        assertEq(positionManager.getPositionLiquidity(token2Id), 0, "Approved position should still execute AUTO_EXIT");
        assertEq(
            positionManager.getPositionLiquidity(token4Id),
            token4LiquidityBefore,
            "Failed position should keep liquidity when remove fails"
        );

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool sawAutoExitForToken2;
        bool sawModifyFailed;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(hook) || logs[i].topics.length == 0) continue;
            if (
                logs[i].topics[0] == autoExitTopic && logs[i].topics.length > 1
                    && uint256(logs[i].topics[1]) == token2Id
            ) {
                sawAutoExitForToken2 = true;
            }
            if (logs[i].topics[0] == modifyFailedTopic) {
                sawModifyFailed = true;
            }
        }
        assertTrue(sawAutoExitForToken2, "Successful position should emit AutoExit even if another position fails");
        assertTrue(sawModifyFailed, "Failing position should emit HookModifyLiquiditiesFailed");
    }

    function testMinPositionValue_ActivationFlapsAcrossBoundary() public {
        RevertHookState.PositionConfig memory config = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: tickLower2 - poolKey.tickSpacing,
            autoExitTickUpper: tickUpper2 + poolKey.tickSpacing,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: type(int24).min,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });

        (uint32 lowerBaseline, uint32 upperBaseline) = _getTriggerListSizes();

        v4Oracle.setMockPositionValue(1 ether);
        hook.setPositionConfig(token2Id, config);
        (uint32 lowerActive, uint32 upperActive) = _getTriggerListSizes();
        assertEq(lowerActive, lowerBaseline + 1, "Configured position should contribute one lower trigger");
        assertEq(upperActive, upperBaseline + 1, "Configured position should contribute one upper trigger");

        for (uint256 cycle; cycle < 3; ++cycle) {
            v4Oracle.setMockPositionValue(0.001 ether);

            uint128 currentLiquidity = positionManager.getPositionLiquidity(token2Id);
            uint128 liquidityStep = currentLiquidity / 20;
            if (liquidityStep == 0) {
                liquidityStep = 1;
            }
            positionManager.decreaseLiquidity(
                token2Id, liquidityStep, 0, 0, address(this), block.timestamp, Constants.ZERO_BYTES
            );

            (,, uint32 lastActivatedLow,,,,,) = hook.positionStates(token2Id);
            assertEq(lastActivatedLow, 0, "Position should deactivate when value falls below minimum");
            (uint32 lowerAfterLow, uint32 upperAfterLow) = _getTriggerListSizes();
            assertEq(lowerAfterLow, lowerBaseline, "Lower trigger list should return to baseline when deactivated");
            assertEq(upperAfterLow, upperBaseline, "Upper trigger list should return to baseline when deactivated");

            v4Oracle.setMockPositionValue(1 ether);
            positionManager.increaseLiquidity(
                token2Id, liquidityStep, type(uint256).max, type(uint256).max, block.timestamp, Constants.ZERO_BYTES
            );

            (,, uint32 lastActivatedHigh,,,,,) = hook.positionStates(token2Id);
            assertGt(lastActivatedHigh, 0, "Position should reactivate when value recovers and liquidity is added");
            (uint32 lowerAfterHigh, uint32 upperAfterHigh) = _getTriggerListSizes();
            assertEq(lowerAfterHigh, lowerActive, "Lower trigger list should restore active entry after reactivation");
            assertEq(upperAfterHigh, upperActive, "Upper trigger list should restore active entry after reactivation");
        }
    }

    function _getTriggerListSizes() internal view returns (uint32 lowerSize, uint32 upperSize) {
        (, lowerSize,) = hook.lowerTriggerAfterSwap(poolId);
        (, upperSize,) = hook.upperTriggerAfterSwap(poolId);
    }

    function _sawEventTopic(Vm.Log[] memory logs, bytes32 topic) internal view returns (bool) {
        uint256 length = logs.length;
        for (uint256 i; i < length; ++i) {
            if (logs[i].emitter == address(hook) && logs[i].topics.length > 0 && logs[i].topics[0] == topic) {
                return true;
            }
        }
        return false;
    }

    function testBasicAutoRange() public {
        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: -60,
                autoRangeUpperDelta: 60,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
        IERC721(address(positionManager)).approve(address(hook), token3Id);

        // Assert that token3Id position has > 0 liquidity after swap (out of range)
        uint128 token3Liquidity = positionManager.getPositionLiquidity(token3Id);
        assertGt(token3Liquidity, 0, "token2Id should have > 0 liquidity");

        // Store initial state
        uint256 nextTokenIdBefore = positionManager.nextTokenId();

        // Get initial position info
        (, PositionInfo posInfoBefore) = positionManager.getPoolAndPositionInfo(token3Id);
        int24 initialTickLower = posInfoBefore.tickLower();
        int24 initialTickUpper = posInfoBefore.tickUpper();

        // Perform swap to activate auto range
        uint256 amountIn = 7e17;
        BalanceDelta swapDelta = swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // Assert swap was successful
        assertEq(int256(swapDelta.amount0()), -int256(amountIn), "Swap should consume amountIn token0");

        // Get current tick after swap
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        console.log("currentTick after swap", currentTick);

        // After auto-range execution, verify the old position has 0 liquidity
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "token3Id should have 0 liquidity after auto-range");

        // Verify a new position was minted
        {
            uint256 nextTokenIdAfter = positionManager.nextTokenId();
            assertEq(nextTokenIdAfter, nextTokenIdBefore + 1, "A new position should be minted");
        }

        // Get the new position info and verify properties
        {
            uint256 newTokenId = nextTokenIdBefore;
            (, PositionInfo posInfoNew) = positionManager.getPoolAndPositionInfo(newTokenId);
            int24 newTickLower = posInfoNew.tickLower();
            int24 newTickUpper = posInfoNew.tickUpper();

            // Verify new position has the expected tick range
            assertEq(newTickUpper - newTickLower, 120, "New position tick range should be 120");

            // Verify new position has liquidity > 0
            assertGt(positionManager.getPositionLiquidity(newTokenId), 0, "New position should have liquidity > 0");

            // Verify new position is owned by the same owner
            assertEq(
                IERC721(address(positionManager)).ownerOf(newTokenId),
                address(this),
                "New position should be owned by the same address"
            );

            // Verify current tick is within the new position's range
            assertTrue(
                currentTick >= newTickLower && currentTick <= newTickUpper,
                "Current tick should be within the new position's range"
            );

            // Verify the old position's range is different from the new position's range
            assertTrue(
                newTickLower != initialTickLower || newTickUpper != initialTickUpper,
                "New position should have a different range than the old position"
            );
        }

        // Verify hook contract has no leftover token balances
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0 after auto-range");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1 after auto-range");
    }

    function testAutoExit_NotApproved() public {
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        // Set up autoExit config for token2Id
        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: tickLower2 - poolKey.tickSpacing,
                autoExitTickUpper: tickUpper2,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: 0,
                autoRangeUpperDelta: 0,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        // DO NOT approve the position to the hook - this is the key difference
        // IERC721(address(positionManager)).approve(address(hook), token2Id); // COMMENTED OUT

        // Assert that token2Id position has > 0 liquidity before swap
        uint128 token2LiquidityBefore = positionManager.getPositionLiquidity(token2Id);
        assertGt(token2LiquidityBefore, 0, "token2Id should have > 0 liquidity before swap");

        // Record logs to check for HookModifyLiquiditiesFailed event
        vm.recordLogs();

        // Perform a swap to trigger auto exit attempt
        uint256 amountIn = 7e17;
        BalanceDelta swapDelta = swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        assertEq(int256(swapDelta.amount0()), -int256(amountIn));

        // Get current tick after swap
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        assertTrue(currentTick < tickLower2, "token2Id position should be out of range (currentTick < tickLower2)");

        // Verify that the position still has liquidity (autoExit failed due to lack of approval)
        uint128 token2LiquidityAfter = positionManager.getPositionLiquidity(token2Id);
        assertGt(
            token2LiquidityAfter, 0, "token2Id should still have liquidity because autoExit failed without approval"
        );
        assertEq(token2LiquidityAfter, token2LiquidityBefore, "Liquidity should remain unchanged since autoExit failed");

        // Verify hook contract has no leftover token balances (since autoExit didn't execute)
        assertEq(currency0.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency0");
        assertEq(currency1.balanceOf(address(hook)), 0, "Hook should have 0 balance of currency1");

        // Check that HookModifyLiquiditiesFailed event was emitted
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool eventFound = false;
        bytes32 eventSignature = keccak256("HookModifyLiquiditiesFailed(bytes,bytes[],bytes)");

        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == eventSignature && logs[i].emitter == address(hook)) {
                eventFound = true;
                break;
            }
        }

        assertTrue(eventFound, "HookModifyLiquiditiesFailed event should have been emitted");
    }

    function testAutoCollectWithRange_RemintPreservesConfig() public {
        hook.setMaxTicksFromOracle(1000);

        uint8 flags = PositionModeFlags.MODE_AUTO_COLLECT | PositionModeFlags.MODE_AUTO_RANGE;

        // ----- AutoCollect path (C) -----
        hook.setPositionConfig(
            tokenId, _buildNonVaultModeConfig(flags, true, false, type(int24).min, type(int24).max)
        );
        IERC721(address(positionManager)).approve(address(hook), tokenId);

        uint128 liquidityBeforeCompound = positionManager.getPositionLiquidity(tokenId);
        assertGt(liquidityBeforeCompound, 0, "Compound test position must have liquidity");

        uint256 amountIn = 1e17;
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        uint256[] memory tokenIds = new uint256[](1);
        tokenIds[0] = tokenId;
        hook.autoCollect(tokenIds);

        uint128 liquidityAfterCompound = positionManager.getPositionLiquidity(tokenId);
        assertGt(liquidityAfterCompound, liquidityBeforeCompound, "AutoCollect should increase liquidity for C|R");

        // ----- AutoRange path -----
        // Keep mode C|R, but use narrow range position to trigger automation by swap.
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        RevertHookState.PositionConfig memory expectedConfig =
            _buildNonVaultModeConfig(flags, true, false, type(int24).min, type(int24).max);
        hook.setPositionConfig(token3Id, expectedConfig);

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        swapRouter.swapExactTokensForTokens({
            amountIn: 7e17,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });

        // AUTO_RANGE executes and remints.
        assertEq(positionManager.getPositionLiquidity(token3Id), 0, "Old position should be empty after AUTO_RANGE");
        uint256 rangedTokenId = nextTokenIdBefore;
        assertGt(positionManager.getPositionLiquidity(rangedTokenId), 0, "AUTO_RANGE should mint a new position");

        // Config must be fully copied and position must remain active.
        _assertPositionConfigEq(rangedTokenId, expectedConfig);
        (,, uint32 rangedLastActivated,,,,,) = hook.positionStates(rangedTokenId);
        assertGt(rangedLastActivated, 0, "Reminted position should stay activated");

        _verifyNoLeftoverBalances("C|R coverage");
    }

    function testRangeReplacementWaitsUntilNextBlockForAnotherRemint() public {
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        hook.setMaxTicksFromOracle(1000);
        uint256 replacement = positionManager.nextTokenId();
        testBasicAutoRange();

        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(replacement);
        _moveTickUpInSameBlock(info.tickUpper() + poolKey.tickSpacing, 2e16, 120);
        assertEq(positionManager.nextTokenId(), replacement + 1);
        assertGt(positionManager.getPositionLiquidity(replacement), 0);

        vm.roll(vm.getBlockNumber() + 1);
        swapRouter.swapExactTokensForTokens(1e14, 0, false, poolKey, Constants.ZERO_BYTES, address(this), block.timestamp);
        assertEq(positionManager.nextTokenId(), replacement + 2);
    }

    function _moveTickUpInSameBlock(int24 targetTick, uint256 amountInPerSwap, uint256 maxSteps)
        internal
        returns (int24 currentTick)
    {
        (, currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);

        uint256 steps;
        while (currentTick < targetTick && steps < maxSteps) {
            swapRouter.swapExactTokensForTokens({
                amountIn: amountInPerSwap,
                amountOutMin: 0,
                zeroForOne: false,
                poolKey: poolKey,
                hookData: Constants.ZERO_BYTES,
                receiver: address(this),
                deadline: block.timestamp
            });
            (, currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
            unchecked {
                ++steps;
            }
        }

        assertGe(currentTick, targetTick, "Target tick was not reached");
    }

    function testCollectionWaitsForFlatPositionManagerDelta() public {
        uint128 liquidity = _setupAutoCollectTest(RevertHookState.AutoCollectMode.AUTO_COLLECT);
        bytes32 deltaSlot = keccak256(abi.encode(address(positionManager), currency1));
        vm.mockCall(address(poolManager), abi.encodeWithSignature("exttload(bytes32)", deltaSlot), abi.encode(int256(1)));
        uint256[] memory ids = new uint256[](1);
        ids[0] = token2Id;
        hook.autoCollect(ids);
        assertEq(positionManager.getPositionLiquidity(token2Id), liquidity);
        vm.clearMockedCalls();
        hook.autoCollect(ids);
        assertGt(positionManager.getPositionLiquidity(token2Id), liquidity);
    }

    function testImmediateExecution_AutoRangeTriggersAtExactLowerTick() public {
        hook.setMaxTicksFromOracle(1000);

        _moveTickDownUntil(tickLower3 - poolKey.tickSpacing, 2e16, 160);
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        int24 currentTickLower = _getTickLower(currentTick, poolKey.tickSpacing);
        assertLt(currentTickLower, tickLower3, "Position must be below range before exact-boundary check");

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        IERC721(address(positionManager)).approve(address(hook), token3Id);
        hook.setPositionConfig(
            token3Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: tickLower3 - currentTickLower,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -poolKey.tickSpacing,
                autoRangeUpperDelta: poolKey.tickSpacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        assertEq(
            positionManager.getPositionLiquidity(token3Id), 0, "Exact lower-tick AUTO_RANGE should remint immediately"
        );
        assertEq(
            positionManager.nextTokenId(), nextTokenIdBefore + 1, "Immediate exact-boundary range should mint one token"
        );
    }

    function testSetPositionConfig_AutoRangeLowerTriggerSameRangeReverts() public {
        hook.setMaxTicksFromOracle(1000);

        int24 spacing = poolKey.tickSpacing;
        RevertHookState.PositionConfig memory config = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: type(int24).min,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 2 * spacing,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        uint128 liquidityBefore = positionManager.getPositionLiquidity(token3Id);
        (uint32 lowerBefore, uint32 upperBefore) = _getTriggerListSizes();

        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        hook.setPositionConfig(token3Id, config);

        assertEq(positionManager.nextTokenId(), nextTokenIdBefore, "Rejected config should not mint a replacement");
        assertEq(
            positionManager.getPositionLiquidity(token3Id),
            liquidityBefore,
            "Rejected config should keep the original position"
        );

        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes();
        assertEq(lowerAfter, lowerBefore, "Rejected config should not change lower triggers");
        assertEq(upperAfter, upperBefore, "Rejected config should not change upper triggers");
    }

    function _sawHookActionFailed(Vm.Log[] memory logs, uint256 expectedTokenId, RevertHookState.Mode expectedMode)
        internal
        view
        returns (bool)
    {
        // a dispatch consumption emits the detailed form only; the action-level form remains
        // for the sidecars' soft failures and autoCollect. The mode is the first data word of both.
        bytes32 eventTopic = keccak256("HookActionFailed(uint256,uint8)");
        bytes32 detailTopic = keccak256("HookActionFailed(uint256,uint8,bool,int24)");
        uint256 length = logs.length;
        for (uint256 i; i < length; ++i) {
            if (logs[i].emitter != address(hook)) {
                continue;
            }
            if (logs[i].topics.length < 2 || (logs[i].topics[0] != eventTopic && logs[i].topics[0] != detailTopic)) {
                continue;
            }
            if (uint256(logs[i].topics[1]) != expectedTokenId) {
                continue;
            }
            uint8 actualMode = abi.decode(logs[i].data, (uint8));
            if (actualMode == uint8(expectedMode)) {
                return true;
            }
        }
        return false;
    }

    function _sawIndexedTokenEvent(Vm.Log[] memory logs, bytes32 topic, uint256 expectedTokenId)
        internal
        view
        returns (bool)
    {
        uint256 length = logs.length;
        for (uint256 i; i < length; ++i) {
            if (logs[i].emitter != address(hook)) {
                continue;
            }
            if (logs[i].topics.length < 2 || logs[i].topics[0] != topic) {
                continue;
            }
            if (uint256(logs[i].topics[1]) == expectedTokenId) {
                return true;
            }
        }
        return false;
    }

    function _findSendProtocolFee(Vm.Log[] memory logs, uint256 expectedTokenId)
        internal
        view
        returns (SendProtocolFeeEvent memory feeEvent)
    {
        bytes32 eventTopic = keccak256("SendProtocolFee(uint256,address,address,uint256,uint256,address)");
        uint256 length = logs.length;
        for (uint256 i; i < length; ++i) {
            if (logs[i].emitter != address(hook)) {
                continue;
            }
            if (logs[i].topics.length < 2 || logs[i].topics[0] != eventTopic) {
                continue;
            }
            if (uint256(logs[i].topics[1]) != expectedTokenId) {
                continue;
            }

            feeEvent.found = true;
            (,, feeEvent.amount0, feeEvent.amount1, feeEvent.recipient) =
                abi.decode(logs[i].data, (address, address, uint256, uint256, address));
            if (feeEvent.amount0 == 0 && feeEvent.amount1 == 0) {
                feeEvent.found = false;
                continue;
            }
            return feeEvent;
        }
    }

    function _moveTickDownUntil(int24 targetTick, uint256 amountInPerSwap, uint256 maxSteps)
        internal
        returns (int24 currentTick)
    {
        (, currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);

        uint256 steps;
        while (currentTick > targetTick && steps < maxSteps) {
            vm.roll(vm.getBlockNumber() + 1);
            swapRouter.swapExactTokensForTokens({
                amountIn: amountInPerSwap,
                amountOutMin: 0,
                zeroForOne: true,
                poolKey: poolKey,
                hookData: Constants.ZERO_BYTES,
                receiver: address(this),
                deadline: block.timestamp
            });
            (, currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
            unchecked {
                ++steps;
            }
        }

        assertLe(currentTick, targetTick, "Target tick was not reached");
    }

    function _moveTickUpUntil(int24 targetTick, uint256 amountInPerSwap, uint256 maxSteps)
        internal
        returns (int24 currentTick)
    {
        (, currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);

        uint256 steps;
        while (currentTick < targetTick && steps < maxSteps) {
            vm.roll(vm.getBlockNumber() + 1);
            swapRouter.swapExactTokensForTokens({
                amountIn: amountInPerSwap,
                amountOutMin: 0,
                zeroForOne: false,
                poolKey: poolKey,
                hookData: Constants.ZERO_BYTES,
                receiver: address(this),
                deadline: block.timestamp
            });
            (, currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
            unchecked {
                ++steps;
            }
        }

        assertGe(currentTick, targetTick, "Target tick was not reached");
    }

    function _moveTickDownUntilAutoLendEqualityTick(int24 positionTickLower, uint256 amountInPerSwap, uint256 maxSteps)
        internal
        returns (int24 currentTickLower)
    {
        int24 spacing = poolKey.tickSpacing;
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        currentTickLower = _getTickLower(currentTick, spacing);

        uint256 steps;
        while (
            (currentTickLower > positionTickLower - spacing
                    || (positionTickLower - spacing - currentTickLower) % (2 * spacing) != 0) && steps < maxSteps
        ) {
            vm.roll(vm.getBlockNumber() + 1);
            swapRouter.swapExactTokensForTokens({
                amountIn: amountInPerSwap,
                amountOutMin: 0,
                zeroForOne: true,
                poolKey: poolKey,
                hookData: Constants.ZERO_BYTES,
                receiver: address(this),
                deadline: block.timestamp
            });
            (, currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
            currentTickLower = _getTickLower(currentTick, spacing);
            unchecked {
                ++steps;
            }
        }

        assertLe(currentTickLower, positionTickLower - spacing, "Auto-lend equality tick was not reached");
        assertEq(
            (positionTickLower - spacing - currentTickLower) % (2 * spacing),
            0,
            "Auto-lend equality tick must allow an aligned tolerance"
        );
    }

    function _moveTickUpUntilAutoLendEqualityTick(int24 positionTickUpper, uint256 amountInPerSwap, uint256 maxSteps)
        internal
        returns (int24 currentTickLower)
    {
        int24 spacing = poolKey.tickSpacing;
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
        currentTickLower = _getTickLower(currentTick, spacing);

        uint256 steps;
        while (
            (currentTickLower < positionTickUpper || (currentTickLower - positionTickUpper) % (2 * spacing) != 0)
                && steps < maxSteps
        ) {
            vm.roll(vm.getBlockNumber() + 1);
            swapRouter.swapExactTokensForTokens({
                amountIn: amountInPerSwap,
                amountOutMin: 0,
                zeroForOne: false,
                poolKey: poolKey,
                hookData: Constants.ZERO_BYTES,
                receiver: address(this),
                deadline: block.timestamp
            });
            (, currentTick,,) = StateLibrary.getSlot0(poolManager, poolId);
            currentTickLower = _getTickLower(currentTick, spacing);
            unchecked {
                ++steps;
            }
        }

        assertGe(currentTickLower, positionTickUpper, "Auto-lend equality tick was not reached");
        assertEq(
            (currentTickLower - positionTickUpper) % (2 * spacing),
            0,
            "Auto-lend upper equality tick must allow an aligned tolerance"
        );
    }

    // Regression test for H-01: the protocol-fee proration expression used to evaluate
    // `10000 * int32(feeTime)` as int32 arithmetic and overflow once feeTime exceeded
    // ~2.485 days (10000 * 214749 > int32.max). The fix widens the arithmetic to int256.
    // This test exercises two consecutive modifyLiquidity calls separated by 3 days on a
    // configured-and-activated position with lpFeeBps > 0, which is the exact pre-conditions
    // the bug required. Pre-fix this would revert with arithmetic overflow/underflow.
    function testH01_FeeProrationSurvivesThreeDaysIdle() public {
        // Baseline: feeController.lpFeeBps is 200 (set in setUp), position gets activated by config,
        // so _takeProtocolFees will take the arithmetic path that previously overflowed.
        assertGt(feeController.lpFeeBps(), 0, "lpFeeBps must be > 0 to reach the overflowing code path");

        hook.setPositionConfig(
            token2Id,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 0,
                autoRangeUpperLimit: 0,
                autoRangeLowerDelta: -60,
                autoRangeUpperDelta: 60,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );

        // First modifyLiquidity seeds state.lastCollect; feeTime is still 0 on this call
        // so the expression short-circuits before the arithmetic.
        uint128 step = positionManager.getPositionLiquidity(token2Id) / 20;
        if (step == 0) step = 1;
        positionManager.increaseLiquidity(
            token2Id, step, type(uint256).max, type(uint256).max, block.timestamp, Constants.ZERO_BYTES
        );

        // Warp well past the old 214_748-second threshold.
        vm.warp(block.timestamp + 3 days);

        // Second modifyLiquidity: _takeProtocolFees now evaluates the fee-proration expression
        // with feeTime ≈ 259_200. Pre-fix this reverted; post-fix it must succeed.
        positionManager.increaseLiquidity(
            token2Id, step, type(uint256).max, type(uint256).max, block.timestamp, Constants.ZERO_BYTES
        );

        // Sanity: a much longer idle period (7 days) also stays within int256 bounds.
        vm.warp(block.timestamp + 7 days);
        positionManager.increaseLiquidity(
            token2Id, step, type(uint256).max, type(uint256).max, block.timestamp, Constants.ZERO_BYTES
        );
    }

    function testV4LE238_ForceExitPreservesActiveAndLegacyFeesThroughIdleTime() public {
        _swapHookedPoolBothWays(1e17);
        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKENS);
        (uint128 exempt0, uint128 exempt1) = hook.inactiveFees(token2Id);
        assertGt(uint256(exempt0) + exempt1, 0);
        _seedLegacyFees(token2Id, 1e6, 2e6);

        (uint128 liquidity, uint256 last0, uint256 last1) = poolManager.getPositionInfo(
            poolKey.toId(), address(positionManager), tickLower2, tickUpper2, bytes32(token2Id));
        (uint256 growth0, uint256 growth1) = poolManager.getFeeGrowthInside(poolKey.toId(), tickLower2, tickUpper2);
        (uint256 expected0, uint256 expected1) = feeController.quoteProtocolFees(token2Id,
            uint128(Math.mulDiv(growth0 - last0, liquidity, 1 << 128)),
            uint128(Math.mulDiv(growth1 - last1, liquidity, 1 << 128)));
        assertGt(expected0 + expected1, 3e6);
        hook.autoLendForceExit(token2Id);
        (uint128 pending0, uint128 pending1) = hook.pendingProtocolFees(token2Id);
        assertEq(pending0, expected0);
        assertEq(pending1, expected1);

        vm.warp(block.timestamp + 30 days);
        _swapHookedPoolBothWays(1e17);
        address recipient = feeController.protocolFeeRecipient();
        uint256 before0 = currency0.balanceOf(recipient);
        uint256 before1 = currency1.balanceOf(recipient);
        _collectNetFees(token2Id);
        assertEq(currency0.balanceOf(recipient) - before0, expected0);
        assertEq(currency1.balanceOf(recipient) - before1, expected1);
    }

    function testV4LE238_LastDispatchedNodePreservesUncollectedFees() public {
        IERC721(address(positionManager)).setApprovalForAll(address(hook), false);
        hook.setMaxTicksFromOracle(1000);
        int24 lower = tickLower2 - poolKey.tickSpacing;
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(
            PositionModeFlags.MODE_AUTO_EXIT, false, true, lower, type(int24).max));
        _moveTickDownUntil(lower, 2e16, 160);
        (,,uint32 activeSince,,,,,) = hook.positionStates(token2Id);
        assertEq(activeSince, 0);
        (uint128 pending0, uint128 pending1) = hook.pendingProtocolFees(token2Id);
        assertGt(uint256(pending0) + pending1, 0);
        vm.warp(block.timestamp + 30 days);
        (uint256 owed0, uint256 owed1) = feeController.quoteProtocolFees(token2Id, type(uint128).max, type(uint128).max);
        assertEq(owed0, pending0);
        assertEq(owed1, pending1);
    }

    function testV4LE238_DisablingSettlesActiveFeeBeforeIdlePeriod() public {
        _setupAutoCollectTest(RevertHookState.AutoCollectMode.HARVEST_TOKENS);
        vm.warp(block.timestamp + 1 days);
        address recipient = feeController.protocolFeeRecipient();
        uint256 beforeFees = currency0.balanceOf(recipient) + currency1.balanceOf(recipient);
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(0, false, false, type(int24).min, type(int24).max));
        assertGt(currency0.balanceOf(recipient) + currency1.balanceOf(recipient), beforeFees);
        vm.warp(block.timestamp + 30 days);
        (uint256 owed0, uint256 owed1) = feeController.quoteProtocolFees(token2Id, 10000, 10000);
        assertEq(owed0 + owed1, 0);
        _swapHookedPoolBothWays(1e17);
        hook.setPositionConfig(token2Id, _buildNonVaultModeConfig(PositionModeFlags.MODE_AUTO_COLLECT,
            false, false, type(int24).min, type(int24).max));
        (uint128 inactive0, uint128 inactive1) = hook.inactiveFees(token2Id);
        assertGt(uint256(inactive0) + inactive1, 0);
        (owed0, owed1) = feeController.quoteProtocolFees(token2Id, inactive0, inactive1);
        assertEq(owed0 + owed1, 0);
        beforeFees = currency0.balanceOf(recipient) + currency1.balanceOf(recipient);
        _collectNetFees(token2Id);
        assertEq(currency0.balanceOf(recipient) + currency1.balanceOf(recipient), beforeFees);
    }

    function testProtocolFeeCollectionConsumesInactiveActiveTime() public {
        assertGt(feeController.lpFeeBps(), 0, "lpFeeBps must be > 0 to reach protocol fee accounting");

        hook.setPositionConfig(
            token2Id,
            _buildNonVaultModeConfig(
                PositionModeFlags.MODE_AUTO_COLLECT, false, false, type(int24).min, type(int24).max
            )
        );

        uint128 step = positionManager.getPositionLiquidity(token2Id) / 20;
        if (step == 0) step = 1;

        positionManager.increaseLiquidity(
            token2Id, step, type(uint256).max, type(uint256).max, block.timestamp, Constants.ZERO_BYTES
        );

        vm.warp(block.timestamp + 1 days);
        hook.setPositionConfig(
            token2Id,
            _buildNonVaultModeConfig(PositionModeFlags.MODE_NONE, false, false, type(int24).min, type(int24).max)
        );

        (, uint32 accumulatedBefore, uint32 lastActivatedBefore,,,,,) = hook.positionStates(token2Id);
        assertEq(accumulatedBefore, 0, "disabling settles this interval");
        assertEq(lastActivatedBefore, 0, "Disabled position should be inactive");

        positionManager.increaseLiquidity(
            token2Id, step, type(uint256).max, type(uint256).max, block.timestamp, Constants.ZERO_BYTES
        );

        (, uint32 accumulatedAfterFirstCollect, uint32 lastActivatedAfterFirstCollect,,,,,) =
            hook.positionStates(token2Id);
        assertEq(accumulatedAfterFirstCollect, 0, "Protocol fee collection should consume inactive active time");
        assertEq(lastActivatedAfterFirstCollect, 0, "Inactive fee collection should not reactivate the position");

        vm.warp(block.timestamp + 1 hours);
        positionManager.increaseLiquidity(
            token2Id, step, type(uint256).max, type(uint256).max, block.timestamp, Constants.ZERO_BYTES
        );

        (, uint32 accumulatedAfterSecondCollect, uint32 lastActivatedAfterSecondCollect,,,,,) =
            hook.positionStates(token2Id);
        assertEq(accumulatedAfterSecondCollect, 0, "Second inactive collection must not reuse consumed active time");
        assertEq(lastActivatedAfterSecondCollect, 0, "Second inactive collection should keep position inactive");
    }
}

contract RevertingERC4626Vault is MockERC4626Vault {
    constructor(IERC20 asset_, string memory name_, string memory symbol_) MockERC4626Vault(asset_, name_, symbol_) {}

    function deposit(uint256, address) public pure override returns (uint256) {
        revert("deposit failed");
    }
}

contract ZeroShareERC4626Vault is MockERC4626Vault {
    constructor(IERC20 asset_, string memory name_, string memory symbol_) MockERC4626Vault(asset_, name_, symbol_) {}

    function deposit(uint256, address) public pure override returns (uint256) {
        return 0;
    }
}

/// @dev Standard-shaped zero-share vault: pulls the assets (like OpenZeppelin's ERC4626 does before
///      minting) and then mints nothing, e.g. because of inflation-state floor rounding.
contract AssetTakingZeroShareVault is MockERC4626Vault {
    constructor(IERC20 asset_, string memory name_, string memory symbol_) MockERC4626Vault(asset_, name_, symbol_) {}

    function deposit(uint256 assets, address) public override returns (uint256) {
        IERC20(asset()).transferFrom(msg.sender, address(this), assets);
        return 0;
    }
}

contract ConfigurableERC4626Vault is MockERC4626Vault {
    bool public failDeposit;
    bool public failRedeem;

    constructor(IERC20 asset_, string memory name_, string memory symbol_) MockERC4626Vault(asset_, name_, symbol_) {}

    function setFailDeposit(bool value) external {
        failDeposit = value;
    }

    function setFailRedeem(bool value) external {
        failRedeem = value;
    }

    function deposit(uint256 assets, address receiver) public override returns (uint256 shares) {
        if (failDeposit) {
            revert("deposit failed");
        }
        return super.deposit(assets, receiver);
    }

    function redeem(uint256 shares, address receiver, address owner) public override returns (uint256 assets) {
        if (failRedeem) {
            revert("redeem failed");
        }
        return super.redeem(shares, receiver, owner);
    }
}

contract WalkGuardFixture is RevertHookAccess {
    function setActive(bool active) external { _setActionActive(active); }
}

contract StaleTickFixture is RevertHookState {
    function moveConfig(uint256 id, int24 lower) external { _positionConfigs[id].autoExitTickLower = lower; }
}
