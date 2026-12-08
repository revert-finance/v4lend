// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.30;

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Constants as V4Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {V4VaultOracleLiquidationBase} from "test/vault/support/V4VaultOracleLiquidationBase.sol";

/// @dev A legacy-style fee collector: it is its own fee quoter, carries a currency0 obligation, and in
///      every removal takes as much of it as the removal releases in that currency, deferring the rest
///      (instead of reverting like the current hook). Deploy it with `deployCodeTo` at an address with
///      the after-remove and after-remove-returns-delta permission bits.
contract DeferringFeeHook {
    IPoolManager internal immutable poolManager;
    uint256 public owed0;
    uint256 public taken0;

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    function setObligation(uint256 _owed0) external {
        owed0 = _owed0;
    }

    function pending0() external view returns (uint256) {
        return owed0 - taken0;
    }

    function hook() external view returns (address) {
        return address(this);
    }

    function quoteProtocolFees(uint256, uint128, uint128) external view returns (uint256, uint256) {
        return (owed0 - taken0, 0);
    }

    function validateVaultPosition(uint256, address) external pure {}

    function afterRemoveLiquidity(
        address,
        PoolKey calldata key,
        ModifyLiquidityParams calldata,
        BalanceDelta delta,
        BalanceDelta,
        bytes calldata
    ) external returns (bytes4, BalanceDelta) {
        require(msg.sender == address(poolManager));
        uint256 released0 = delta.amount0() > 0 ? uint256(uint128(delta.amount0())) : 0;
        uint256 due = owed0 - taken0;
        uint256 take0 = due < released0 ? due : released0;
        if (take0 > 0) {
            poolManager.take(key.currency0, address(this), take0);
            taken0 += take0;
        }
        return (IHooks.afterRemoveLiquidity.selector, toBalanceDelta(int128(uint128(take0)), 0));
    }
}

/// @notice Cantina V4LE-2985: the oracle refused to size a removal whose hook obligation exceeded what
///         the whole position pays out in that currency at the live price (`HookChargeUnfundable`), so a
///         loan on retained legacy-hook collateral with a deferred fee in the currency the payout lacks
///         could not be liquidated at all. The oracle now sizes the whole position; the vault's
///         liquidation completes, the liquidator receives the authorized value, the owner the remainder,
///         and the collector carries the unpaid remainder forward.
contract CantinaV4LE2985DeferringHookTest is V4VaultOracleLiquidationBase {
    DeferringFeeHook internal hook;
    PoolKey internal hookedKey;

    function setUp() public override {
        super.setUp();
        address flags = address(
            uint160(Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG)
                ^ (0x2985 << 144)
        );
        deployCodeTo("CantinaFixesVaultDeferringHook.t.sol:DeferringFeeHook", abi.encode(poolManager), flags);
        hook = DeferringFeeHook(flags);
        oracle.setHookFeeQuoter(address(hook), address(hook));
        vault.setHookAllowList(address(hook), true);
        hookedKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        poolManager.initialize(hookedKey, V4Constants.SQRT_PRICE_1_1);
    }

    function testV4LE2985_UnfundableDeferredChargeLiquidatesWholePositionWithoutRevert() public {
        // entirely currency1 at the oracle price and at the live price: no removal pays out currency0
        uint256 id = _createLoan(hookedKey, -120, -60, 1e22);
        (, uint256 value,,,) = vault.loanInfo(id);
        vm.prank(borrower);
        vault.borrow(id, value * 85 / 100);
        _setCollateralFactor(uint32(Q32 * 8 / 10));
        // a currency0 obligation the live payout cannot fund
        hook.setObligation(1e18);

        (,,,, uint256 liquidationValue) = vault.loanInfo(id);
        assertGt(liquidationValue, 0, "liquidatable");
        (uint256 valueNow,, uint256 price0X96, uint256 price1X96) = oracle.getValue(id, asset);
        assertLt(liquidationValue, valueNow, "by value alone this would be a partial liquidation");

        uint256 owner1Before = currency1.balanceOf(borrower);
        (uint256 amount0, uint256 amount1) = _liquidateAs(liquidator, id);

        assertEq(vault.loans(id), 0, "liquidation completed");
        assertEq(positionManager.getPositionLiquidity(id), 0, "the whole position was removed");
        uint256 received = _oracleValue(amount0, amount1, price0X96, price1X96);
        assertLe(received, liquidationValue, "the liquidator receives at most the authorized value");
        assertGt(received, liquidationValue * 999 / 1000, "and receives the quote");
        assertGt(currency1.balanceOf(borrower) - owner1Before, 0, "the remainder goes to the owner");
        assertEq(hook.pending0(), 1e18, "the unpaid obligation stays deferred");
        assertEq(hook.taken0(), 0, "nothing of currency0 was paid out to fund it");
    }
}
