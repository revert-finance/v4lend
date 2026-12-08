// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

import {EasyPosm} from "test/utils/libraries/EasyPosm.sol";
import {BaseTest} from "test/utils/BaseTest.sol";
import {LiquidityCalculator, ILiquidityCalculator} from "src/shared/math/LiquidityCalculator.sol";

/// @notice Planner regressions from the Cantina competition that need a real pool: the auditors'
///         layouts rely on initialised ticks next to the price, which the slot-backed single-segment
///         fixture of LiquidityCalculatorProperties.t.sol does not have.
contract LiquidityCalculatorCantinaFixesTest is BaseTest {
    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;

    LiquidityCalculator internal calculator;
    PoolKey internal poolKey;
    ILiquidityCalculator.V4PoolInfo internal pool;

    int24 internal constant INITIALISED_TICK = 120;

    function setUp() public {
        deployArtifactsAndLabel();
        (Currency currency0, Currency currency1) = deployCurrencyPair();
        calculator = new LiquidityCalculator();
        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(0)));
        // V4LE-470 layout: the price one sqrt-price unit past an initialised tick.
        poolManager.initialize(poolKey, TickMath.getSqrtPriceAtTick(INITIALISED_TICK) + 1);
        pool = ILiquidityCalculator.V4PoolInfo(poolManager, poolKey.toId(), poolKey.tickSpacing);
        _mint(TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 1e21);
        _mint(INITIALISED_TICK, INITIALISED_TICK + 60, 1000); // dust position initialising ticks 120 and 180
    }

    function _mint(int24 lower, int24 upper, uint128 liquidity) internal {
        positionManager.mint(
            poolKey, lower, upper, liquidity, type(uint256).max, type(uint256).max, address(this), block.timestamp,
            Constants.ZERO_BYTES
        );
    }

    /// @notice V4LE-470: a range that ends on the initialised tick the price just passed, with nothing
    ///         held on the side to sell. The audited traversal ran with a zero swap amount, the step to
    ///         the adjacent tick rounded the consumed input up to 1 + 1 wei and the unchecked
    ///         subtraction wrapped (Math_Overflow, or a plan in a token that is not held). Nothing to
    ///         sell means no swap.
    function testV4LE470_ZeroSwapSideNextToInitialisedTickPlansNothing() public view {
        (uint256 input, uint256 output,, uint160 end) =
            calculator.calculateSamePool(pool, -480, INITIALISED_TICK, 0, 1 ether);
        assertEq(input, 0, "nothing held on the swap side: no input");
        assertEq(output, 0, "nothing held on the swap side: no output");
        assertEq(end, TickMath.getSqrtPriceAtTick(INITIALISED_TICK) + 1, "price untouched");
    }

    /// @notice Same layout with a dust holding on the swap side: the rounded-up 1-wei step must not
    ///         plan more than is held.
    function testV4LE470_DustSwapSideNextToInitialisedTickStaysWithinHolding(uint8 held) public view {
        (uint256 input,,,) = calculator.calculateSamePool(pool, -480, INITIALISED_TICK, held, 1 ether);
        assertLe(input, held, "plan must not exceed the holding");
    }
}
