// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency,CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IV4Oracle, SqrtPriceQuote} from "../oracle/interfaces/IV4Oracle.sol";
import {IVault} from "./interfaces/IVault.sol";
import {LiquidationEscrow} from "./LiquidationEscrow.sol";
import {IWETH9} from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20, SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {FeeFirstRemovalLib} from "../shared/FeeFirstRemovalLib.sol";

/// @notice Immutable delegatecall helper for the vault's fee-first position withdrawals.
/// @dev No storage writes. Each vault deploys its own helper with its PositionManager fixed.
contract V4VaultPositionActions {
    using CurrencyLibrary for Currency;
    IPositionManager private immutable positionManager;
    address private immutable self = address(this);
    error DirectCallNotAllowed();
    using Math for uint256;
    IV4Oracle private immutable oracle;
    address private immutable asset;
    IWETH9 private immutable weth;
    LiquidationEscrow private immutable liquidationEscrow;

    constructor(IPositionManager manager, IV4Oracle oracle_, address asset_, IWETH9 weth_, LiquidationEscrow escrow_) {
        positionManager = manager;
        oracle = oracle_;
        asset = asset_;
        weth = weth_;
        liquidationEscrow = escrow_;
    }

    function decreaseLiquidity(uint256 tokenId,uint128 liquidityRemove,uint256 amount0Min,uint256 amount1Min,
        uint256 deadline,bytes calldata decreaseLiquidityHookData,address recipient)
        public returns (uint256 amount0,uint256 amount1)
    {
        if (address(this) == self) revert DirectCallNotAllowed();
        // Get position info to determine currencies for TAKE_PAIR
        (PoolKey memory poolKey,) = positionManager.getPoolAndPositionInfo(tokenId);

        // Cache currencies to save gas
        Currency currency0 = poolKey.currency0;
        Currency currency1 = poolKey.currency1;

        // check balance before decreasing liquidity
        amount0 = currency0.balanceOf(recipient);
        amount1 = currency1.balanceOf(recipient);

        // fee-first removal: INCREASE(0) settles the hook's protocol fee, then DECREASE and TAKE_PAIR
        positionManager.modifyLiquidities(
            FeeFirstRemovalLib.encodeDecrease(
                tokenId, liquidityRemove, amount0Min, amount1Min, decreaseLiquidityHookData, currency0, currency1, recipient
            ),
            deadline
        );

        // calculate delta
        amount0 = currency0.balanceOf(recipient) - amount0;
        amount1 = currency1.balanceOf(recipient) - amount1;
    }

    // removes the liquidation share from the position and pays it out
    // returns the amounts the liquidator (params.recipient) actually received
    function sendPositionValue(IVault.LiquidateParams calldata params, uint256 target, uint256 feeValue, address owner)
        external returns (uint256 amount0, uint256 amount1)
    {
        if (address(this) == self) revert DirectCallNotAllowed();
        // when the uncollected fees alone cover the liquidation value the oracle sizes no liquidity
        // and the collected fees are split between liquidator and owner by value share
        (uint128 liquidity, uint256 sqrt0, uint256 sqrt1, uint256 sqrtQuote) =
            oracle.getLiquidityForValue(params.tokenId, asset, target);
        bool feesOnly = liquidity == 0;

        (uint256 received0, uint256 received1) = decreaseLiquidity(
            params.tokenId, liquidity, 0, 0, params.deadline, params.decreaseLiquidityHookData, address(this)
        );

        // The quote (fullValue, feeValue, liquidationValue) is oracle-priced and taken before the removal,
        // while the amounts that actually come out are settled at the live pool price (up to
        // maxPoolPriceDifference away) and include whatever the pool hook credits to the position in its
        // before-remove callback (an auction drip donated to in-range liquidity). Both can make the removal
        // worth more than the quote at the oracle's own prices. The liquidator's share is what the quote
        // authorizes: liquidationValue out of the value the removal was sized on, and never more than
        // liquidationValue worth at oracle prices. Anything above stays with the loan owner. Receiving less
        // (a hook skim, a pool price below the oracle) is the liquidator's risk, covered by the penalty; the
        // split is applied to what was actually received so a skim is carried proportionally (L-02).
        // The received amounts are valued with the oracle's raw prices, exactly as the oracle values the
        // position: a per-leg price first rounded to Q96 in asset terms is zero for a leg worth less than
        // one asset unit per raw unit, which would drop that leg from the cap and hand all of it to the
        // liquidator (V4LE-104).
        uint256 base = feesOnly ? feeValue : target;
        uint256 receivedValue = SqrtPriceQuote.value(received0, sqrt0, sqrtQuote, false)
            + SqrtPriceQuote.value(received1, sqrt1, sqrtQuote, false);
        if (receivedValue > base) {
            base = receivedValue;
        }
        if (base > 0) {
            amount0 = received0.mulDiv(target, base);
            amount1 = received1.mulDiv(target, base);
        }

        (PoolKey memory key,) = positionManager.getPoolAndPositionInfo(params.tokenId);
        // Native currency sorts first. Complete both owner remainders before paying its recipient.
        _payLiquidationProceeds(key.currency1, amount1, received1 - amount1, params.recipient, owner);
        _payLiquidationProceeds(key.currency0, amount0, received0 - amount0, params.recipient, owner);
    }

    // pays the liquidator's share and hands the remainder to the loan owner. Native ETH is wrapped so a
    // reverting owner cannot block the liquidation. Rejected ERC20 surplus is escrowed for the owner.
    function _payLiquidationProceeds(
        Currency currency,
        uint256 share,
        uint256 remainder,
        address recipient,
        address owner
    ) internal {
        if (remainder > 0) {
            address token = Currency.unwrap(currency);
            if (currency.isAddressZero()) {
                weth.deposit{value: remainder}();
                token = address(weth);
            }
            if (!_tryTransfer(token, owner, remainder)) {
                SafeERC20.safeTransfer(IERC20(token), address(liquidationEscrow), remainder);
                liquidationEscrow.credit(token, owner, remainder);
            }
        }
        if (share > 0) {
            currency.transfer(recipient, share);
        }
    }

    // ERC20 transfer that reports failure instead of reverting
    function _tryTransfer(address token, address to, uint256 amount) internal returns (bool) {
        (bool success, bytes memory data) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        return success && (data.length == 0 || (data.length >= 32 && abi.decode(data, (bool))));
    }

}
