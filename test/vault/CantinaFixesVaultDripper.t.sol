// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {Constants as V4Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {MockV4Oracle} from "test/utils/MockV4Oracle.sol";
import {RevertHook} from "src/RevertHook.sol";
import {HookAuctionController} from "src/hook/HookAuctionController.sol";
import {HookFeeController} from "src/hook/HookFeeController.sol";
import {V4Vault} from "src/vault/V4Vault.sol";
import {requireLiquidationDripperRegistry, rotateVaultHooks} from "script/DeployBaseHookUpgrade.s.sol";
import {IVault} from "src/vault/interfaces/IVault.sol";
import {V4VaultOracleLiquidationBase} from "test/vault/support/V4VaultOracleLiquidationBase.sol";

/// @dev Hook stand-in with no permission bits: a dynamic-fee pool only needs a nonzero hook address.
contract PlainHook {
    function validateVaultPosition(uint256, address) external pure {}
}

/// @dev Models the audited vault generation which exposed escrow but had no dripper registry.
contract EscrowOnlyVault {
    address public liquidationEscrow = address(1);
}

/// @dev A registered dripper that always reverts.
contract RevertingDripper {
    function checkpointLiquidation(PoolKey calldata) external pure {
        revert("drip failed");
    }
}

/// @notice Cantina V4LE-1121 (reviewer follow-up): the vault's pre-check drip is best effort. A registered
///         dripper that has no code (a retired controller after a redeploy, a typo) or that reverts must
///         not block the liquidation of an unhealthy loan on that hook's dynamic-fee pools.
contract CantinaV4LE1121DripperLivenessTest is V4VaultOracleLiquidationBase {
    PlainHook internal hook;
    PoolKey internal dynamicKey;

    function setUp() public override {
        super.setUp();
        address flags = address(uint160(0x1121) << 144); // no permission bits
        deployCodeTo("CantinaFixesVaultDripper.t.sol:PlainHook", "", flags);
        hook = PlainHook(flags);
        oracle.setHookFeeQuoter(address(hook), address(oracle));
        vault.setHookAllowList(address(hook), true);
        dynamicKey = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)));
        poolManager.initialize(dynamicKey, V4Constants.SQRT_PRICE_1_1);
    }

    function testV4LE1121_UpgradeRejectsEscrowOnlyVaultBeforeBroadcast() public {
        EscrowOnlyVault legacy = new EscrowOnlyVault();
        assertTrue(legacy.liquidationEscrow() != address(0));
        vm.expectRevert(bytes("DeployBaseHookUpgrade: redeploy dripper-capable vault first"));
        this.checkUpgradeRegistry(V4Vault(payable(address(legacy))));
        this.checkUpgradeRegistry(vault);
    }

    function checkUpgradeRegistry(V4Vault candidate) external view {
        requireLiquidationDripperRegistry(candidate, address(hook));
    }

    function _unhealthyLoan() internal returns (uint256 id) {
        id = _createLoan(dynamicKey, -600, 600, 1e22);
        (, uint256 value,,,) = vault.loanInfo(id);
        vm.prank(borrower);
        vault.borrow(id, value * 85 / 100);
        _setCollateralFactor(uint32(Q32 * 8 / 10));
        (,,,, uint256 quote) = vault.loanInfo(id);
        assertGt(quote, 0, "liquidatable");
    }

    function testV4LE1121_RejectsCodelessDripper() public {
        uint256 id = _unhealthyLoan();
        address retired = makeAddr("retiredController");
        assertEq(retired.code.length, 0);
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        vault.setLiquidationDripper(address(hook), retired);
        _liquidateAs(liquidator, id);
        assertEq(vault.loans(id), 0, "liquidated");
    }

    function testV4LE1121_RequiresRegisteredCheckpointBeforeLiquidation() public {
        uint256 id = _unhealthyLoan();
        vault.setLiquidationDripper(address(hook), address(new RevertingDripper()));
        vm.prank(liquidator);
        vm.expectRevert();
        vault.liquidate(IVault.LiquidateParams(id, 0, 0, liquidator, block.timestamp, ""));
        assertGt(vault.loans(id), 0);
        vault.setLiquidationDripper(address(hook), address(0));
        _liquidateAs(liquidator, id);
        assertEq(vault.loans(id), 0, "liquidated");
    }
}

/// @notice Cantina V4LE-1121 end to end with the real RevertHook / HookAuctionController pair: a winning
///         bid's proceeds vest linearly to the pool's in-range LPs, but only a pool touch (or `drip`)
///         donates them. The vault checked health before its own removal dripped them, so a borrower
///         whose vested share restores health was still liquidated and charged the penalty. With the
///         controller registered as the hook's liquidation dripper the vault drips first and refuses the
///         liquidation.
contract CantinaV4LE1121AuctionControllerDripTest is V4VaultOracleLiquidationBase {
    uint32 internal constant EPOCH_LENGTH = 3600;

    RevertHook internal hook;
    HookAuctionController internal controller;
    PoolKey internal auctionKey;
    uint256 internal startTime;
    address internal bidder = makeAddr("bidder");

    function setUp() public override {
        super.setUp();
        address flags = address(
            uint160(
                Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                    | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                    | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
                    | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
            ) ^ (0x1121 << 144)
        );
        // the stack deployer only reads poolManager() from the oracle: the real oracle serves
        RevertHookStack memory stack =
            deployRevertHookStack(flags, MockV4Oracle(address(oracle)), makeAddr("protocolFeeRecipient"));
        hook = stack.hook;
        hook.setVault(address(vault));
        controller = stack.auctionController;
        oracle.setHookFeeQuoter(address(hook), address(stack.feeController));
        vault.setHookAllowList(address(hook), true);

        auctionKey = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)));
        poolManager.initialize(auctionKey, V4Constants.SQRT_PRICE_1_1);
        // thin background liquidity so the borrower's position collects nearly the whole drip
        _mint(auctionKey, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 1e18);

        controller.setExecutorAdmission(address(this), true);
        controller.configurePool(
            auctionKey,
            HookAuctionController.PoolAuctionConfig({
                epochStartTime: 0,
                epochLengthSeconds: EPOCH_LENGTH,
                minDripSeconds: 60,
                normalLpFee: 3000,
                feeDiscountPpm: 1_000_000,
                biddingEnabled: true,
                auctionCurrency: currency1,
                minBidBumpPpm: 50_000,
                protocolFeeBps: 1000,
                protocolFeeRecipient: makeAddr("protocolFeeRecipient"),
                openingBidReserve: 1e15
            })
        );
        startTime = block.timestamp;

        IERC20(asset).transfer(bidder, 10e18);
        vm.startPrank(bidder);
        IERC20(asset).approve(address(controller), type(uint256).max);
        controller.bidNext(auctionKey, address(this), 1, 1e18);
        vm.stopPrank();
    }

    /// @dev Borrowed to 85% of value, then made unhealthy by lowering the collateral factor to 80%. Half
    ///      way through the won epoch about half of the bid has vested to the position, enough to cover the
    ///      5% shortfall, but nobody has dripped it.
    function _loanHealthyOnlyAfterTheDrip() internal returns (uint256 id) {
        id = _createLoan(auctionKey, -600, 600, 1e20);
        (, uint256 value,,,) = vault.loanInfo(id);
        vm.prank(borrower);
        vault.borrow(id, value * 85 / 100);
        _setCollateralFactor(uint32(Q32 * 8 / 10));
        vm.warp(startTime + EPOCH_LENGTH + EPOCH_LENGTH / 2);
        (,,,, uint256 quote) = vault.loanInfo(id);
        assertGt(quote, 0, "unhealthy on the undripped state");
    }

    function _liquidate(uint256 id, bool expectRefusal) internal {
        (uint256 debt,,,,) = vault.loanInfo(id);
        IERC20(asset).transfer(liquidator, debt);
        vm.startPrank(liquidator);
        IERC20(asset).approve(address(vault), debt);
        if (expectRefusal) {
            vm.expectRevert(abi.encodeWithSignature("NotLiquidatable()"));
        }
        vault.liquidate(IVault.LiquidateParams(id, 0, 0, liquidator, block.timestamp, ""));
        vm.stopPrank();
    }

    /// @dev Control: the vested proceeds do restore health once dripped.
    function testV4LE1121_ControlDripFirstMakesTheLoanHealthy() public {
        uint256 id = _loanHealthyOnlyAfterTheDrip();
        uint256 donated = controller.drip(auctionKey);
        assertGt(donated, 0.4e18, "about half of the bid vested");
        (,,,, uint256 quote) = vault.loanInfo(id);
        assertEq(quote, 0, "healthy after the drip");
        _liquidate(id, true);
    }

    /// @dev Without a registered dripper the vault's own removal drips the proceeds after the health
    ///      check: the liquidation goes through and the borrower pays the penalty (the finding).
    function testV4LE1121_ControlWithoutDripperTheLiquidationGoesThrough() public {
        uint256 id = _loanHealthyOnlyAfterTheDrip();
        _liquidate(id, false);
        assertEq(vault.loans(id), 0, "liquidated although the drip would have restored health");
    }

    function testV4LE1121_HookRotationPreservesLegacyLoanCheckpoint() public {
        uint256 id = _loanHealthyOnlyAfterTheDrip();
        vault.setLiquidationDripper(address(hook), address(controller));
        address replacement = makeAddr("new hook");
        address newController = address(new RevertingDripper());
        rotateVaultHooks(vault, address(hook), replacement, newController);
        assertFalse(vault.hookAllowList(address(hook)));
        assertTrue(vault.hookAllowList(replacement));
        assertEq(vault.liquidationDrippers(replacement), newController);
        assertEq(vault.liquidationDrippers(address(hook)), address(controller));
        _liquidate(id, true);
    }

    function testLiquidationCheckpointOnlyRegisteredVaultAndIncludesFreshVesting() public {
        _loanHealthyOnlyAfterTheDrip();
        controller.drip(auctionKey);
        vm.warp(block.timestamp + 1);
        assertEq(controller.drip(auctionKey), 0, "ordinary drip stays throttled");
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        controller.checkpointLiquidation(auctionKey);
        uint256 before = IERC20(asset).balanceOf(address(controller));
        vm.prank(address(vault));
        controller.checkpointLiquidation(auctionKey);
        assertLt(IERC20(asset).balanceOf(address(controller)), before, "credit fresh vesting during liquidation");
    }

    function testV4LE1121_RegisteredControllerDripsBeforeTheHealthCheck() public {
        uint256 id = _loanHealthyOnlyAfterTheDrip();
        vault.setLiquidationDripper(address(hook), address(controller));
        _liquidate(id, true);
        // the quote the vault refused on is the dripped one: drip as anyone and the loan is healthy
        controller.drip(auctionKey);
        (,,,, uint256 quote) = vault.loanInfo(id);
        assertEq(quote, 0, "healthy");
    }
}
