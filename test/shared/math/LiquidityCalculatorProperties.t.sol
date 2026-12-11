// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {RevertHookSwapActions} from "src/hook/RevertHookSwapActions.sol";
import {RevertHookState} from "src/hook/RevertHookState.sol";
import {IHookFeeController} from "src/hook/interfaces/IHookFeeController.sol";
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
        // Only slot0 and active liquidity are needed. No bitmap traversal for an empty input side.
        vm.expectCall(address(this), abi.encodePacked(this.extsload.selector), held == 0 ? uint64(0) : uint64(2));
        (uint256 input, uint256 output,, uint160 end) =
            calculator.calculateSamePool(pool, -60, 60, above ? 0 : held, above ? held : 0);
        assertEq(input, 0);
        assertEq(output, 0);
        if (held != 0) assertEq(end, price);
    }

    function testV4LE3769_GrossInputReachesPlannedPrice(bool down, uint16 fee) public {
        uint160 price = down ? Q96 + 1 : Q96 - 1;
        _pool(price, 1e26, fee);
        (uint256 input,, bool zeroForOne, uint160 end) = calculator.calculateSamePool(
            pool, down ? int24(0) : -60, down ? int24(60) : int24(0), down ? 1 ether : 0, down ? 0 : 1 ether
        );
        assertEq(zeroForOne, down);
        assertLe(input, 1 ether);
        (uint160 realized,,,) = SwapMath.computeSwapStep(price, Q96, 1e26, -int256(input), fee);
        if (down) assertLe(realized, end);
        else assertGe(realized, end);
    }

    function testV4LE5957_CapsQuoteAtHeldInput(bool samePool, bool down, uint128 quoted, uint128 held) public {
        IHookFeeController fees = IHookFeeController(address(0xf001));
        RevertHookSwapActions actions = new RevertHookSwapActions(pool.poolMgr, fees);
        vm.mockCall(address(fees), abi.encodePacked(fees.swapFeeBps.selector), abi.encode(uint16(0)));
        vm.mockCall(address(calculator), bytes(""), abi.encode(uint256(quoted), uint256(0), down, Q96));
        PoolKey memory key;
        key.tickSpacing = 60;
        (uint256 input, bool direction) = actions.planExternalRoute(
            calculator, Q96, key, -60, 60, down ? held : 0, down ? 0 : held, RevertHookState.Mode.AUTO_RANGE, samePool
        );
        assertEq(direction, down);
        assertEq(input, quoted > held ? held : quoted);
    }
}
