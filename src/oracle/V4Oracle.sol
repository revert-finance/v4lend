// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {PositionInfoLibrary, PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

import {Constants} from "../shared/Constants.sol";
import {IRemintMigrationHook} from "../vault/interfaces/IRemintMigrationHook.sol";
import {IPositionFeeQuoter} from "./interfaces/IPositionFeeQuoter.sol";
import {IV4Oracle, SqrtPriceQuote} from "./interfaces/IV4Oracle.sol";

// Chainlink Price Feed Interface
interface AggregatorV3Interface {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

interface IUniswapV3Pool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        );
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
}

/// @title V4Oracle for Uniswap V4 position valuation using two independent price sources
/// @notice Oracle that combines Chainlink-compatible feeds and Uniswap v3 TWAPs for lending/borrowing values
/// @dev Validates configured source prices against each other and validates v4 pool spot prices against the derived oracle price
/// @custom:security Price Manipulation Protection:
///   - Two-source modes enforce Chainlink-compatible and Uniswap v3 TWAP prices must agree within maxDifference
///   - maxPoolPriceDifference enforces v4 pool spot price must be within X% of the derived oracle price
///   - Position values use oracle-derived prices, not raw pool prices
///   - Sequencer uptime feed check for L2 networks prevents stale data during outages
/// @custom:security Feed Staleness:
///   - Each token has configurable maxFeedAge to reject stale Chainlink-compatible data
///   - Sequencer grace period (10 min) ensures L2 data is fresh after restart
/// @custom:security Trust Assumptions:
///   - Owner is trusted to configure valid feeds, TWAP pools, staleness parameters, and emergency modes
contract V4Oracle is IV4Oracle, Ownable2Step, Constants {
    uint256 private constant SEQUENCER_GRACE_PERIOD_TIME = 600; // 10mins
    // Uniswap v4 settles every principal and fee amount of a modifyLiquidity call, and every take, through
    // SafeCast.toInt128, which rejects amounts >= 2^127. A position cannot pay out more of a currency than
    // exists, so a token whose total supply is below this bound can never put a removal past it; the
    // constructor and `setTokenConfig` refuse any other token (`_requireBoundedSupply`, V4LE-61 / V4LE-98 /
    // V4LE-156). Fees and a hook obligation at or beyond it are reported rather than counted (V4LE-6,
    // V4LE-113): v4 could never pay them out.
    uint256 private constant V4_SETTLEMENT_BOUND = 1 << 127;

    event TokenConfigUpdated(address indexed token, TokenConfig config);
    event OracleModeUpdated(address indexed token, Mode mode);
    event SetMaxPoolPriceDifference(uint16 maxPoolPriceDifference);
    event SetEmergencyAdmin(address emergencyAdmin);
    event SetSequencerUptimeFeed(address sequencerUptimeFeed);

    error InvalidPool();
    error SqrtPriceOutOfRange();
    error SettlementBoundExceeded();
    error FeedDecimalsChanged();
    error TokenDecimalsChanged();

    enum Mode {
        NOT_SET,
        CHAINLINK_TWAP_VERIFY,
        TWAP_CHAINLINK_VERIFY,
        CHAINLINK,
        TWAP
    }

    IPoolManager public immutable poolManager;
    IPositionManager public immutable positionManager;

    // Common token used as reference for price calculations (typically WETH/USDC)
    address public immutable referenceToken;
    uint8 public immutable referenceTokenDecimals;

    // Common token used in Chainlink feeds as "pair" (address(0xdead) if USD or other non-token reference)
    address public immutable chainlinkReferenceToken;

    struct TokenConfig {
        AggregatorV3Interface feed; // Chainlink-compatible feed
        uint32 maxFeedAge; // Max age of feed data in seconds
        uint8 feedDecimals; // Decimals of the feed
        uint8 tokenDecimals; // Decimals of the token
        uint32 twapSeconds; // Uniswap v3 TWAP period
        IUniswapV3Pool twapPool; // Uniswap v3 reference pool against referenceToken
        address twapTokenAlias; // Token used in the TWAP pool, e.g. WETH for native ETH; carries tokenDecimals
        bool twapTokenIsToken0; // True when twapTokenAlias is token0 in twapPool
        Mode mode; // Source selection and verification mode
        uint16 maxDifference; // Max difference between Chainlink-compatible and TWAP sources x10000
    }

    error SourceNotRecovered(address token);
    mapping(address token => uint32 secondsAfterRestart) public recoveryPeriods;
    event SetRecoveryPeriod(address indexed token, uint32 period);

    /// @notice Additional per-token recovery delay; the common grace and full TWAP window also apply.
    function setRecoveryPeriod(address token, uint32 period) external onlyOwner {
        recoveryPeriods[token] = period;
        emit SetRecoveryPeriod(token, period);
    }

    /// @notice Compare debt shares per unit of collateral at one unchanged vault exchange rate.
    function getRiskScore(uint256 tokenId, address quoteToken, uint256 debtShares) public view returns (uint256) {
        if (debtShares == 0) return 0;
        (uint256 value,,,) = getValue(tokenId, quoteToken);
        return value == 0 ? type(uint256).max : Math.mulDiv(debtShares, Q96, value, Math.Rounding.Ceil);
    }

    function validateRiskChange(uint256 tokenId, address quoteToken, uint256 debtShares, uint256 previousRisk, bool reminted) external view {
        if (debtShares != 0) _validateVaultPosition(tokenId, quoteToken);
        if (debtShares != 0 && (reminted || getRiskScore(tokenId, quoteToken, debtShares) > previousRisk)) validateBorrow(tokenId, quoteToken);
    }

    function validateBorrow(uint256 tokenId, address quoteToken) public view {
        _validateVaultPosition(tokenId, quoteToken);
        uint256 restart = _requireSequencerUp();
        if (restart == 0) return;
        (PoolKey memory key,) = positionManager.getPoolAndPositionInfo(tokenId);
        _requireRecoveredToken(Currency.unwrap(key.currency0), restart);
        _requireRecoveredToken(Currency.unwrap(key.currency1), restart);
        _requireRecoveredToken(quoteToken, restart);
    }

    /// @dev Token amounts the whole position pays out at the LIVE pool price, where v4 settles a decrease
    ///      (the oracle-derived composition is what is valued, not what is paid). Requires `_getAmounts` to
    ///      have filled the range sqrt prices.
    function _liveAmounts(PositionState memory state) internal pure returns (uint256 live0, uint256 live1) {
        if (state.liquidity == 0) return (0, 0);
        return LiquidityAmounts.getAmountsForLiquidity(
            state.sqrtPriceX96, state.sqrtPriceX96Lower, state.sqrtPriceX96Upper, state.liquidity
        );
    }

    function _validateVaultPosition(uint256 tokenId, address asset) internal view {
        (PoolKey memory key,) = positionManager.getPoolAndPositionInfo(tokenId);
        if (address(key.hooks) != address(0)) IRemintMigrationHook(address(key.hooks)).validateVaultPosition(tokenId, asset);
    }

    /// @dev A token is accepted only while its total supply is below v4's int128 settlement bound: a
    ///      position's principal and fees in a currency are bounded by what exists of it, so no decrease and
    ///      no take of such a token can ever exceed what v4 settles in one call, at any pool price and any
    ///      liquidity. This is the whole settlement guard; the valuation never bounds principal (a snapshot
    ///      bound there was a liquidation lockout once the price drifted past it, V4LE-61 / V4LE-98 /
    ///      V4LE-156). Native ETH is far below the bound. A token minting past it after configuration is a
    ///      token failure outside the trust model, like any other supply attack on its price.
    function _requireBoundedSupply(address token) internal view {
        if (token != address(0) && IERC20Metadata(token).totalSupply() >= V4_SETTLEMENT_BOUND) {
            revert SettlementBoundExceeded();
        }
    }

    function _requireRecoveredToken(address token, uint256 restart) internal view {
        if (token == referenceToken) return; // identity price; its feed is checked when used as denominator
        TokenConfig memory config = feedConfigs[token];
        if (config.mode == Mode.NOT_SET) revert NotConfigured();
        uint256 elapsed = block.timestamp - restart;
        if (elapsed < recoveryPeriods[token]) revert SourceNotRecovered(token);
        if (_usesChainlink(config.mode)) {
            _requireRecoveredFeed(token, restart);
            _requireRecoveredFeed(referenceToken, restart);
        }
        if (config.mode != Mode.CHAINLINK && elapsed < config.twapSeconds) revert SourceNotRecovered(token);
    }

    function _requireRecoveredFeed(address token, uint256 restart) internal view {
        if (token == chainlinkReferenceToken) return;
        (, , , uint256 updatedAt,) = feedConfigs[token].feed.latestRoundData();
        if (updatedAt < restart || block.timestamp - restart < recoveryPeriods[token]) {
            revert SourceNotRecovered(token);
        }
    }

    error HookFeeQuoterNotConfigured(address hook);
    error InvalidFeeQuoter();
    /// @notice The hook's obligation in one currency exceeds what the whole position pays out in that currency
    ///         at the live pool price, so no removal can settle it in the fee-first unlock.
    /// @notice Nonzero hooks must have an explicit trusted fee quoter. This oracle's address is
    /// the explicit no-fee sentinel, only for hooks reviewed as not charging position fees.
    mapping(address hook => address quoter) public hookFeeQuoters;
    event SetHookFeeQuoter(address indexed hook, address quoter);

    function setHookFeeQuoter(address hook, address quoter) external onlyOwner {
        if (quoter != address(0) && quoter != address(this) && IPositionFeeQuoter(quoter).hook() != hook) {
            revert InvalidFeeQuoter();
        }
        hookFeeQuoters[hook] = quoter;
        emit SetHookFeeQuoter(hook, quoter);
    }

    function _feeObligation(PositionState memory state, uint128 fees0, uint128 fees1)
        internal view returns (uint256 owed0, uint256 owed1)
    {
        address hook = address(state.poolKey.hooks);
        if (hook == address(0)) return (0,0);
        address quoter = hookFeeQuoters[hook];
        if (quoter == address(0)) revert HookFeeQuoterNotConfigured(hook);
        if (quoter == address(this)) return (0,0);
        (owed0, owed1) = IPositionFeeQuoter(quoter).quoteProtocolFees(state.tokenId,fees0,fees1);
        // The hook takes its whole obligation in the fee-first INCREASE(0) of every removal (a remainder
        // reverts with ProtocolFeesUnsettled) and narrows the take with SafeCast.toInt128, so an obligation
        // at or beyond 2^127 blocks every decrease of the position. Like fees and principal it is reported
        // instead of netted, which would have left the other currency counted as collateral (V4LE-113).
        if (owed0 >= V4_SETTLEMENT_BOUND || owed1 >= V4_SETTLEMENT_BOUND) {
            revert SettlementBoundExceeded();
        }
    }

    function _netCurrency(uint256 principal, uint128 fees, uint256 owed)
        internal pure returns (uint256 netPrincipal, uint128 netFees)
    {
        if (owed <= fees) return (principal, uint128(uint256(fees)-owed));
        uint256 principalCharge = owed - fees;
        return (principal > principalCharge ? principal-principalCharge : 0, 0);
    }

    /// @dev Values the position net of its fee obligations (fees first, then principal) in the quote
    ///      token. Each price-times-amount term is a 512-bit product (an extreme-tick price is ~2^224
    ///      in Q96), so it is divided by the quote price with full precision instead of as a checked
    ///      uint256 product, which overflowed for valid positions even though the quotient fits.
    function _netValues(
        PositionState memory state,
        uint256 amount0,
        uint256 amount1,
        uint128 fees0,
        uint128 fees1,
        uint256 owed0,
        uint256 owed1,
        uint256 sqrtQuotePriceX96
    ) internal pure returns (uint256 value, uint256 feeValue) {
        uint256 short0 = owed0 > amount0 + fees0 ? owed0 - amount0 - fees0 : 0;
        uint256 short1 = owed1 > amount1 + fees1 ? owed1 - amount1 - fees1 : 0;
        (amount0, fees0) = _netCurrency(amount0, fees0, owed0);
        (amount1, fees1) = _netCurrency(amount1, fees1, owed1);
        value = SqrtPriceQuote.value(amount0 + fees0, state.sqrtPrice0X96, sqrtQuotePriceX96, false)
            + SqrtPriceQuote.value(amount1 + fees1, state.sqrtPrice1X96, sqrtQuotePriceX96, false);
        uint256 shortfall = SqrtPriceQuote.value(short0, state.sqrtPrice0X96, sqrtQuotePriceX96, true)
            + SqrtPriceQuote.value(short1, state.sqrtPrice1X96, sqrtQuotePriceX96, true);
        value = shortfall >= value ? 0 : value - shortfall;
        feeValue = SqrtPriceQuote.value(fees0, state.sqrtPrice0X96, sqrtQuotePriceX96, false)
            + SqrtPriceQuote.value(fees1, state.sqrtPrice1X96, sqrtQuotePriceX96, false);
    }

    /// @notice Size a fee-first withdrawal, accounting for fixed liabilities consuming principal.
    /// @dev One position-state load (sequencer guard, feed / TWAP reads, quoter calls) serves both the
    ///      value the target is compared against and the sizing itself. The raw prices are returned so
    ///      the caller values the removal's actual proceeds at full precision, see `IV4Oracle` (V4LE-104).
    function getLiquidityForValue(uint256 tokenId, address quoteToken, uint256 target)
        external
        view
        returns (uint128, uint256 sqrtPrice0X96, uint256 sqrtPrice1X96, uint256 quotePrice)
    {
        PositionState memory state = _loadPositionState(tokenId);
        (uint256 a0,uint256 a1) = _getAmounts(state);
        (uint128 f0,uint128 f1) = _getFees(state);
        (uint256 owed0,uint256 owed1) = _feeObligation(state,f0,f1);
        quotePrice = _quoteTokenPrice(state, quoteToken);
        sqrtPrice0X96 = state.sqrtPrice0X96;
        sqrtPrice1X96 = state.sqrtPrice1X96;
        uint256 c0 = owed0 > f0 ? owed0-f0 : 0;
        uint256 c1 = owed1 > f1 ? owed1-f1 : 0;
        // A legacy fee collector can defer an obligation beyond the live principal.
        // Realize the full position in that case; fundable partial removals retain the floors below.
        (uint256 live0, uint256 live1) = _liveAmounts(state);
        if (live0 < c0 || live1 < c1) return (state.liquidity, sqrtPrice0X96, sqrtPrice1X96, quotePrice);
        (uint256 value,uint256 netFeeValue) = _netValues(state,a0,a1,f0,f1,owed0,owed1,quotePrice);
        if (target >= value) return (state.liquidity, sqrtPrice0X96, sqrtPrice1X96, quotePrice);
        uint256 charge = SqrtPriceQuote.value(c0,state.sqrtPrice0X96,quotePrice,true)
            + SqrtPriceQuote.value(c1,state.sqrtPrice1X96,quotePrice,true);
        uint256 principalValue = SqrtPriceQuote.value(a0,state.sqrtPrice0X96,quotePrice,false)
            + SqrtPriceQuote.value(a1,state.sqrtPrice1X96,quotePrice,false);
        uint256 needed = target + charge > netFeeValue ? target + charge - netFeeValue : 0;
        // A principal whose floored quote is zero (each leg worth less than one quote unit, e.g. a sub-Q96
        // per-unit price with a real amount) cannot be split by value; when more value is still needed the
        // sizing is all of it rather than a division by zero (V4LE-139).
        uint256 liquidity = needed == 0
            ? 0
            : principalValue == 0
                ? state.liquidity
                : Math.mulDiv(needed,state.liquidity,principalValue,Math.Rounding.Ceil);
        // Each charged currency must also be funded from what v4 pays out of it at the live price: surplus
        // of the other currency cannot settle it (live_i >= c_i > 0 here, see above).
        if (c0 != 0) liquidity = Math.max(liquidity, Math.mulDiv(c0, state.liquidity, live0, Math.Rounding.Ceil));
        if (c1 != 0) liquidity = Math.max(liquidity, Math.mulDiv(c1, state.liquidity, live1, Math.Rounding.Ceil));
        // forge-lint: disable-next-line(unsafe-typecast)
        return (uint128(Math.min(liquidity,state.liquidity)), sqrtPrice0X96, sqrtPrice1X96, quotePrice);
    }

    // token => config mapping
    mapping(address => TokenConfig) public feedConfigs;

    uint16 public maxPoolPriceDifference; // Max price difference x10000

    // Feed to check sequencer up on L2s - address(0) when not needed
    address public sequencerUptimeFeed;

    // Address which can call emergency source-mode changes without the owner.
    address public emergencyAdmin;

    /// @dev Constructor for V4Oracle deployment
    /// @notice Initializes the V4Oracle contract with core V4 components
    /// @param _positionManager The Uniswap V4 PositionManager contract instance
    /// @param _referenceToken Token used as reference for price calculations (typically WETH or USDC)
    /// @param _chainlinkReferenceToken Token used as base currency for Chainlink feeds (typically USD-linked token)
    constructor(IPositionManager _positionManager, address _referenceToken, address _chainlinkReferenceToken)
        Ownable(msg.sender)
    {
        if (_chainlinkReferenceToken == address(0)) {
            revert InvalidConfig();
        }
        poolManager = _positionManager.poolManager();
        positionManager = _positionManager;
        referenceToken = _referenceToken;
        referenceTokenDecimals = IERC20Metadata(_referenceToken).decimals();
        _requireBoundedSupply(_referenceToken);
        chainlinkReferenceToken = _chainlinkReferenceToken;
    }

    /// @notice Calculates "pool price" using configured oracle sources
    /// @dev Calculates price of a token in quote token terms using the configured source mode.
    ///      Reverts if token or quoteToken is not configured (except reference token shortcuts).
    /// @param token0 Token address to get price for (use address(0) for native ETH)
    /// @param token1 Token address to quote the price in (use address(0) for native ETH)
    /// @return priceX96 Price of token in quote token terms in X96
    function getPoolSqrtPriceX96(address token0, address token1) external view returns (uint160) {
        if (token0 == token1) {
            return SafeCast.toUint160(Q96);
        }
        _requireSequencerUp();

        (uint256 sqrtPrice0X96, uint256 referenceAnswer) = _getReferenceTokenSqrtPriceX96(token0, 0);
        (uint256 sqrtPrice1X96,) = _getReferenceTokenSqrtPriceX96(token1, referenceAnswer);
        uint256 sqrtPriceX96 = FullMath.mulDiv(sqrtPrice0X96, Q96, sqrtPrice1X96);
        // Callers use this value numerically (swap floors, oracle ticks), so a ratio outside the
        // sqrt-price domain is reported as such instead of surfacing as a SafeCast revert (above)
        // or a silent zero (below).
        if (sqrtPriceX96 < TickMath.MIN_SQRT_PRICE || sqrtPriceX96 > TickMath.MAX_SQRT_PRICE) {
            revert SqrtPriceOutOfRange();
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint160(sqrtPriceX96);
    }

    /// @notice Gets value of a V4 position in a specific token
    /// @dev Calculates position value using liquidity amount + uncollected fees at current Oracle prices
    /// @param tokenId Token ID of the position NFT to be valued
    /// @param token Token address to quote the position value in (use address(0) for native ETH)
    /// @return value Total value of complete position (liquidity + fees) at Oracle prices in the specified token
    /// @return feeValue Value of uncollected fees only at Oracle prices in the specified token
    /// @return sqrtPrice0X96 Price of token0 normalized to Q96 format in the specified token
    /// @return sqrtPrice1X96 Price of token1 normalized to Q96 format in the specified token
    function getValue(uint256 tokenId, address token)
        public
        view
        override
        returns (uint256 value, uint256 feeValue, uint256 sqrtPrice0X96, uint256 sqrtPrice1X96)
    {
        PositionState memory state = _loadPositionState(tokenId);
        (uint256 amount0, uint256 amount1) = _getAmounts(state);
        (uint128 fees0, uint128 fees1) = _getFees(state);
        (uint256 owed0, uint256 owed1) = _feeObligation(state, fees0, fees1);

        uint256 sqrtQuotePriceX96 = _quoteTokenPrice(state, token);

        (value, feeValue) = _netValues(state, amount0, amount1, fees0, fees1, owed0, owed1, sqrtQuotePriceX96);
        sqrtPrice0X96 = FullMath.mulDiv(state.sqrtPrice0X96, Q96, sqrtQuotePriceX96);
        sqrtPrice1X96 = FullMath.mulDiv(state.sqrtPrice1X96, Q96, sqrtQuotePriceX96);
    }

    function _quoteTokenPrice(PositionState memory state, address token) internal view returns (uint256 price) {
        if (state.currency0 == Currency.wrap(token)) return state.sqrtPrice0X96;
        if (state.currency1 == Currency.wrap(token)) return state.sqrtPrice1X96;
        (price,) = _getReferenceTokenSqrtPriceX96(token, state.cachedReferenceAnswer);
    }

    /// @notice Gets liquidity and uncollected fees for a V4 position by tokenId
    /// @dev Calculates current position liquidity and uncollected trading fees following Uniswap V4 methodology
    /// @param tokenId Token ID of the position NFT to analyze
    /// @return liquidity Current liquidity amount remaining in the position
    /// @return fees0 Uncollected token0 fees that have accrued since last collection
    /// @return fees1 Uncollected token1 fees that have accrued since last collection
    function getLiquidityAndFees(uint256 tokenId)
        external
        view
        override
        returns (uint128 liquidity, uint128 fees0, uint128 fees1)
    {
        PositionState memory state = _loadPositionState(tokenId);

        // Get position liquidity
        liquidity = state.liquidity;

        // Get uncollected fees
        (fees0, fees1) = _getFees(state);
    }

    /// @notice Gets comprehensive breakdown of a V4 position
    /// @dev Returns all essential position data including currencies, liquidity, token amounts, and fees
    /// @param tokenId Token ID of the position NFT to analyze
    /// @return currency0 Currency struct representing token0 of the position (use Currency.unwrap() to get address)
    /// @return currency1 Currency struct representing token1 of the position (use Currency.unwrap() to get address)
    /// @return fee Fee tier of the position in basis points (e.g., 3000 = 0.3%)
    /// @return liquidity Current liquidity amount in the position
    /// @return amount0 Current token amount of token0 based on oracle-derived price
    /// @return amount1 Current token amount of token1 based on oracle-derived price
    /// @return fees0 Uncollected token0 fees accrued by the position
    /// @return fees1 Uncollected token1 fees accrued by the position
    function getPositionBreakdown(uint256 tokenId)
        external
        view
        override
        returns (
            Currency currency0,
            Currency currency1,
            uint24 fee,
            uint128 liquidity,
            uint256 amount0,
            uint256 amount1,
            uint128 fees0,
            uint128 fees1,
            uint256 owed0,
            uint256 owed1
        )
    {
        PositionState memory state = _loadPositionState(tokenId);
        (amount0, amount1) = _getAmounts(state);
        (fees0, fees1) = _getFees(state);
        (owed0, owed1) = _feeObligation(state, fees0, fees1);
        liquidity = state.liquidity;
        // Extract basic position data
        currency0 = state.currency0;
        currency1 = state.currency1;
        fee = state.fee;
    }

    /// @notice Sets or updates the oracle configuration for a token (requires owner privileges)
    /// @dev Configures Chainlink-compatible feed and optional Uniswap v3 TWAP verification.
    ///      This controls whether the token can be used in:
    ///      - Vault loan valuation/health checks
    ///      - Oracle slippage checks in automators/rehook (when slippage != 10000)
    /// @param token Token address to configure (use address(0) for native ETH)
    /// @param feed Valid Chainlink-compatible AggregatorV3Interface contract address for price data
    /// @param maxFeedAge Maximum age of feed data in seconds before considering stale
    /// @param twapPool Uniswap v3 pool containing twapTokenAlias and referenceToken
    /// @param twapTokenAlias Token represented in twapPool, e.g. WETH for native ETH
    /// @param twapSeconds TWAP window used by modes that read TWAP
    /// @param mode Oracle source mode
    /// @param maxDifference Maximum source price difference expressed in basis points
    /// @dev Chainlink domain: feed answers below 2^128 and a combined decimal gap of at most 36 between
    ///      the token side (token decimals + feed decimals) and the reference side (reference token
    ///      decimals + reference feed decimals). A wider gap is rejected here and in `setOracleMode`;
    ///      the read re-checks it as a backstop for a reference feed reconfigured after the token.
    function setTokenConfig(
        address token,
        AggregatorV3Interface feed,
        uint32 maxFeedAge,
        IUniswapV3Pool twapPool,
        address twapTokenAlias,
        uint32 twapSeconds,
        Mode mode,
        uint16 maxDifference
    ) external onlyOwner {
        if (!_isValidMode(mode) || address(feed) == address(0)) {
            revert InvalidConfig();
        }
        _requireBoundedSupply(token);

        uint8 feedDecimals = feed.decimals();
        uint8 tokenDecimals = address(token) == address(0) ? 18 : IERC20Metadata(token).decimals();
        address effectiveTwapToken = twapTokenAlias == address(0) && token != address(0) ? token : twapTokenAlias;
        // The TWAP leg is read in the alias's raw unit and applied to the token's, so the alias must carry
        // the token's decimals; the token itself as its own alias has them by definition (V4LE-147).
        if (
            effectiveTwapToken != address(0) && effectiveTwapToken != token
                && IERC20Metadata(effectiveTwapToken).decimals() != tokenDecimals
        ) {
            revert InvalidConfig();
        }

        bool twapTokenIsToken0;
        if (_usesTWAP(mode)) {
            if (effectiveTwapToken == address(0)) {
                revert InvalidConfig();
            }
            // @custom:accepted-risk AUDIT-ACCEPTED-ORACLE-ZERO-TWAP-SPOT
            // twapSeconds == 0 is intentionally allowed and makes the reference read the pool's slot0
            // spot (v3-like), see _getReferencePoolSqrtPriceX96 and testZeroTwapWindowUsesPoolSpotLikeV3.
            // The owner opts into this per token; spot is manipulable within a block, so it must only be
            // configured for references where that is acceptable. A non-zero window is required otherwise (M-6b).
            twapTokenIsToken0 = _validateTWAPPool(twapPool, effectiveTwapToken);
        } else if (address(twapPool) != address(0)) {
            if (effectiveTwapToken == address(0)) {
                revert InvalidConfig();
            }
            twapTokenIsToken0 = _validateTWAPPool(twapPool, effectiveTwapToken);
        }

        TokenConfig memory config = TokenConfig(
            feed,
            maxFeedAge,
            feedDecimals,
            tokenDecimals,
            twapSeconds,
            twapPool,
            effectiveTwapToken,
            twapTokenIsToken0,
            mode,
            maxDifference
        );

        feedConfigs[token] = config;
        if (_usesChainlink(mode)) {
            _requireChainlinkDecimalGap(token, config);
        }
        emit TokenConfigUpdated(token, config);
        emit OracleModeUpdated(token, mode);
    }

    /// @notice Updates the oracle source mode for a token.
    /// @dev Intended for emergency mode changes without rewriting full token configuration.
    function setOracleMode(address token, Mode mode) external {
        if (msg.sender != emergencyAdmin && msg.sender != owner()) {
            revert Unauthorized();
        }
        if (!_isValidMode(mode)) {
            revert InvalidConfig();
        }
        TokenConfig storage config = feedConfigs[token];
        config.mode = mode;
        if (_usesChainlink(mode) && address(config.feed) != address(0)) {
            _requireChainlinkDecimalGap(token, config);
        }
        emit OracleModeUpdated(token, mode);
    }

    /// @notice Sets the address allowed to perform emergency mode switches.
    function setEmergencyAdmin(address admin) external onlyOwner {
        emergencyAdmin = admin;
        emit SetEmergencyAdmin(admin);
    }

    /// @notice Sets the maximum price difference parameter for validation (requires owner privileges)
    /// @dev Controls price deviation tolerance between different oracle sources
    /// @param _maxPoolPriceDifference Maximum allowable price difference expressed in basis points (e.g., 1000 = 10%)
    function setMaxPoolPriceDifference(uint16 _maxPoolPriceDifference) external onlyOwner {
        maxPoolPriceDifference = _maxPoolPriceDifference;
        emit SetMaxPoolPriceDifference(_maxPoolPriceDifference);
    }

    /// @notice Sets sequencer uptime feed for L2 validation (requires owner privileges)
    /// @dev Configures Chainlink sequencer uptime monitor for L2 networks like Arbitrum/Optimism
    /// @param feed Address of Chainlink sequencer uptime feed (use address(0) to disable for L1)
    function setSequencerUptimeFeed(address feed) external onlyOwner {
        sequencerUptimeFeed = feed;
        emit SetSequencerUptimeFeed(feed);
    }

    /// @notice Gets configured price for a token in reference token terms with caching support
    /// @dev Internal function that calculates relative price between a token and the reference token
    /// @param token Token address to get price for (use address(0) for native ETH)
    /// @param cachedReferenceAnswer Cached price of reference token to avoid redundant Chainlink calls
    /// @return priceX96 Price of token relative to reference token in Q96 format
    /// @return referenceAnswer Chainlink price of reference token used for calculation
    function _getReferenceTokenSqrtPriceX96(address token, uint256 cachedReferenceAnswer)
        internal
        view
        returns (uint256 priceX96, uint256 referenceAnswer)
    {
        if (token == referenceToken) {
            return (Q96, cachedReferenceAnswer);
        }

        TokenConfig memory feedConfig = feedConfigs[token];
        Mode mode = feedConfig.mode;

        if (mode == Mode.NOT_SET) {
            revert NotConfigured();
        }

        uint256 verifyPriceX96;
        // A single-source read (or a two-source read whose deviation check is disabled) has no independent
        // price that would expose changed feed or token metadata, so the metadata cached at configuration
        // is re-checked against the live contracts; a verified two-source read fails closed on its own
        // (a 10^k mis-scaling always exceeds any representable maxDifference) and pays nothing.
        bool unverified = !_isTwoSourceMode(mode) || feedConfig.maxDifference == type(uint16).max;
        if (_usesChainlink(mode)) {
            uint256 tokenAnswer = _getChainlinkAnswer(token, unverified);
            if (cachedReferenceAnswer == 0) {
                referenceAnswer = _getChainlinkAnswer(referenceToken, unverified);
            } else {
                referenceAnswer = cachedReferenceAnswer;
                // The cached denominator comes from the other leg's read. When that was a verified
                // two-source read it checked only the ratio of its two feeds, not the reference feed's own
                // scale (a coordinated precision migration of both feeds passes it), so an unverified read
                // re-checks the reference feed it divides by, cache or not (V4LE-112).
                if (unverified) {
                    _requireReferenceFeedDecimals();
                }
            }
            if (unverified) {
                _requireTokenDecimals(referenceToken, referenceTokenDecimals);
                _requireTokenDecimals(token, feedConfig.tokenDecimals);
            }
            uint256 referencePriceX96 =
                _chainlinkSqrtPrice(token, feedConfig, tokenAnswer, referenceAnswer);

            if (mode == Mode.TWAP_CHAINLINK_VERIFY) {
                verifyPriceX96 = referencePriceX96;
            } else {
                priceX96 = referencePriceX96;
            }
        }

        if (_usesTWAP(mode)) {
            // The TWAP leg is read in the alias's raw unit and applied to the token's: an unverified read
            // re-checks that both still carry the unit bound at configuration (V4LE-147). The token as its
            // own alias moves with itself and needs no check; in Chainlink-using modes the token was
            // checked above.
            if (unverified && feedConfig.twapTokenAlias != token) {
                if (mode == Mode.TWAP) {
                    _requireTokenDecimals(token, feedConfig.tokenDecimals);
                }
                _requireTokenDecimals(feedConfig.twapTokenAlias, feedConfig.tokenDecimals);
            }
            uint256 twapPriceX96 = _getTWAPSqrtPriceX96(feedConfig);
            if (mode == Mode.CHAINLINK_TWAP_VERIFY) {
                verifyPriceX96 = twapPriceX96;
            } else {
                priceX96 = twapPriceX96;
            }
        }

        if (_isTwoSourceMode(mode)) {
            _requireMaxDifference(priceX96, verifyPriceX96, feedConfig.maxDifference);
        }
    }

    /// @notice L2 sequencer guard, applied once per external price read (`getPoolSqrtPriceX96` and every
    ///         position read through `_loadPositionState`) and therefore to every source mode. A TWAP-only
    ///         read consults the v3 pool's observations, which are just as frozen during a sequencer outage
    ///         as a Chainlink round, so the guard is not tied to the Chainlink path.
    /// @dev No-op on chains without a configured uptime feed (L1).
    function _requireSequencerUp() internal view returns (uint256 restart) {
        if (sequencerUptimeFeed == address(0)) {
            return 0;
        }
        (
            uint80 sequencerRoundId,
            int256 sequencerAnswer,
            uint256 sequencerStartedAt,
            uint256 sequencerUpdatedAt,
            uint80 sequencerAnsweredInRound
        ) = AggregatorV3Interface(sequencerUptimeFeed).latestRoundData();

        // Answer == 0: Sequencer is up
        // Answer == 1: Sequencer is down
        if (sequencerAnswer == 1) {
            revert SequencerDown();
        }

        // Feed result must be valid
        if (
            sequencerRoundId == 0 || sequencerAnsweredInRound < sequencerRoundId || sequencerStartedAt == 0
                || sequencerUpdatedAt < sequencerStartedAt || sequencerUpdatedAt > block.timestamp || sequencerAnswer != 0
        ) {
            revert SequencerUptimeFeedInvalid();
        }

        // Make sure grace period has passed since sequencer is back up
        uint256 timeSinceUp = block.timestamp - sequencerStartedAt;
        if (timeSinceUp <= SEQUENCER_GRACE_PERIOD_TIME) {
            revert SequencerGracePeriodNotOver();
        }
        return sequencerStartedAt;
    }

    /// @notice Calculates Chainlink-compatible price with validation for given token address
    /// @dev Internal function that fetches feed price with stale check validation; the sequencer guard runs
    ///      once per read in the callers, see `_requireSequencerUp`.
    /// @param token Token address to get price for (use address(0) for native ETH)
    /// @param checkDecimals Re-read the feed's `decimals()` and reject a value that differs from the one
    ///        cached at configuration (an upgraded feed proxy would otherwise be scaled with the old exponent)
    /// @return uint256 Chainlink price normalized to Q96 format (decimal adjustment included)
    function _getChainlinkAnswer(address token, bool checkDecimals) internal view returns (uint256) {
        if (token == chainlinkReferenceToken) {
            return 1;
        }

        TokenConfig memory feedConfig = feedConfigs[token];

        // Check if token is configured
        if (address(feedConfig.feed) == address(0)) {
            revert NotConfigured();
        }

        if (checkDecimals && feedConfig.feed.decimals() != feedConfig.feedDecimals) {
            revert FeedDecimalsChanged();
        }

        // Get latest round data from Chainlink
        (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound) =
            feedConfig.feed.latestRoundData();

        // Check for stale data or invalid price
        if (
            roundId == 0 || answeredInRound < roundId || startedAt == 0 || updatedAt == 0 || updatedAt > block.timestamp
                || block.timestamp - updatedAt > feedConfig.maxFeedAge || answer <= 0
        ) {
            revert ChainlinkPriceError();
        }

        return SafeCast.toUint256(answer);
    }

    /// @dev Reference-feed counterpart of the `checkDecimals` re-read in `_getChainlinkAnswer`, for a read
    ///      that reuses a cached reference price instead of reading the feed.
    function _requireReferenceFeedDecimals() internal view {
        if (referenceToken == chainlinkReferenceToken) {
            return;
        }
        TokenConfig storage referenceConfig = feedConfigs[referenceToken];
        if (referenceConfig.feed.decimals() != referenceConfig.feedDecimals) {
            revert FeedDecimalsChanged();
        }
    }

    /// @dev Rejects a token whose live `decimals()` differs from the exponent cached for it (an upgraded
    ///      token would otherwise have its Chainlink price converted into the wrong raw unit). Native ETH
    ///      has fixed 18 decimals. For a configured token the owner re-runs `setTokenConfig`; the
    ///      reference token's decimals are immutable, so a change there needs a new oracle deployment.
    function _requireTokenDecimals(address token, uint8 cachedDecimals) internal view {
        if (token != address(0) && IERC20Metadata(token).decimals() != cachedDecimals) {
            revert TokenDecimalsChanged();
        }
    }

    /// @dev Decimal exponents of the two sides of a token's Chainlink ratio: reference token decimals plus
    ///      reference feed decimals, and token decimals plus token feed decimals (a side that is the
    ///      Chainlink reference itself has no feed). Combined gaps up to 36 fit for every uint128 answer;
    ///      wider answers are supported whenever the actual scaled operand fits uint256.
    function _chainlinkScales(address token, uint8 tokenDecimals, uint8 feedDecimals)
        internal view returns (uint256 refScale, uint256 tokenScale)
    {
        refScale = uint256(referenceTokenDecimals)
            + (referenceToken == chainlinkReferenceToken ? 0 : feedConfigs[referenceToken].feedDecimals);
        tokenScale = uint256(tokenDecimals) + (token == chainlinkReferenceToken ? 0 : feedDecimals);
    }

    /// @dev Configuration-time rejection of a decimal gap the ratio scaling cannot represent (V4LE-511).
    function _requireChainlinkDecimalGap(address token, TokenConfig memory config) internal view {
        (uint256 refScale, uint256 tokenScale) = _chainlinkScales(token, config.tokenDecimals, config.feedDecimals);
        if ((refScale > tokenScale ? refScale - tokenScale : tokenScale - refScale) > 36) revert InvalidConfig();
    }

    /// @dev Raw reference units / raw token units. Cancel decimal exponents before scaling either answer.
    function _chainlinkSqrtPrice(address token, TokenConfig memory config, uint256 num, uint256 den)
        internal view returns (uint256 sqrtPrice)
    {
        (uint256 refScale, uint256 tokenScale) = _chainlinkScales(token, config.tokenDecimals, config.feedDecimals);
        uint256 gap = refScale > tokenScale ? refScale - tokenScale : tokenScale - refScale;
        // backstop for a reference feed reconfigured after this token (see setTokenConfig)
        if (gap > 36) revert InvalidConfig();
        uint256 scale = 10 ** gap;
        if (refScale > tokenScale) {
            if (num > type(uint256).max / scale) revert SqrtPriceOutOfRange();
            num *= scale;
        } else {
            if (den > type(uint256).max / scale) revert SqrtPriceOutOfRange();
            den *= scale;
        }
        sqrtPrice = _sqrtPriceFromRatio(num, den);
        if (sqrtPrice == 0) revert SqrtPriceOutOfRange();
    }

    function _getTWAPSqrtPriceX96(TokenConfig memory feedConfig) internal view returns (uint256 poolTWAPPriceX96) {
        if (feedConfig.twapTokenAlias == referenceToken) {
            return Q96;
        }
        if (address(feedConfig.twapPool) == address(0)) {
            revert NotConfigured();
        }

        uint256 priceX96 = _getReferencePoolSqrtPriceX96(feedConfig.twapPool, feedConfig.twapSeconds);
        if (feedConfig.twapTokenIsToken0) {
            poolTWAPPriceX96 = priceX96;
        } else {
            poolTWAPPriceX96 = FullMath.mulDiv(Q96, Q96, priceX96);
        }
    }

    function _getReferencePoolSqrtPriceX96(IUniswapV3Pool pool, uint32 twapSeconds) internal view returns (uint256) {
        if (twapSeconds == 0) {
            (uint160 sqrtPriceX96,,,,,,) = pool.slot0();
            return sqrtPriceX96;
        }

        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = 0;
        secondsAgos[1] = twapSeconds;
        (int56[] memory tickCumulatives,) = pool.observe(secondsAgos);

        int56 tickCumulativeDelta = tickCumulatives[0] - tickCumulatives[1];
        int56 twapPeriod = int56(uint56(twapSeconds));
        int24 tick = int24(tickCumulativeDelta / twapPeriod);
        if (tickCumulativeDelta < 0 && tickCumulativeDelta % twapPeriod != 0) {
            tick--;
        }

        return TickMath.getSqrtPriceAtTick(tick);
    }

    function _validateTWAPPool(IUniswapV3Pool pool, address twapToken) internal view returns (bool twapTokenIsToken0) {
        if (twapToken == referenceToken) {
            return false;
        }
        if (address(pool) == address(0)) {
            revert InvalidPool();
        }

        address poolToken0 = pool.token0();
        address poolToken1 = pool.token1();
        if (!((poolToken0 == twapToken && poolToken1 == referenceToken)
                    || (poolToken0 == referenceToken && poolToken1 == twapToken))) {
            revert InvalidPool();
        }
        twapTokenIsToken0 = poolToken0 == twapToken;
    }

    function _isValidMode(Mode mode) internal pure returns (bool) {
        return mode == Mode.CHAINLINK_TWAP_VERIFY || mode == Mode.TWAP_CHAINLINK_VERIFY || mode == Mode.CHAINLINK
            || mode == Mode.TWAP;
    }

    function _usesChainlink(Mode mode) internal pure returns (bool) {
        return mode == Mode.CHAINLINK_TWAP_VERIFY || mode == Mode.TWAP_CHAINLINK_VERIFY || mode == Mode.CHAINLINK;
    }

    function _usesTWAP(Mode mode) internal pure returns (bool) {
        return mode == Mode.CHAINLINK_TWAP_VERIFY || mode == Mode.TWAP_CHAINLINK_VERIFY || mode == Mode.TWAP;
    }

    function _isTwoSourceMode(Mode mode) internal pure returns (bool) {
        return mode == Mode.CHAINLINK_TWAP_VERIFY || mode == Mode.TWAP_CHAINLINK_VERIFY;
    }

    /// @notice Validates that price difference between two sources doesn't exceed maximum threshold
    /// @dev Internal function that enforces price deviation limits for oracle validation
    /// @param priceX96 First price in Q96 format for comparison
    /// @param verifyPriceX96 Second price in Q96 format for comparison
    /// @param maxDifferenceX10000 Maximum allowable difference expressed in basis points (e.g., 1000 = 10%)
    function _requireMaxDifference(uint256 priceX96, uint256 verifyPriceX96, uint16 maxDifferenceX10000) internal pure {
        if (maxDifferenceX10000 == type(uint16).max) {
            return;
        }
        if (verifyPriceX96 == 0) {
            revert PriceDifferenceExceeded();
        }

        uint256 difference = priceX96 >= verifyPriceX96 ? priceX96 - verifyPriceX96 : verifyPriceX96 - priceX96;

        // A symmetric half-band in square-root space differs from the linear price band
        // by (bps / 20_000)^2 in relative price, e.g. one basis point at 200 bps.
        if (difference > Math.mulDiv(verifyPriceX96, maxDifferenceX10000, 20_000)) {
            revert PriceDifferenceExceeded();
        }
    }

    struct PositionState {
        uint256 tokenId;
        PoolId poolId;
        PoolKey poolKey;
        Currency currency0;
        Currency currency1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint256 feeGrowthInside0LastX128;
        uint256 feeGrowthInside1LastX128;
        uint160 sqrtPriceX96;
        int24 tick;
        uint160 sqrtPriceX96Lower;
        uint160 sqrtPriceX96Upper;
        uint256 sqrtPrice0X96;
        uint256 sqrtPrice1X96;
        uint160 derivedSqrtPriceX96;
        uint256 cachedReferenceAnswer;
    }

    /// @notice Loads complete position state and price data from V4 position manager using tokenId
    /// @dev Internal function that consolidates all position data including liquidity, ticks, currencies, and price calculations
    /// @param tokenId Token ID of the position NFT to load state for
    /// @return state Complete PositionState struct containing all position data and calculated prices
    function _loadPositionState(uint256 tokenId) internal view returns (PositionState memory state) {
        _requireSequencerUp();
        state.tokenId = tokenId;

        // Get position info from PositionManager
        (PoolKey memory poolKey, PositionInfo positionInfo) = positionManager.getPoolAndPositionInfo(tokenId);

        state.poolId = PoolIdLibrary.toId(poolKey);
        state.poolKey = poolKey;

        // Extract position data
        state.tickLower = PositionInfoLibrary.tickLower(positionInfo);
        state.tickUpper = PositionInfoLibrary.tickUpper(positionInfo);

        state.poolId = PoolIdLibrary.toId(poolKey);
        state.currency0 = poolKey.currency0;
        state.currency1 = poolKey.currency1;
        state.fee = poolKey.fee;

        // Get basic pool slot0 data (price, tick)
        (state.sqrtPriceX96, state.tick,,) = StateLibrary.getSlot0(poolManager, state.poolId);

        // Get price data from chainlink feeds
        (state.sqrtPrice0X96, state.cachedReferenceAnswer) =
            _getReferenceTokenSqrtPriceX96(Currency.unwrap(state.currency0), state.cachedReferenceAnswer);
        (state.sqrtPrice1X96,) =
            _getReferenceTokenSqrtPriceX96(Currency.unwrap(state.currency1), state.cachedReferenceAnswer);

        // Check derived pool price for manipulation attacks
        uint256 derivedSqrtPriceX96 = FullMath.mulDiv(state.sqrtPrice0X96, Q96, state.sqrtPrice1X96);

        // Current pool price
        _requireMaxDifference(state.sqrtPriceX96, derivedSqrtPriceX96, maxPoolPriceDifference);

        // Derived sqrt price, used only to split the position's liquidity into token amounts.
        // That split saturates outside the position's tick range, and no range extends past the
        // TickMath bounds, so clamping the derived price to those bounds yields exactly the
        // amounts of the unclamped value. A live pool sitting at the price boundary with an
        // honest feed ratio a fraction of a percent higher still passes the deviation check but
        // overflows uint160 (MAX_SQRT_PRICE is within 0.01% of it); an unchecked cast would then
        // revert here and block valuation, health checks and liquidation of the position.
        if (derivedSqrtPriceX96 > TickMath.MAX_SQRT_PRICE) {
            derivedSqrtPriceX96 = TickMath.MAX_SQRT_PRICE;
        } else if (derivedSqrtPriceX96 < TickMath.MIN_SQRT_PRICE) {
            derivedSqrtPriceX96 = TickMath.MIN_SQRT_PRICE;
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        state.derivedSqrtPriceX96 = uint160(derivedSqrtPriceX96);

        // Get position liquidity and previous fee growth data
        (state.liquidity, state.feeGrowthInside0LastX128, state.feeGrowthInside1LastX128) = StateLibrary.getPositionInfo(
            poolManager, state.poolId, address(positionManager), state.tickLower, state.tickUpper, bytes32(tokenId)
        );
    }

    /// @dev Scale before taking the square root. For ratios >= 2^64 retain as many
    /// fractional bits as fit in the 256-bit radicand, then restore the even shift.
    function _sqrtPriceFromRatio(uint256 numerator, uint256 denominator) internal pure returns (uint256) {
        uint256 integerPart = numerator / denominator;
        uint256 shift = integerPart < 1 << 64 ? 0 : (Math.log2(integerPart) - 62) / 2;
        return Math.sqrt(Math.mulDiv(numerator, uint256(1) << (192 - 2 * shift), denominator)) << shift;
    }

    /// @notice Calculates token amounts of a position based on oracle-derived price
    /// @dev Internal function that converts liquidity to token amounts using oracle price instead of pool price.
    ///      Not bounded at the v4 settlement limit: a configured token's supply is below it
    ///      (`_requireBoundedSupply`), so no principal amount of an accepted position can reach it, and a bound
    ///      in the valuation itself became a liquidation lockout as soon as the price drifted past it
    ///      (V4LE-61, V4LE-98, V4LE-156).
    /// @param state Complete PositionState struct containing position data and derived price
    /// @return amount0 Calculated amount of token0 based on oracle-derived sqrt price
    /// @return amount1 Calculated amount of token1 based on oracle-derived sqrt price
    function _getAmounts(PositionState memory state) internal pure returns (uint256 amount0, uint256 amount1) {
        if (state.liquidity > 0) {
            // Calculate sqrt prices for tick range using derived price from oracle
            state.sqrtPriceX96Lower = TickMath.getSqrtPriceAtTick(state.tickLower);
            state.sqrtPriceX96Upper = TickMath.getSqrtPriceAtTick(state.tickUpper);

            // Use LiquidityAmounts library to calculate amounts from liquidity
            // Similar to V4Utils._calculateLiquidity but in reverse (amounts from liquidity)
            (amount0, amount1) = LiquidityAmounts.getAmountsForLiquidity(
                state.derivedSqrtPriceX96, // Current price (from oracle)
                state.sqrtPriceX96Lower, // Lower tick price
                state.sqrtPriceX96Upper, // Upper tick price
                state.liquidity // Position liquidity
            );
        }
    }

    /// @notice Calculates uncollected fees for a V4 position using FullMath precision
    /// @dev Internal function that computes accrued trading fees following Uniswap V4 fee calculation methodology
    /// @param state PositionState
    function _getFees(PositionState memory state) internal view returns (uint128 fees0, uint128 fees1) {
        if (state.liquidity == 0) {
            return (0, 0);
        }

        // Get current fee growth inside the position range
        (uint256 feeGrowthInside0X128, uint256 feeGrowthInside1X128) =
            StateLibrary.getFeeGrowthInside(poolManager, state.poolId, state.tickLower, state.tickUpper);

        // Calculate uncollected fees following Uniswap V4 guide
        fees0 = _calculateUncollectedFees(feeGrowthInside0X128, state.feeGrowthInside0LastX128, state.liquidity);

        fees1 = _calculateUncollectedFees(feeGrowthInside1X128, state.feeGrowthInside1LastX128, state.liquidity);
    }

    /// @notice Helper function to calculate uncollected fees using FullMath precision math
    /// @dev Internal function that implements the core fee calculation formula: liquidity * (feeGrowth - feeGrowthLast) / Q128
    /// @dev The subtraction MUST be unchecked, mirroring Uniswap v4 `Position.update`. `feeGrowthInside` is a
    ///      modular (mod 2^256) accumulator: `Pool.getFeeGrowthInside` derives it from `feeGrowthGlobal` minus the
    ///      `feeGrowthOutside` snapshots of both ticks, each written with `unchecked` arithmetic, so both the live
    ///      value and the position's `feeGrowthInsideLast` snapshot can wrap and be numerically smaller than the
    ///      other while the true accrued growth (their difference mod 2^256) stays small and positive. A common
    ///      trigger is a position whose upper tick was initialized before its lower tick while the price sat
    ///      above both. With checked arithmetic that wrapped state panics, which would block `getValue` and every
    ///      vault health check and liquidation of the position. The final narrowing is bounded like Uniswap's:
    ///      `Pool.modifyLiquidity` narrows the same product with `toInt128()`, so a fee amount >= 2^127 reverts
    ///      every collection and liquidity decrease of the position (fees are settled on each of them). Such an
    ///      amount is reported with `SettlementBoundExceeded` instead of being counted as collateral; a plain
    ///      uint128 cast accepted [2^127, 2^128) although v4 can never pay it out.
    /// @param feeGrowthInsideX128 Current fee growth accumulator inside the position range (Q128 format)
    /// @param feeGrowthInsideLastX128 Last fee growth accumulator when fees were collected (Q128 format)
    /// @param liquidity Current liquidity amount in the position
    /// @return uint128 Calculated uncollected fees for this token type
    function _calculateUncollectedFees(uint256 feeGrowthInsideX128, uint256 feeGrowthInsideLastX128, uint128 liquidity)
        internal
        pure
        returns (uint128)
    {
        if (liquidity == 0) {
            return 0;
        }

        uint256 deltaFeeGrowth;
        unchecked {
            deltaFeeGrowth = feeGrowthInsideX128 - feeGrowthInsideLastX128;
        }
        if (deltaFeeGrowth == 0) {
            return 0;
        }

        uint256 fees = FullMath.mulDiv(deltaFeeGrowth, liquidity, FixedPoint128.Q128);
        if (fees >= V4_SETTLEMENT_BOUND) {
            revert SettlementBoundExceeded();
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint128(fees);
    }
}
