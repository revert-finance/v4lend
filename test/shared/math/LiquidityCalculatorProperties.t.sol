// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {LiquidityCalculator, ILiquidityCalculator} from "src/shared/math/LiquidityCalculator.sol";

/// Single constant-liquidity segment backed by the same slot encoding as the PoolManager.
contract LiquidityCalculatorPropertiesTest is Test {
    LiquidityCalculator internal calculator = new LiquidityCalculator();
    ILiquidityCalculator.V4PoolInfo internal pool;
    mapping(bytes32 => bytes32) internal slots;
    uint160 internal constant Q96 = 1 << 96;

    function setUp() public {
        pool = ILiquidityCalculator.V4PoolInfo(IPoolManager(address(this)), PoolId.wrap(bytes32(0)), 60);
    }

    function extsload(bytes32 slot) external view returns (bytes32) {
        return slots[slot];
    }

    function _pool(uint160 price, uint128 liquidity, uint24 fee) internal {
        bytes32 base = keccak256(abi.encode(pool.poolIdentifier, StateLibrary.POOLS_SLOT));
        int24 tick = TickMath.getTickAtSqrtPrice(price);
        slots[base] = bytes32(uint256(price) | uint256(uint24(tick)) << 160 | uint256(fee) << 208);
        slots[bytes32(uint256(base) + StateLibrary.LIQUIDITY_OFFSET)] = bytes32(uint256(liquidity));
    }

    function testV4LE470_ZeroInputBeforeTraversal(bool above, uint128 held) public {
        uint160 price = above ? TickMath.getSqrtPriceAtTick(60) + 1 : TickMath.getSqrtPriceAtTick(-60) - 1;
        _pool(price, 1e18, 3000);
        (uint256 input, uint256 output,, uint160 end) =
            calculator.calculateSamePool(pool, -60, 60, above ? 0 : held, above ? held : 0);
        assertEq(input, 0);
        assertEq(output, 0);
        if (held != 0) assertEq(end, price);
    }

    function testV4LE1181_RoutedPlanBuysTheMissingSide(uint16 offset) public {
        uint160 positionPrice = Q96 + uint160(offset) + 1;
        _pool(Q96, 1e22, 3000);
        (uint256 input, uint256 output,) = calculator.calculateSimple(positionPrice, pool, 0, 120, 1 ether, 0, 0);
        assertGt(output, 0);
        assertLt(input, 1 ether);
        (input, output,) = calculator.calculateSimple(positionPrice, Q96, 1e22, 0, 120, 1 ether, 0, 3000, 0);
        assertGt(output, 0);
        assertLt(input, 1 ether);
    }

    function testV4LE1424_SamePoolFeePlanBuysOutputNearRangeBoundary(uint32 offset) public {
        uint160 price = Q96 + uint160(offset) + 1;
        _pool(price, 1e34, 3000);
        (uint256 input, uint256 output, bool down, uint160 end) =
            calculator.calculateSamePool(pool, 0, 120, 1 ether, 0, 100);
        assertTrue(down);
        assertGt(input, 0);
        assertGt(output, 0);
        assertLe(end, price);
    }

    function testV4LE3769_GrossInputReachesThePlannedPrice(uint16 fee) public {
        uint160 price = Q96 - 1;
        _pool(price, 1e26, uint24(fee));
        (uint256 input,, bool down, uint160 end) = calculator.calculateSamePool(pool, -60, 0, 0, 1 ether);
        assertFalse(down);
        assertLe(input, 1 ether);
        (uint160 realized,,,) = SwapMath.computeSwapStep(price, Q96, 1e26, -int256(input), uint24(fee));
        assertGe(realized, end);
    }

    function testV4LE5957_PlansRespectHeldAmountsAtBothBounds(bool upper, uint128 held) public {
        uint160 price = TickMath.getSqrtPriceAtTick(upper ? int24(60) : int24(-60));
        _pool(price, 1e22, 3000);
        uint256 a0 = upper ? 0 : held;
        uint256 a1 = upper ? held : 0;
        (uint256 input,,,) = calculator.calculateSamePool(pool, -60, 60, a0, a1);
        assertEq(input, 0);
        (input,,,) = calculator.calculateSamePool(pool, -60, 60, a0, a1, 500);
        assertEq(input, 0);
        (input,,) = calculator.calculateSimple(price, pool, -60, 60, a0, a1, 500);
        assertEq(input, 0);
    }

    function testV4LE6299_DustSegmentPlansWithinHoldings(uint64 extra) public {
        _pool(Q96, 1, 3000);
        uint256 holding = uint256(type(uint64).max) + 1 + extra;
        (uint256 input,, bool down, uint160 end) = calculator.calculateSamePool(pool, 60, 120, 0, holding);
        assertFalse(down);
        assertLe(input, holding);
        assertLe(end, TickMath.getSqrtPriceAtTick(120));
    }

    function testV4LE6521_AnalyticPlannerHasAFixedReadBudget() public {
        pool.tickSpacing = 1;
        _pool(Q96, 0, 3000);
        uint256 beforeGas = gasleft();
        (uint256 input, uint256 output,, uint160 end) = calculator.calculateSamePool(pool, 800000, 800100, 0, 1 ether);
        assertLt(beforeGas - gasleft(), 1100000);
        assertEq(end, Q96);
        assertEq(input, 0);
        assertEq(output, 0);
    }

    function testV4LE875_EmptySegmentStopsAtTheRange() public {
        pool.tickSpacing = 1;
        _pool(Q96, 0, 3000);
        uint256 beforeGas = gasleft();
        (uint256 input, uint256 output,,) = calculator.calculateSamePool(pool, -10, 10, 0, 1 ether, 500);
        assertLt(beforeGas - gasleft(), 260000);
        assertEq(input, 0);
        assertEq(output, 0);
    }

    function testV4LE6441_SamePoolAndRouteObserveExecutionStop(bool down) public {
        _pool(Q96, 1e16, 3000);
        uint160 limit = TickMath.getSqrtPriceAtTick(down ? int24(-1) : int24(1));
        uint256 a0 = down ? 1 ether : 0;
        uint256 a1 = down ? 0 : 1 ether;
        (uint256 input, uint256 output,, uint160 end) = calculator.calculateSamePool(pool, -600, 600, a0, a1, 0, limit);
        assertEq(end, limit);
        (uint160 realized, uint256 paid, uint256 received, uint256 fee) =
            SwapMath.computeSwapStep(Q96, limit, 1e16, -int256(input), 3000);
        assertEq(realized, limit);
        assertEq(paid + fee, input);
        assertEq(received, output);
        (uint256 routeInput, uint256 routeOut,) = calculator.calculateSimple(Q96, pool, -600, 600, a0, a1, 0, limit);
        assertEq(routeInput, input);
        assertEq(routeOut, output);
    }
    function testV4LE1424_OverloadsAgreeAndSurplusRaisesInput(uint64 surplus) public {
        uint256 held = bound(surplus, 1e8, 1e18);
        _pool(Q96, 1e28, 3000);
        (uint256 analytic,,,) = calculator.calculateSamePool(pool, -600, 600, held, 0);
        (uint256 quoted,,,) = calculator.calculateSamePool(pool, -600, 600, held, 0, 0);
        (uint256 stopped,,,) = calculator.calculateSamePool(pool, -600, 600, held, 0, 0, 0);
        assertEq(quoted, stopped);
        assertApproxEqRel(analytic, quoted, 1e13);
        (uint256 larger,,,) = calculator.calculateSamePool(pool, -600, 600, held * 2, 0, 0);
        assertGe(larger, quoted);
    }

}
