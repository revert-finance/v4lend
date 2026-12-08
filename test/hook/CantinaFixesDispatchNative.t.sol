// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

import {RevertHook} from "src/RevertHook.sol";
import {RevertHookState} from "src/hook/RevertHookState.sol";
import {PositionModeFlags} from "src/hook/lib/PositionModeFlags.sol";
import {RevertHookNativeAutoLendTest} from "test/hook/RevertHookNativeAutoLend.t.sol";

/// @dev A position owner whose `receive()` is hostile: either it burns every gas unit it is
///      handed (V4LE-250) or it leaves a 1-wei PoolManager credit open from inside the swapper's
///      unlock (V4LE-2808). Neither may ever run: exit proceeds are paid in WETH.
contract TrapOwner {
    enum Trap {
        BURN,
        CREDIT
    }

    Trap internal immutable trap;
    IPoolManager internal immutable poolManager;
    uint256 public callbacks;

    constructor(Trap _trap, IPoolManager _poolManager) {
        trap = _trap;
        poolManager = _poolManager;
    }

    receive() external payable {
        ++callbacks;
        if (trap == Trap.BURN) {
            assembly {
                invalid()
            }
        }
        poolManager.sync(CurrencyLibrary.ADDRESS_ZERO);
        poolManager.settle{value: 1}();
    }

    function configure(RevertHook hook, IPositionManager positionManager, uint256 tokenId, RevertHookState.PositionConfig memory config)
        external
    {
        IERC721(address(positionManager)).setApprovalForAll(address(hook), true);
        hook.setPositionConfig(tokenId, config);
    }
}

/// @notice Native-pool regression tests for the walk items of the Cantina remediation review.
///         Fixture: test/hook/RevertHookNativeAutoLend.t.sol (ETH/token1 pool at spacing 60;
///         `tokenId` is a two-tick position around the start price that setUp configures for
///         AUTO_LEND, disabled here so only the trap positions are armed).
contract CantinaFixesDispatchNativeTest is RevertHookNativeAutoLendTest {
    uint128 internal constant TRAP_LIQUIDITY = 5e18;

    function _exitConfig(int24 lower) internal pure returns (RevertHookState.PositionConfig memory) {
        return RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_EXIT,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: lower,
            autoExitTickUpper: type(int24).max,
            // pay both legs out, so the native leg reaches the owner
            autoExitSwapOnLowerTrigger: false,
            autoExitSwapOnUpperTrigger: false,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: 0,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: 0
        });
    }

    function _disableFixtureAutomation() internal {
        RevertHookState.PositionConfig memory none = _exitConfig(type(int24).min);
        none.modeFlags = PositionModeFlags.MODE_NONE;
        hook.setPositionConfig(tokenId, none);
    }

    /// @dev Mints a two-tick position, hands it to a trap owner and arms its exit one bucket below.
    function _trapPosition(TrapOwner owner) internal returns (uint256 id) {
        id = _mintPositionEth(poolKey, positionTickLower, positionTickUpper, TRAP_LIQUIDITY);
        IERC721(address(positionManager)).transferFrom(address(this), address(owner), id);
        owner.configure(hook, positionManager, id, _exitConfig(positionTickLower - poolKey.tickSpacing));
    }

    function _crossingSwap(uint128 amountIn) internal returns (bool ok) {
        vm.roll(vm.getBlockNumber() + 1);
        (ok,) = address(swapRouter).call{value: amountIn, gas: 30_000_000}(
            abi.encodeWithSignature(
                "swapExactTokensForTokens(uint256,uint256,bool,(address,address,uint24,int24,address),bytes,address,uint256)",
                amountIn,
                0,
                true,
                poolKey,
                bytes(""),
                address(this),
                block.timestamp
            )
        );
    }

    /// @dev V4LE-250: three gas-burning owners at one bucket. The crossing swap lands under the
    ///      per-action budget, all three exits run, no ETH ever reaches a `receive()` (the native
    ///      leg is paid as WETH) and a stop-loss beyond the trap tick still fires. On f6d0fb4 the
    ///      native payout forwarded all gas to each owner and the swap ran out of gas.
    function testV4LE250_GasBurningOwnersCannotBlockTheCrossingSwap() public {
        _disableFixtureAutomation();
        TrapOwner[3] memory owners;
        uint256[3] memory traps;
        for (uint256 i; i < 3; ++i) {
            owners[i] = new TrapOwner(TrapOwner.Trap.BURN, poolManager);
            traps[i] = _trapPosition(owners[i]);
        }
        uint256 honest = _mintPositionEth(poolKey, positionTickLower, positionTickUpper, TRAP_LIQUIDITY);
        hook.setPositionConfig(honest, _exitConfig(positionTickLower - 2 * poolKey.tickSpacing));

        assertTrue(_crossingSwap(2e18), "the crossing swap lands");

        for (uint256 i; i < 3; ++i) {
            assertEq(positionManager.getPositionLiquidity(traps[i]), 0, "trap exit executed");
            assertEq(owners[i].callbacks(), 0, "no ETH callback ran");
            assertEq(address(owners[i]).balance, 0, "no ETH paid");
            assertGt(weth.balanceOf(address(owners[i])), 0, "proceeds paid as WETH");
        }
        assertEq(positionManager.getPositionLiquidity(honest), 0, "the stop-loss beyond the traps fired");
        assertEq(address(hook).balance, 0, "hook holds no ETH");
    }

    /// @dev V4LE-2808: an owner whose `receive()` settles 1 wei it never takes back, leaving a
    ///      PoolManager credit that fails the swapper's unlock with CurrencyNotSettled and re-arms
    ///      the trap. The walk must complete with the PoolManager settled, the trap's ETH untouched
    ///      and the stop-loss behind it fired.
    function testV4LE2808_CreditTrapOwnerCannotPinThePool() public {
        _disableFixtureAutomation();
        TrapOwner owner = new TrapOwner(TrapOwner.Trap.CREDIT, poolManager);
        vm.deal(address(owner), 1 ether);
        uint256 trap = _trapPosition(owner);
        uint256 honest = _mintPositionEth(poolKey, positionTickLower, positionTickUpper, TRAP_LIQUIDITY);
        hook.setPositionConfig(honest, _exitConfig(positionTickLower - 2 * poolKey.tickSpacing));

        assertTrue(_crossingSwap(2e18), "the crossing swap lands");

        assertEq(TransientStateLibrary.getNonzeroDeltaCount(poolManager), 0, "PoolManager settled");
        assertEq(positionManager.getPositionLiquidity(trap), 0, "trap exit executed");
        assertEq(owner.callbacks(), 0, "the credit callback never ran");
        assertEq(address(owner).balance, 1 ether, "trap ETH untouched");
        assertGt(weth.balanceOf(address(owner)), 0, "proceeds paid as WETH");
        assertEq(positionManager.getPositionLiquidity(honest), 0, "the stop-loss behind the trap fired");
    }
}
