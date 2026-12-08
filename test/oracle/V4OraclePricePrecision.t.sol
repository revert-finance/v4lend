// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.30;
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants as V4Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {EasyPosm} from "test/utils/libraries/EasyPosm.sol";
import {BaseTest} from "test/utils/BaseTest.sol";
import {MockUniswapV3Pool} from "test/utils/MockUniswapV3Pool.sol";
import {V4Oracle, AggregatorV3Interface, IUniswapV3Pool} from "src/oracle/V4Oracle.sol";
import {SqrtPriceQuote} from "src/oracle/interfaces/IV4Oracle.sol";
import {V4OracleChainlinkNormalizationTest} from "./V4OracleChainlinkNormalization.t.sol";
import {MutableChainlinkFeed} from "test/oracle/support/OracleMocks.sol";

contract OraclePrecisionHarness is V4Oracle {
    constructor(IPositionManager manager, address reference_) V4Oracle(manager, reference_, address(0xdead)) {}
    function sqrtRatio(uint256 num, uint256 den) external pure returns (uint256) {
        return _sqrtPriceFromRatio(num, den);
    }
}

contract V4OraclePricePrecisionTest is V4OracleChainlinkNormalizationTest {
    function testV4LE511_SubQ96RawFeedPriceRetainsPrecision() public {
        // Raw price 10^-30 after normalizing the 12-decimal token unit gap.
        _configure(address(token), new MutableChainlinkFeed(1, 18));
        assertEq(oracle.getPoolSqrtPriceX96(address(token), address(referenceToken)), Q96 / 1e15);
    }

    function testV4LE509_FuzzValuesAtFinalQuotePrecision(uint64 amount, uint64 numerator, uint64 denominator) public pure {
        if (denominator == 0) return;
        uint256 n = uint256(amount) * numerator * numerator;
        uint256 d = uint256(denominator) * denominator;
        assertEq(SqrtPriceQuote.value(amount, numerator, denominator, false), n / d);
        assertEq(SqrtPriceQuote.value(amount, numerator, denominator, true), Math.ceilDiv(n, d));
    }

    function testV4LE1146_ScaleBeforeTakingSquareRoot() public {
        OraclePrecisionHarness h = new OraclePrecisionHarness(positionManager, address(referenceToken));
        assertEq(h.sqrtRatio(3, Q96), Math.sqrt(3 * Q96));
    }

    /// @dev Production domain of `SqrtPriceQuote.value`: amounts below the v4 settlement bound (2^127) and
    ///      square-root prices anywhere in [2^32, 2^224] (the TickMath domain and the reference-leg ratios
    ///      beyond it), wherever the result fits. The reference is 768-bit integer arithmetic built here,
    ///      independent of the library: floor and ceiling of amount * n^2 / d^2 to the unit.
    function testV4LE509_FuzzFullDomainQuoteMatchesExactRational(uint128 amount, uint256 numerator, uint256 denominator)
        public
        pure
    {
        amount = uint128(bound(amount, 0, (1 << 127) - 1));
        numerator = bound(numerator, 1 << 32, 1 << 224);
        denominator = bound(denominator, 1 << 32, 1 << 224);
        // keep the result below 2^254: amount * n^2 < 2^(la + 2 ln + 3) and d^2 >= 2^(2 ld)
        if (amount == 0) return;
        if (Math.log2(amount) + 2 * Math.log2(numerator) + 3 > 2 * Math.log2(denominator) + 254) return;

        (uint256 e2, uint256 e1, uint256 e0) = _mul3(amount, numerator, numerator);
        uint256 floorValue = SqrtPriceQuote.value(amount, numerator, denominator, false);
        uint256 ceilValue = SqrtPriceQuote.value(amount, numerator, denominator, true);
        (uint256 f2, uint256 f1, uint256 f0) = _mul3(floorValue, denominator, denominator);
        (uint256 c2, uint256 c1, uint256 c0) = _mul3(ceilValue, denominator, denominator);

        // floor * d^2 <= a * n^2 <= ceil * d^2, and the two differ by at most one unit
        assertTrue(_lte(f2, f1, f0, e2, e1, e0), "floor too large");
        assertTrue(_lte(e2, e1, e0, c2, c1, c0), "ceil too small");
        assertLe(ceilValue - floorValue, 1, "floor and ceil differ by more than one");
        bool exact = f2 == e2 && f1 == e1 && f0 == e0;
        assertEq(ceilValue == floorValue, exact, "ceil equals floor exactly when the division is exact");
        if (!exact) {
            // the floor is the largest integer below: floor + 1 = ceil, and ceil * d^2 > a * n^2
            assertFalse(_lte(c2, c1, c0, e2, e1, e0), "floor too small");
        }
    }

    function _mul(uint256 a, uint256 b) internal pure returns (uint256 hi, uint256 lo) {
        unchecked {
            lo = a * b;
            uint256 mm = mulmod(a, b, type(uint256).max);
            hi = mm - lo;
            if (mm < lo) hi -= 1;
        }
    }

    /// @dev a * b * c as three 256-bit limbs (most significant first); the operands keep it below 2^768.
    function _mul3(uint256 a, uint256 b, uint256 c) internal pure returns (uint256 w2, uint256 w1, uint256 w0) {
        (uint256 h, uint256 l) = _mul(a, b);
        (uint256 h2, uint256 l2) = _mul(l, c);
        (uint256 h3, uint256 l3) = _mul(h, c);
        w0 = l2;
        unchecked {
            w1 = h2 + l3;
        }
        w2 = h3 + (w1 < h2 ? 1 : 0);
    }

    function _lte(uint256 a2, uint256 a1, uint256 a0, uint256 b2, uint256 b1, uint256 b0) internal pure returns (bool) {
        if (a2 != b2) return a2 < b2;
        if (a1 != b1) return a1 < b1;
        return a0 <= b0;
    }
}

/// @dev Mintable ERC20 with chosen decimals, deployed at chosen addresses so the pool ordering is fixed.
contract PrecisionToken is MockERC20 {
    constructor(uint8 decimals_) MockERC20("Precision", "PRC", decimals_) {}
}

/// @notice Cantina V4LE-509 / V4LE-511 / V4LE-512 / V4LE-1146 end to end through `getValue`: the oracle
///         floored every price to one integer Q96 unit before composing the position and before comparing
///         sources, which at the low end of the raw-unit price domain (a cross price between 1 and 2 Q96
///         units, i.e. ~2^-96 in raw units) lost up to half the price. A narrow range between the floored
///         and the exact square-root price was composed as the wrong token and valued at nearly twice its
///         live redemption value, the pool-deviation check could not see the gap, a third-token quote in
///         (1, 2) nearly doubled the collateral, and the two-source check compared 1 with 1.
///         Fork-free: real PoolManager / PositionManager, real V4Oracle, mock tokens, feeds and v3 pools.
contract V4OraclePricePrecisionEndToEndTest is BaseTest {
    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 constant Q96 = 2 ** 96;
    uint8 constant FEED_DECIMALS = 18;
    // fixed addresses: LOW < HIGH < THIRD, so LOW is currency0 of every pool and HIGH currency1
    address constant LOW = address(uint160(0x50) << 152);
    address constant HIGH = address(uint160(0x60) << 152);
    address constant THIRD = address(uint160(0x70) << 152);
    // the auditors' low cross price: token0 (18 dec) at 25,243,549e-18 against a reference (0 dec) at 1.01
    int256 constant REFERENCE_ANSWER = 1.01e18;
    int256 constant LOW_PRICE_ANSWER = 25_243_549;

    V4Oracle oracle;
    MutableChainlinkFeed referenceFeed;

    function setUp() public {
        deployArtifactsAndLabel();
        vm.warp(30 days);
    }

    // ---------------------------------------------------------------- fixture helpers

    function _deployToken(address at, uint8 decimals_) internal returns (MockERC20 token) {
        deployCodeTo("V4OraclePricePrecision.t.sol:PrecisionToken", abi.encode(decimals_), at);
        token = MockERC20(at);
        token.mint(address(this), 1e37); // below the 2^127 settlement bound
        token.approve(address(permit2), type(uint256).max);
        permit2.approve(at, address(positionManager), type(uint160).max, type(uint48).max);
    }

    /// @dev Reference token HIGH (0 decimals, answer 1.01) and the oracle around it, zero pool tolerance.
    function _deployOracle(uint8 lowDecimals) internal {
        _deployToken(LOW, lowDecimals);
        _deployToken(HIGH, 0);
        oracle = new V4Oracle(positionManager, HIGH, address(0xdead));
        referenceFeed = new MutableChainlinkFeed(REFERENCE_ANSWER, FEED_DECIMALS);
        _configureChainlink(HIGH, referenceFeed);
    }

    function _configureChainlink(address token, MutableChainlinkFeed feed) internal {
        oracle.setTokenConfig(
            token, AggregatorV3Interface(address(feed)), 1 days, IUniswapV3Pool(address(0)), address(0), 0,
            V4Oracle.Mode.CHAINLINK, 0
        );
    }

    /// @dev Exact square-root price (Q96) of `answer / 10^FEED_DECIMALS / 10^tokenDecimals` reference raw
    ///      units per token raw unit: floor(sqrt(ratio * 2^192)) of the exact rational.
    function _exactSqrt(int256 answer, uint8 tokenDecimals) internal pure returns (uint256 num, uint256 den, uint256 sqrt) {
        num = uint256(answer) * 10 ** FEED_DECIMALS; // reference side: feed decimals, 0 token decimals
        den = uint256(REFERENCE_ANSWER) * 10 ** FEED_DECIMALS * 10 ** tokenDecimals;
        sqrt = Math.sqrt(FullMath.mulDiv(num, 2 ** 192, den));
    }

    function _initPool(uint24 fee, uint160 sqrtPriceX96) internal returns (PoolKey memory key) {
        key = PoolKey(Currency.wrap(LOW), Currency.wrap(HIGH), fee, 1, IHooks(address(0)));
        poolManager.initialize(key, sqrtPriceX96);
    }

    function _mint(PoolKey memory key, int24 tickLower, int24 tickUpper, uint128 liquidity) internal returns (uint256 id) {
        (id,) = positionManager.mint(
            key, tickLower, tickUpper, liquidity, type(uint128).max, type(uint128).max, address(this), block.timestamp,
            V4Constants.ZERO_BYTES
        );
    }

    /// @dev The attack range: between the square-root price of the floored cross price (one Q96 unit,
    ///      sqrt 2^48) and the exact one. At the exact (live) price it holds only token1; composed at the
    ///      floored price it would hold only token0.
    function _attackRange(uint256 exactSqrt) internal pure returns (int24 tickLower, int24 tickUpper) {
        tickLower = TickMath.getTickAtSqrtPrice(uint160(1 << 48)) + 1;
        tickUpper = TickMath.getTickAtSqrtPrice(uint160(exactSqrt)) - 1;
    }

    function _liveAmounts(PoolKey memory key, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        view
        returns (uint256 amount0, uint256 amount1)
    {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        return LiquidityAmounts.getAmountsForLiquidity(
            sqrtPriceX96, TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), liquidity
        );
    }

    // ---------------------------------------------------------------- V4LE-509: Chainlink cross price in (1, 2)

    /// @dev Both feeds exact, cross price 1.98 Q96 units, pool at the exact derived sqrt price, narrow range
    ///      between sqrt(1) and sqrt(1.98): the composition must be the live one (all token1) and the value
    ///      in token1 the live token1 amount. Before the fix the position was composed at sqrt(1) as all
    ///      token0 and valued at the exact ratio: 1.98x the live redemption value.
    function testV4LE509_NarrowRangeAtLowCrossPriceValuesLiveComposition() public {
        _deployOracle(18);
        _configureChainlink(LOW, new MutableChainlinkFeed(LOW_PRICE_ANSWER, FEED_DECIMALS));
        (,, uint256 exactSqrt) = _exactSqrt(LOW_PRICE_ANSWER, 18);
        assertGt(exactSqrt, 1 << 48, "cross price above one Q96 unit");
        assertLt(exactSqrt, 2 << 48, "and below four");
        assertEq(oracle.getPoolSqrtPriceX96(LOW, HIGH), uint160(exactSqrt), "derived sqrt price is the exact one");

        PoolKey memory key = _initPool(100, uint160(exactSqrt));
        (int24 tickLower, int24 tickUpper) = _attackRange(exactSqrt);
        uint128 liquidity = 1e30;
        uint256 id = _mint(key, tickLower, tickUpper, liquidity);
        (uint256 live0, uint256 live1) = _liveAmounts(key, tickLower, tickUpper, liquidity);
        assertEq(live0, 0, "scenario: all token1 at the live price");
        assertGt(live1, 1e12, "scenario: a real position");

        (uint256 value,, uint256 price0X96, uint256 price1X96) = oracle.getValue(id, HIGH);
        assertEq(price1X96, Q96, "token1 is the quote");
        assertEq(value, live1, "valued as the live composition: the token1 amount, to the unit");
        // the same exchange rate composes the position and values its amounts
        assertApproxEqAbs(
            SqrtPriceQuote.value(1e30, price0X96, Q96, false), FullMath.mulDiv(1e30, exactSqrt * exactSqrt, Q96 * Q96), 2
        );
    }

    /// @dev Zero pool tolerance: a pool one basis point off the exact derived price is rejected. Before the
    ///      fix both sides floored to the same integer and any pool between sqrt(1) and sqrt(2) passed.
    function testV4LE509_ZeroToleranceRejectsOneBpPoolOffset() public {
        _deployOracle(18);
        _configureChainlink(LOW, new MutableChainlinkFeed(LOW_PRICE_ANSWER, FEED_DECIMALS));
        (,, uint256 exactSqrt) = _exactSqrt(LOW_PRICE_ANSWER, 18);
        PoolKey memory key = _initPool(500, uint160(exactSqrt * 10_001 / 10_000));
        (int24 tickLower, int24 tickUpper) = _attackRange(exactSqrt);
        uint256 id = _mint(key, tickLower, tickUpper, 1e30);
        vm.expectRevert(abi.encodeWithSignature("PriceDifferenceExceeded()"));
        oracle.getValue(id, HIGH);
    }

    // ---------------------------------------------------------------- V4LE-512 / V4LE-1146: TWAP legs, both v3 orderings

    /// @dev The same narrow range with token0 priced from a v3 reference pool, as that pool's token0 and
    ///      as its token1 (inverted in sqrt space), with a TWAP window and with the zero-window spot read.
    ///      Before the fix the TWAP leg was floored to one Q96 unit (and the inverted leg to the inverse of
    ///      a floored integer), so the composition fell to sqrt(1).
    function testV4LE512_NarrowRangeAtLowTwapCrossPriceBothOrderingsAndWindows() public {
        _deployOracle(18);
        (,, uint256 exactSqrt) = _exactSqrt(LOW_PRICE_ANSWER, 18);
        int24 tick = TickMath.getTickAtSqrtPrice(uint160(exactSqrt));
        for (uint256 i = 0; i < 4; i++) {
            bool tokenIsV3Token0 = i % 2 == 0;
            uint32 window = i < 2 ? 600 : 0;
            MockUniswapV3Pool twapPool = tokenIsV3Token0
                ? new MockUniswapV3Pool(LOW, HIGH, tick)
                : new MockUniswapV3Pool(HIGH, LOW, -tick);
            oracle.setTokenConfig(
                LOW, AggregatorV3Interface(address(referenceFeed)), 1 days, twapPool, LOW, window, V4Oracle.Mode.TWAP, 0
            );
            // the v3 leg as the oracle must carry it: the tick's sqrt price, or its exact inverse
            uint256 derivedSqrt = tokenIsV3Token0
                ? TickMath.getSqrtPriceAtTick(tick)
                : FullMath.mulDiv(Q96, Q96, TickMath.getSqrtPriceAtTick(-tick));
            assertEq(oracle.getPoolSqrtPriceX96(LOW, HIGH), uint160(derivedSqrt), "derived sqrt from the v3 leg");

            PoolKey memory key = _initPool(uint24(100 * (i + 1)), uint160(derivedSqrt));
            (int24 tickLower, int24 tickUpper) = _attackRange(derivedSqrt);
            uint128 liquidity = 1e30;
            uint256 id = _mint(key, tickLower, tickUpper, liquidity);
            (uint256 live0, uint256 live1) = _liveAmounts(key, tickLower, tickUpper, liquidity);
            assertEq(live0, 0, "scenario: all token1 at the live price");
            (uint256 value,,,) = oracle.getValue(id, HIGH);
            assertEq(value, live1, string(abi.encodePacked("live composition, case ", vm.toString(i))));
        }
    }

    // ---------------------------------------------------------------- V4LE-511: third-token quote in (1, 2) at 200 bps

    /// @dev LP pair at identity (token0 and the reference carry the same feed), vault asset a third token
    ///      whose raw price is ~1.9999 Q96 units, CHAINLINK_TWAP_VERIFY at 200 bps with the v3 leg at the
    ///      matching tick. The value in the third token must be the exact rational quotient (to the
    ///      precision of a 2^48-scale square-root quote), and a TWAP 3% away must be rejected. Before the
    ///      fix both sources floored to 1, the check compared 1 with 1 and the value doubled.
    function testV4LE511_ThirdTokenQuoteBetweenOneAndTwoQ96Units() public {
        _deployOracle(0);
        _configureChainlink(LOW, referenceFeed); // identity: same answer and decimals as the reference
        _deployToken(THIRD, 18);
        int256 thirdAnswer = 25_493_700; // ~1.9999 Q96 units per raw unit
        (uint256 num, uint256 den, uint256 thirdSqrt) = _exactSqrt(thirdAnswer, 18);
        assertGt(thirdSqrt, uint256(1_414 << 48) / 1_000, "between sqrt(1.999) and sqrt(2)");
        assertLt(thirdSqrt, uint256(1_415 << 48) / 1_000);
        int24 thirdTick = TickMath.getTickAtSqrtPrice(uint160(thirdSqrt));
        MockUniswapV3Pool twapPool = new MockUniswapV3Pool(THIRD, HIGH, thirdTick);
        oracle.setTokenConfig(
            THIRD, AggregatorV3Interface(address(new MutableChainlinkFeed(thirdAnswer, FEED_DECIMALS))), 1 days, twapPool,
            THIRD, 600, V4Oracle.Mode.CHAINLINK_TWAP_VERIFY, 200
        );

        PoolKey memory key = _initPool(100, uint160(Q96));
        uint128 liquidity = 1e12;
        uint256 id = _mint(key, -60, 60, liquidity);
        (uint256 live0, uint256 live1) = _liveAmounts(key, -60, 60, liquidity);
        (uint256 valueInReference,,,) = oracle.getValue(id, HIGH);
        assertEq(valueInReference, live0 + live1, "identity pair: value in the reference is the amount sum");

        (uint256 value,,,) = oracle.getValue(id, THIRD);
        uint256 exact = FullMath.mulDiv(live0 + live1, den, num);
        assertApproxEqRel(value, exact, 1e18 >> 44, "third-token quote carried at full precision");
        assertLt(value, exact + exact / 1000, "not the doubled value");

        // the two-source check sees the real gap: a TWAP 3% below (still inside (1, 2) Q96 units, where the
        // audited pipeline compared 1 with 1) is rejected
        twapPool.setTick(thirdTick - 296);
        vm.expectRevert(abi.encodeWithSignature("PriceDifferenceExceeded()"));
        oracle.getValue(id, THIRD);
    }

    // ---------------------------------------------------------------- V4LE-511: sub-Q96 raw feed price

    /// @dev A 12-decimal token0 at a raw price of ~10^-30 reference units (feed answer 1 at 18 decimals):
    ///      below one Q96 unit, so the audited pipeline floored it to zero and could not value the
    ///      position at all. In range at the live price, both legs count, to the unit.
    function testV4LE511_SubQ96RawFeedPricePositionValue() public {
        _deployOracle(12);
        int256 answer = 1;
        _configureChainlink(LOW, new MutableChainlinkFeed(answer, FEED_DECIMALS));
        (uint256 num, uint256 den, uint256 exactSqrt) = _exactSqrt(answer, 12);
        assertLt(FullMath.mulDiv(num, Q96, den), 1, "raw price below one Q96 unit");
        assertGt(exactSqrt, TickMath.MIN_SQRT_PRICE, "inside the sqrt domain");
        assertEq(oracle.getPoolSqrtPriceX96(LOW, HIGH), uint160(exactSqrt));

        PoolKey memory key = _initPool(100, uint160(exactSqrt));
        int24 tick = TickMath.getTickAtSqrtPrice(uint160(exactSqrt));
        uint128 liquidity = 1e22;
        uint256 id = _mint(key, tick - 100, tick + 100, liquidity);
        (uint256 live0, uint256 live1) = _liveAmounts(key, tick - 100, tick + 100, liquidity);
        assertGt(live0, 0, "scenario: both legs");
        assertGt(live1, 0);

        (uint256 value,,,) = oracle.getValue(id, HIGH);
        uint256 exact = live1 + FullMath.mulDiv(live0, num, den);
        assertGt(FullMath.mulDiv(live0, num, den), live1 / 2, "scenario: the sub-Q96 leg carries real value");
        assertApproxEqAbs(value, exact, 2, "both legs valued at the exact rational price");
    }

    // ---------------------------------------------------------------- V4LE-511: decimal-gap domain at configuration

    /// @dev The Chainlink ratio scaling supports a combined decimal gap of at most 36. A wider gap is
    ///      rejected when the token is configured (or switched to a Chainlink mode), not at read time,
    ///      where it would have been a valuation and liquidation revert for an already configured token.
    function testV4LE511_DecimalGapBeyondDomainIsRejectedAtConfiguration() public {
        _deployOracle(18);
        // reference side 0 + 18; token side 18 + 37 = 55: gap 37
        MutableChainlinkFeed wide = new MutableChainlinkFeed(1, 37);
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        _configureChainlink(LOW, wide);
        // gap 36 is the domain edge and accepted
        _configureChainlink(LOW, new MutableChainlinkFeed(1, 36));
        // a TWAP-only configuration never scales a feed answer, so the gap does not apply to it ...
        MockUniswapV3Pool twapPool = new MockUniswapV3Pool(LOW, HIGH, -600_000);
        oracle.setTokenConfig(
            LOW, AggregatorV3Interface(address(wide)), 1 days, twapPool, LOW, 0, V4Oracle.Mode.TWAP, 0
        );
        // ... until the mode is switched to one that does
        vm.expectRevert(abi.encodeWithSignature("InvalidConfig()"));
        oracle.setOracleMode(LOW, V4Oracle.Mode.CHAINLINK_TWAP_VERIFY);
        oracle.setOracleMode(LOW, V4Oracle.Mode.TWAP);
    }
}
