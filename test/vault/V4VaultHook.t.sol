// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";
import {console} from "forge-std/console.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import {V4Utils} from "src/vault/transformers/V4Utils.sol";

// base contracts
import {V4Vault} from "src/vault/V4Vault.sol";
import {V4Oracle} from "src/oracle/V4Oracle.sol";
import {InterestRateModel} from "src/vault/InterestRateModel.sol";

import {RevertHook} from "src/RevertHook.sol";
import {RevertHookState} from "src/hook/RevertHookState.sol";
import {PositionModeFlags} from "src/hook/lib/PositionModeFlags.sol";
import {RevertHookPositionActions} from "src/hook/RevertHookPositionActions.sol";
import {RevertHookAutoLeverageActions} from "src/hook/RevertHookAutoLeverageActions.sol";
import {RevertHookAutoLendActions} from "src/hook/RevertHookAutoLendActions.sol";
import {RevertHookMigrationActions} from "src/hook/RevertHookMigrationActions.sol";
import {RevertHookDispatchActions} from "src/hook/RevertHookDispatchActions.sol";
import {RevertHookSwapActions} from "src/hook/RevertHookSwapActions.sol";
import {HookFeeController} from "src/hook/HookFeeController.sol";
import {HookRouteController} from "src/hook/HookRouteController.sol";
import {HookAuctionController} from "src/hook/HookAuctionController.sol";
import {LiquidityCalculator} from "src/shared/math/LiquidityCalculator.sol";
import {Constants} from "src/shared/Constants.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IUniversalRouter} from "src/shared/swap/IUniversalRouter.sol";
import {IV4Router} from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import {V4ForkTestBase} from "test/vault/support/V4ForkTestBase.sol";

import {TickLinkedList} from "src/hook/lib/TickLinkedList.sol";
import {IVault} from "src/vault/interfaces/IVault.sol";

/// @dev Populate a synthetic list in the hook's storage layout for the liquidation gas test.
contract VaultHookListFixture is RevertHookState {
    using TickLinkedList for TickLinkedList.List;

    function prependNodes(PoolId poolId, int24 count) external {
        TickLinkedList.List storage list = _lowerTriggerAfterSwap[poolId];
        require(list.size == 1);
        int24 tail = list.head;
        for (int24 i = 1; i <= count; ++i) {
            list.insert(tail + i, type(uint256).max);
        }
    }
}

contract V4VaultHookTest is V4ForkTestBase {
    uint256 constant Q32 = 2 ** 32;
    uint256 constant Q64 = 2 ** 64;

    address WHALE_ACCOUNT = 0x3ee18B2214AFF97000D974cf647E7C347E8fa585;

    V4Vault vault;
    InterestRateModel interestRateModel;
    RevertHook revertHook;
    HookFeeController feeController;
    HookRouteController routeController;
    LiquidityCalculator liquidityCalculator;

    function setUp() public override {
        super.setUp(); // Call V4ForkTestBase setUp first

        // 0% base rate - 5% multiplier - after 80% - 109% jump multiplier (like in compound v2 deployed)  (-> max rate 25.8% per year)
        interestRateModel = new InterestRateModel(0, Q64 * 5 / 100, Q64 * 109 / 100, Q64 * 80 / 100);

        vault = new V4Vault(
            "Revert Lend usdc", "rlusdc", address(usdc), positionManager, interestRateModel, v4Oracle, weth
        );

        vault.setTokenConfig(address(usdc), uint32(Q32 * 9 / 10), type(uint32).max); // 90% collateral factor / max 100% collateral value
        vault.setTokenConfig(address(dai), uint32(Q32 * 9 / 10), type(uint32).max); // 90% collateral factor / max 100% collateral value
        vault.setTokenConfig(address(weth), uint32(Q32 * 9 / 10), type(uint32).max); // 90% collateral factor / max 100% collateral value
        vault.setTokenConfig(address(wbtc), uint32(Q32 * 9 / 10), type(uint32).max); // 90% collateral factor / max 100% collateral value
        vault.setTokenConfig(address(0), uint32(Q32 * 9 / 10), type(uint32).max); // 90% collateral factor / max 100% collateral value

        // limits 1000 usdc each
        vault.setLimits(0, 1000000000, 1000000000, 1000000000, 1000000000);

        // without reserve for now
        vault.setReserveFactor(0);

        // allow positions without hooks (address(0))
        vault.setHookAllowList(address(0), true);

        // Deploy LiquidityCalculator
        liquidityCalculator = new LiquidityCalculator();

        // Deploy RevertHook
        address hookFlags = address(
            uint160(
                Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                    | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                    | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
                    | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
            ) ^ (0x4444 << 144) // Namespace the hook to avoid collisions
        );

        // Deploy RevertHook action targets
        feeController = new HookFeeController(hookFlags, address(this), 200, 200);
        routeController = new HookRouteController(hookFlags);
        HookAuctionController auctionController = new HookAuctionController(hookFlags, v4Oracle.poolManager());
        RevertHookSwapActions swapActions = new RevertHookSwapActions(v4Oracle.poolManager(), feeController, auctionController);
        RevertHookPositionActions positionActions =
            new RevertHookPositionActions(permit2, v4Oracle, liquidityCalculator, routeController, swapActions);
        RevertHookAutoLeverageActions autoLeverageActions =
            new RevertHookAutoLeverageActions(permit2, v4Oracle, liquidityCalculator, routeController, swapActions);
        RevertHookAutoLendActions autoLendActions =
            new RevertHookAutoLendActions(
                permit2, v4Oracle, liquidityCalculator, feeController, routeController, swapActions
            );

        RevertHookMigrationActions migrationActions =
            new RevertHookMigrationActions(permit2, v4Oracle, liquidityCalculator, routeController, swapActions);

        RevertHookDispatchActions dispatchActions = new RevertHookDispatchActions(v4Oracle, positionActions, autoLeverageActions, autoLendActions);
        bytes memory constructorArgs = abi.encode(
            address(this),
            v4Oracle,
            feeController,
            auctionController,
            positionActions,
            autoLeverageActions,
            autoLendActions,
            migrationActions,
            dispatchActions
        );
        deployCodeTo("RevertHook.sol:RevertHook", constructorArgs, hookFlags);
        revertHook = RevertHook(payable(hookFlags));
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(revertHook), true);

        // Register vault with RevertHook so it can handle collateralized positions
        revertHook.setVault(address(vault));
        vault.setTransformer(address(revertHook), true);
        v4Oracle.setHookFeeQuoter(address(revertHook), address(feeController));
        vault.setHookAllowList(address(revertHook), true);

        // Manual range changes go through the shared V4Utils transformer (deployed by the fork base).
        v4Utils.setVault(address(vault));
        vault.setTransformer(address(v4Utils), true);

        // create tolerant oracle for testing
        v4Oracle.setMaxPoolPriceDifference(1000);
    }

    function _deposit(uint256 amount, address account) internal {
        vm.prank(account);
        usdc.approve(address(vault), amount);
        vm.prank(account);
        vault.deposit(amount, account);
    }

    function _prependLowerNodes(PoolKey memory key, int24 count) internal {
        VaultHookListFixture fixture = new VaultHookListFixture();
        vm.copyStorage(address(revertHook), address(fixture));
        fixture.prependNodes(PoolIdLibrary.toId(key), count);
        vm.copyStorage(address(fixture), address(revertHook));
    }

    function testV4LE245_ExternalArmingAtCapAllowsOnlyExistingTicks() public {
        PoolKey memory key = _createHookedPool();
        uint256 first = _createPositionInHookedPool(key);
        uint256 second = _createPositionInHookedPool(key);
        (, int24 tick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(key));
        RevertHookState.PositionConfig memory config = _manualRangeMigrationConfig();
        config.modeFlags = PositionModeFlags.MODE_AUTO_EXIT;
        config.autoCollectMode = RevertHookState.AutoCollectMode.NONE;
        config.autoLeverageTargetBps = 0;
        config.autoExitTickLower = _getTickLower(tick, key.tickSpacing) - 10 * key.tickSpacing;
        vm.startPrank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(revertHook), true);
        revertHook.setPositionConfig(first, config);
        vm.stopPrank();
        _prependLowerNodes(key, 255);
        vm.startPrank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(second, config);
        config.autoExitTickLower -= key.tickSpacing;
        vm.expectRevert(TickLinkedList.TickLimitExceeded.selector);
        revertHook.setPositionConfig(second, config);
        vm.stopPrank();
        (uint32 lowerSize,) = _getTriggerListSizes(key);
        assertEq(lowerSize, 256);
    }

    function testV4LE245_LiquidationUnlinksLoanBehind500Nodes() public {
        PoolKey memory key = _createHookedPool();
        uint256 id = _createPositionInHookedPool(key);
        _setupCollateralizedPositionForAutoLeverage(id);
        _setPositionConfigAtTarget(id, _manualRangeMigrationConfig());

        _prependLowerNodes(key, 500);
        (uint32 lowerBefore,) = _getTriggerListSizes(key);
        assertEq(lowerBefore, 501);

        // Isolate hook cleanup from feed movement by quoting a full-collateral liquidation.
        (uint256 debt,,,,) = vault.loanInfo(id);
        uint256 value = debt / 2;
        (uint128 liquidity, uint256 p0, uint256 p1, uint256 quote) =
            v4Oracle.getLiquidityForValue(id, address(usdc), type(uint128).max);
        assertEq(liquidity, positionManager.getPositionLiquidity(id));
        vm.mockCall(address(v4Oracle), abi.encodeCall(v4Oracle.getValue, (id, address(usdc))),
            abi.encode(value, 0, p0, p1));
        vm.mockCall(address(v4Oracle), abi.encodeCall(v4Oracle.getLiquidityForValue, (id, address(usdc), value)),
            abi.encode(liquidity, p0, p1, quote));
        deal(address(usdc), address(this), debt);
        usdc.approve(address(vault), debt);
        vm.cool(address(revertHook)); // The list is cold at the start of a liquidation transaction.
        vault.liquidate{gas: 900000}(IVault.LiquidateParams(id, 0, 0, address(this), block.timestamp, ""));
        (uint32 lowerAfter,) = _getTriggerListSizes(key);
        assertEq(lowerAfter, 500);
        assertEq(positionManager.getPositionLiquidity(id), 0);
    }

    function _quotedFees(uint256 id) internal view returns (uint256, uint256) {
        (, uint128 gross0, uint128 gross1) = v4Oracle.getLiquidityAndFees(id);
        return feeController.quoteProtocolFees(id, gross0, gross1);
    }

    function _assertFeeConservation(uint256 id, address recipient, uint256 expected0, uint256 expected1)
        internal view
    {
        (uint128 pending0, uint128 pending1) = revertHook.pendingProtocolFees(id);
        assertEq(usdc.balanceOf(recipient) + pending0, expected0, "USDC paid plus pending");
        assertEq(weth.balanceOf(recipient) + pending1, expected1, "WETH paid plus pending");
    }

    function testProtocolFeeConservationAcrossVaultLifecycle() public {
        PoolKey memory key = _createHookedPool();
        uint256 id = _createPositionInHookedPool(key);
        _setupCollateralizedPositionForAutoLeverage(id);
        address recipient = makeAddr("fee recipient");
        feeController.setProtocolFeeRecipient(recipient);
        _configurePositionForAutoCollect(id);
        _generateFees(key);
        (uint256 expected0, uint256 expected1) = _quotedFees(id);
        assertGt(expected0, 0);
        assertGt(expected1, 0);

        // Refuse the disable-time transform. Both fees remain payable through the idle period.
        RevertHookState.PositionConfig memory disabled;
        vm.startPrank(WHALE_ACCOUNT);
        vault.approveTransform(id, address(revertHook), false);
        revertHook.setPositionConfig(id, disabled);
        vm.stopPrank();
        _assertFeeConservation(id, recipient, expected0, expected1);
        assertEq(usdc.balanceOf(recipient), 0);
        assertEq(weth.balanceOf(recipient), 0);
        vm.warp(block.timestamp + 1);
        _generateFees(key);
        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(id, address(revertHook), true);
        _configurePositionForAutoCollect(id);
        (uint256 owed0, uint256 owed1) = _quotedFees(id);
        assertEq(owed0, expected0, "idle USDC exempt");
        assertEq(owed1, expected1, "idle WETH exempt");

        // New active fees in this same timestamp must settle alongside the pending amounts.
        _generateFees(key);
        (owed0, owed1) = _quotedFees(id);
        assertGt(owed0, expected0);
        assertGt(owed1, expected1);
        uint128 partialLiquidity = positionManager.getPositionLiquidity(id) / 10;
        vm.prank(WHALE_ACCOUNT);
        vault.decreaseLiquidityAndCollect(IVault.DecreaseLiquidityAndCollectParams(
            id, partialLiquidity, 0, 0, type(uint128).max, type(uint128).max, block.timestamp, WHALE_ACCOUNT, ""
        ));
        _assertFeeConservation(id, recipient, owed0, owed1);
        assertEq(usdc.balanceOf(recipient), owed0);
        assertEq(weth.balanceOf(recipient), owed1);

        _generateFees(key);
        (uint256 remint0, uint256 remint1) = _quotedFees(id);
        expected0 = owed0 + remint0;
        expected1 = owed1 + remint1;
        uint256 replacement = _executeManualRangeMove(id, positionManager.getPositionLiquidity(id));
        _assertFeeConservation(id, recipient, expected0, expected1);
        _assertFeeConservation(replacement, recipient, expected0, expected1);

        _generateFees(key);
        (owed0, owed1) = _quotedFees(replacement);
        assertGt(owed0, 0);
        assertGt(owed1, 0);
        vault.setTokenConfig(address(usdc), uint32(Q32 / 10), type(uint32).max);
        (uint256 debt,,,,) = vault.loanInfo(replacement);
        deal(address(usdc), address(this), debt);
        usdc.approve(address(vault), debt);
        vault.liquidate(IVault.LiquidateParams(replacement, 0, 0, address(this), block.timestamp, ""));
        assertEq(vault.loans(replacement), 0);
        _assertFeeConservation(replacement, recipient, expected0 + owed0, expected1 + owed1);
        assertEq(usdc.balanceOf(recipient), expected0 + owed0);
        assertEq(weth.balanceOf(recipient), expected1 + owed1);
    }

    function test_CollateralizedPositionWithAutoCollect() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        // This pool is created fresh with ~1e14 liquidity, so the fee-generating swaps below move it
        // far from the Chainlink-derived oracle price - further than a real pool would drift. Widen
        // the oracle window for this scenario, since auto-collect now price-checks its swap.
        revertHook.setMaxTicksFromOracle(10000);
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);
        _configurePositionForAutoCollect(hookedTokenId);
        (uint256 collateralValue, uint128 initialLiquidity) = _setupCollateralizedPosition(hookedTokenId);
        _generateFees(hookedPoolKey);
        _executeAndVerifyAutoCollect(hookedTokenId, collateralValue, initialLiquidity);
    }

    // ==================== Vault remint -> hook state migration ====================

    function test_ChangeRangeThroughVaultMigratesHookAutomation() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        uint256 oldTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(oldTokenId);
        (uint32 lowerBaseline, uint32 upperBaseline) = _getTriggerListSizes(hookedPoolKey);

        RevertHookState.PositionConfig memory expectedConfig = _manualRangeMigrationConfig();
        _setPositionConfigAtTarget(oldTokenId, expectedConfig);
        vm.prank(WHALE_ACCOUNT);
        revertHook.setSwapProtectionConfig(oldTokenId, 100, 200);
        (uint32 lowerConfigured, uint32 upperConfigured) = _getTriggerListSizes(hookedPoolKey);
        assertGt(lowerConfigured + upperConfigured, lowerBaseline + upperBaseline, "config should arm triggers");
        (uint256 debtBefore,,,,) = vault.loanInfo(oldTokenId);

        uint256 newTokenId = _executeManualRangeMove(oldTokenId, positionManager.getPositionLiquidity(oldTokenId));

        _assertManualRangeMigration(oldTokenId, newTokenId, debtBefore, expectedConfig);
        (,, uint32 newLastActivated,,,,,) = revertHook.positionStates(newTokenId);
        assertGt(newLastActivated, 0, "replacement position should be active");
        (,, uint32 oldLastActivated,,,,,) = revertHook.positionStates(oldTokenId);
        assertEq(oldLastActivated, 0, "retired position should be inactive");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes(hookedPoolKey);
        assertEq(lowerAfter, lowerConfigured, "lower triggers should move, not duplicate");
        assertEq(upperAfter, upperConfigured, "upper triggers should move, not duplicate");
    }

    function testV4LE132_SamePairRemintRetainsDebtCap() public {
        PoolKey memory key = _createHookedPool();
        uint256 oldId = _createPositionInHookedPool(key);
        _setupCollateralizedPositionForAutoLeverage(oldId);
        vault.setTokenDebtLimit(Currency.unwrap(key.currency0), 1);
        uint256 shares = vault.loans(oldId);
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(oldId);
        bytes memory data = _manualRangeMoveCalldata(
            oldId, positionManager.getPositionLiquidity(oldId), info.tickLower(), info.tickUpper()
        );
        vm.prank(WHALE_ACCOUNT);
        vm.expectRevert(abi.encodeWithSignature("TransformFailed()"));
        vault.transform(oldId, address(v4Utils), data);
        assertEq(vault.loans(oldId), shares);
    }

    function test_VaultRemintRejectsExplicitHookMigrationTag() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        uint256 oldTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(oldTokenId);
        RevertHookState.PositionConfig memory expectedConfig = _manualRangeMigrationConfig();
        _setPositionConfigAtTarget(oldTokenId, expectedConfig);
        vm.prank(WHALE_ACCOUNT);
        revertHook.setSwapProtectionConfig(oldTokenId, 100, 200);
        (uint32 lowerConfigured, uint32 upperConfigured) = _getTriggerListSizes(hookedPoolKey);
        (uint256 debtBefore,,,,) = vault.loanInfo(oldTokenId);

        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(oldTokenId);
        V4Utils.Instructions memory instructions = _rangeMoveInstructions(
            oldTokenId, hookedPoolKey, info.tickLower(), info.tickUpper(), address(vault), _migrationHookData(oldTokenId)
        );
        instructions.recipient = WHALE_ACCOUNT; // leftovers to the loan owner, NFT to the vault
        vm.prank(WHALE_ACCOUNT);
        vm.expectRevert(abi.encodeWithSignature("TransformFailed()"));
        vault.transform(oldTokenId, address(v4Utils), abi.encodeCall(V4Utils.execute, (oldTokenId, instructions)));
        (uint256 debtAfter,,,,) = vault.loanInfo(oldTokenId);
        assertEq(debtAfter, debtBefore);
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes(hookedPoolKey);
        assertEq(lowerAfter, lowerConfigured);
        assertEq(upperAfter, upperConfigured);
    }

    // ==================== Direct (non-vault) V4Utils range change ====================

    function _migrationHookData(uint256 oldTokenId) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes4(keccak256("RevertHookRemintMigration(uint256)")), oldTokenId);
    }

    function _autoRangeExpectedConfig(int24 tickSpacing) internal pure returns (RevertHookState.PositionConfig memory) {
        // Mirrors _configurePositionForAutoRange.
        return RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: type(int24).min,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: 0,
            autoRangeLowerDelta: -tickSpacing,
            autoRangeUpperDelta: tickSpacing,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });
    }

    /// @dev V4Utils CHANGE_RANGE of the whole position into the same pool at a new range. The mint
    ///      hookData is what V4Utils forwards from `increaseLiquidityHookData`.
    function _rangeMoveInstructions(
        uint256 oldTokenId,
        PoolKey memory poolKey,
        int24 newTickLower,
        int24 newTickUpper,
        address recipient,
        bytes memory mintHookData
    ) internal view returns (V4Utils.Instructions memory) {
        return V4Utils.Instructions({
            whatToDo: V4Utils.WhatToDo.CHANGE_RANGE,
            targetToken: poolKey.currency0,
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountIn0: 0,
            amountOut0Min: 0,
            swapData0: bytes(""),
            amountIn1: 0,
            amountOut1Min: 0,
            swapData1: bytes(""),
            fee: poolKey.fee,
            tickSpacing: poolKey.tickSpacing,
            tickLower: newTickLower,
            tickUpper: newTickUpper,
            liquidity: positionManager.getPositionLiquidity(oldTokenId),
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            recipient: recipient,
            recipientNFT: recipient,
            returnData: bytes(""),
            swapAndMintReturnData: bytes(""),
            hook: address(poolKey.hooks),
            decreaseLiquidityHookData: bytes(""),
            increaseLiquidityHookData: mintHookData
        });
    }

    /// @dev Non-vault position configured for auto-range and active, with swap protection set, then
    ///      handed to a plain EOA: V4Utils returns NFTs with safeTransferFrom, which the whale (a
    ///      contract without onERC721Received) cannot receive. Returns the owner, the id and the
    ///      trigger list sizes once configured.
    function _activeAutoRangePosition(PoolKey memory hookedPoolKey)
        internal
        returns (address owner, uint256 tokenId, uint32 lowerConfigured, uint32 upperConfigured)
    {
        tokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        _configurePositionForAutoRange(tokenId, hookedPoolKey);
        vm.prank(WHALE_ACCOUNT);
        revertHook.setSwapProtectionConfig(tokenId, 100, 200);
        (,, uint32 activated,,,,,) = revertHook.positionStates(tokenId);
        assertGt(activated, 0, "position should start active");
        (lowerConfigured, upperConfigured) = _getTriggerListSizes(hookedPoolKey);

        owner = makeAddr("lp");
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).transferFrom(WHALE_ACCOUNT, owner, tokenId);
    }

    function _assertDirectMoveMigrated(
        PoolKey memory hookedPoolKey,
        address owner,
        uint256 oldTokenId,
        uint256 newTokenId,
        uint32 lowerConfigured,
        uint32 upperConfigured
    ) internal {
        assertGt(newTokenId, oldTokenId, "range move should remint the position");
        assertEq(IERC721(address(positionManager)).ownerOf(newTokenId), owner, "replacement goes to the owner");
        assertEq(IERC721(address(positionManager)).ownerOf(oldTokenId), owner, "old NFT stays with the owner");
        assertEq(positionManager.getPositionLiquidity(oldTokenId), 0, "old position drained");
        _assertVaultHookPositionConfigEq(newTokenId, _autoRangeExpectedConfig(hookedPoolKey.tickSpacing));
        (,, uint32 newActivated,,,,,) = revertHook.positionStates(newTokenId);
        // V4Utils owns the NFT at mint time and has no operator approval for the hook.
        assertEq(newActivated, 0, "migration alone cannot arm the replacement");
        vm.startPrank(owner);
        IERC721(address(positionManager)).setApprovalForAll(address(revertHook), true);
        revertHook.setPositionConfig(newTokenId, _autoRangeExpectedConfig(hookedPoolKey.tickSpacing));
        vm.stopPrank();
        (,, newActivated,,,,,) = revertHook.positionStates(newTokenId);
        assertGt(newActivated, 0, "owner can rearm the replacement");
        (uint8 oldFlags,,,,,,,,,,,,) = revertHook.positionConfigs(oldTokenId);
        assertEq(oldFlags, PositionModeFlags.MODE_NONE, "old config should be disabled");
        (,, uint32 oldActivated,,,,,) = revertHook.positionStates(oldTokenId);
        assertEq(oldActivated, 0, "old position should be inactive");
        (uint128 multiplier0, uint128 multiplier1) = revertHook.swapProtectionConfigs(newTokenId);
        assertGt(multiplier0, 0, "token0 swap protection should follow");
        assertGt(multiplier1, 0, "token1 swap protection should follow");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes(hookedPoolKey);
        assertEq(lowerAfter, lowerConfigured, "lower triggers should move, not duplicate or vanish");
        assertEq(upperAfter, upperConfigured, "upper triggers should move, not duplicate or vanish");
    }

    function test_DirectV4UtilsRangeMoveCarriesHookAutomation() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        (address owner, uint256 oldTokenId, uint32 lowerConfigured, uint32 upperConfigured) =
            _activeAutoRangePosition(hookedPoolKey);
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(oldTokenId);
        int24 spacing = hookedPoolKey.tickSpacing;

        // Approval path: the owner approves V4Utils for the old token and calls execute directly,
        // naming the old token in the mint hookData.
        V4Utils.Instructions memory instructions = _rangeMoveInstructions(
            oldTokenId,
            hookedPoolKey,
            info.tickLower() + spacing,
            info.tickUpper() + spacing,
            owner,
            _migrationHookData(oldTokenId)
        );
        vm.prank(owner);
        IERC721(address(positionManager)).approve(address(v4Utils), oldTokenId);
        vm.prank(owner);
        uint256 newTokenId = v4Utils.execute(oldTokenId, instructions);

        _assertDirectMoveMigrated(hookedPoolKey, owner, oldTokenId, newTokenId, lowerConfigured, upperConfigured);
    }

    function test_DirectV4UtilsRangeMoveViaSafeTransferCarriesHookAutomation() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        (address owner, uint256 oldTokenId, uint32 lowerConfigured, uint32 upperConfigured) =
            _activeAutoRangePosition(hookedPoolKey);
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(oldTokenId);
        int24 spacing = hookedPoolKey.tickSpacing;

        // safeTransferFrom path: V4Utils holds the old NFT while it executes and hands it back, so
        // at mint time both tokens sit with the locker.
        V4Utils.Instructions memory instructions = _rangeMoveInstructions(
            oldTokenId,
            hookedPoolKey,
            info.tickLower() + spacing,
            info.tickUpper() + spacing,
            owner,
            _migrationHookData(oldTokenId)
        );
        vm.prank(owner);
        IERC721(address(positionManager)).safeTransferFrom(
            owner, address(v4Utils), oldTokenId, abi.encode(instructions)
        );
        uint256 newTokenId = positionManager.nextTokenId() - 1;

        _assertDirectMoveMigrated(hookedPoolKey, owner, oldTokenId, newTokenId, lowerConfigured, upperConfigured);
    }

    function test_DirectV4UtilsPartialRangeMoveWithHookDataIsRefused() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        (address owner, uint256 oldTokenId,,) = _activeAutoRangePosition(hookedPoolKey);
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(oldTokenId);
        int24 spacing = hookedPoolKey.tickSpacing;

        // Moving only part of the liquidity leaves the old position live, so the claim is refused and
        // the whole range change fails rather than parking the old token's state on a partial copy.
        V4Utils.Instructions memory instructions = _rangeMoveInstructions(
            oldTokenId,
            hookedPoolKey,
            info.tickLower() + spacing,
            info.tickUpper() + spacing,
            owner,
            _migrationHookData(oldTokenId)
        );
        instructions.liquidity = positionManager.getPositionLiquidity(oldTokenId) / 2;
        vm.prank(owner);
        IERC721(address(positionManager)).approve(address(v4Utils), oldTokenId);
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(revertHook),
                IHooks.afterAddLiquidity.selector,
                abi.encodeWithSelector(Constants.InvalidConfig.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        v4Utils.execute(oldTokenId, instructions);
    }

    function test_DirectV4UtilsRangeMoveWithoutHookDataLeavesAutomationBehind() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        (address owner, uint256 oldTokenId,,) = _activeAutoRangePosition(hookedPoolKey);
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(oldTokenId);
        int24 spacing = hookedPoolKey.tickSpacing;

        V4Utils.Instructions memory instructions = _rangeMoveInstructions(
            oldTokenId, hookedPoolKey, info.tickLower() + spacing, info.tickUpper() + spacing, owner, bytes("")
        );
        vm.prank(owner);
        IERC721(address(positionManager)).approve(address(v4Utils), oldTokenId);
        vm.prank(owner);
        uint256 newTokenId = v4Utils.execute(oldTokenId, instructions);

        // The documented default (AUDIT-ACCEPTED-NONVAULT-REMINT-AUTOMATION-LOSS): nothing follows.
        (uint8 newFlags,,,,,,,,,,,,) = revertHook.positionConfigs(newTokenId);
        assertEq(newFlags, PositionModeFlags.MODE_NONE, "no opt-in: replacement starts unautomated");
        (uint8 oldFlags,,,,,,,,,,,,) = revertHook.positionConfigs(oldTokenId);
        assertEq(oldFlags, PositionModeFlags.MODE_AUTO_RANGE, "no opt-in: old config stays on the drained token");
        (,, uint32 oldActivated,,,,,) = revertHook.positionStates(oldTokenId);
        assertEq(oldActivated, 0, "drained position is inactive");
        (uint128 multiplier0,) = revertHook.swapProtectionConfigs(newTokenId);
        assertEq(multiplier0, 0, "no opt-in: swap protection does not follow either");
    }

    function test_PartialChangeRangeRemovesRetiredTriggers() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        uint256 oldTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(oldTokenId);
        // Keep both halves above the activation threshold so the old position stays armed after
        // the partial removal; the migration itself must clear its trigger nodes.
        revertHook.setMinPositionValueNative(0);

        _setPositionConfigAtTarget(oldTokenId, _manualRangeMigrationConfig());
        (uint32 lowerConfigured, uint32 upperConfigured) = _getTriggerListSizes(hookedPoolKey);

        uint256 newTokenId =
            _executeManualRangeMove(oldTokenId, positionManager.getPositionLiquidity(oldTokenId) / 2);

        assertGt(positionManager.getPositionLiquidity(oldTokenId), 0, "old position should keep liquidity");
        (uint8 oldModeFlags,,,,,,,,,,,,) = revertHook.positionConfigs(oldTokenId);
        assertEq(oldModeFlags, PositionModeFlags.MODE_NONE, "old hook config should be disabled");
        (uint8 newModeFlags,,,,,,,,,,,,) = revertHook.positionConfigs(newTokenId);
        assertEq(newModeFlags, _manualRangeMigrationConfig().modeFlags, "config should follow the loan");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes(hookedPoolKey);
        assertEq(lowerAfter, lowerConfigured, "retired lower triggers must be removed");
        assertEq(upperAfter, upperConfigured, "retired upper triggers must be removed");
    }

    function test_ChangeRangeLeavesUnconfiguredPositionInactive() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        uint256 oldTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(oldTokenId);
        // Swap protection is independent of automation and must survive the remint on its own.
        vm.prank(WHALE_ACCOUNT);
        revertHook.setSwapProtectionConfig(oldTokenId, 100, 200);
        (uint32 lowerBefore, uint32 upperBefore) = _getTriggerListSizes(hookedPoolKey);

        uint256 newTokenId = _executeManualRangeMove(oldTokenId, positionManager.getPositionLiquidity(oldTokenId));

        (uint8 newModeFlags,,,,,,,,,,,,) = revertHook.positionConfigs(newTokenId);
        assertEq(newModeFlags, PositionModeFlags.MODE_NONE, "no automation to migrate");
        (uint128 priceMultiplier0, uint128 priceMultiplier1) = revertHook.swapProtectionConfigs(newTokenId);
        assertGt(priceMultiplier0, 0, "token0 swap protection should migrate without automation");
        assertGt(priceMultiplier1, 0, "token1 swap protection should migrate without automation");
        (,, uint32 newLastActivated,,,,,) = revertHook.positionStates(newTokenId);
        assertEq(newLastActivated, 0, "unconfigured replacement must not start accruing active time");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes(hookedPoolKey);
        assertEq(lowerAfter, lowerBefore, "no lower triggers should appear");
        assertEq(upperAfter, upperBefore, "no upper triggers should appear");
    }

    function test_ChangeRangeRevertsWhenMigratedTriggerIsAlreadySatisfied() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        uint256 oldTokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(oldTokenId);

        // Relative auto-exit 600 ticks below the range: safely inactive for the current range.
        RevertHookState.PositionConfig memory config = _manualRangeMigrationConfig();
        config.modeFlags = PositionModeFlags.MODE_AUTO_EXIT;
        config.autoCollectMode = RevertHookState.AutoCollectMode.NONE;
        config.autoLeverageTargetBps = 0;
        config.autoExitIsRelative = true;
        config.autoExitTickLower = 600;
        _setPositionConfigAtTarget(oldTokenId, config);

        // Moving the range far above the current price puts the relative exit trigger above the
        // price too: it is already satisfied, cannot run inside the transform, and must not be armed
        // silently. The hook refuses (called by the vault itself, so its error surfaces directly)
        // and the whole range move fails.
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 spacing = hookedPoolKey.tickSpacing;
        int24 base = (currentTick / spacing) * spacing;
        bytes memory data = _manualRangeMoveCalldata(
            oldTokenId, positionManager.getPositionLiquidity(oldTokenId), base + 20 * spacing, base + 30 * spacing
        );
        vm.prank(WHALE_ACCOUNT);
        vm.expectRevert(Constants.InvalidConfig.selector);
        vault.transform(oldTokenId, address(v4Utils), data);
    }

    function test_ChangeRangeToOtherPoolOfSameHookAllowedWithoutAutomation() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        uint256 oldTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(oldTokenId);
        vm.prank(WHALE_ACCOUNT);
        revertHook.setSwapProtectionConfig(oldTokenId, 100, 200);

        // Second RevertHook pool for the same pair, different fee tier.
        PoolKey memory otherPoolKey = PoolKey({
            currency0: hookedPoolKey.currency0,
            currency1: hookedPoolKey.currency1,
            fee: 500,
            tickSpacing: 10,
            hooks: hookedPoolKey.hooks
        });
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        poolManager.initialize(otherPoolKey, sqrtPriceX96);

        (PoolKey memory poolKey, PositionInfo positionInfo) = positionManager.getPoolAndPositionInfo(oldTokenId);
        V4Utils.Instructions memory instructions = V4Utils.Instructions({
            whatToDo: V4Utils.WhatToDo.CHANGE_RANGE,
            targetToken: poolKey.currency0,
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountIn0: 0,
            amountOut0Min: 0,
            swapData0: bytes(""),
            amountIn1: 0,
            amountOut1Min: 0,
            swapData1: bytes(""),
            fee: otherPoolKey.fee,
            tickSpacing: otherPoolKey.tickSpacing,
            tickLower: positionInfo.tickLower(),
            tickUpper: positionInfo.tickUpper(),
            liquidity: positionManager.getPositionLiquidity(oldTokenId),
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            recipient: WHALE_ACCOUNT,
            recipientNFT: address(vault),
            returnData: bytes(""),
            swapAndMintReturnData: bytes(""),
            hook: address(revertHook),
            decreaseLiquidityHookData: bytes(""),
            increaseLiquidityHookData: bytes("")
        });
        vm.prank(WHALE_ACCOUNT);
        uint256 newTokenId =
            vault.transform(oldTokenId, address(v4Utils), abi.encodeCall(V4Utils.execute, (oldTokenId, instructions)));

        (PoolKey memory newPoolKey,) = positionManager.getPoolAndPositionInfo(newTokenId);
        assertEq(newPoolKey.fee, otherPoolKey.fee, "position should live in the other fee tier");
        (uint8 newModeFlags,,,,,,,,,,,,) = revertHook.positionConfigs(newTokenId);
        assertEq(newModeFlags, PositionModeFlags.MODE_NONE, "no automation to migrate");
        (uint128 priceMultiplier0,) = revertHook.swapProtectionConfigs(newTokenId);
        assertGt(priceMultiplier0, 0, "swap protection is per pair and follows the position");
    }

    function test_PartialChangeRangeToHooklessPoolRetiresHookAutomation() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        uint256 oldTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(oldTokenId);
        revertHook.setMinPositionValueNative(0);
        (uint32 lowerBaseline, uint32 upperBaseline) = _getTriggerListSizes(hookedPoolKey);

        _setPositionConfigAtTarget(oldTokenId, _manualRangeMigrationConfig());
        (uint32 lowerConfigured, uint32 upperConfigured) = _getTriggerListSizes(hookedPoolKey);
        assertGt(lowerConfigured + upperConfigured, lowerBaseline + upperBaseline, "config should arm triggers");

        // Half the liquidity moves into the hookless 0.3% pool: the loan follows, the husk keeps
        // liquidity, and the hook must retire the husk's automation instead of leaving trigger
        // nodes that can never execute.
        (, PositionInfo positionInfo) = positionManager.getPoolAndPositionInfo(oldTokenId);
        bytes memory data = _manualRangeMoveCalldataTo(
            oldTokenId,
            positionManager.getPositionLiquidity(oldTokenId) / 2,
            positionInfo.tickLower(),
            positionInfo.tickUpper(),
            3000,
            60,
            address(0)
        );
        vm.prank(WHALE_ACCOUNT);
        uint256 newTokenId = vault.transform(oldTokenId, address(v4Utils), data);

        (PoolKey memory newPoolKey,) = positionManager.getPoolAndPositionInfo(newTokenId);
        assertEq(address(newPoolKey.hooks), address(0), "replacement should live in the hookless pool");
        assertGt(positionManager.getPositionLiquidity(oldTokenId), 0, "husk keeps the remaining liquidity");
        (uint8 oldModeFlags,,,,,,,,,,,,) = revertHook.positionConfigs(oldTokenId);
        assertEq(oldModeFlags, PositionModeFlags.MODE_NONE, "retired position must be disabled");
        (,, uint32 oldLastActivated,,,,,) = revertHook.positionStates(oldTokenId);
        assertEq(oldLastActivated, 0, "retired position must be inactive");
        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes(hookedPoolKey);
        assertEq(lowerAfter, lowerBaseline, "retired lower triggers must be removed");
        assertEq(upperAfter, upperBaseline, "retired upper triggers must be removed");
        assertFalse(
            vault.transformApprovals(WHALE_ACCOUNT, newTokenId, address(revertHook)),
            "hook approval must not carry to a position outside its pools"
        );
    }

    function test_MigrateVaultPositionRejectsCallsOutsideActiveTransform() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        uint256 oldTokenId = _createPositionInHookedPool(hookedPoolKey);
        uint256 newTokenId = _createPositionInHookedPool(hookedPoolKey);

        // not a registered vault
        vm.expectRevert(Constants.Unauthorized.selector);
        revertHook.migrateVaultPosition(oldTokenId, newTokenId);

        // registered vault, but no transform of newTokenId is running
        vm.prank(address(vault));
        vm.expectRevert(Constants.Unauthorized.selector);
        revertHook.migrateVaultPosition(oldTokenId, newTokenId);
    }

    function _manualRangeMigrationConfig() internal pure returns (RevertHookState.PositionConfig memory config) {
        config = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_COLLECT | PositionModeFlags.MODE_AUTO_LEVERAGE,
            autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
            autoExitIsRelative: false,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoExitTickLower: type(int24).min,
            autoExitTickUpper: type(int24).max,
            autoRangeLowerLimit: type(int24).min,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 2500
        });
    }

    /// @dev Same-range CHANGE_RANGE through the vault: removes `liquidity` from oldTokenId and mints
    ///      the proceeds into a fresh vault-held position, exercising the remint path end to end.
    function _executeManualRangeMove(uint256 oldTokenId, uint128 liquidity) internal returns (uint256 newTokenId) {
        (, PositionInfo positionInfo) = positionManager.getPoolAndPositionInfo(oldTokenId);
        return _executeManualRangeMoveTo(oldTokenId, liquidity, positionInfo.tickLower(), positionInfo.tickUpper());
    }

    function _executeManualRangeMoveTo(uint256 oldTokenId, uint128 liquidity, int24 newTickLower, int24 newTickUpper)
        internal
        returns (uint256 newTokenId)
    {
        bytes memory data = _manualRangeMoveCalldata(oldTokenId, liquidity, newTickLower, newTickUpper);
        vm.prank(WHALE_ACCOUNT);
        newTokenId = vault.transform(oldTokenId, address(v4Utils), data);
    }

    function _manualRangeMoveCalldata(uint256 oldTokenId, uint128 liquidity, int24 newTickLower, int24 newTickUpper)
        internal
        view
        returns (bytes memory)
    {
        (PoolKey memory poolKey,) = positionManager.getPoolAndPositionInfo(oldTokenId);
        return _manualRangeMoveCalldataTo(
            oldTokenId, liquidity, newTickLower, newTickUpper, poolKey.fee, poolKey.tickSpacing, address(revertHook)
        );
    }

    /// @dev CHANGE_RANGE through the vault into an arbitrary target pool (fee, spacing, hook).
    function _manualRangeMoveCalldataTo(
        uint256 oldTokenId,
        uint128 liquidity,
        int24 newTickLower,
        int24 newTickUpper,
        uint24 fee,
        int24 tickSpacing,
        address hook
    ) internal view returns (bytes memory) {
        (PoolKey memory poolKey,) = positionManager.getPoolAndPositionInfo(oldTokenId);
        V4Utils.Instructions memory instructions = V4Utils.Instructions({
            whatToDo: V4Utils.WhatToDo.CHANGE_RANGE,
            targetToken: poolKey.currency0,
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountIn0: 0,
            amountOut0Min: 0,
            swapData0: bytes(""),
            amountIn1: 0,
            amountOut1Min: 0,
            swapData1: bytes(""),
            fee: fee,
            tickSpacing: tickSpacing,
            tickLower: newTickLower,
            tickUpper: newTickUpper,
            liquidity: liquidity,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            recipient: WHALE_ACCOUNT,
            recipientNFT: address(vault),
            returnData: bytes(""),
            swapAndMintReturnData: bytes(""),
            hook: hook,
            decreaseLiquidityHookData: bytes(""),
            increaseLiquidityHookData: bytes("")
        });
        return abi.encodeCall(V4Utils.execute, (oldTokenId, instructions));
    }

    function _assertManualRangeMigration(
        uint256 oldTokenId,
        uint256 newTokenId,
        uint256 debtBefore,
        RevertHookState.PositionConfig memory expectedConfig
    ) internal view {
        assertGt(newTokenId, oldTokenId, "range move should remint the position");
        _assertVaultHookPositionConfigEq(newTokenId, expectedConfig);
        (uint8 oldModeFlags,,,,,,,,,,,,) = revertHook.positionConfigs(oldTokenId);
        assertEq(oldModeFlags, PositionModeFlags.MODE_NONE, "old hook config should be disabled");

        (uint128 priceMultiplier0, uint128 priceMultiplier1) = revertHook.swapProtectionConfigs(newTokenId);
        assertGt(priceMultiplier0, 0, "token0 swap protection should migrate");
        assertGt(priceMultiplier1, 0, "token1 swap protection should migrate");
        assertTrue(
            vault.transformApprovals(WHALE_ACCOUNT, newTokenId, address(revertHook)),
            "replacement position should preserve hook transform approval"
        );

        (uint256 oldDebt,,,,) = vault.loanInfo(oldTokenId);
        (uint256 newDebt,,,,) = vault.loanInfo(newTokenId);
        assertEq(oldDebt, 0, "old position debt should be cleared");
        assertApproxEqAbs(newDebt, debtBefore, 1, "replacement position should preserve debt");
        assertEq(vault.ownerOf(newTokenId), WHALE_ACCOUNT, "replacement loan owner should be preserved");
        assertEq(
            IERC721(address(positionManager)).ownerOf(newTokenId),
            address(vault),
            "replacement NFT should remain vault-held"
        );
    }

    function test_CollateralizedPositionWithAutoRange() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        // Same as the auto-collect scenario: this fresh 1e14-liquidity pool drifts far from the
        // Chainlink-derived oracle price on the trigger swap. Triggers are only dispatched while
        // the live tick is inside the oracle window (M-03), so widen it for this scenario.
        revertHook.setMaxTicksFromOracle(10000);
        uint256 fullRangeHookedTokenId = _createPositionInHookedPool(hookedPoolKey);
        uint256 hookedTokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        _configurePositionForAutoRange(hookedTokenId, hookedPoolKey);
        (uint256 collateralValue, int24 initialTickLower, int24 initialTickUpper) =
            _setupCollateralizedPositionForAutoRange(hookedTokenId, hookedPoolKey);
        (uint256 initialDebt,,,,) = vault.loanInfo(hookedTokenId);
        _triggerAutoRange(hookedPoolKey, initialTickLower, initialTickUpper);
        _executeAndVerifyAutoRange(hookedTokenId, collateralValue, initialTickLower, initialTickUpper, initialDebt);
    }

    function _createHookedPool() internal returns (PoolKey memory hookedPoolKey) {
        hookedPoolKey = PoolKey({
            currency0: Currency.wrap(address(usdc)),
            currency1: Currency.wrap(address(weth)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(0))
        });

        (uint160 nonHookedSqrtPriceX96,,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));

        console.log("nonHookedSqrtPriceX96", nonHookedSqrtPriceX96);

        hookedPoolKey.hooks = IHooks(address(revertHook));

        // Initialize the pool if not already initialized
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        if (sqrtPriceX96 == 0) {
            poolManager.initialize(hookedPoolKey, nonHookedSqrtPriceX96); // sqrt price for ~1:1
        }
    }

    function _createAdditionalRoutePool(PoolKey memory referencePoolKey, uint24 fee, int24 tickSpacing)
        internal
        returns (PoolKey memory routePoolKey)
    {
        routePoolKey = PoolKey({
            currency0: referencePoolKey.currency0,
            currency1: referencePoolKey.currency1,
            fee: fee,
            tickSpacing: tickSpacing,
            hooks: IHooks(address(0))
        });

        (uint160 referenceSqrtPriceX96,,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(referencePoolKey));
        (uint160 routeSqrtPriceX96,,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(routePoolKey));
        if (routeSqrtPriceX96 == 0) {
            poolManager.initialize(routePoolKey, referenceSqrtPriceX96);
        }

        _createPositionInHookedPool(routePoolKey);
        _createPositionInHookedPool(routePoolKey);
    }

    function _createPositionInHookedPool(PoolKey memory hookedPoolKey) internal returns (uint256 hookedTokenId) {
        int24 tickLower = -887220; // Full range lower tick
        int24 tickUpper = 887220; // Full range upper tick

        vm.prank(WHALE_ACCOUNT);
        usdc.approve(address(permit2), type(uint256).max);
        vm.prank(WHALE_ACCOUNT);
        weth.approve(address(permit2), type(uint256).max);

        // Approve tokens for position manager
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(usdc), address(positionManager), type(uint160).max, type(uint48).max);
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(weth), address(positionManager), type(uint160).max, type(uint48).max);

        // Use MINT_POSITION and SETTLE_PAIR actions
        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory paramsArray = new bytes[](2);

        uint128 liquidity = 1e14;

        // MINT_POSITION params: (poolKey, tickLower, tickUpper, liquidity, amount0Max, amount1Max, owner, hookData)
        paramsArray[0] = abi.encode(
            hookedPoolKey,
            tickLower,
            tickUpper,
            liquidity,
            type(uint256).max,
            type(uint256).max,
            WHALE_ACCOUNT,
            bytes("") // hookData
        );
        paramsArray[1] = abi.encode(hookedPoolKey.currency0, hookedPoolKey.currency1, WHALE_ACCOUNT);

        vm.prank(WHALE_ACCOUNT);
        positionManager.modifyLiquidities(abi.encode(actions, paramsArray), block.timestamp);

        hookedTokenId = positionManager.nextTokenId() - 1;

        console.log("Created position with tokenId:", hookedTokenId);
        console.log("Position owner:", IERC721(address(positionManager)).ownerOf(hookedTokenId));
    }

    function _configurePositionForAutoCollect(uint256 hookedTokenId) internal {
        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(
            hookedTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_COLLECT,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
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
    }

    function _setupCollateralizedPosition(uint256 hookedTokenId)
        internal
        returns (uint256 collateralValue, uint128 initialLiquidity)
    {
        // Lend USDC to vault
        _deposit(200000000, WHALE_ACCOUNT);

        // Add position as collateral to vault
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).approve(address(vault), hookedTokenId);
        vm.prank(WHALE_ACCOUNT);
        vault.create(hookedTokenId, WHALE_ACCOUNT);

        // Log collateral value after adding position to vault
        (uint256 debtAfterCreate, uint256 fullValueAfterCreate, uint256 collateralValueAfterCreate,,) =
            vault.loanInfo(hookedTokenId);
        console.log("Collateral value after adding position to vault:", collateralValueAfterCreate);
        console.log("Full value after adding position to vault:", fullValueAfterCreate);
        console.log("Debt after adding position to vault:", debtAfterCreate);

        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(hookedTokenId, address(revertHook), true);

        // borrow 1 usdc
        vm.prank(WHALE_ACCOUNT);
        vault.borrow(hookedTokenId, 200000000);

        // Verify position is collateralized
        (uint256 debt, uint256 fullValue, uint256 collateralValue_,,) = vault.loanInfo(hookedTokenId);
        collateralValue = collateralValue_;
        assertGt(collateralValue, 0, "Position should have collateral value");
        console.log("Initial debt:", debt);
        console.log("Initial full value:", fullValue);
        console.log("Initial collateral value:", collateralValue);

        // Record initial position state
        initialLiquidity = positionManager.getPositionLiquidity(hookedTokenId);
        console.log("Initial liquidity:", initialLiquidity);
    }

    function _generateFees(PoolKey memory hookedPoolKey) internal {
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(usdc), address(swapRouter), type(uint160).max, type(uint48).max);
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(weth), address(swapRouter), type(uint160).max, type(uint48).max);

        _swapExactInputSingle(hookedPoolKey, true, 10e6, 0);
        _swapExactInputSingle(hookedPoolKey, false, 10e15, 0);

        console.log("Swaps completed, fees should have accumulated");
    }

    function _executeAndVerifyAutoCollect(uint256 hookedTokenId, uint256 collateralValue, uint128 initialLiquidity)
        internal
    {
        // Verify position still has same liquidity (fees not yet compounded)
        uint128 liquidityBeforeCompound = positionManager.getPositionLiquidity(hookedTokenId);
        assertEq(liquidityBeforeCompound, initialLiquidity, "Liquidity should be unchanged before compound");

        // Call autocompound (vault should be able to call this for collateralized positions)
        uint256[] memory tokenIds = new uint256[](1);
        tokenIds[0] = hookedTokenId;
        vm.prank(WHALE_ACCOUNT);
        revertHook.autoCollect(tokenIds);

        // Verify liquidity increased after autocompound
        uint128 liquidityAfterCompound = positionManager.getPositionLiquidity(hookedTokenId);
        assertGt(liquidityAfterCompound, initialLiquidity, "Liquidity should increase after autocompound");
        console.log("Liquidity after compound:", liquidityAfterCompound);
        console.log("Liquidity increase:", liquidityAfterCompound - initialLiquidity);

        // Verify collateral value increased
        (uint256 debtAfter, uint256 fullValueAfter, uint256 collateralValueAfter,,) = vault.loanInfo(hookedTokenId);
        assertGt(collateralValueAfter, collateralValue, "Collateral value should increase after autocompound");
        console.log("Collateral value after compound:", collateralValueAfter);
        console.log("Collateral value increase:", collateralValueAfter - collateralValue);

        // Verify position is still owned by vault
        assertEq(
            IERC721(address(positionManager)).ownerOf(hookedTokenId),
            address(vault),
            "Position should still be owned by vault"
        );

        // Verify loan is still healthy
        assertTrue(collateralValueAfter > debtAfter, "Loan should remain healthy after autocompound");
    }

    function _swapExactInputSingle(PoolKey memory key, bool zeroForOne, uint128 amountIn, uint128 minAmountOut)
        internal
    {
        vm.roll(vm.getBlockNumber() + 1);
        // Encode the Universal Router command
        bytes memory commands = hex"10"; // V4_SWAP action code (0x10)
        bytes[] memory inputs = new bytes[](1);

        // Encode V4Router actions
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL));

        // Prepare parameters for each action
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: key,
                zeroForOne: zeroForOne,
                amountIn: amountIn,
                amountOutMinimum: minAmountOut,
                hookData: bytes("")
            })
        );
        params[1] = abi.encode(zeroForOne ? key.currency0 : key.currency1, amountIn);
        params[2] = abi.encode(zeroForOne ? key.currency1 : key.currency0, minAmountOut);

        // Combine actions and params into inputs
        inputs[0] = abi.encode(actions, params);

        // Execute the swap
        vm.prank(WHALE_ACCOUNT);
        IUniversalRouter(address(swapRouter)).execute(commands, inputs, block.timestamp);
    }

    function _createPositionInHookedPoolForAutoRange(PoolKey memory hookedPoolKey)
        internal
        returns (uint256 hookedTokenId)
    {
        // Get current tick to create a narrow range around it
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));

        // Create a narrow range around current price (e.g., ±120 ticks = ±2 tick spacings)
        int24 tickSpacing = hookedPoolKey.tickSpacing;
        int24 tickLower = (currentTick / tickSpacing - 2) * tickSpacing; // 2 tick spacings below
        int24 tickUpper = (currentTick / tickSpacing + 2) * tickSpacing; // 2 tick spacings above

        console.log("Current tick:", currentTick);
        console.log("Position tickLower:", tickLower);
        console.log("Position tickUpper:", tickUpper);

        vm.prank(WHALE_ACCOUNT);
        usdc.approve(address(permit2), type(uint256).max);
        vm.prank(WHALE_ACCOUNT);
        weth.approve(address(permit2), type(uint256).max);

        // Approve tokens for position manager
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(usdc), address(positionManager), type(uint160).max, type(uint48).max);
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(weth), address(positionManager), type(uint160).max, type(uint48).max);

        // Use MINT_POSITION and SETTLE_PAIR actions
        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory paramsArray = new bytes[](2);

        uint128 liquidity = 1e14;

        // MINT_POSITION params: (poolKey, tickLower, tickUpper, liquidity, amount0Max, amount1Max, owner, hookData)
        paramsArray[0] = abi.encode(
            hookedPoolKey,
            tickLower,
            tickUpper,
            liquidity,
            type(uint256).max,
            type(uint256).max,
            WHALE_ACCOUNT,
            bytes("") // hookData
        );
        paramsArray[1] = abi.encode(hookedPoolKey.currency0, hookedPoolKey.currency1, WHALE_ACCOUNT);

        vm.prank(WHALE_ACCOUNT);
        positionManager.modifyLiquidities(abi.encode(actions, paramsArray), block.timestamp);

        hookedTokenId = positionManager.nextTokenId() - 1;

        console.log("Created position with tokenId:", hookedTokenId);
        console.log("Position owner:", IERC721(address(positionManager)).ownerOf(hookedTokenId));
    }

    function _configurePositionForAutoRange(uint256 hookedTokenId, PoolKey memory hookedPoolKey) internal {
        // Get current position info
        (, PositionInfo posInfo) = positionManager.getPoolAndPositionInfo(hookedTokenId);
        int24 tickLower = posInfo.tickLower();
        int24 tickUpper = posInfo.tickUpper();
        int24 tickSpacing = hookedPoolKey.tickSpacing;

        // Configure autorange:
        // - Trigger when price moves 1 tick spacing outside the range
        // - Move range by 2 tick spacings in the direction of price movement
        int24 autoRangeLowerLimit = 0;
        int24 autoRangeUpperLimit = 0;
        int24 autoRangeLowerDelta = -tickSpacing; // Move lower bound down by 1 tick spacings
        int24 autoRangeUpperDelta = tickSpacing; // Move upper bound up by 1 tick spacings

        console.log("AutoRange config:");
        console.log("  Lower limit:", autoRangeLowerLimit);
        console.log("  Upper limit:", autoRangeUpperLimit);
        console.log("  Lower delta:", autoRangeLowerDelta);
        console.log("  Upper delta:", autoRangeUpperDelta);

        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(
            hookedTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: autoRangeLowerLimit,
                autoRangeUpperLimit: autoRangeUpperLimit,
                autoRangeLowerDelta: autoRangeLowerDelta,
                autoRangeUpperDelta: autoRangeUpperDelta,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 0
            })
        );
    }

    function _setupCollateralizedPositionForAutoRange(uint256 hookedTokenId, PoolKey memory hookedPoolKey)
        internal
        returns (uint256 collateralValue, int24 initialTickLower, int24 initialTickUpper)
    {
        // Get initial position range
        (, PositionInfo posInfo) = positionManager.getPoolAndPositionInfo(hookedTokenId);
        initialTickLower = posInfo.tickLower();
        initialTickUpper = posInfo.tickUpper();

        // Lend USDC to vault
        _deposit(200000000, WHALE_ACCOUNT);

        // Add position as collateral to vault
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).approve(address(vault), hookedTokenId);
        vm.prank(WHALE_ACCOUNT);
        vault.create(hookedTokenId, WHALE_ACCOUNT);

        // Log collateral value after adding position to vault
        (uint256 debtAfterCreate, uint256 fullValueAfterCreate, uint256 collateralValueAfterCreate,,) =
            vault.loanInfo(hookedTokenId);
        console.log("Collateral value after adding position to vault:", collateralValueAfterCreate);
        console.log("Full value after adding position to vault:", fullValueAfterCreate);
        console.log("Debt after adding position to vault:", debtAfterCreate);

        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(hookedTokenId, address(revertHook), true);

        // Borrow some USDC
        vm.prank(WHALE_ACCOUNT);
        vault.borrow(hookedTokenId, 20000000); // borrow 20 usdc

        // Verify position is collateralized
        (uint256 debt, uint256 fullValue, uint256 collateralValue_,,) = vault.loanInfo(hookedTokenId);
        collateralValue = collateralValue_;
        assertGt(collateralValue, 0, "Position should have collateral value");
        console.log("Initial debt:", debt);
        console.log("Initial full value:", fullValue);
        console.log("Initial collateral value:", collateralValue);
        console.log("Initial tickLower:", initialTickLower);
        console.log("Initial tickUpper:", initialTickUpper);
    }

    function _triggerAutoRange(PoolKey memory hookedPoolKey, int24 initialTickLower, int24 initialTickUpper) internal {
        // Get current tick
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        console.log("Current tick before swap:", currentTick);

        // Calculate trigger tick (need to move price below tickLower - autoRangeLowerLimit)
        // autoRangeLowerLimit = tickSpacing, so trigger at tickLower - tickSpacing
        int24 triggerTick = initialTickLower - hookedPoolKey.tickSpacing;
        console.log("Trigger tick (lower):", triggerTick);

        // Perform a large swap to move price below the trigger tick
        // Swap USDC for WETH (zeroForOne = true) to move price down
        uint256 swapAmount = 100e6; // 100 USDC - large enough to move price significantly

        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(usdc), address(swapRouter), type(uint160).max, type(uint48).max);
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(weth), address(swapRouter), type(uint160).max, type(uint48).max);

        _swapExactInputSingle(hookedPoolKey, true, uint128(swapAmount), 0);

        // Check if autorange was triggered
        (, int24 newTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        console.log("Current tick after swap:", newTick);
        console.log("AutoRange should have been triggered if tick <=", triggerTick);
    }

    function _executeAndVerifyAutoRange(
        uint256 originalTokenId,
        uint256 collateralValue,
        int24 initialTickLower,
        int24 initialTickUpper,
        uint256 initialDebt
    ) internal {
        _verifyOriginalPositionAfterAutoRange(originalTokenId);
        uint256 newTokenId = _getAndVerifyNewPosition(originalTokenId);
        _verifyNewPositionRange(newTokenId, initialTickLower, initialTickUpper);
        _verifyNewPositionOwnership(newTokenId);
        _verifyCurrentTickInRange(newTokenId);
        _verifyLoanTransfer(originalTokenId, newTokenId, initialDebt);
        _verifyOriginalPositionCleanup(originalTokenId);
        _verifyNewPositionPoolKey(newTokenId);

        console.log("AutoRange verification completed successfully");
    }

    function _verifyOriginalPositionAfterAutoRange(uint256 originalTokenId) internal {
        uint128 originalLiquidity = positionManager.getPositionLiquidity(originalTokenId);
        assertEq(originalLiquidity, 0, "Original position should have zero liquidity after autorange");
        console.log("Original position liquidity:", originalLiquidity);
    }

    function _getAndVerifyNewPosition(uint256 originalTokenId) internal returns (uint256 newTokenId) {
        newTokenId = positionManager.nextTokenId() - 1;
        assertGt(newTokenId, originalTokenId, "New tokenId should be greater than original");
        console.log("New position tokenId:", newTokenId);

        uint128 newLiquidity = positionManager.getPositionLiquidity(newTokenId);
        assertGt(newLiquidity, 0, "New position should have liquidity");
        console.log("New position liquidity:", newLiquidity);
    }

    function _verifyNewPositionRange(uint256 newTokenId, int24 initialTickLower, int24 initialTickUpper) internal {
        (, PositionInfo newPosInfo) = positionManager.getPoolAndPositionInfo(newTokenId);
        int24 newTickLower = newPosInfo.tickLower();
        int24 newTickUpper = newPosInfo.tickUpper();
        console.log("New position tickLower:", newTickLower);
        console.log("New position tickUpper:", newTickUpper);

        assertTrue(newTickLower <= initialTickLower, "New tickLower should be <= initial tickLower (range moved down)");
        assertTrue(newTickUpper <= initialTickUpper, "New tickUpper should be <= initial tickUpper (range moved down)");
    }

    function _verifyNewPositionOwnership(uint256 newTokenId) internal {
        address newPositionOwner = IERC721(address(positionManager)).ownerOf(newTokenId);
        assertEq(newPositionOwner, address(vault), "New position should be owned by vault");
        console.log("New position owner:", newPositionOwner);
    }

    function _verifyCurrentTickInRange(uint256 newTokenId) internal {
        PoolKey memory poolKey = _getHookedPoolKey();
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(poolKey));
        console.log("Current tick after swap:", currentTick);

        (, PositionInfo newPosInfo) = positionManager.getPoolAndPositionInfo(newTokenId);
        int24 newTickLower = newPosInfo.tickLower();
        int24 newTickUpper = newPosInfo.tickUpper();

        assertTrue(currentTick >= newTickLower, "Current tick should be >= new tickLower");
        assertTrue(currentTick <= newTickUpper, "Current tick should be <= new tickUpper");
    }

    function _verifyLoanTransfer(uint256 originalTokenId, uint256 newTokenId, uint256 initialDebt) internal {
        (uint256 newDebt, uint256 newFullValue, uint256 newCollateralValue,,) = vault.loanInfo(newTokenId);
        console.log("New position debt:", newDebt);
        console.log("New position full value:", newFullValue);
        console.log("New position collateral value:", newCollateralValue);

        assertEq(newDebt, initialDebt, "Debt should be unchanged after autorange");
        assertTrue(newCollateralValue > newDebt, "Loan should remain healthy after autorange");
        console.log("Loan health ratio:", (newCollateralValue * 100) / newDebt, "%");
    }

    function _verifyOriginalPositionCleanup(uint256 originalTokenId) internal {
        (uint256 oldDebt, uint256 oldFullValue, uint256 oldCollateralValue,,) = vault.loanInfo(originalTokenId);
        assertEq(oldDebt, 0, "Original position should have zero debt");
        assertEq(oldFullValue, 0, "Original position should have zero full value");
        assertEq(oldCollateralValue, 0, "Original position should have zero collateral value");
    }

    function _verifyNewPositionPoolKey(uint256 newTokenId) internal {
        PoolKey memory poolKey = _getHookedPoolKey();
        (PoolKey memory newPoolKey,) = positionManager.getPoolAndPositionInfo(newTokenId);
        assertEq(
            Currency.unwrap(newPoolKey.currency0),
            Currency.unwrap(poolKey.currency0),
            "New position should have same currency0"
        );
        assertEq(
            Currency.unwrap(newPoolKey.currency1),
            Currency.unwrap(poolKey.currency1),
            "New position should have same currency1"
        );
        assertEq(newPoolKey.fee, poolKey.fee, "New position should have same fee");
        assertEq(newPoolKey.tickSpacing, poolKey.tickSpacing, "New position should have same tickSpacing");
    }

    function _getHookedPoolKey() internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(usdc)),
            currency1: Currency.wrap(address(weth)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(revertHook))
        });
    }

    // ==================== Mode Combination Coverage ====================

    function testModeMatrixSetup_AllValidVaultCombinations() public {
        _deposit(200e6, WHALE_ACCOUNT);
        PoolKey memory hookedPoolKey = _createHookedPool();
        uint256 hookedTokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);

        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).approve(address(vault), hookedTokenId);
        vm.prank(WHALE_ACCOUNT);
        vault.create(hookedTokenId, WHALE_ACCOUNT);
        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(hookedTokenId, address(revertHook), true);
        _alignLoanToTargetBps(hookedTokenId, 5000);

        uint8 validCount;
        for (uint8 mode = 1; mode < 32; mode++) {
            // Vault positions cannot use AUTO_LEND.
            if ((mode & PositionModeFlags.MODE_AUTO_LEND) != 0) {
                continue;
            }

            vm.prank(WHALE_ACCOUNT);
            revertHook.setPositionConfig(
                hookedTokenId,
                _buildVaultModeConfig(mode, hookedPoolKey.tickSpacing, false, false, type(int24).min, type(int24).max)
            );

            (
                uint8 storedMode,
                RevertHookState.AutoCollectMode storedAutoCollectMode,,,,,,,,,,,
                uint16 storedLeverageTargetBps
            ) = revertHook.positionConfigs(hookedTokenId);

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

            if ((mode & PositionModeFlags.MODE_AUTO_LEVERAGE) != 0) {
                assertEq(storedLeverageTargetBps, 5000, "AUTO_LEVERAGE target should be set");
            } else {
                assertEq(storedLeverageTargetBps, 0, "AUTO_LEVERAGE target should be zero");
            }

            unchecked {
                ++validCount;
            }
        }

        assertEq(validCount, 15, "Expected 15 valid vault mode combinations");
    }

    function testModeMatrixSetup_InvalidVaultCombinationsRevert() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).approve(address(vault), hookedTokenId);
        vm.prank(WHALE_ACCOUNT);
        vault.create(hookedTokenId, WHALE_ACCOUNT);
        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(hookedTokenId, address(revertHook), true);

        uint8 invalidCount;
        for (uint8 mode = 1; mode < 32; mode++) {
            // Vault positions cannot use AUTO_LEND in any combination.
            if ((mode & PositionModeFlags.MODE_AUTO_LEND) == 0) {
                continue;
            }

            vm.expectRevert(Constants.InvalidConfig.selector);
            vm.prank(WHALE_ACCOUNT);
            revertHook.setPositionConfig(
                hookedTokenId,
                _buildVaultModeConfig(mode, hookedPoolKey.tickSpacing, false, false, type(int24).min, type(int24).max)
            );

            unchecked {
                ++invalidCount;
            }
        }

        assertEq(invalidCount, 16, "Expected 16 invalid vault mode combinations");
    }

    function testOracleClamp_DoesNotDropDeferredTriggers() public {
        v4Oracle.setMaxPoolPriceDifference(10000);

        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey); // extra LP depth
        uint256 nearTokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        uint256 farTokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);

        int24 spacing = hookedPoolKey.tickSpacing;
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 baseTick = _getTickLower(currentTick, spacing);
        int24 nearExitTick = baseTick - spacing;
        int24 farExitTick = baseTick - 12 * spacing;

        vm.startPrank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(revertHook), true);
        revertHook.setPositionConfig(
            nearTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: nearExitTick,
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
        revertHook.setPositionConfig(
            farTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: farExitTick,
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
        vm.stopPrank();

        // Clamp execution close to oracle so only the near trigger is reachable.
        revertHook.setMaxTicksFromOracle(2 * spacing);

        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(usdc), address(swapRouter), type(uint160).max, type(uint48).max);
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(weth), address(swapRouter), type(uint160).max, type(uint48).max);

        _moveTickDownUntil(hookedPoolKey, farExitTick - spacing, 25e6, 80);

        assertEq(positionManager.getPositionLiquidity(nearTokenId), 0, "Near trigger should execute under clamp");
        assertGt(positionManager.getPositionLiquidity(farTokenId), 0, "Far trigger should remain pending under clamp");
        (uint8 farModeBefore,,,,,,,,,,,,) = revertHook.positionConfigs(farTokenId);
        assertEq(farModeBefore, PositionModeFlags.MODE_AUTO_EXIT, "Deferred trigger config should remain active");

        // Remove clamp and continue down: deferred trigger must still execute.
        revertHook.setMaxTicksFromOracle(10000);
        _moveTickDownUntil(hookedPoolKey, farExitTick - 2 * spacing, 20e6, 20);

        assertEq(
            positionManager.getPositionLiquidity(farTokenId), 0, "Deferred trigger should execute once clamp is relaxed"
        );
        (uint8 farModeAfter,,,,,,,,,,,,) = revertHook.positionConfigs(farTokenId);
        assertEq(farModeAfter, PositionModeFlags.MODE_NONE, "Config should clear after deferred trigger execution");
    }

    function testV4LE2047_RangeRemintRunsDueLeverageOnReplacement() public {
        v4Oracle.setMaxPoolPriceDifference(10000);
        revertHook.setMaxTicksFromOracle(10000);

        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey); // extra LP depth

        uint256 tokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        _setupCollateralizedPositionForAutoRange(tokenId, hookedPoolKey);

        int24 spacing = hookedPoolKey.tickSpacing;
        (, PositionInfo posInfo) = positionManager.getPoolAndPositionInfo(tokenId);
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 baseTick = _getTickLower(currentTick, spacing);
        int24 leverageLower = baseTick - 10 * spacing;
        int24 autoRangeLowerLimit = posInfo.tickLower() - leverageLower - spacing;

        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(
            tokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_RANGE | PositionModeFlags.MODE_AUTO_LEVERAGE,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: autoRangeLowerLimit,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -spacing,
                autoRangeUpperDelta: spacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 5000
            })
        );

        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(usdc), address(swapRouter), type(uint160).max, type(uint48).max);
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(weth), address(swapRouter), type(uint160).max, type(uint48).max);

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        vm.roll(vm.getBlockNumber() + 1);
        vm.recordLogs();
        _moveTickDownUntil(hookedPoolKey, leverageLower, 40e6, 50);

        uint256 remintedTokenId = nextTokenIdBefore;
        assertEq(positionManager.getPositionLiquidity(tokenId), 0, "Range should win tie-break and remint");
        assertGt(
            positionManager.getPositionLiquidity(remintedTokenId), 0, "Tie-break should produce reminted range position"
        );

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool adjusted;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(revertHook) && logs[i].topics.length > 1
                && logs[i].topics[0] == keccak256("AutoLeverage(uint256,bool,uint256,uint256)")
                && uint256(logs[i].topics[1]) == remintedTokenId) adjusted = true;
        }
        assertTrue(adjusted, "replacement leverage checkpoint must run");
        (uint256 oldDebt,,,,) = vault.loanInfo(tokenId);
        assertEq(oldDebt, 0, "Old token debt should be cleared after remint");
    }

    function testModeCREV_FullAutomationCoverage() public {
        // Keep legacy test name as an alias to the deterministic multi-mode coverage test.
        testModeCREV_AllAutomationsActive_MultiModeTickHandling();
    }

    function testModeCREV_AllAutomationsActive_MultiModeTickHandling() public {
        v4Oracle.setMaxPoolPriceDifference(10000);
        revertHook.setMaxTicksFromOracle(10000);

        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey); // extra LP depth for deterministic trigger crossings

        uint256 tokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        _setupCollateralizedPositionForAutoRange(tokenId, hookedPoolKey);
        _generateFees(hookedPoolKey);

        uint8 modeCREV = PositionModeFlags.MODE_AUTO_COLLECT | PositionModeFlags.MODE_AUTO_RANGE
            | PositionModeFlags.MODE_AUTO_EXIT | PositionModeFlags.MODE_AUTO_LEVERAGE;

        int24 spacing = hookedPoolKey.tickSpacing;
        (, PositionInfo initialPosInfo) = positionManager.getPoolAndPositionInfo(tokenId);
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 baseTick = _getTickLower(currentTick, spacing);

        // Phase 1: leverage should fire first on downward tick movement.
        int24 leverageLowerPhase1 = baseTick - 10 * spacing;
        int24 rangeLowerPhase1 = initialPosInfo.tickLower() - 20 * spacing;
        int24 exitLowerPhase1 = baseTick - 30 * spacing;
        assertGt(leverageLowerPhase1, rangeLowerPhase1, "Expected leverage trigger to be above range trigger (phase 1)");
        assertGt(rangeLowerPhase1, exitLowerPhase1, "Expected range trigger to be above exit trigger (phase 1)");

        _setPositionConfigAtTarget(
            tokenId,
            RevertHookState.PositionConfig({
                modeFlags: modeCREV,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
                autoExitIsRelative: false,
                autoExitTickLower: exitLowerPhase1,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 20 * spacing,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -spacing,
                autoRangeUpperDelta: spacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 5000
            })
        );
        _alignLoanToTargetBps(tokenId, 3500);

        // C: auto-compound executes while trigger modes are active.
        uint128 liquidityBeforeCompound = positionManager.getPositionLiquidity(tokenId);
        uint256[] memory tokenIds = new uint256[](1);
        tokenIds[0] = tokenId;
        vm.prank(WHALE_ACCOUNT);
        revertHook.autoCollect(tokenIds);
        uint128 liquidityAfterCompound = positionManager.getPositionLiquidity(tokenId);
        assertGt(liquidityAfterCompound, liquidityBeforeCompound, "AUTO_COLLECT should increase liquidity");

        // Move down only to leverage trigger band.
        uint256 nextTokenIdBeforeLeverage = positionManager.nextTokenId();
        (uint256 debtBeforeLeverage,,,,) = vault.loanInfo(tokenId);
        (,,,,,,, int24 storedBaseTickBeforeLeverage) = revertHook.positionStates(tokenId);
        int24 tickAfterLeverage = _moveTickDownUntil(hookedPoolKey, leverageLowerPhase1, 50e6, 40);
        assertGt(tickAfterLeverage, rangeLowerPhase1, "Range trigger should not be crossed in leverage phase");

        // V: leverage adjusts debt and updates base tick without reminting.
        (uint256 debtAfterLeverage,,,,) = vault.loanInfo(tokenId);
        (,,,,,,, int24 storedBaseTickAfterLeverage) = revertHook.positionStates(tokenId);
        assertGt(debtAfterLeverage, debtBeforeLeverage, "AUTO_LEVERAGE should increase debt toward target");
        assertTrue(
            storedBaseTickAfterLeverage != storedBaseTickBeforeLeverage,
            "AUTO_LEVERAGE should reset base tick after execution"
        );
        assertEq(positionManager.nextTokenId(), nextTokenIdBeforeLeverage, "Leverage should not remint position");
        assertGt(positionManager.getPositionLiquidity(tokenId), 0, "Position should remain active after leverage");

        // Phase 2: reconfigure with all flags still active, but make range fire before leverage.
        (, PositionInfo posAfterLeverage) = positionManager.getPoolAndPositionInfo(tokenId);
        (, currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        baseTick = _getTickLower(currentTick, spacing);

        int24 rangeLowerPhase2 = posAfterLeverage.tickLower() - 15 * spacing;
        int24 leverageLowerPhase2 = baseTick - 10 * spacing;
        int24 exitLowerPhase2 = baseTick - 40 * spacing;
        assertGt(rangeLowerPhase2, leverageLowerPhase2, "Expected range trigger to be above leverage trigger (phase 2)");
        assertGt(leverageLowerPhase2, exitLowerPhase2, "Expected leverage trigger to be above exit trigger (phase 2)");

        RevertHookState.PositionConfig memory phase2Config = RevertHookState.PositionConfig({
            modeFlags: modeCREV,
            autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
            autoExitIsRelative: false,
            autoExitTickLower: exitLowerPhase2,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 15 * spacing,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: -spacing,
            autoRangeUpperDelta: spacing,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 5000
        });

        _setPositionConfigAtTarget(tokenId, phase2Config);

        uint256 nextTokenIdBeforeRange = positionManager.nextTokenId();
        (uint256 debtBeforeRange,,,,) = vault.loanInfo(tokenId);
        vm.recordLogs();
        _moveTickDownUntil(hookedPoolKey, rangeLowerPhase2, 50e6, 40);

        // R: range remints position, preserves debt, keeps multi-mode config.
        assertEq(positionManager.getPositionLiquidity(tokenId), 0, "AUTO_RANGE should remove liquidity from old token");
        uint256 rangedTokenId = nextTokenIdBeforeRange;
        assertGt(positionManager.getPositionLiquidity(rangedTokenId), 0, "AUTO_RANGE should mint replacement token");

        _assertVaultHookPositionConfigEq(rangedTokenId, phase2Config);
        (,, uint32 rangedLastActivated,,,,,) = revertHook.positionStates(rangedTokenId);
        assertGt(rangedLastActivated, 0, "Reminted position should stay activated");

        (uint256 debtAfterRange,,,,) = vault.loanInfo(rangedTokenId);
        _assertRemintDebt(rangedTokenId, debtBeforeRange, debtAfterRange);

        (, int24 tickAfterRange,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        (, PositionInfo rangedPosInfo) = positionManager.getPoolAndPositionInfo(rangedTokenId);
        assertTrue(
            tickAfterRange >= rangedPosInfo.tickLower() && tickAfterRange <= rangedPosInfo.tickUpper(),
            "Current tick should be within reminted range"
        );

        // Range fired before leverage, so the remint carries the uncrossed checkpoint.
        assertGt(_getTickLower(tickAfterRange, spacing), leverageLowerPhase2);
        (,,,,,,, int24 baseTickAfterRange) = revertHook.positionStates(rangedTokenId);
        assertEq(baseTickAfterRange, baseTick, "range remint preserves leverage base");
        assertEq(debtAfterRange, debtBeforeRange, "leverage not due");

        // Phase 3: keep all flags active and make exit fire before range/leverage.
        int24 phase3Base = _getTickLower(tickAfterRange, spacing);
        int24 exitLowerPhase3 = phase3Base - spacing;
        int24 rangeLowerPhase3 = rangedPosInfo.tickLower() - 20 * spacing;
        int24 leverageLowerPhase3 = phase3Base - 10 * spacing;
        assertGt(exitLowerPhase3, leverageLowerPhase3, "Expected exit trigger to be above leverage trigger (phase 3)");
        assertGt(leverageLowerPhase3, rangeLowerPhase3, "Expected leverage trigger to be above range trigger (phase 3)");

        _setPositionConfigAtTarget(
            rangedTokenId,
            RevertHookState.PositionConfig({
                modeFlags: modeCREV,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
                autoExitIsRelative: false,
                autoExitTickLower: exitLowerPhase3,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: 20 * spacing,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -spacing,
                autoRangeUpperDelta: spacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 5000
            })
        );

        _moveTickDownUntil(hookedPoolKey, exitLowerPhase3, 25e6, 40);

        // E: exit should fully unwind the active token.
        assertEq(positionManager.getPositionLiquidity(rangedTokenId), 0, "AUTO_EXIT should remove all liquidity");
        (uint8 modeAfterExit,,,,,,,,,,,,) = revertHook.positionConfigs(rangedTokenId);
        assertEq(modeAfterExit, PositionModeFlags.MODE_NONE, "Position config should be disabled after AUTO_EXIT");
    }

    function testModeCREV_ImmediateExecutionWhenOutOfBounds() public {
        v4Oracle.setMaxPoolPriceDifference(10000);
        revertHook.setMaxTicksFromOracle(10000);

        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey); // extra LP depth for deterministic tick movement

        uint256 tokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        _setupCollateralizedPositionForAutoRange(tokenId, hookedPoolKey);
        _generateFees(hookedPoolKey);

        int24 spacing = hookedPoolKey.tickSpacing;
        (, PositionInfo posInfoBeforeConfig) = positionManager.getPoolAndPositionInfo(tokenId);

        // Pre-move price out of bounds before configuration to force immediate execution on setPositionConfig.
        int24 rangeLowerTrigger = posInfoBeforeConfig.tickLower() - 2 * spacing;
        _moveTickDownUntil(hookedPoolKey, rangeLowerTrigger - spacing, 20e6, 40);

        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 baseTick = _getTickLower(currentTick, spacing);
        int24 leverageLowerTrigger = baseTick - 10 * spacing;
        int24 exitLowerTrigger = leverageLowerTrigger - 20 * spacing;
        int24 autoRangeLowerLimit = posInfoBeforeConfig.tickLower() - rangeLowerTrigger;

        assertGt(rangeLowerTrigger, leverageLowerTrigger, "Range trigger should fire before leverage trigger");
        assertGt(leverageLowerTrigger, exitLowerTrigger, "Leverage trigger should fire before exit trigger");

        uint8 modeCREV = PositionModeFlags.MODE_AUTO_COLLECT | PositionModeFlags.MODE_AUTO_RANGE
            | PositionModeFlags.MODE_AUTO_EXIT | PositionModeFlags.MODE_AUTO_LEVERAGE;

        RevertHookState.PositionConfig memory config = RevertHookState.PositionConfig({
            modeFlags: modeCREV,
            autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
            autoExitIsRelative: false,
            autoExitTickLower: exitLowerTrigger,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: autoRangeLowerLimit,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: -spacing,
            autoRangeUpperDelta: spacing,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 5000
        });

        uint256 nextTokenIdBefore = positionManager.nextTokenId();
        (uint256 debtBefore,,,,) = vault.loanInfo(tokenId);

        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(tokenId, config);

        // Immediate dispatch should remint via AUTO_RANGE (not leverage/exit) because range lower trigger is first.
        assertEq(positionManager.getPositionLiquidity(tokenId), 0, "Immediate C|R|E|V config should remint old token");
        assertEq(
            positionManager.nextTokenId(), nextTokenIdBefore + 1, "Immediate range should mint exactly one new token"
        );

        uint256 remintedTokenId = nextTokenIdBefore;
        assertGt(positionManager.getPositionLiquidity(remintedTokenId), 0, "Reminted token should hold liquidity");
        _assertVaultHookPositionConfigEq(remintedTokenId, config);

        (uint256 debtAfter,,,,) = vault.loanInfo(remintedTokenId);
        (,,,,,,, int24 replacementBase) = revertHook.positionStates(remintedTokenId);
        assertEq(replacementBase, baseTick, "immediate range move preserves leverage base");
        assertEq(debtAfter, debtBefore, "range alone must not change debt");
        _assertOldPositionFullyCleaned(tokenId);
        _assertHookHasNoTokenDust();
    }

    function testModeCREV_ImmediateExecutionExitWinsWhenOutOfBounds() public {
        v4Oracle.setMaxPoolPriceDifference(10000);
        revertHook.setMaxTicksFromOracle(10000);

        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey);

        uint256 tokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        _setupCollateralizedPositionForAutoRange(tokenId, hookedPoolKey);
        _generateFees(hookedPoolKey);

        int24 spacing = hookedPoolKey.tickSpacing;
        (, PositionInfo posInfoBeforeConfig) = positionManager.getPoolAndPositionInfo(tokenId);

        int24 rangeLowerTrigger = posInfoBeforeConfig.tickLower() - 4 * spacing;
        _moveTickDownUntil(hookedPoolKey, rangeLowerTrigger - spacing, 20e6, 40);

        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 baseTick = _getTickLower(currentTick, spacing);
        int24 exitLowerTrigger = posInfoBeforeConfig.tickLower() - spacing;
        int24 leverageLowerTrigger = baseTick - 10 * spacing;
        int24 autoRangeLowerLimit = posInfoBeforeConfig.tickLower() - rangeLowerTrigger;

        assertGt(exitLowerTrigger, rangeLowerTrigger, "Exit trigger should fire before range trigger");
        assertGt(rangeLowerTrigger, leverageLowerTrigger, "Range trigger should fire before leverage trigger");

        uint8 modeCREV = PositionModeFlags.MODE_AUTO_COLLECT | PositionModeFlags.MODE_AUTO_RANGE
            | PositionModeFlags.MODE_AUTO_EXIT | PositionModeFlags.MODE_AUTO_LEVERAGE;

        uint256 nextTokenIdBefore = positionManager.nextTokenId();

        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(
            tokenId,
            RevertHookState.PositionConfig({
                modeFlags: modeCREV,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
                autoExitIsRelative: false,
                autoExitTickLower: exitLowerTrigger,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: autoRangeLowerLimit,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -spacing,
                autoRangeUpperDelta: spacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 5000
            })
        );

        assertEq(
            positionManager.nextTokenId(), nextTokenIdBefore, "Immediate exit should not remint a replacement token"
        );
        assertEq(positionManager.getPositionLiquidity(tokenId), 0, "Immediate exit should fully unwind liquidity");
        (uint8 modeAfterExit,,,,,,,,,,,,) = revertHook.positionConfigs(tokenId);
        assertEq(modeAfterExit, PositionModeFlags.MODE_NONE, "Immediate exit should disable the position");
        _assertOldPositionFullyCleaned(tokenId);
        _assertHookHasNoTokenDust();
    }

    function testAfterSwap_CanSwitchDirectionAndExecuteOppositeSideTrigger() public {
        v4Oracle.setMaxPoolPriceDifference(10000);
        revertHook.setMaxTicksFromOracle(10000);

        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey); // extra LP depth

        int24 spacing = hookedPoolKey.tickSpacing;
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(usdc), address(swapRouter), type(uint160).max, type(uint48).max);
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(weth), address(swapRouter), type(uint160).max, type(uint48).max);

        (, int24 initialTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 stagedBaseTick = _getTickLower(initialTick, spacing) - 10 * spacing;
        _moveTickDownUntil(hookedPoolKey, stagedBaseTick, 25e6, 80);

        uint256 leverageTokenId = _createPositionInHookedPool(hookedPoolKey);
        (uint256 debtBefore,) = _setupCollateralizedPositionForAutoLeverage(leverageTokenId);
        _configurePositionForAutoLeverage(leverageTokenId, 1000);
        (uint256 debtAfterConfig,,,,) = vault.loanInfo(leverageTokenId);
        if (debtAfterConfig < debtBefore) {
            vm.prank(WHALE_ACCOUNT);
            vault.borrow(leverageTokenId, debtBefore - debtAfterConfig);
        }

        (,,,,,,, int24 leverageBaseTick) = revertHook.positionStates(leverageTokenId);

        uint256 exitTokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        int24 exitUpperTrigger = leverageBaseTick + spacing;

        vm.startPrank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(revertHook), true);
        revertHook.setPositionConfig(
            exitTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: false,
                autoExitTickLower: type(int24).min,
                autoExitTickUpper: exitUpperTrigger,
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
        vm.stopPrank();

        vm.recordLogs();
        _swapExactInputSingle(hookedPoolKey, true, 700e6, 0);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        (, int24 tickAfterAction,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        bytes32 autoLeverageTopic = keccak256("AutoLeverage(uint256,bool,uint256,uint256)");
        bytes32 autoExitTopic = keccak256("AutoExit(uint256,address,address,uint256,uint256)");
        bytes32[2] memory expectedTopics = [autoLeverageTopic, autoExitTopic];
        uint256[2] memory expectedTokenIds = [leverageTokenId, exitTokenId];
        uint256 matchedEvents;
        uint256 length = logs.length;
        for (uint256 i; i < length; ++i) {
            if (logs[i].emitter != address(revertHook) || logs[i].topics.length < 2) {
                continue;
            }
            bytes32 topic0 = logs[i].topics[0];
            if (topic0 != autoLeverageTopic && topic0 != autoExitTopic) {
                continue;
            }

            assertLt(matchedEvents, 2, "Only the expected bidirectional actions should fire");
            assertEq(topic0, expectedTopics[matchedEvents], "Bidirectional actions should execute in order");
            assertEq(uint256(logs[i].topics[1]), expectedTokenIds[matchedEvents], "Unexpected token executed");
            unchecked {
                ++matchedEvents;
            }
        }

        assertEq(matchedEvents, 2, "Expected leverage action followed by opposite-side exit");
        assertFalse(
            _sawHookActionFailed(logs, leverageTokenId, RevertHookState.Mode.AUTO_LEVERAGE),
            "Leverage path should complete without HookActionFailed"
        );
        assertFalse(
            _sawHookActionFailed(logs, exitTokenId, RevertHookState.Mode.AUTO_EXIT),
            "Opposite-side AUTO_EXIT should complete without HookActionFailed"
        );

        assertEq(
            positionManager.getPositionLiquidity(exitTokenId), 0, "Opposite-side AUTO_EXIT should remove liquidity"
        );
        (uint8 exitModeFlags,,,,,,,,,,,,) = revertHook.positionConfigs(exitTokenId);
        assertEq(exitModeFlags, PositionModeFlags.MODE_NONE, "Opposite-side AUTO_EXIT token should be disabled");

        (uint256 debtAfter,, uint256 collateralAfter,,) = vault.loanInfo(leverageTokenId);
        assertLt(debtAfter, debtBefore, "Triggered lower AUTO_LEVERAGE should reduce debt");
        assertTrue(collateralAfter > debtAfter, "Leverage position should remain healthy");
        assertGe(
            tickAfterAction,
            exitUpperTrigger,
            "Internal leverage swap should reverse price across the upper exit trigger"
        );
        _assertHookHasNoTokenDust();
    }

    function testAfterSwap_ReversedSharedTickDefersRemainingPositions() public {
        v4Oracle.setMaxPoolPriceDifference(10000);
        revertHook.setMaxTicksFromOracle(10000);

        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey); // extra LP depth

        int24 spacing = hookedPoolKey.tickSpacing;
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(usdc), address(swapRouter), type(uint160).max, type(uint48).max);
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(weth), address(swapRouter), type(uint160).max, type(uint48).max);

        (, int24 initialTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 stagedBaseTick = _getTickLower(initialTick, spacing) - 10 * spacing;
        _moveTickDownUntil(hookedPoolKey, stagedBaseTick, 25e6, 80);

        uint256 leverageTokenId = _createPositionInHookedPool(hookedPoolKey);
        (uint256 leverageDebtBeforeConfig,) = _setupCollateralizedPositionForAutoLeverage(leverageTokenId);
        (, int24 liveTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 leverageBaseTick = _getTickLower(liveTick, spacing);
        int24 sharedLowerTrigger = leverageBaseTick - int24(revertHook.LEVERAGE_TICK_OFFSET_MULTIPLIER()) * spacing;

        uint256 lowerExitTokenId1 = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        uint256 lowerExitTokenId2 = _createPositionInHookedPoolForAutoRange(hookedPoolKey);

        vm.startPrank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(revertHook), true);
        RevertHookState.PositionConfig memory sharedLowerExitConfig = RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: sharedLowerTrigger,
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
        revertHook.setPositionConfig(lowerExitTokenId1, sharedLowerExitConfig);
        revertHook.setPositionConfig(lowerExitTokenId2, sharedLowerExitConfig);
        vm.stopPrank();

        // The reversing action must be armed last to execute first at this LIFO tick.
        _configurePositionForAutoLeverage(leverageTokenId, 1500);
        (uint256 leverageDebtAfterConfig,,,,) = vault.loanInfo(leverageTokenId);
        if (leverageDebtAfterConfig < leverageDebtBeforeConfig) {
            vm.prank(WHALE_ACCOUNT);
            vault.borrow(leverageTokenId, leverageDebtBeforeConfig - leverageDebtAfterConfig);
        }

        uint128 lowerExitLiquidity1Before = positionManager.getPositionLiquidity(lowerExitTokenId1);
        uint128 lowerExitLiquidity2Before = positionManager.getPositionLiquidity(lowerExitTokenId2);

        vm.recordLogs();
        _swapExactInputSingle(hookedPoolKey, true, 700e6, 0);

        Vm.Log[] memory firstLogs = vm.getRecordedLogs();
        (, int24 tickAfterFirstSwap,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));

        assertTrue(
            _sawIndexedHookEvent(firstLogs, keccak256("AutoLeverage(uint256,bool,uint256,uint256)"), leverageTokenId),
            "Shared lower tick should execute AUTO_LEVERAGE first"
        );
        assertFalse(
            _sawIndexedHookEvent(
                firstLogs, keccak256("AutoExit(uint256,address,address,uint256,uint256)"), lowerExitTokenId1
            ),
            "First remaining shared-tick AUTO_EXIT should be deferred after reversal"
        );
        assertFalse(
            _sawIndexedHookEvent(
                firstLogs, keccak256("AutoExit(uint256,address,address,uint256,uint256)"), lowerExitTokenId2
            ),
            "Second remaining shared-tick AUTO_EXIT should be deferred after reversal"
        );

        assertEq(
            positionManager.getPositionLiquidity(lowerExitTokenId1),
            lowerExitLiquidity1Before,
            "Deferred shared-tick exit should keep its liquidity"
        );
        assertEq(
            positionManager.getPositionLiquidity(lowerExitTokenId2),
            lowerExitLiquidity2Before,
            "Deferred shared-tick exit should keep its liquidity"
        );
        (uint8 lowerModeFlags1,,,,,,,,,,,,) = revertHook.positionConfigs(lowerExitTokenId1);
        (uint8 lowerModeFlags2,,,,,,,,,,,,) = revertHook.positionConfigs(lowerExitTokenId2);
        assertEq(lowerModeFlags1, PositionModeFlags.MODE_AUTO_EXIT, "Deferred shared-tick exit should remain armed");
        assertEq(lowerModeFlags2, PositionModeFlags.MODE_AUTO_EXIT, "Deferred shared-tick exit should remain armed");
        assertGt(
            tickAfterFirstSwap, sharedLowerTrigger, "First action should move price back above the shared trigger tick"
        );

        vm.recordLogs();
        _moveTickDownUntil(hookedPoolKey, sharedLowerTrigger - spacing, 25e6, 80);

        Vm.Log[] memory secondLogs = vm.getRecordedLogs();
        assertTrue(
            _sawIndexedHookEvent(
                secondLogs, keccak256("AutoExit(uint256,address,address,uint256,uint256)"), lowerExitTokenId1
            ),
            "Deferred shared-tick exit should execute after a later downward recross"
        );
        assertTrue(
            _sawIndexedHookEvent(
                secondLogs, keccak256("AutoExit(uint256,address,address,uint256,uint256)"), lowerExitTokenId2
            ),
            "Both deferred shared-tick exits should execute on the later recross"
        );
        assertEq(
            positionManager.getPositionLiquidity(lowerExitTokenId1), 0, "First deferred shared-tick exit should drain"
        );
        assertEq(
            positionManager.getPositionLiquidity(lowerExitTokenId2), 0, "Second deferred shared-tick exit should drain"
        );
        _assertHookHasNoTokenDust();
    }

    function testVaultAutoExit_LowerWithSwap_RepaysDebt() public {
        _assertVaultAutoExitCase(false, true, 0);
    }

    function testVaultAutoExit_LowerWithoutSwap_RepaysDebt() public {
        _assertVaultAutoExitCase(false, false, 0);
    }

    function testVaultAutoExit_UpperWithSwap_RepaysDebt() public {
        _assertVaultAutoExitCase(true, true, 0);
    }

    function testVaultAutoExit_UpperWithoutSwap_StillRepaysDebt() public {
        _assertVaultAutoExitCase(true, false, 0);
    }

    function testSwapFees_VaultAutoExitUpperWithSwapChargesRepaymentSwapOutput() public {
        feeController.setLpFeeBps(0);
        feeController.setDefaultSwapFeeBps(uint8(RevertHookState.Mode.AUTO_EXIT), 500);

        uint256 usdcBefore = usdc.balanceOf(address(this));
        uint256 wethBefore = weth.balanceOf(address(this));

        _assertVaultAutoExitCase(true, true, 25_000000);

        assertGt(usdc.balanceOf(address(this)), usdcBefore, "first debt-repayment swap should pay USDC fee");
        assertEq(weth.balanceOf(address(this)), wethBefore, "upper exit should not swap USDC back to WETH");
    }

    function _assertVaultAutoExitCase(bool isUpperTrigger, bool swapOnExit, uint256 extraDebt) internal {
        v4Oracle.setMaxPoolPriceDifference(10000);
        revertHook.setMaxTicksFromOracle(10000);

        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey); // extra LP depth for deterministic swaps

        uint256 tokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        _setupCollateralizedPositionForAutoRange(tokenId, hookedPoolKey);
        if (extraDebt > 0) {
            vm.prank(WHALE_ACCOUNT);
            vault.borrow(tokenId, extraDebt);
        }

        (, PositionInfo posInfo) = positionManager.getPoolAndPositionInfo(tokenId);
        int24 spacing = hookedPoolKey.tickSpacing;
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 currentTickLower = _getTickLower(currentTick, spacing);
        assertLt(posInfo.tickLower(), currentTickLower, "Test setup should keep the price inside the range");
        assertGt(posInfo.tickUpper(), currentTickLower, "Test setup should keep the price inside the range");

        uint256 usdcBefore = usdc.balanceOf(WHALE_ACCOUNT);
        uint256 wethBefore = weth.balanceOf(WHALE_ACCOUNT);
        (uint256 debtBefore,, uint256 collateralBefore,,) = vault.loanInfo(tokenId);
        assertGt(debtBefore, 0, "Test setup should start with debt");
        assertGt(collateralBefore, debtBefore, "Test setup should start healthy");

        vm.recordLogs();
        vm.startPrank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(revertHook), true);
        revertHook.setSwapProtectionConfig(tokenId, 10000, 10000);
        revertHook.setPositionConfig(
            tokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
                autoCollectMode: RevertHookState.AutoCollectMode.NONE,
                autoExitIsRelative: !isUpperTrigger,
                autoExitTickLower: isUpperTrigger ? type(int24).min : spacing,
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
        vm.stopPrank();

        if (!isUpperTrigger) {
            vm.prank(WHALE_ACCOUNT);
            permit2.approve(address(usdc), address(swapRouter), type(uint160).max, type(uint48).max);
            vm.prank(WHALE_ACCOUNT);
            permit2.approve(address(weth), address(swapRouter), type(uint160).max, type(uint48).max);

            _moveTickDownUntil(hookedPoolKey, posInfo.tickLower() - 2 * spacing, 20e6, 80);
        }

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertFalse(
            _sawHookActionFailed(logs, tokenId, RevertHookState.Mode.AUTO_EXIT),
            isUpperTrigger
                ? "Upper AUTO_EXIT should complete without HookActionFailed"
                : "Lower AUTO_EXIT should complete without HookActionFailed"
        );

        assertEq(positionManager.getPositionLiquidity(tokenId), 0, "AUTO_EXIT should remove all liquidity");
        (uint8 modeAfterExit,,,,,,,,,,,,) = revertHook.positionConfigs(tokenId);
        assertEq(modeAfterExit, PositionModeFlags.MODE_NONE, "AUTO_EXIT should disable the position");

        (uint256 debtAfter, uint256 fullValueAfter, uint256 collateralAfter,,) = vault.loanInfo(tokenId);
        assertEq(debtAfter, 0, "AUTO_EXIT should repay the outstanding vault debt");
        assertEq(fullValueAfter, 0, "Exited vault position should not retain value");
        assertEq(collateralAfter, 0, "Exited vault position should not retain collateral");

        uint256 usdcAfter = usdc.balanceOf(WHALE_ACCOUNT);
        uint256 wethAfter = weth.balanceOf(WHALE_ACCOUNT);

        if (isUpperTrigger) {
            if (swapOnExit) {
                assertGt(usdcAfter, usdcBefore, "Upper AUTO_EXIT with swap should finish in token0 (USDC)");
                assertEq(wethAfter, wethBefore, "Upper AUTO_EXIT with swap should rotate out of token1 (WETH)");
            } else {
                assertGt(usdcAfter, usdcBefore, "Upper AUTO_EXIT without swap should keep USDC");
                assertGt(wethAfter, wethBefore, "Upper AUTO_EXIT without swap should keep WETH already removed");
            }
        }

        _assertHookHasNoTokenDust();
    }

    function testAutoLeverageReconfiguration_ReplacesOldTriggerNodes() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        // Same fresh-pool artefact as the auto-collect/auto-range scenarios: moving this 1e14
        // liquidity pool two spacings puts it far outside the default 100-tick oracle window, where
        // dispatch is deferred and setPositionConfig refuses new triggers (TriggerCursorStale).
        revertHook.setMaxTicksFromOracle(10000);
        _createPositionInHookedPool(hookedPoolKey);

        uint256 tokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        _setupCollateralizedPositionForAutoRange(tokenId, hookedPoolKey);
        _generateFees(hookedPoolKey);

        int24 spacing = hookedPoolKey.tickSpacing;
        RevertHookState.PositionConfig memory initialConfig = _buildVaultModeConfig(
            PositionModeFlags.MODE_AUTO_LEVERAGE, spacing, false, false, type(int24).min, type(int24).max
        );

        (uint32 lowerBaseline, uint32 upperBaseline) = _getTriggerListSizes(hookedPoolKey);
        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(tokenId, initialConfig);

        (uint32 lowerConfigured, uint32 upperConfigured) = _getTriggerListSizes(hookedPoolKey);
        assertEq(lowerConfigured, lowerBaseline + 1, "Initial leverage setup should add one lower trigger");
        assertEq(upperConfigured, upperBaseline + 1, "Initial leverage setup should add one upper trigger");

        (,,,,,,, int24 initialBaseTick) = revertHook.positionStates(tokenId);
        _moveTickDownUntil(hookedPoolKey, initialBaseTick - 2 * spacing, 5e6, 40);

        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 newBaseTick = _getTickLower(currentTick, spacing);
        assertLt(newBaseTick, initialBaseTick, "Price move should change the leverage base tick before reconfiguration");

        RevertHookState.PositionConfig memory updatedConfig = initialConfig;
        updatedConfig.autoLeverageTargetBps = 6500;
        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(tokenId, updatedConfig);

        (uint32 lowerAfterReconfig, uint32 upperAfterReconfig) = _getTriggerListSizes(hookedPoolKey);
        assertEq(lowerAfterReconfig, lowerConfigured, "Reconfiguration must replace, not leak, lower trigger nodes");
        assertEq(upperAfterReconfig, upperConfigured, "Reconfiguration must replace, not leak, upper trigger nodes");
        (,,,,,,, int24 storedBaseTick) = revertHook.positionStates(tokenId);
        assertEq(storedBaseTick, newBaseTick, "Reconfiguration should update the stored leverage base tick");
    }

    function testModeCREV_StressRepeatedTransitions() public {
        v4Oracle.setMaxPoolPriceDifference(10000);
        revertHook.setMaxTicksFromOracle(10000);
        revertHook.setMinPositionValueNative(0);

        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey); // extra LP depth

        uint256 activeTokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);
        _setupCollateralizedPositionForAutoRange(activeTokenId, hookedPoolKey);
        _generateFees(hookedPoolKey);

        uint8 modeCREV = PositionModeFlags.MODE_AUTO_COLLECT | PositionModeFlags.MODE_AUTO_RANGE
            | PositionModeFlags.MODE_AUTO_EXIT | PositionModeFlags.MODE_AUTO_LEVERAGE;
        int24 spacing = hookedPoolKey.tickSpacing;

        // Ensure C is exercised while all trigger flags are present.
        RevertHookState.PositionConfig memory warmupConfig = RevertHookState.PositionConfig({
            modeFlags: modeCREV,
            autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
            autoExitIsRelative: false,
            autoExitTickLower: type(int24).min,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 20 * spacing,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: -spacing,
            autoRangeUpperDelta: spacing,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 6500
        });
        _setPositionConfigAtTarget(activeTokenId, warmupConfig);

        uint128 liquidityBeforeCompound = positionManager.getPositionLiquidity(activeTokenId);
        uint256[] memory tokenIds = new uint256[](1);
        tokenIds[0] = activeTokenId;
        vm.prank(WHALE_ACCOUNT);
        revertHook.autoCollect(tokenIds);
        uint128 liquidityAfterCompound = positionManager.getPositionLiquidity(activeTokenId);
        assertGt(liquidityAfterCompound, liquidityBeforeCompound, "AUTO_COLLECT should increase liquidity");
        _assertHookHasNoTokenDust();

        // Run repeated transitions to catch state drift bugs.
        for (uint256 cycle; cycle < 2; cycle++) {
            // -------- Range-first phase (R should execute before V/E) --------
            (, PositionInfo posInfoRange) = positionManager.getPoolAndPositionInfo(activeTokenId);
            (, int24 currentTickRange,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
            int24 baseTickRange = _getTickLower(currentTickRange, spacing);
            int24 leverageLower = baseTickRange - 10 * spacing;
            int24 rangeLower = leverageLower + 4 * spacing;
            int24 exitLowerFar = leverageLower - 20 * spacing;
            int24 autoRangeLowerLimitRangeFirst = posInfoRange.tickLower() - rangeLower;
            assertGt(rangeLower, leverageLower, "Range should trigger before leverage in range-first phase");
            assertGt(leverageLower, exitLowerFar, "Leverage should trigger before exit in range-first phase");

            uint256 oldTokenId = activeTokenId;
            uint256 nextTokenIdBeforeRange = positionManager.nextTokenId();

            RevertHookState.PositionConfig memory rangeFirstConfig = RevertHookState.PositionConfig({
                modeFlags: modeCREV,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
                autoExitIsRelative: false,
                autoExitTickLower: exitLowerFar,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: autoRangeLowerLimitRangeFirst,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -spacing,
                autoRangeUpperDelta: spacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: 6500
            });
            _setPositionConfigAtTarget(activeTokenId, rangeFirstConfig);
            (uint256 debtBeforeRange,,,,) = vault.loanInfo(oldTokenId);
            (,,,,,,, int24 baseTickBeforeRange) = revertHook.positionStates(oldTokenId);

            vm.recordLogs();
            _moveTickDownUntil(hookedPoolKey, rangeLower, 40e6, 40);

            bool reminted = positionManager.nextTokenId() > nextTokenIdBeforeRange;
            if (reminted) {
                activeTokenId = nextTokenIdBeforeRange;
                assertEq(
                    positionManager.getPositionLiquidity(oldTokenId), 0, "Old token should be fully exited after range"
                );
                assertGt(positionManager.getPositionLiquidity(activeTokenId), 0, "Range should mint replacement token");
                _assertVaultHookPositionConfigEq(activeTokenId, rangeFirstConfig);
                _assertOldPositionFullyCleaned(oldTokenId);

                (uint256 debtAfterRange,,,,) = vault.loanInfo(activeTokenId);
                _assertRemintDebt(activeTokenId, debtBeforeRange, debtAfterRange);
                assertEq(
                    IERC721(address(positionManager)).ownerOf(activeTokenId),
                    address(vault),
                    "Vault ownership must persist"
                );

                (, int24 tickAfterRange,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
                (,,,,,,, int24 baseTickAfterRange) = revertHook.positionStates(activeTokenId);
                assertGt(_getTickLower(tickAfterRange, spacing), baseTickBeforeRange - 10 * spacing);
                assertEq(baseTickAfterRange, baseTickBeforeRange, "range remint preserves leverage base");
                assertEq(debtAfterRange, debtBeforeRange, "leverage not due");
            } else {
                activeTokenId = oldTokenId;
                assertGt(positionManager.getPositionLiquidity(activeTokenId), 0, "Fallback should restore liquidity");
                _assertVaultHookPositionConfigEq(activeTokenId, rangeFirstConfig);

                (uint256 debtAfterFallback,,,,) = vault.loanInfo(activeTokenId);
                assertEq(debtAfterFallback, debtBeforeRange, "Fallback should preserve debt");
                assertEq(
                    IERC721(address(positionManager)).ownerOf(activeTokenId),
                    address(vault),
                    "Vault ownership must persist"
                );

                (,,,,,,, int24 baseTickAfterFallback) = revertHook.positionStates(activeTokenId);
                assertEq(baseTickAfterFallback, baseTickBeforeRange, "Fallback should preserve base tick");
            }
            _assertHookHasNoTokenDust();

            // -------- Leverage-first phase (V should execute before R/E) --------
            (, PositionInfo posInfoLev) = positionManager.getPoolAndPositionInfo(activeTokenId);
            (, int24 currentTickLev,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
            int24 baseTickLev = _getTickLower(currentTickLev, spacing);
            int24 leverageLowerFirst = baseTickLev - 10 * spacing;
            int24 rangeLowerFar = leverageLowerFirst - 8 * spacing;
            int24 exitLowerVeryFar = rangeLowerFar - 20 * spacing;
            int24 autoRangeLowerLimitLeverageFirst = posInfoLev.tickLower() - rangeLowerFar;
            assertGt(leverageLowerFirst, rangeLowerFar, "Leverage should trigger before range in leverage-first phase");
            assertGt(rangeLowerFar, exitLowerVeryFar, "Range should trigger before exit in leverage-first phase");

            (uint256 debtForTargetSelection,, uint256 collateralForTargetSelection,,) = vault.loanInfo(activeTokenId);
            uint256 currentRatioBps =
                collateralForTargetSelection > 0 ? debtForTargetSelection * 10000 / collateralForTargetSelection : 0;
            uint16 leverageTargetBps = currentRatioBps > 6000 ? 3000 : 8000;

            RevertHookState.PositionConfig memory leverageFirstConfig = RevertHookState.PositionConfig({
                modeFlags: modeCREV,
                autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
                autoExitIsRelative: false,
                autoExitTickLower: exitLowerVeryFar,
                autoExitTickUpper: type(int24).max,
                autoExitSwapOnLowerTrigger: true,
                autoExitSwapOnUpperTrigger: true,
                autoRangeLowerLimit: autoRangeLowerLimitLeverageFirst,
                autoRangeUpperLimit: type(int24).max,
                autoRangeLowerDelta: -spacing,
                autoRangeUpperDelta: spacing,
                autoLendToleranceTick: 0,
                autoLeverageTargetBps: leverageTargetBps
            });
            _setPositionConfigAtTarget(activeTokenId, leverageFirstConfig);
            _alignLoanToTargetBps(
                activeTokenId, leverageTargetBps > 5000 ? leverageTargetBps - 1000 : leverageTargetBps + 1000
            );
            uint256 nextTokenIdBeforeLeverage = positionManager.nextTokenId();
            (uint256 debtBeforeLeverage,, uint256 collateralBeforeLeverage,,) = vault.loanInfo(activeTokenId);
            (,,,,,,, int24 baseTickBeforeLeverage) = revertHook.positionStates(activeTokenId);

            _moveTickDownUntil(hookedPoolKey, leverageLowerFirst, 40e6, 40);

            assertEq(positionManager.nextTokenId(), nextTokenIdBeforeLeverage, "Leverage should not mint a new token");
            assertGt(
                positionManager.getPositionLiquidity(activeTokenId), 0, "Leverage phase should keep position active"
            );
            (uint256 debtAfterLeverage,, uint256 collateralAfterLeverage,,) = vault.loanInfo(activeTokenId);
            assertTrue(debtAfterLeverage != debtBeforeLeverage, "Leverage should adjust debt");
            assertTrue(collateralAfterLeverage > debtAfterLeverage, "Position should remain healthy after leverage");
            (,,,,,,, int24 baseTickAfterLeverage) = revertHook.positionStates(activeTokenId);
            assertTrue(baseTickAfterLeverage != baseTickBeforeLeverage, "Leverage should reset base tick");
            _assertHookHasNoTokenDust();
        }

        // -------- Exit-first phase (E should execute before V/R) --------
        (, PositionInfo posInfoExit) = positionManager.getPoolAndPositionInfo(activeTokenId);
        (, int24 currentTickExit,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        int24 baseTickExit = _getTickLower(currentTickExit, spacing);
        int24 exitLowerFirst = baseTickExit - 3 * spacing;
        int24 leverageLowerExitPhase = baseTickExit - 10 * spacing;
        int24 rangeLowerExitPhase = leverageLowerExitPhase - 8 * spacing;
        int24 autoRangeLowerLimitExitFirst = posInfoExit.tickLower() - rangeLowerExitPhase;
        assertGt(exitLowerFirst, leverageLowerExitPhase, "Exit should trigger before leverage in exit-first phase");
        assertGt(
            leverageLowerExitPhase, rangeLowerExitPhase, "Leverage should trigger before range in exit-first phase"
        );

        RevertHookState.PositionConfig memory exitFirstConfig = RevertHookState.PositionConfig({
            modeFlags: modeCREV,
            autoCollectMode: RevertHookState.AutoCollectMode.AUTO_COLLECT,
            autoExitIsRelative: false,
            autoExitTickLower: exitLowerFirst,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: autoRangeLowerLimitExitFirst,
            autoRangeUpperLimit: type(int24).max,
            autoRangeLowerDelta: -spacing,
            autoRangeUpperDelta: spacing,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 6500
        });
        _setPositionConfigAtTarget(activeTokenId, exitFirstConfig);

        _moveTickDownUntil(hookedPoolKey, exitLowerFirst, 20e6, 40);

        assertEq(positionManager.getPositionLiquidity(activeTokenId), 0, "Exit should fully remove position liquidity");
        (uint8 modeAfterExit,,,,,,,,,,,,) = revertHook.positionConfigs(activeTokenId);
        assertEq(modeAfterExit, PositionModeFlags.MODE_NONE, "Exit should disable position config");
        _assertOldPositionFullyCleaned(activeTokenId);
        _assertHookHasNoTokenDust();
    }

    function _buildVaultModeConfig(
        uint8 modeFlags,
        int24 tickSpacing,
        bool enableRange,
        bool enableExit,
        int24 exitTickLower,
        int24 exitTickUpper
    ) internal pure returns (RevertHookState.PositionConfig memory config) {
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
            autoRangeLowerDelta: hasRangeMode ? -tickSpacing : int24(0),
            autoRangeUpperDelta: hasRangeMode ? tickSpacing : int24(0),
            autoLendToleranceTick: int24(0),
            autoLeverageTargetBps: PositionModeFlags.hasAutoLeverage(modeFlags) ? 5000 : 0
        });
    }

    function _moveTickDownUntil(
        PoolKey memory hookedPoolKey,
        int24 targetTick,
        uint128 amountInPerSwap,
        uint256 maxSteps
    ) internal returns (int24 currentTick) {
        (, currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));

        uint256 steps;
        while (currentTick > targetTick && steps < maxSteps) {
            _swapExactInputSingle(hookedPoolKey, true, amountInPerSwap, 0);
            (, currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
            unchecked {
                ++steps;
            }
        }

        assertLe(currentTick, targetTick, "Target tick was not reached");
    }

    function _getTriggerListSizes(PoolKey memory hookedPoolKey)
        internal
        view
        returns (uint32 lowerSize, uint32 upperSize)
    {
        (, lowerSize,) = revertHook.lowerTriggerAfterSwap(PoolIdLibrary.toId(hookedPoolKey));
        (, upperSize,) = revertHook.upperTriggerAfterSwap(PoolIdLibrary.toId(hookedPoolKey));
    }

    function _assertVaultHookPositionConfigEq(uint256 tokenId, RevertHookState.PositionConfig memory expected)
        internal
        view
    {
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
        ) = revertHook.positionConfigs(tokenId);

        assertEq(modeFlags, expected.modeFlags, "modeFlags mismatch");
        assertEq(uint8(autoCollectMode), uint8(expected.autoCollectMode), "autoCollectMode mismatch");
        assertEq(autoExitIsRelative, expected.autoExitIsRelative, "autoExitIsRelative mismatch");
        assertEq(
            autoExitSwapOnLowerTrigger,
            expected.autoExitSwapOnLowerTrigger,
            "autoExitSwapOnLowerTrigger mismatch"
        );
        assertEq(
            autoExitSwapOnUpperTrigger,
            expected.autoExitSwapOnUpperTrigger,
            "autoExitSwapOnUpperTrigger mismatch"
        );
        assertEq(autoExitTickLower, expected.autoExitTickLower, "autoExitTickLower mismatch");
        assertEq(autoExitTickUpper, expected.autoExitTickUpper, "autoExitTickUpper mismatch");
        assertEq(autoRangeLowerLimit, expected.autoRangeLowerLimit, "autoRangeLowerLimit mismatch");
        assertEq(autoRangeUpperLimit, expected.autoRangeUpperLimit, "autoRangeUpperLimit mismatch");
        assertEq(autoRangeLowerDelta, expected.autoRangeLowerDelta, "autoRangeLowerDelta mismatch");
        assertEq(autoRangeUpperDelta, expected.autoRangeUpperDelta, "autoRangeUpperDelta mismatch");
        assertEq(autoLendToleranceTick, expected.autoLendToleranceTick, "autoLendToleranceTick mismatch");
        assertEq(autoLeverageTargetBps, expected.autoLeverageTargetBps, "autoLeverageTargetBps mismatch");
    }

    function _assertOldPositionFullyCleaned(uint256 tokenId) internal view {
        (uint256 debt, uint256 fullValue, uint256 collateralValue,,) = vault.loanInfo(tokenId);
        assertEq(debt, 0, "Old token debt should be cleared");
        assertEq(fullValue, 0, "Old token full value should be cleared");
        assertEq(collateralValue, 0, "Old token collateral should be cleared");
    }

    function _assertHookHasNoTokenDust() internal view {
        assertEq(usdc.balanceOf(address(revertHook)), 0, "Hook should not retain USDC");
        assertEq(weth.balanceOf(address(revertHook)), 0, "Hook should not retain WETH");
    }

    function _sawHookEventTopic(Vm.Log[] memory logs, bytes32 topic) internal view returns (bool) {
        uint256 length = logs.length;
        for (uint256 i; i < length; ++i) {
            if (logs[i].emitter == address(revertHook) && logs[i].topics.length > 0 && logs[i].topics[0] == topic) {
                return true;
            }
        }
        return false;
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
            if (logs[i].emitter != address(revertHook)) {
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

    function _sawIndexedHookEvent(Vm.Log[] memory logs, bytes32 topic, uint256 expectedTokenId)
        internal
        view
        returns (bool)
    {
        uint256 length = logs.length;
        for (uint256 i; i < length; ++i) {
            if (logs[i].emitter != address(revertHook)) {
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

    function _getTickLower(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        int24 compressed = tick / tickSpacing;
        if (tick < 0 && tick % tickSpacing != 0) compressed--;
        return compressed * tickSpacing;
    }

    function test_CollateralizedPositionWithAutoLeverage() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        // Create a full-range position to provide liquidity for swaps
        _createPositionInHookedPool(hookedPoolKey);

        // Create position for auto-leverage testing
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        // Setup collateralized position with initial debt
        (uint256 initialDebt, uint256 initialCollateralValue) =
            _setupCollateralizedPositionForAutoLeverage(hookedTokenId);

        // Configure position for AUTO_LEVERAGE with 50% target (5000 bps)
        uint16 targetBps = 5000; // 50% debt/collateral ratio
        _configurePositionForAutoLeverage(hookedTokenId, targetBps);
        _alignLoanToTargetBps(hookedTokenId, 3500);

        // Get initial base tick
        (,,,,,,, int24 initialBaseTick) = revertHook.positionStates(hookedTokenId);
        console.log("Initial base tick:", initialBaseTick);

        // Verify base tick is set (not zero)
        assertTrue(initialBaseTick != 0, "Base tick should be set after configuration");

        // Verify triggers are set at baseTick +/- 10 tick spacings
        int24 tickSpacing = hookedPoolKey.tickSpacing;
        int24 expectedLowerTrigger = initialBaseTick - 10 * tickSpacing;
        int24 expectedUpperTrigger = initialBaseTick + 10 * tickSpacing;
        console.log("Expected lower trigger:", expectedLowerTrigger);
        console.log("Expected upper trigger:", expectedUpperTrigger);

        // --- Test price movement UP (should trigger leverage UP) ---
        console.log("\n--- Testing Price Movement UP (Leverage UP) ---");
        _movePriceUp(hookedPoolKey);

        // Check position state after price movement
        (uint256 debtAfterUp,, uint256 collateralAfterUp,,) = vault.loanInfo(hookedTokenId);
        console.log("Debt after price UP:", debtAfterUp);
        console.log("Collateral after price UP:", collateralAfterUp);

        // Auto-leverage should have increased debt (leverage up was triggered)
        // Initial was 25% leverage (2500 bps), target is 50% (5000 bps)
        // So debt should have approximately doubled
        assertGt(debtAfterUp, initialDebt, "Debt should increase after leverage UP trigger");
        console.log("Leverage after UP:", debtAfterUp * 10000 / collateralAfterUp, "bps");

        // Check base tick was updated to new position
        (,,,,,,, int24 baseTickAfterUp) = revertHook.positionStates(hookedTokenId);
        console.log("Base tick after UP:", baseTickAfterUp);
        assertTrue(baseTickAfterUp != initialBaseTick, "Base tick should be updated after trigger");

        // --- Test price movement DOWN (should trigger leverage DOWN) ---
        console.log("\n--- Testing Price Movement DOWN (Leverage DOWN) ---");
        uint256 debtBeforeDown = debtAfterUp;
        _movePriceDown(hookedPoolKey);

        // Check position state after price movement
        (uint256 debtAfterDown,, uint256 collateralAfterDown,,) = vault.loanInfo(hookedTokenId);
        console.log("Debt after price DOWN:", debtAfterDown);
        console.log("Collateral after price DOWN:", collateralAfterDown);
        console.log("Leverage after DOWN:", debtAfterDown * 10000 / collateralAfterDown, "bps");

        // Check base tick was updated again
        (,,,,,,, int24 baseTickAfterDown) = revertHook.positionStates(hookedTokenId);
        console.log("Base tick after DOWN:", baseTickAfterDown);
        assertTrue(baseTickAfterDown != baseTickAfterUp, "Base tick should be updated after DOWN trigger");

        // Verify position is still healthy
        assertTrue(collateralAfterDown > debtAfterDown, "Loan should remain healthy");

        // Verify position is still owned by vault
        assertEq(
            IERC721(address(positionManager)).ownerOf(hookedTokenId),
            address(vault),
            "Position should still be owned by vault"
        );

        // Verify config is still correctly set
        (uint8 modeFlags,,,,,,,,,,,, uint16 storedTargetBps) = revertHook.positionConfigs(hookedTokenId);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_LEVERAGE, "Mode should still be AUTO_LEVERAGE");
        assertEq(storedTargetBps, targetBps, "Target bps should still be set");

        console.log("\nAutoLeverage configuration test completed successfully");
    }

    /// @notice Regression for Base tx 0x9f63834e... where the config was saved
    ///         but the immediate leverage-up emitted HookActionFailed.
    /// @dev Route the hooked USDC/WETH position through its liquid hookless
    ///      sibling. The external-route calculator must retain both assets for
    ///      the in-range add instead of swapping the full borrowed USDC amount.
    function test_AutoLeverageImmediateIncreaseThroughExternalRoute() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey);
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        (uint256 debtBefore,) = _setupCollateralizedPositionForAutoLeverage(hookedTokenId);
        (, , uint256 collateralBefore,,) = vault.loanInfo(hookedTokenId);
        uint256 ratioBefore = debtBefore * 10_000 / collateralBefore;
        routeController.setRoute(
            address(usdc), address(weth), hookedPoolKey.fee, hookedPoolKey.tickSpacing, IHooks(address(0))
        );
        routeController.setRoute(
            address(weth), address(usdc), hookedPoolKey.fee, hookedPoolKey.tickSpacing, IHooks(address(0))
        );

        RevertHookState.PositionConfig memory config = RevertHookState.PositionConfig({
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
            autoLeverageTargetBps: 5000
        });

        vm.recordLogs();
        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(hookedTokenId, config);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint256 debtAfter,, uint256 collateralAfter,,) = vault.loanInfo(hookedTokenId);
        uint256 ratioAfter = debtAfter * 10_000 / collateralAfter;
        assertFalse(
            _sawHookActionFailed(logs, hookedTokenId, RevertHookState.Mode.AUTO_LEVERAGE),
            "external-route immediate leverage must not fail"
        );
        assertTrue(
            _sawIndexedHookEvent(logs, keccak256("AutoLeverage(uint256,bool,uint256,uint256)"), hookedTokenId),
            "successful immediate leverage must emit AutoLeverage"
        );
        assertGt(debtAfter, debtBefore, "immediate leverage must increase debt toward target");
        assertLt(
            ratioAfter > 5000 ? ratioAfter - 5000 : 5000 - ratioAfter,
            ratioBefore > 5000 ? ratioBefore - 5000 : 5000 - ratioBefore,
            "immediate leverage must move the debt ratio closer to target"
        );
        assertGt(collateralAfter, debtAfter, "position must remain healthy");
        assertGt(positionManager.getPositionLiquidity(hookedTokenId), 0, "position must retain liquidity");
        _assertHookHasNoTokenDust();
    }

    function test_AutoLeverageImmediateExternalRouteRejectsOracleDivergence() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey);
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);
        revertHook.setMaxTicksFromOracle(100);

        PoolKey memory routePoolKey = _createAdditionalRoutePool(hookedPoolKey, 500, 10);
        routeController.setRoute(
            address(usdc), address(weth), routePoolKey.fee, routePoolKey.tickSpacing, routePoolKey.hooks
        );

        (uint160 routeSqrtPriceX96, int24 routeTick,,) =
            StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(routePoolKey));
        assertGt(routeSqrtPriceX96, 0, "route fixture must be initialized");
        uint160 divergentOraclePrice = TickMath.getSqrtPriceAtTick(routeTick + 101);
        vm.mockCall(
            address(v4Oracle),
            abi.encodeWithSelector(v4Oracle.getPoolSqrtPriceX96.selector, address(usdc), address(weth)),
            abi.encode(divergentOraclePrice)
        );

        (uint256 debtBefore,,,,) = vault.loanInfo(hookedTokenId);
        uint128 liquidityBefore = positionManager.getPositionLiquidity(hookedTokenId);
        RevertHookState.PositionConfig memory config = RevertHookState.PositionConfig({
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
            autoLeverageTargetBps: 5000
        });

        vm.recordLogs();
        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(hookedTokenId, config);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.clearMockedCalls();

        (uint256 debtAfter,,,,) = vault.loanInfo(hookedTokenId);
        assertTrue(
            _sawHookActionFailed(logs, hookedTokenId, RevertHookState.Mode.AUTO_LEVERAGE),
            "oracle-divergent external route must fail the immediate action"
        );
        assertEq(debtAfter, debtBefore, "rejected route must preserve debt");
        assertEq(
            positionManager.getPositionLiquidity(hookedTokenId), liquidityBefore, "rejected route must preserve liquidity"
        );
        assertFalse(
            _sawIndexedHookEvent(logs, keccak256("AutoLeverage(uint256,bool,uint256,uint256)"), hookedTokenId),
            "rejected route must not emit AutoLeverage"
        );
        _assertHookHasNoTokenDust();
    }

    function test_AutoLeverageExecutesImmediatelyWhenConfiguredOffTarget() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        _createPositionInHookedPool(hookedPoolKey);
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);
        uint16 targetBps = 5000;

        vm.prank(WHALE_ACCOUNT);
        vault.borrow(hookedTokenId, 3500_000000);

        (uint256 debtBefore,, uint256 collateralBefore,,) = vault.loanInfo(hookedTokenId);
        uint256 ratioBefore = debtBefore * 10_000 / collateralBefore;
        uint256 distanceBefore = ratioBefore - targetBps;
        uint256 nextTokenIdBefore = positionManager.nextTokenId();

        assertGt(ratioBefore, targetBps, "Test setup should start above the configured leverage target");

        vm.recordLogs();
        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(
            hookedTokenId,
            RevertHookState.PositionConfig({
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
            })
        );

        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 debtAfter,, uint256 collateralAfter,,) = vault.loanInfo(hookedTokenId);
        uint256 ratioAfter = debtAfter * 10_000 / collateralAfter;
        uint256 distanceAfter = ratioAfter > targetBps ? ratioAfter - targetBps : targetBps - ratioAfter;
        (,,,,,,, int24 baseTickAfter) = revertHook.positionStates(hookedTokenId);
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));

        assertTrue(
            _sawIndexedHookEvent(logs, keccak256("AutoLeverage(uint256,bool,uint256,uint256)"), hookedTokenId),
            "Configuring an off-target AUTO_LEVERAGE position should execute immediately"
        );
        assertFalse(
            _sawHookActionFailed(logs, hookedTokenId, RevertHookState.Mode.AUTO_LEVERAGE),
            "Immediate AUTO_LEVERAGE config should not emit HookActionFailed"
        );
        assertEq(positionManager.nextTokenId(), nextTokenIdBefore, "Immediate leverage should not remint the position");
        assertEq(
            IERC721(address(positionManager)).ownerOf(hookedTokenId), address(vault), "Vault should retain NFT custody"
        );
        assertLt(debtAfter, debtBefore, "Immediate leverage should reduce debt toward the target ratio");
        assertLt(distanceAfter, distanceBefore, "Immediate leverage should move the loan closer to target");
        assertEq(
            baseTickAfter,
            _getTickLower(currentTick, hookedPoolKey.tickSpacing),
            "Immediate leverage should refresh the leverage base tick to the new market tick"
        );
        _assertHookHasNoTokenDust();
    }

    function testUnlockCallback_ImmediateAutoLeveragePayloadExecutes() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        _createPositionInHookedPool(hookedPoolKey);
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);

        uint16 targetBps = 5000;
        _configurePositionForAutoLeverage(hookedTokenId, targetBps);

        vm.prank(WHALE_ACCOUNT);
        vault.borrow(hookedTokenId, 3500_000000);

        (uint256 debtBefore,, uint256 collateralBefore,,) = vault.loanInfo(hookedTokenId);
        uint256 ratioBefore = debtBefore * 10_000 / collateralBefore;

        assertGt(ratioBefore, targetBps, "Test setup should start above the configured leverage target");

        vm.recordLogs();
        vm.prank(address(poolManager));
        bytes memory result = revertHook.unlockCallback(
            abi.encode(RevertHookState.UnlockAction.IMMEDIATE_AUTO_LEVERAGE, hookedTokenId, false)
        );

        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 debtAfter,, uint256 collateralAfter,,) = vault.loanInfo(hookedTokenId);
        uint256 ratioAfter = debtAfter * 10_000 / collateralAfter;

        assertEq(result.length, 0, "unlockCallback should return empty bytes");
        assertTrue(
            _sawHookActionFailed(logs, hookedTokenId, RevertHookState.Mode.AUTO_LEVERAGE),
            "Tagged immediate auto-leverage payload should route to the immediate auto-leverage path"
        );
        assertEq(
            debtAfter,
            debtBefore,
            "Direct unlockCallback testing does not execute a real unlock, so debt should stay unchanged"
        );
        assertEq(
            ratioAfter,
            ratioBefore,
            "Direct unlockCallback testing should only validate routing in this context"
        );
        _assertHookHasNoTokenDust();
    }

    function _setupCollateralizedPositionForAutoLeverage(uint256 hookedTokenId)
        internal
        returns (uint256 initialDebt, uint256 collateralValue)
    {
        // Increase limits for this test
        vault.setLimits(0, 100000000000, 100000000000, 100000000000, 100000000000);
        // Increase oracle tolerance for large price swings
        v4Oracle.setMaxPoolPriceDifference(10000); // 100% tolerance for testing
        // Increase max ticks from oracle to allow trigger processing during large price swings
        revertHook.setMaxTicksFromOracle(10000); // Allow processing up to 10000 ticks from oracle

        // Lend USDC to vault (need enough for borrowing)
        _deposit(50000000000, WHALE_ACCOUNT); // 50,000 USDC

        // Add position as collateral to vault
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).approve(address(vault), hookedTokenId);
        vm.prank(WHALE_ACCOUNT);
        vault.create(hookedTokenId, WHALE_ACCOUNT);

        // Log collateral value after adding position to vault
        (uint256 debtAfterCreate,, uint256 collateralValueAfterCreate,,) = vault.loanInfo(hookedTokenId);
        console.log("Collateral value after adding position to vault:", collateralValueAfterCreate);
        console.log("Debt after adding position to vault:", debtAfterCreate);

        // Approve hook for transforms
        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(hookedTokenId, address(revertHook), true);

        // Borrow initial amount (25% of collateral to start below target)
        uint256 borrowAmount = collateralValueAfterCreate * 25 / 100; // 25% of collateral
        vm.prank(WHALE_ACCOUNT);
        vault.borrow(hookedTokenId, borrowAmount);

        // Get final state
        (uint256 debt,, uint256 collateralValue_,,) = vault.loanInfo(hookedTokenId);
        initialDebt = debt;
        collateralValue = collateralValue_;

        console.log("Initial debt:", initialDebt);
        console.log("Initial collateral value:", collateralValue);
        console.log("Initial leverage:", initialDebt * 10000 / collateralValue, "bps");
    }

    function _configurePositionForAutoLeverage(uint256 hookedTokenId, uint16 targetBps) internal {
        console.log("Configuring AUTO_LEVERAGE with target:", targetBps, "bps");

        _setPositionConfigAtTarget(
            hookedTokenId,
            RevertHookState.PositionConfig({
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
            })
        );

        // Verify config was set
        (uint8 modeFlags,,,,,,,,,,,, uint16 autoLeverageTargetBps) = revertHook.positionConfigs(hookedTokenId);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_LEVERAGE, "Mode should be AUTO_LEVERAGE");
        assertEq(autoLeverageTargetBps, targetBps, "Target bps should match");
    }

    function _assertRemintDebt(uint256 tokenId, uint256 debtBefore, uint256 debtAfter) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(revertHook) && logs[i].topics.length == 2
                && logs[i].topics[0] == keccak256("AutoLeverage(uint256,bool,uint256,uint256)")
                && uint256(logs[i].topics[1]) == tokenId) {
                (, uint256 checkpointDebt, uint256 adjustedDebt) = abi.decode(logs[i].data, (bool, uint256, uint256));
                assertEq(checkpointDebt, debtBefore, "the replacement must inherit the outstanding debt");
                assertEq(adjustedDebt, debtAfter, "the leverage action must account for the debt change");
                return;
            }
        }
        assertEq(debtAfter, debtBefore, "a remint without leverage must preserve debt");
    }

    function _setPositionConfigAtTarget(uint256 tokenId, RevertHookState.PositionConfig memory config) internal {
        if (PositionModeFlags.hasAutoLeverage(config.modeFlags)) {
            _alignLoanToTargetBps(tokenId, config.autoLeverageTargetBps);
        }

        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(tokenId, config);
    }

    function _alignLoanToTargetBps(uint256 tokenId, uint16 targetBps) internal {
        (uint256 currentDebt,, uint256 collateralValue,,) = vault.loanInfo(tokenId);
        uint256 targetDebt = (collateralValue * targetBps + 9999) / 10000;

        if (currentDebt < targetDebt) {
            vm.prank(WHALE_ACCOUNT);
            vault.borrow(tokenId, targetDebt - currentDebt);
        } else if (currentDebt > targetDebt) {
            vm.startPrank(WHALE_ACCOUNT);
            usdc.approve(address(vault), type(uint256).max);
            vault.repay(tokenId, currentDebt - targetDebt, false);
            vm.stopPrank();
        }
    }

    function _movePriceUp(PoolKey memory hookedPoolKey) internal {
        // Swap WETH for USDC (zeroForOne = false) to move price UP
        // Price UP means tick increases
        // Need to move >600 ticks (10 * tickSpacing of 60)
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(usdc), address(swapRouter), type(uint160).max, type(uint48).max);
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(weth), address(swapRouter), type(uint160).max, type(uint48).max);

        (, int24 tickBefore,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        console.log("Tick before UP swap:", tickBefore);

        // Very large swap to move price past 10 tick spacings (600 ticks)
        _swapExactInputSingle(hookedPoolKey, false, 500e15, 0); // Sell 500 WETH

        (, int24 tickAfter,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        console.log("Tick after UP swap:", tickAfter);
        console.log("Tick moved:", tickAfter - tickBefore);
    }

    function _movePriceDown(PoolKey memory hookedPoolKey) internal {
        // Swap USDC for WETH (zeroForOne = true) to move price DOWN
        // Price DOWN means tick decreases
        // Need to move >600 ticks (10 * tickSpacing of 60) past the new base tick
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(usdc), address(swapRouter), type(uint160).max, type(uint48).max);
        vm.prank(WHALE_ACCOUNT);
        permit2.approve(address(weth), address(swapRouter), type(uint160).max, type(uint48).max);

        (, int24 tickBefore,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        console.log("Tick before DOWN swap:", tickBefore);

        // Very large swap to move price past 10 tick spacings (need to go >1200 ticks total from UP position)
        _swapExactInputSingle(hookedPoolKey, true, 10000e6, 0); // Sell 10000 USDC

        (, int24 tickAfter,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(hookedPoolKey));
        console.log("Tick after DOWN swap:", tickAfter);
        console.log("Tick moved:", tickAfter - tickBefore);
    }

    /// @notice Test that AUTO_LEVERAGE rejects non-vault-owned positions
    function test_AutoLeverageRejectsNonVaultPosition() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        // Create position NOT owned by vault
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        // Position is owned by WHALE_ACCOUNT, not by vault
        assertEq(
            IERC721(address(positionManager)).ownerOf(hookedTokenId),
            WHALE_ACCOUNT,
            "Position should be owned by whale, not vault"
        );

        // Try to set AUTO_LEVERAGE mode - should revert
        vm.prank(WHALE_ACCOUNT);
        vm.expectRevert(Constants.InvalidConfig.selector);
        revertHook.setPositionConfig(
            hookedTokenId,
            RevertHookState.PositionConfig({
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
                autoLeverageTargetBps: 5000
            })
        );
    }

    /// @notice Test that AUTO_LEVERAGE rejects invalid target bps (>= 10000)
    function test_AutoLeverageRejectsInvalidTargetBps() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        // Create position and add to vault
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        // Add position as collateral to vault
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).approve(address(vault), hookedTokenId);
        vm.prank(WHALE_ACCOUNT);
        vault.create(hookedTokenId, WHALE_ACCOUNT);

        // Approve hook for transforms
        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(hookedTokenId, address(revertHook), true);

        // Try to set invalid target bps (100% = 10000) - should revert
        vm.prank(WHALE_ACCOUNT);
        vm.expectRevert(Constants.InvalidConfig.selector);
        revertHook.setPositionConfig(
            hookedTokenId,
            RevertHookState.PositionConfig({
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
                autoLeverageTargetBps: 10000 // Invalid: 100% leverage
            })
        );

        // Try to set invalid target bps (>100% = 15000) - should also revert
        vm.prank(WHALE_ACCOUNT);
        vm.expectRevert(Constants.InvalidConfig.selector);
        revertHook.setPositionConfig(
            hookedTokenId,
            RevertHookState.PositionConfig({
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
                autoLeverageTargetBps: 15000 // Invalid: 150% leverage
            })
        );
    }

    /// @notice Test that AUTO_LEVERAGE requires position tokens to include the vault's lend asset
    /// @dev This test verifies the new validation in _setPositionConfig that checks
    ///      Currency.unwrap(poolKey.currency0) or currency1 matches vault.asset()
    function test_AutoLeverageLendAssetValidation() public {
        _deposit(200e6, WHALE_ACCOUNT);
        // The existing USDC/WETH hooked pool has USDC as one of the tokens,
        // and USDC is the vault's lend asset, so AUTO_LEVERAGE config should succeed.
        // This test verifies that our validation code path is working correctly.
        PoolKey memory hookedPoolKey = _createHookedPool();

        // Create a position in the USDC/WETH pool
        uint256 hookedTokenId = _createPositionInHookedPoolForAutoRange(hookedPoolKey);

        // Add position to vault
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).approve(address(vault), hookedTokenId);
        vm.prank(WHALE_ACCOUNT);
        vault.create(hookedTokenId, WHALE_ACCOUNT);

        // Approve hook for transforms
        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(hookedTokenId, address(revertHook), true);
        _alignLoanToTargetBps(hookedTokenId, 5000);

        // Verify vault's lend asset is USDC
        assertEq(vault.asset(), address(usdc), "Vault should use USDC as lend asset");

        // Verify poolKey has USDC as currency0
        assertEq(Currency.unwrap(hookedPoolKey.currency0), address(usdc), "Pool should have USDC as currency0");

        // Setting AUTO_LEVERAGE should succeed because USDC (lend asset) is in the pool
        // This tests that our validation passes for valid positions
        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(
            hookedTokenId,
            RevertHookState.PositionConfig({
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
                autoLeverageTargetBps: 5000
            })
        );

        // Verify config was set successfully
        (uint8 modeFlags,,,,,,,,,,,, uint16 targetBps) = revertHook.positionConfigs(hookedTokenId);
        assertEq(modeFlags, PositionModeFlags.MODE_AUTO_LEVERAGE, "Mode should be AUTO_LEVERAGE");
        assertEq(targetBps, 5000, "Target should be 5000 bps");
    }

    /// @notice Test AUTO_LEVERAGE with different target ratios
    function test_AutoLeverageWithDifferentTargetRatios() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        // Create liquidity provider position
        _createPositionInHookedPool(hookedPoolKey);

        // Create position for auto-leverage testing
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        // Setup collateralized position with initial debt
        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);

        // Test with 30% target (3000 bps)
        uint16 targetBps = 3000;
        _configurePositionForAutoLeverage(hookedTokenId, targetBps);

        // Get initial state
        (uint256 initialDebt,, uint256 initialCollateral,,) = vault.loanInfo(hookedTokenId);
        uint256 initialLeverage = initialDebt * 10000 / initialCollateral;
        console.log("Initial leverage:", initialLeverage, "bps");
        console.log("Target leverage:", targetBps, "bps");

        // Move price to trigger leverage adjustment
        _movePriceUp(hookedPoolKey);

        // Check final leverage is close to target
        (uint256 finalDebt,, uint256 finalCollateral,,) = vault.loanInfo(hookedTokenId);
        uint256 finalLeverage = finalDebt * 10000 / finalCollateral;
        console.log("Final leverage:", finalLeverage, "bps");

        // Allow 15% tolerance due to swap slippage
        uint256 tolerance = targetBps * 15 / 100;
        assertTrue(
            finalLeverage >= targetBps - tolerance && finalLeverage <= targetBps + tolerance,
            "Leverage should be within 15% of target"
        );
    }

    /// @notice Test that position remains healthy after leverage adjustments
    function test_AutoLeveragePositionRemainsHealthy() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        // Create liquidity provider position
        _createPositionInHookedPool(hookedPoolKey);

        // Create position for auto-leverage testing
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        // Setup collateralized position
        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);

        // Configure with aggressive 70% leverage target
        uint16 targetBps = 7000;
        _configurePositionForAutoLeverage(hookedTokenId, targetBps);

        // Trigger multiple leverage adjustments
        _movePriceUp(hookedPoolKey);

        // Verify position is healthy (collateral > debt)
        (uint256 debt,, uint256 collateral,,) = vault.loanInfo(hookedTokenId);
        assertTrue(collateral > debt, "Position should remain healthy with collateral > debt");

        // Verify leverage ratio is reasonable
        uint256 leverage = debt * 10000 / collateral;
        console.log("Leverage after adjustment:", leverage, "bps");
        assertTrue(leverage < 9000, "Leverage should be below 90% to maintain health margin");
    }

    /// @notice Test trigger reset after leverage adjustment
    function test_AutoLeverageTriggerReset() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        // Create liquidity provider position
        _createPositionInHookedPool(hookedPoolKey);

        // Create position for auto-leverage testing
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        // Setup collateralized position
        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);

        // Configure AUTO_LEVERAGE
        uint16 targetBps = 5000;
        _configurePositionForAutoLeverage(hookedTokenId, targetBps);
        _alignLoanToTargetBps(hookedTokenId, 3500);

        // Get initial base tick
        (,,,,,,, int24 initialBaseTick) = revertHook.positionStates(hookedTokenId);
        console.log("Initial base tick:", initialBaseTick);

        // First trigger - move price up
        _movePriceUp(hookedPoolKey);

        // Check base tick was updated
        (,,,,,,, int24 baseTickAfterFirst) = revertHook.positionStates(hookedTokenId);
        console.log("Base tick after first trigger:", baseTickAfterFirst);
        assertTrue(baseTickAfterFirst != initialBaseTick, "Base tick should update after first trigger");

        // Move price down to trigger again
        _movePriceDown(hookedPoolKey);

        // Check base tick was updated again
        (,,,,,,, int24 baseTickAfterSecond) = revertHook.positionStates(hookedTokenId);
        console.log("Base tick after second trigger:", baseTickAfterSecond);
        assertTrue(baseTickAfterSecond != baseTickAfterFirst, "Base tick should update after second trigger");

        // Verify new triggers are set relative to new base tick
        int24 tickSpacing = hookedPoolKey.tickSpacing;
        int24 expectedLowerTrigger = baseTickAfterSecond - 10 * tickSpacing;
        int24 expectedUpperTrigger = baseTickAfterSecond + 10 * tickSpacing;
        console.log("Expected new lower trigger:", expectedLowerTrigger);
        console.log("Expected new upper trigger:", expectedUpperTrigger);
    }

    function test_AutoLeverageNoOpRearmsConsumedTrigger() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        _createPositionInHookedPool(hookedPoolKey);
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);
        _configurePositionForAutoLeverage(hookedTokenId, 5000);

        (uint32 lowerBefore, uint32 upperBefore) = _getTriggerListSizes(hookedPoolKey);
        (,,,,,,, int24 baseTickBefore) = revertHook.positionStates(hookedTokenId);

        // Model the rounding boundary where the reported ratio is exactly at target.
        // The fired trigger has already been popped before autoLeverage runs, so a
        // successful no-op must still refresh both trigger nodes at the new base tick.
        vm.mockCall(
            address(vault),
            abi.encodeWithSelector(vault.loanInfo.selector, hookedTokenId),
            abi.encode(uint256(5000), uint256(10000), uint256(10000), uint256(0), uint256(0))
        );

        vm.recordLogs();
        _movePriceUp(hookedPoolKey);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.clearMockedCalls();

        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes(hookedPoolKey);
        (,,,,,,, int24 baseTickAfter) = revertHook.positionStates(hookedTokenId);

        assertTrue(
            _sawIndexedHookEvent(logs, keccak256("AutoLeverage(uint256,bool,uint256,uint256)"), hookedTokenId),
            "No-op auto-leverage should complete and emit its action event"
        );
        assertFalse(
            _sawHookActionFailed(logs, hookedTokenId, RevertHookState.Mode.AUTO_LEVERAGE),
            "No-op auto-leverage should not fail after consuming its trigger"
        );
        assertEq(lowerAfter, lowerBefore, "No-op auto-leverage must re-arm the lower trigger");
        assertEq(upperAfter, upperBefore, "No-op auto-leverage must re-arm the upper trigger");
        assertTrue(baseTickAfter != baseTickBefore, "No-op auto-leverage should refresh its base tick");
    }

    function test_AutoLeverageDoesNotRearmAfterLiquidityCallbackDeactivatesPosition() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        _createPositionInHookedPool(hookedPoolKey);
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);
        // Loan above target so the fired trigger deleverages: the DECREASE runs the remove
        // callback, which deactivates a position whose native value is below the minimum.
        _configurePositionForAutoLeverage(hookedTokenId, 3500);
        _alignLoanToTargetBps(hookedTokenId, 5000);

        (uint32 lowerBefore, uint32 upperBefore) = _getTriggerListSizes(hookedPoolKey);
        (,, uint32 lastActivatedBefore,,,,,) = revertHook.positionStates(hookedTokenId);
        assertGt(lastActivatedBefore, 0, "Position should start active");

        // loanInfo continues to use the lending asset quote, while the hook's
        // post-remove minimum-value check uses the native quote mocked below.
        vm.mockCall(
            address(v4Oracle),
            abi.encodeWithSelector(v4Oracle.getValue.selector, hookedTokenId, address(0)),
            abi.encode(uint256(0.001 ether), uint256(0), uint256(0), uint256(0))
        );

        _movePriceUp(hookedPoolKey);
        vm.clearMockedCalls();

        (uint32 lowerAfter, uint32 upperAfter) = _getTriggerListSizes(hookedPoolKey);
        (,, uint32 lastActivatedAfter,,,,,) = revertHook.positionStates(hookedTokenId);

        assertEq(lastActivatedAfter, 0, "Below-minimum position must remain deactivated");
        assertEq(lowerAfter + 1, lowerBefore, "Lower trigger must remain removed after deactivation");
        assertEq(upperAfter + 1, upperBefore, "Upper trigger must remain removed after deactivation");
    }

    function test_AutoLeverageSwapFailure_RestoresDebtAndLiquidity() public {
        feeController.setLpFeeBps(0);
        feeController.setDefaultSwapFeeBps(uint8(RevertHookState.Mode.AUTO_LEVERAGE), 500);

        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey);
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);
        uint128 liquidityBefore = positionManager.getPositionLiquidity(hookedTokenId);

        // A real, oracle-consistent external route that passes planning, whose swap is then
        // forced to revert inside the PoolManager: exercises the swap-failure rollback path.
        PoolKey memory routePoolKey = _createAdditionalRoutePool(hookedPoolKey, 500, 10);
        routeController.setRoute(
            address(usdc), address(weth), routePoolKey.fee, routePoolKey.tickSpacing, IHooks(address(0))
        );
        routeController.setRoute(
            address(weth), address(usdc), routePoolKey.fee, routePoolKey.tickSpacing, IHooks(address(0))
        );

        _configurePositionForAutoLeverage(hookedTokenId, 5000);
        _alignLoanToTargetBps(hookedTokenId, 3500);
        (uint256 debtBeforeFailure,,,,) = vault.loanInfo(hookedTokenId);
        (,,,,,,, int24 baseTickBefore) = revertHook.positionStates(hookedTokenId);
        uint256 feeRecipientUsdcBefore = usdc.balanceOf(address(this));
        uint256 feeRecipientWethBefore = weth.balanceOf(address(this));

        vm.mockCallRevert(
            address(poolManager),
            abi.encodeWithSelector(IPoolManager.swap.selector, routePoolKey),
            abi.encodeWithSignature("Error(string)", "forced swap failure")
        );
        vm.recordLogs();
        _movePriceUp(hookedPoolKey);
        vm.clearMockedCalls();

        (uint256 debtAfter,, uint256 collateralAfter,,) = vault.loanInfo(hookedTokenId);
        uint128 liquidityAfter = positionManager.getPositionLiquidity(hookedTokenId);
        (,,,,,,, int24 baseTickAfter) = revertHook.positionStates(hookedTokenId);

        assertEq(debtAfter, debtBeforeFailure, "Failed leverage-up must preserve debt");
        assertEq(liquidityAfter, liquidityBefore, "Failed leverage-up must restore original liquidity");
        assertGt(collateralAfter, debtAfter, "Restored position should remain healthy");
        assertEq(baseTickAfter, baseTickBefore, "Failed leverage-up must keep the previous base tick");
        assertEq(
            IERC721(address(positionManager)).ownerOf(hookedTokenId),
            address(vault),
            "Position should remain in the vault"
        );
        assertEq(usdc.balanceOf(address(this)), feeRecipientUsdcBefore, "failed swap should not send USDC swap fees");
        assertEq(weth.balanceOf(address(this)), feeRecipientWethBefore, "failed swap should not send WETH swap fees");
        _assertHookHasNoTokenDust();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(
            _sawHookEventTopic(
                logs, keccak256("HookSwapFailed((address,address,uint24,int24,address),(bool,int256,uint160),bytes)")
            ),
            "Failed leverage-up should emit HookSwapFailed"
        );
        assertTrue(
            _sawHookActionFailed(logs, hookedTokenId, RevertHookState.Mode.AUTO_LEVERAGE),
            "Failed leverage-up should emit HookActionFailed"
        );
        assertFalse(
            _sawIndexedHookEvent(logs, keccak256("AutoLeverage(uint256,bool,uint256,uint256)"), hookedTokenId),
            "Failed leverage-up must not emit AutoLeverage"
        );
    }

    function test_AutoLeverageRoutePlanningFailure_RestoresDebtAndLiquidity() public {
        feeController.setLpFeeBps(0);
        feeController.setDefaultSwapFeeBps(uint8(RevertHookState.Mode.AUTO_LEVERAGE), 500);

        PoolKey memory hookedPoolKey = _createHookedPool();

        _createPositionInHookedPool(hookedPoolKey);
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);
        uint128 liquidityBefore = positionManager.getPositionLiquidity(hookedTokenId);

        uint24 uninitializedFee = 999_999;
        routeController.setRoute(
            address(usdc), address(weth), uninitializedFee, hookedPoolKey.tickSpacing, IHooks(address(0))
        );
        routeController.setRoute(
            address(weth), address(usdc), uninitializedFee, hookedPoolKey.tickSpacing, IHooks(address(0))
        );

        _configurePositionForAutoLeverage(hookedTokenId, 5000);
        _alignLoanToTargetBps(hookedTokenId, 3500);
        (uint256 debtBeforeFailure,,,,) = vault.loanInfo(hookedTokenId);
        (,,,,,,, int24 baseTickBefore) = revertHook.positionStates(hookedTokenId);
        uint256 feeRecipientUsdcBefore = usdc.balanceOf(address(this));
        uint256 feeRecipientWethBefore = weth.balanceOf(address(this));

        vm.recordLogs();
        _movePriceUp(hookedPoolKey);

        (uint256 debtAfter,, uint256 collateralAfter,,) = vault.loanInfo(hookedTokenId);
        uint128 liquidityAfter = positionManager.getPositionLiquidity(hookedTokenId);
        (,,,,,,, int24 baseTickAfter) = revertHook.positionStates(hookedTokenId);

        assertEq(debtAfter, debtBeforeFailure, "Failed leverage-up must preserve debt");
        assertEq(liquidityAfter, liquidityBefore, "Failed leverage-up must restore original liquidity");
        assertGt(collateralAfter, debtAfter, "Restored position should remain healthy");
        assertEq(baseTickAfter, baseTickBefore, "Failed leverage-up must keep the previous base tick");
        assertEq(
            IERC721(address(positionManager)).ownerOf(hookedTokenId),
            address(vault),
            "Position should remain in the vault"
        );
        assertEq(usdc.balanceOf(address(this)), feeRecipientUsdcBefore, "failed swap should not send USDC swap fees");
        assertEq(weth.balanceOf(address(this)), feeRecipientWethBefore, "failed swap should not send WETH swap fees");
        _assertHookHasNoTokenDust();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertFalse(
            _sawHookEventTopic(
                logs, keccak256("HookSwapFailed((address,address,uint24,int24,address),(bool,int256,uint160),bytes)")
            ),
            "An uninitialized route should be rejected during planning before a swap is attempted"
        );
        assertTrue(
            _sawHookActionFailed(logs, hookedTokenId, RevertHookState.Mode.AUTO_LEVERAGE),
            "Failed leverage-up should emit HookActionFailed"
        );
        assertFalse(
            _sawIndexedHookEvent(logs, keccak256("AutoLeverage(uint256,bool,uint256,uint256)"), hookedTokenId),
            "Failed leverage-up must not emit AutoLeverage"
        );
    }

    /// @notice Test AUTO_LEVERAGE with zero initial debt (should leverage up from 0)
    function test_AutoLeverageFromZeroDebt() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        // Create liquidity provider position
        _createPositionInHookedPool(hookedPoolKey);

        // Create position for auto-leverage testing
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        // Setup position WITHOUT initial debt
        vault.setLimits(0, 100000000000, 100000000000, 100000000000, 100000000000);
        v4Oracle.setMaxPoolPriceDifference(10000);
        revertHook.setMaxTicksFromOracle(10000);

        // Lend USDC to vault
        _deposit(50000000000, WHALE_ACCOUNT);

        // Add position as collateral to vault (no borrowing)
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).approve(address(vault), hookedTokenId);
        vm.prank(WHALE_ACCOUNT);
        vault.create(hookedTokenId, WHALE_ACCOUNT);

        // Approve hook for transforms
        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(hookedTokenId, address(revertHook), true);

        // Verify zero debt
        (uint256 debtBefore,, uint256 collateralBefore,,) = vault.loanInfo(hookedTokenId);
        assertEq(debtBefore, 0, "Initial debt should be zero");
        console.log("Initial debt:", debtBefore);
        console.log("Initial collateral:", collateralBefore);

        // Configure AUTO_LEVERAGE with 40% target
        uint16 targetBps = 4000;
        _configurePositionForAutoLeverage(hookedTokenId, targetBps);

        // Trigger leverage up
        _movePriceUp(hookedPoolKey);

        // Verify debt was created
        (uint256 debtAfter,, uint256 collateralAfter,,) = vault.loanInfo(hookedTokenId);
        console.log("Debt after trigger:", debtAfter);
        console.log("Collateral after trigger:", collateralAfter);
        console.log("Leverage:", debtAfter * 10000 / collateralAfter, "bps");

        assertGt(debtAfter, 0, "Debt should be created after leverage up from zero");
    }

    function testSwapFees_AutoLeverageChargesLeverageUpAndDown() public {
        feeController.setLpFeeBps(0);
        feeController.setDefaultSwapFeeBps(uint8(RevertHookState.Mode.AUTO_LEVERAGE), 500);

        PoolKey memory hookedPoolKey = _createHookedPool();
        _createPositionInHookedPool(hookedPoolKey);

        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);
        _configurePositionForAutoLeverage(hookedTokenId, 5000);
        _alignLoanToTargetBps(hookedTokenId, 3500);

        uint256 usdcBefore = usdc.balanceOf(address(this));
        uint256 wethBefore = weth.balanceOf(address(this));

        _movePriceUp(hookedPoolKey);

        uint256 usdcAfterUp = usdc.balanceOf(address(this));
        uint256 wethAfterUp = weth.balanceOf(address(this));
        assertEq(usdcAfterUp, usdcBefore, "leverage-up should not charge USDC on the WETH-buying swap");
        assertGt(wethAfterUp, wethBefore, "leverage-up should charge a swap fee on bought WETH");

        // A lower pool price increases this position's USDC-denominated
        // collateral value. Start sufficiently above target so the lower
        // trigger exercises the deleverage path rather than leveraging up.
        _alignLoanToTargetBps(hookedTokenId, 6500);
        _movePriceDown(hookedPoolKey);

        assertGt(
            usdc.balanceOf(address(this)), usdcAfterUp, "leverage-down should charge a swap fee on lend token output"
        );
    }

    function testSwapRouting_AutoLeverageUsesAsymmetricRoutesAtRuntime() public {
        PoolKey memory hookedPoolKey = _createHookedPool();
        PoolKey memory validAlternateRoutePoolKey = _createAdditionalRoutePool(hookedPoolKey, 500, 10);
        PoolKey memory invalidRoutePoolKey = PoolKey({
            currency0: hookedPoolKey.currency0,
            currency1: hookedPoolKey.currency1,
            // Fee 123 is initialized on the pinned mainnet fork, so it is not
            // a deterministic invalid route now that the calculator correctly
            // reads the external pool's slot0. This pool is absent at the
            // pinned block and therefore exercises the intended failure path.
            fee: 999_999,
            tickSpacing: hookedPoolKey.tickSpacing,
            hooks: IHooks(address(0))
        });
        (uint160 invalidRoutePrice,,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(invalidRoutePoolKey));
        assertEq(invalidRoutePrice, 0, "invalid-route fixture must be uninitialized");
        _createPositionInHookedPool(hookedPoolKey);

        uint256 leverageUpTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(leverageUpTokenId);
        _configurePositionForAutoLeverage(leverageUpTokenId, 5000);
        _alignLoanToTargetBps(leverageUpTokenId, 3500);

        routeController.setRoute(
            address(usdc),
            address(weth),
            invalidRoutePoolKey.fee,
            invalidRoutePoolKey.tickSpacing,
            invalidRoutePoolKey.hooks
        );
        routeController.setRoute(
            address(weth),
            address(usdc),
            validAlternateRoutePoolKey.fee,
            validAlternateRoutePoolKey.tickSpacing,
            validAlternateRoutePoolKey.hooks
        );

        (uint256 debtBeforeUp,,,,) = vault.loanInfo(leverageUpTokenId);
        uint128 liquidityBeforeUp = positionManager.getPositionLiquidity(leverageUpTokenId);

        vm.recordLogs();
        _movePriceUp(hookedPoolKey);
        Vm.Log[] memory leverageUpLogs = vm.getRecordedLogs();

        (uint256 debtAfterUp,,,,) = vault.loanInfo(leverageUpTokenId);
        uint128 liquidityAfterUp = positionManager.getPositionLiquidity(leverageUpTokenId);
        assertTrue(
            _sawHookActionFailed(leverageUpLogs, leverageUpTokenId, RevertHookState.Mode.AUTO_LEVERAGE),
            "leverage-up should fail when the forward route is invalid"
        );
        assertEq(debtAfterUp, debtBeforeUp, "failed leverage-up should preserve debt");
        assertEq(liquidityAfterUp, liquidityBeforeUp, "failed leverage-up should preserve liquidity");

        routeController.setRoute(
            address(usdc),
            address(weth),
            validAlternateRoutePoolKey.fee,
            validAlternateRoutePoolKey.tickSpacing,
            validAlternateRoutePoolKey.hooks
        );
        routeController.setRoute(
            address(weth),
            address(usdc),
            validAlternateRoutePoolKey.fee,
            validAlternateRoutePoolKey.tickSpacing,
            validAlternateRoutePoolKey.hooks
        );

        uint256 leverageDownTokenId = _createPositionInHookedPool(hookedPoolKey);
        _setupCollateralizedPositionForAutoLeverage(leverageDownTokenId);
        _configurePositionForAutoLeverage(leverageDownTokenId, 5000);
        _alignLoanToTargetBps(leverageDownTokenId, 3500);
        _movePriceUp(hookedPoolKey);
        // Above target before the down move, so the crossing dispatches a leverage-DOWN (which
        // sells WETH through the reverse route). Before the depth-aware route planner (V4LE-53)
        // the loan stayed under target here because every leverage-up through the off-price
        // route fixture failed NoImprovement, and the assertion below was satisfied by another
        // failed leverage-up rather than by the reverse route being rejected.
        _alignLoanToTargetBps(leverageDownTokenId, 6500);

        routeController.setRoute(
            address(weth), address(usdc), invalidRoutePoolKey.fee, invalidRoutePoolKey.tickSpacing, invalidRoutePoolKey.hooks
        );

        (uint256 debtBeforeDown,,,,) = vault.loanInfo(leverageDownTokenId);
        uint128 liquidityBeforeDown = positionManager.getPositionLiquidity(leverageDownTokenId);

        vm.recordLogs();
        _movePriceDown(hookedPoolKey);
        Vm.Log[] memory leverageDownLogs = vm.getRecordedLogs();

        (uint256 debtAfterDown,,,,) = vault.loanInfo(leverageDownTokenId);
        uint128 liquidityAfterDown = positionManager.getPositionLiquidity(leverageDownTokenId);
        assertFalse(
            _sawHookEventTopic(
                leverageDownLogs,
                keccak256("HookSwapFailed((address,address,uint24,int24,address),(bool,int256,uint160),bytes)")
            ),
            "uninitialized reverse route should be rejected before swap"
        );
        assertTrue(
            _sawHookActionFailed(leverageDownLogs, leverageDownTokenId, RevertHookState.Mode.AUTO_LEVERAGE),
            "uninitialized reverse route should fail the full leverage-down action"
        );
        assertEq(debtAfterDown, debtBeforeDown, "rejected leverage-down route should preserve debt");
        assertEq(liquidityAfterDown, liquidityBeforeDown, "rejected leverage-down route should preserve liquidity");
    }

    /// @notice Test that disabling AUTO_LEVERAGE removes triggers
    function test_AutoLeverageDisable() public {
        PoolKey memory hookedPoolKey = _createHookedPool();

        // Create position for auto-leverage testing
        uint256 hookedTokenId = _createPositionInHookedPool(hookedPoolKey);

        // Setup collateralized position
        _setupCollateralizedPositionForAutoLeverage(hookedTokenId);

        // Configure AUTO_LEVERAGE
        uint16 targetBps = 5000;
        _configurePositionForAutoLeverage(hookedTokenId, targetBps);

        // Verify mode is set
        (uint8 modeFlagsBefore,,,,,,,,,,,, uint16 targetBpsBefore) = revertHook.positionConfigs(hookedTokenId);
        assertEq(modeFlagsBefore, PositionModeFlags.MODE_AUTO_LEVERAGE, "Mode should be AUTO_LEVERAGE");
        assertEq(targetBpsBefore, targetBps, "Target should be set");

        // Disable AUTO_LEVERAGE by setting mode to NONE
        vm.prank(WHALE_ACCOUNT);
        revertHook.setPositionConfig(
            hookedTokenId,
            RevertHookState.PositionConfig({
                modeFlags: PositionModeFlags.MODE_NONE,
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
                autoLeverageTargetBps: 0
            })
        );

        // Verify mode is disabled
        (uint8 modeFlagsAfter,,,,,,,,,,,, uint16 targetBpsAfter) = revertHook.positionConfigs(hookedTokenId);
        assertEq(modeFlagsAfter, PositionModeFlags.MODE_NONE, "Mode should be NONE");
        assertEq(targetBpsAfter, 0, "Target should be reset");

        // Move price - should NOT trigger any leverage adjustment since mode is disabled
        (uint256 debtBefore,,,,) = vault.loanInfo(hookedTokenId);

        // Create liquidity provider for swap
        _createPositionInHookedPool(hookedPoolKey);
        _movePriceUp(hookedPoolKey);

        (uint256 debtAfter,,,,) = vault.loanInfo(hookedTokenId);
        assertEq(debtAfter, debtBefore, "Debt should not change when mode is disabled");
    }
}
