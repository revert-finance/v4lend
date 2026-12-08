// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {Constants as V4Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {EasyPosm} from "test/utils/libraries/EasyPosm.sol";
import {MockV4Oracle} from "test/utils/MockV4Oracle.sol";
import {IVault} from "src/vault/interfaces/IVault.sol";
import {Swapper} from "src/shared/swap/Swapper.sol";
import {
    FlashloanLiquidator, IUniswapV3Pool, IUniswapV3FlashCallback
} from "src/vault/liquidation/FlashloanLiquidator.sol";
import {V4VaultLocalBase} from "test/vault/support/V4VaultLocalBase.sol";

// ====================================================================================================
// V4LE-15: cross-token liquidation reentrancy through the native payout
// ====================================================================================================

/// @dev The auditors' liquidator: liquidates an outer loan whose position holds native ETH as currency0
///      and the vault asset as currency1, and from the raw native payout call liquidates a second,
///      reserve-backed loan while the outer removal's asset leg still sits in the vault's balance.
contract NestedLiquidator {
    IVault internal immutable vault;
    MockV4Oracle internal immutable oracle;

    uint256 public innerTokenId;
    uint256 public innerValue;
    bool public innerAttempted;
    bool public innerOk;
    bytes4 public innerError;
    uint256 public balanceSeen;
    uint256 public reservesSeen;

    constructor(IVault _vault, IERC20 _asset, MockV4Oracle _oracle) {
        vault = _vault;
        oracle = _oracle;
        _asset.approve(address(_vault), type(uint256).max);
    }

    function attack(uint256 outer, uint256 inner, uint256 innerVal) external {
        innerTokenId = inner;
        innerValue = innerVal;
        vault.liquidate(IVault.LiquidateParams(outer, 0, 0, address(this), block.timestamp, ""));
    }

    receive() external payable {
        if (innerAttempted) return;
        innerAttempted = true;
        // the mock oracle has one global value; this stands in for "the inner loan is deeply underwater"
        oracle.setMockPositionValue(innerValue);
        (,, balanceSeen, reservesSeen,,) = vault.vaultInfo();
        (bool ok, bytes memory ret) = address(vault).call(
            abi.encodeCall(
                IVault.liquidate, (IVault.LiquidateParams(innerTokenId, 0, 0, address(this), block.timestamp, ""))
            )
        );
        innerOk = ok;
        if (!ok && ret.length >= 4) innerError = bytes4(ret);
    }
}

/// @notice Cantina V4LE-15: `liquidate` refused re-entry only for the same token id. The liquidator's
///         native share was paid with a raw call while the asset leg of the same removal was still in the
///         vault, so a nested liquidation of a reserve-backed loan read the in-transit proceeds as
///         reserves, skipped the lender write-down and left `lent > balance + debt` (hidden insolvency,
///         last lender out loses principal). The auditors' PoC on the local fixture, ported.
contract CantinaV4LE15NestedLiquidationTest is V4VaultLocalBase {
    using EasyPosm for IPositionManager;

    uint256 internal constant Q96 = 2 ** 96;

    PoolKey internal nativeKey;
    address internal victimLender = makeAddr("victimLender");
    address internal attackerLender = makeAddr("attackerLender");
    NestedLiquidator internal attacker;

    receive() external payable {}

    function setUp() public override {
        super.setUp();
        // native ETH / vault-asset pool like the deployed ETH/USDC pools (currency0 native, currency1 asset)
        nativeKey = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(asset)), 3000, 60, IHooks(address(0)));
        poolManager.initialize(nativeKey, V4Constants.SQRT_PRICE_1_1);
        vault.setTokenConfig(address(0), COLLATERAL_FACTOR_X32, type(uint32).max);
        vault.setTokenConfig(address(asset), COLLATERAL_FACTOR_X32, type(uint32).max);

        asset.mint(address(this), 1e24);
        asset.approve(address(permit2), type(uint256).max);
        permit2.approve(address(asset), address(positionManager), type(uint160).max, type(uint48).max);
        vm.deal(address(this), 1e24);

        attacker = new NestedLiquidator(vault, IERC20(address(asset)), oracle);
    }

    function _createNativeLoan(uint128 liquidity) internal returns (uint256 tokenId) {
        (tokenId,) = positionManager.mint(
            nativeKey, -600, 600, liquidity, 2000e18, 2000e18, address(this), block.timestamp, V4Constants.ZERO_BYTES
        );
        IERC721(address(positionManager)).approve(address(vault), tokenId);
        vault.create(tokenId, borrower);
    }

    /// @dev Two lenders (1000 each). Outer loan X: native/asset position, debt 1600, valued 1770, so it is
    ///      liquidatable in the standard branch (the liquidator pays the whole debt). Inner loan Y: debt
    ///      400, later valued 50, so it is in the reserve branch with reserveCost 390 against zero true
    ///      reserves: lenders must absorb 390.
    function _setupTwoLoans() internal returns (uint256 x, uint256 y) {
        _deposit(victimLender, 1000e18);
        _deposit(attackerLender, 1000e18);
        oracle.setMockPositionValue(2000e18);
        x = _createNativeLoan(34_000e18);
        _borrow(x, 1600e18);
        y = _createLoan(10e18);
        _borrow(y, 400e18);
        oracle.setMockPositionValue(1770e18);
        (uint256 debt,,, uint256 cost, uint256 value) = vault.loanInfo(x);
        assertEq(debt, 1600e18);
        assertEq(cost, 1600e18, "standard branch: liquidator pays the whole debt");
        assertGt(value, 0);
    }

    /// @dev Control: the same two liquidations, sequentially, socialize the 390 shortfall.
    function testV4LE15_ControlSequentialLiquidationsSocializeTheLoss() public {
        (uint256 x, uint256 y) = _setupTwoLoans();
        _liquidateAs(liquidator, x, liquidator);
        oracle.setMockPositionValue(50e18);
        _liquidateAs(liquidator, y, liquidator);

        (uint256 debt, uint256 lent, uint256 balance, uint256 reserves,,) = vault.vaultInfo();
        assertEq(debt, 0);
        assertLt(vault.lastLendExchangeRateX96(), Q96, "lenders took the haircut");
        assertApproxEqRel(lent, 1610e18, 1e12, "surviving claims == assets");
        assertApproxEqRel(balance, 1610e18, 1e9);
        assertEq(reserves, 0);
        assertApproxEqRel(vault.maxWithdraw(victimLender), 805e18, 1e12, "each lender bears 195");
    }

    /// @dev The attack, funded for both liquidations (1600 for X in the standard branch, 10 for Y in the
    ///      reserve branch), so the only thing that can stop the nested liquidation is the vault's lock.
    ///      Before the fix the nested call succeeds, no write-down happens and 2000 of claims are backed
    ///      by 1610 of assets; after the fix the nested call is refused with `Reentrancy()`, the outer
    ///      liquidation completes, and the sequential liquidation of Y then socializes the loss exactly
    ///      like the control.
    function testV4LE15_GlobalLockKeepsEveryLenderClaimBacked() public {
        (uint256 x, uint256 y) = _setupTwoLoans();
        asset.mint(address(attacker), 1700e18);

        attacker.attack(x, y, 50e18);

        assertTrue(attacker.innerAttempted(), "the native payout reached the attacker");
        (uint256 debt, uint256 lent, uint256 balance,,,) = vault.vaultInfo();
        assertLe(lent, balance + debt, "no lender claim is unbacked after the outer liquidation");
        assertFalse(attacker.innerOk(), "nested liquidation of another loan is refused");
        assertEq(attacker.innerError(), bytes4(keccak256("Reentrancy()")));
        assertEq(debt, 400e18, "the inner loan is untouched");
        assertEq(vault.lastLendExchangeRateX96(), Q96, "nothing was written down yet");

        // Y is still liquidatable; done outside the callback it reads the true reserves (none)
        (,,, uint256 costY,) = vault.loanInfo(y);
        assertApproxEqRel(costY, 10e18, 1e12, "reserve branch: value minus the maximum penalty");
        vm.prank(address(attacker));
        vault.liquidate(IVault.LiquidateParams(y, 0, 0, address(attacker), block.timestamp, ""));

        uint256 reserves;
        (debt, lent, balance, reserves,,) = vault.vaultInfo();
        assertEq(debt, 0, "both loans liquidated");
        assertLt(vault.lastLendExchangeRateX96(), Q96, "the shortfall was written down");
        assertLe(lent, balance + debt, "lender claims are backed");
        assertApproxEqRel(lent, 1610e18, 1e12, "surviving claims == assets");
        assertApproxEqRel(balance, 1610e18, 1e9);
        assertEq(reserves, 0);

        // both lenders bear the loss: first out does not take more than its share
        vm.prank(attackerLender);
        vault.redeem(1000e18, attackerLender, attackerLender);
        assertApproxEqRel(asset.balanceOf(attackerLender), 805e18, 1e12, "attacker-lender exits with its share");
        assertApproxEqRel(vault.maxWithdraw(victimLender), 805e18, 1e12, "victim keeps its share");
        vm.prank(victimLender);
        vault.redeem(1000e18, victimLender, victimLender);
        assertApproxEqRel(asset.balanceOf(victimLender), 805e18, 1e12);
    }
}

// ====================================================================================================
// V4LE-270 sibling: the reserve write-down resizes the day's debt quota too
// ====================================================================================================

/// @notice Reviewer finding (V4LE-270 sibling): `_handleReserveLiquidation` shrinks the settled supply
///         (lender write-down) and capped only the lend quota, leaving the debt quota sized on claims that
///         were just written off. The same cap applies to `dailyDebtIncreaseLimitLeft`.
contract CantinaV4LE270ReserveWriteDownTest is V4VaultLocalBase {
    uint256 internal constant Q96 = 2 ** 96;

    function testV4LE270_ReserveWriteDownCapsRemainingDailyDebtQuota() public {
        _deposit(lender, 2000e18);
        oracle.setMockPositionValue(2000e18);
        uint256 y = _createLoan(10e18);
        _borrow(y, 400e18);
        // settle the deposit, then size the daily quotas on the supply: 10% of 2000 = 200
        vm.warp(block.timestamp + 1 days);
        vault.setLimits(0, 1e30, 1e30, 1, 1);
        assertApproxEqRel(vault.dailyDebtIncreaseLimitLeft(), 200e18, 1e12, "quota sized on the pre-write-down supply");

        // reserve branch with zero true reserves: lenders absorb 390 of the 400 debt
        oracle.setMockPositionValue(50e18);
        (uint256 debt,,, uint256 cost,) = vault.loanInfo(y);
        assertApproxEqRel(cost, 10e18, 1e12, "reserve branch: value minus the maximum penalty");
        _liquidateAs(liquidator, y, liquidator);
        assertLt(vault.lastLendExchangeRateX96(), Q96, "write-down happened");

        (, uint256 lent,,,,) = vault.vaultInfo();
        assertApproxEqRel(lent, 1610e18, 1e12);
        // the quota is capped at a fresh day's allowance on the surviving supply, plus the repaid debt
        uint256 allowance = lent * vault.MAX_DAILY_DEBT_INCREASE_X32() / Q32;
        assertApproxEqAbs(vault.dailyDebtIncreaseLimitLeft(), allowance + debt, 2, "debt quota resized");
        assertLt(vault.dailyDebtIncreaseLimitLeft(), 200e18 + debt, "not the stale quota");
    }
}
