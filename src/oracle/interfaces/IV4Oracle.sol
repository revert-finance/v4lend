// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

/// @dev Convert raw units using the square of a ratio of square-root prices.
library SqrtPriceQuote {
    function value(uint256 amount, uint256 numerator, uint256 denominator, bool roundUp) internal pure returns (uint256) {
        if (numerator == denominator) return amount;
        uint256 first = Math.mulDiv(amount, numerator, denominator);
        uint256 remainder = mulmod(amount, numerator, denominator);
        uint256 tail = Math.mulDiv(remainder, numerator, denominator);
        uint256 result = Math.mulDiv(first, numerator, denominator) + tail / denominator;
        uint256 combined = mulmod(first, numerator, denominator);
        uint256 tailMod = tail % denominator;
        if (combined >= denominator - tailMod) {
            ++result;
            combined -= denominator - tailMod;
        } else {
            combined += tailMod;
        }
        if (roundUp && (combined != 0 || mulmod(remainder, numerator, denominator) != 0)) ++result;
        return result;
    }
}

// V4 Oracle Interface for position valuation
interface IV4Oracle {
    /// @notice Sizes the fee-first removal that realizes `target` quote-token value from a position.
    /// @dev Prices are Q96 square roots in reference-token terms. Use SqrtPriceQuote.value
    /// to value the proceeds in quote-token units using the same rounding as the oracle.
    function getLiquidityForValue(uint256 tokenId, address quoteToken, uint256 target)
        external
        view
        returns (uint128 liquidity, uint256 sqrtPrice0X96, uint256 sqrtPrice1X96, uint256 sqrtQuotePriceX96);
    /// @notice Additional source-recovery requirements for increasing loan risk after an L2 restart.
    function getRiskScore(uint256 tokenId, address quoteToken, uint256 debtShares) external view returns (uint256);
    function validateRiskChange(uint256 tokenId, address quoteToken, uint256 debtShares, uint256 previousRisk, bool reminted) external view;
    function validateBorrow(uint256 tokenId, address quoteToken) external view;

    function poolManager() external view returns (IPoolManager);
    function positionManager() external view returns (IPositionManager);
    function getPoolSqrtPriceX96(address token0, address token1) external view returns (uint160);
    function getValue(uint256 tokenId, address token) external view returns (uint256 value, uint256 feeValue, uint256 sqrtPrice0X96, uint256 sqrtPrice1X96);
    function getPositionBreakdown(uint256 tokenId) external view returns (Currency currency0, Currency currency1, uint24 fee, uint128 liquidity, uint256 amount0, uint256 amount1, uint128 fees0, uint128 fees1, uint256 owed0, uint256 owed1);
    function getLiquidityAndFees(uint256 tokenId)
        external
        view
        returns (uint128 liquidity, uint128 fees0, uint128 fees1);
}
