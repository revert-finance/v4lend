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
// V4LE-3197: FlashloanLiquidator callback origin / data binding
// ====================================================================================================

/// @dev Mirror of the audited helper's callback payload (the fixed helper carries extra start balances,
///      but it rejects the payload on its hash before decoding, so the layout only matters for the
///      audited code, where the forged payload must decode).
struct ForgedSwap {
    Currency tokenIn;
    Currency tokenOut;
    uint256 amountIn;
    uint256 amountOutMin;
    bytes swapData;
}

struct ForgedCallbackData {
    uint256 tokenId;
    uint256 liquidationCost;
    address vault;
    Currency asset;
    ForgedSwap swap0;
    ForgedSwap swap1;
    address liquidator;
    uint256 minReward;
    uint256 deadline;
    bytes decreaseLiquidityHookData;
}

/// @dev Vault stand-in named in forged payloads: `liquidate` is a no-op.
contract FakeVault {
    function liquidate(IVault.LiquidateParams calldata) external pure returns (uint256, uint256) {
        return (0, 0);
    }
}

/// @dev Minimal v3-style flash pool lending the vault asset (token0) at 5 bps. Optionally routes the
///      callback through a second contract (a "different pool" caller) that forwards the repayment.
contract MockFlashPool {
    address public immutable token0;
    address public relay;

    constructor(address asset) {
        token0 = asset;
    }

    function setRelay(address _relay) external {
        relay = _relay;
    }

    function flash(address recipient, uint256 amount0, uint256 amount1, bytes calldata data) external {
        uint256 amount = amount0 + amount1;
        uint256 balBefore = IERC20(token0).balanceOf(address(this));
        uint256 fee = (amount * 5 + 9_999) / 10_000;
        IERC20(token0).transfer(recipient, amount);
        if (relay == address(0)) {
            IUniswapV3FlashCallback(msg.sender).uniswapV3FlashCallback(fee, 0, data);
        } else {
            RelayPool(relay).relay(msg.sender, fee, data);
        }
        require(IERC20(token0).balanceOf(address(this)) >= balBefore + fee, "flash not repaid");
    }
}

/// @dev A second "pool": delivers the callback from its own address and forwards whatever the helper
///      repays to the real pool, so the audited helper's flow completes through it.
contract RelayPool {
    address internal immutable asset;
    address internal immutable realPool;

    constructor(address _asset, address _realPool) {
        asset = _asset;
        realPool = _realPool;
    }

    function relay(address helper, uint256 fee, bytes calldata data) external {
        IUniswapV3FlashCallback(helper).uniswapV3FlashCallback(fee, 0, data);
        IERC20(asset).transfer(realPool, IERC20(asset).balanceOf(address(this)));
    }
}

/// @dev Stand-in for the Universal Router at the helper's configured router address: sells the token it
///      received 1:1 for freshly minted vault asset. When armed it first re-enters the helper's flash
///      callback with a forged payload, standing in for the hook / subscriber code the auditors used to
///      gain execution inside the liquidator's own collateral sale.
contract MaliciousRouter {
    MockERC20 internal immutable asset;
    address internal immutable helper;

    Currency public tokenIn;
    bytes public forged;
    bool public armed;
    bool public fired;
    bool public forgedOk;
    bytes4 public forgedError;

    constructor(MockERC20 _asset, address _helper) {
        asset = _asset;
        helper = _helper;
    }

    function setTokenIn(Currency _tokenIn) external {
        tokenIn = _tokenIn;
    }

    function arm(Currency _tokenIn, bytes calldata _forged) external {
        tokenIn = _tokenIn;
        forged = _forged;
        armed = true;
    }

    function execute(bytes calldata, bytes[] calldata, uint256) external payable {
        if (armed && !fired) {
            fired = true;
            (bool ok, bytes memory ret) = helper.call(
                abi.encodeCall(IUniswapV3FlashCallback.uniswapV3FlashCallback, (0, 0, forged))
            );
            forgedOk = ok;
            if (!ok && ret.length >= 4) forgedError = bytes4(ret);
        }
        uint256 received = IERC20(Currency.unwrap(tokenIn)).balanceOf(address(this));
        asset.mint(msg.sender, received);
    }
}

/// @notice Cantina V4LE-3197: `uniswapV3FlashCallback` had no origin check and did whatever its payload
///         said. During an honest liquidation the helper holds the liquidator's whole payout while it runs
///         the collateral swaps, and the hook hands arbitrary accounts execution inside those swaps, so a
///         forged nested callback could sweep the liquidator's proceeds. The callback must come from the
///         pool the helper is flashing from, carry exactly the payload it registered, be consumed once,
///         and the payout must be the liquidation's own delta.
contract CantinaV4LE3197FlashCallbackTest is V4VaultLocalBase {
    using EasyPosm for IPositionManager;

    FlashloanLiquidator internal helper;
    MaliciousRouter internal router;
    MockFlashPool internal flashPool;
    FakeVault internal fakeVault;
    MockERC20 internal dummy;
    address internal attacker = makeAddr("attacker");
    uint256 internal tokenId;
    uint256 internal collateral0;
    uint256 internal collateral1;

    function setUp() public override {
        super.setUp();
        // the helper binds its router at construction and the router stand-in binds the helper: deploy the
        // helper against a reserved address, then put the stand-in's code (immutables inlined) there
        address routerAddress = makeAddr("router");
        helper = new FlashloanLiquidator(positionManager, routerAddress, makeAddr("allowanceHolder"));
        vm.etch(routerAddress, address(new MaliciousRouter(asset, address(helper))).code);
        router = MaliciousRouter(routerAddress);

        flashPool = new MockFlashPool(address(asset));
        asset.mint(address(flashPool), 1e24);
        fakeVault = new FakeVault();
        dummy = new MockERC20("dummy", "DUM", 18);

        _deposit(lender, 1000e18);
        oracle.setMockPositionValue(1000e18);
        tokenId = _createLoan(1e22);
        _borrow(tokenId, 500e18);
        // deeply underwater: the whole position is liquidated (mock sizing returns all liquidity)
        oracle.setMockPositionValue(300e18);
        (collateral0, collateral1) = LiquidityAmounts.getAmountsForLiquidity(
            V4Constants.SQRT_PRICE_1_1, TickMath.getSqrtPriceAtTick(-600), TickMath.getSqrtPriceAtTick(600), 1e22
        );
    }

    /// @dev Honest params: sell the whole currency0 leg through the router, keep currency1 in kind.
    function _honestParams() internal view returns (FlashloanLiquidator.LiquidateParams memory) {
        bytes[] memory inputs = new bytes[](0);
        bytes memory swapData = abi.encode(
            address(router), abi.encode(Swapper.UniversalRouterData({commands: "", inputs: inputs, deadline: 0}))
        );
        return FlashloanLiquidator.LiquidateParams({
            tokenId: tokenId,
            vault: IVault(address(vault)),
            flashLoanPool: IUniswapV3Pool(address(flashPool)),
            amount0In: collateral0,
            swapData0: swapData,
            amount1In: 0,
            swapData1: "",
            minReward: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: ""
        });
    }

    /// @dev Forged payload: a no-op vault, a dummy asset, and the token to sweep as `swap0.tokenIn`.
    function _forged(Currency sweep, address payoutTo) internal view returns (bytes memory) {
        return abi.encode(
            ForgedCallbackData({
                tokenId: 0,
                liquidationCost: 0,
                vault: address(fakeVault),
                asset: Currency.wrap(address(dummy)),
                swap0: ForgedSwap(sweep, Currency.wrap(address(dummy)), 0, 0, ""),
                swap1: ForgedSwap(Currency.wrap(address(dummy)), Currency.wrap(address(dummy)), 0, 0, ""),
                liquidator: payoutTo,
                minReward: 0,
                deadline: block.timestamp,
                decreaseLiquidityHookData: ""
            })
        );
    }

    /// @dev The theft path: the liquidator's own collateral sale hands the attacker execution (here the
    ///      router stand-in), which calls the helper's callback with a forged payload while the helper
    ///      holds the in-kind currency1 leg. Before the fix the forged call swept that leg to the attacker
    ///      and the honest flow still completed; now it is refused and the liquidator is paid in full.
    function testV4LE3197_ForgedCallbackNestedInHonestFlashIsRefused() public {
        router.arm(currency0, _forged(currency1, attacker));
        // a stray balance left in the helper must not reach the liquidator either (delta accounting)
        asset.mint(address(helper), 7e18);
        (,,, uint256 liquidationCost,) = vault.loanInfo(tokenId);
        uint256 fee = (liquidationCost * 5 + 9_999) / 10_000;

        vm.prank(liquidator);
        helper.liquidate(_honestParams());

        assertTrue(router.fired(), "the forged callback was attempted mid-swap");
        assertEq(currency1.balanceOf(attacker), 0, "the in-kind leg is not sweepable");
        assertEq(currency1.balanceOf(liquidator), collateral1, "the liquidator keeps the in-kind leg");
        assertFalse(router.forgedOk(), "nested forged callback is refused");
        assertEq(router.forgedError(), bytes4(keccak256("Unauthorized()")));
        assertEq(vault.loans(tokenId), 0, "the honest liquidation completed");
        // the asset payout is exactly what this liquidation redeemed: the 1:1 sale of the currency0 leg
        // minus the flash repayment, no more (stray balance), no less
        assertEq(asset.balanceOf(liquidator), collateral0 - liquidationCost - fee, "exact asset delta");
        assertEq(asset.balanceOf(address(helper)), 7e18, "stray balance untouched");
        assertEq(currency0.balanceOf(liquidator), 0, "the whole currency0 leg was sold");
    }

    /// @dev A callback delivered by a contract that is not the pool the helper flashed from must be
    ///      refused even when it carries the genuine payload.
    function testV4LE3197_CallbackFromAnotherPoolIsRefused() public {
        // an honest-looking swap path so that a helper honoring the relayed callback completes the flow
        router.setTokenIn(currency0);
        flashPool.setRelay(address(new RelayPool(address(asset), address(flashPool))));
        vm.prank(liquidator);
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        helper.liquidate(_honestParams());
        assertEq(vault.loans(tokenId), 500e18, "nothing happened");
    }

    /// @dev A direct call with a well-formed forged payload outside any flash is refused and sweeps
    ///      nothing, the audited helper's accepted "stray balance" exposure included.
    function testV4LE3197_DirectForgedCallbackIsRefused() public {
        MockERC20(Currency.unwrap(currency1)).mint(address(helper), 5e18);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        helper.uniswapV3FlashCallback(0, 0, _forged(currency1, attacker));
        assertEq(currency1.balanceOf(attacker), 0);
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
