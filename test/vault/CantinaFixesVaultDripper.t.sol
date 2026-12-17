// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {Constants as V4Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {MockV4Oracle} from "test/utils/MockV4Oracle.sol";
import {RevertHook} from "src/RevertHook.sol";
import {HookAuctionController} from "src/hook/HookAuctionController.sol";
import {IVault} from "src/vault/interfaces/IVault.sol";
import {V4VaultOracleLiquidationBase} from "test/vault/support/V4VaultOracleLiquidationBase.sol";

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
    function testV4LE1121_DistributedProceedsRestoreHealth() public {
        uint256 id = _loanHealthyOnlyAfterTheDrip();
        uint256 donated = controller.drip(auctionKey);
        assertGt(donated, 0.4e18, "about half of the bid vested");
        (,,,, uint256 quote) = vault.loanInfo(id);
        assertEq(quote, 0, "healthy after the drip");
        _liquidate(id, true);
    }

    function testV4LE1121_UndistributedProceedsDoNotPreventLiquidation() public {
        uint256 id = _loanHealthyOnlyAfterTheDrip();
        _liquidate(id, false);
        assertEq(vault.loans(id), 0, "liquidated although the drip would have restored health");
    }
}
