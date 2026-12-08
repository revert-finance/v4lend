// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

import {EasyPosm} from "test/utils/libraries/EasyPosm.sol";
import {HookLeaseControllerTest} from "test/hook/HookLeaseController.t.sol";

/// @notice Outcome-level regression tests for the controller findings of the Cantina review
///         (WS-H), on top of the lease harness. The pace-bound test in HookLeaseController.t.sol
///         pins the internal invariant; this file ports the auditors' PoC timeline inverted, so the
///         LP-to-LP redistribution itself is what is asserted against.
contract CantinaFixesAutomatorsTest is HookLeaseControllerTest {
    using EasyPosm for IPositionManager;

    uint256 constant ATTACKER_LIQ = 1e18;
    uint256 constant HONEST_LIQ = 10e18;
    uint256 constant PHASE1_DRIPS = 59; // ~one horizon of 61s throttle hops
    uint256 constant PHASE2_DRIPS = 118; // ~two horizons
    /// @dev The attacker's entry commitment at price 1 (1 wei/s for MIN_RENT_SECONDS): the only value
    ///      its lease ever parks, 90% of it net of the protocol fee.
    uint256 constant ATTACKER_COMMITMENT = MIN_RENT_SECONDS;

    address attacker;
    address honestLP;

    function _fund(address who) internal {
        deal(Currency.unwrap(currency0), who, 1_000e18);
        deal(Currency.unwrap(currency1), who, 1_000e18);
        vm.startPrank(who);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token0), address(positionManager), type(uint160).max, type(uint48).max);
        permit2.approve(address(token1), address(positionManager), type(uint160).max, type(uint48).max);
        token1.approve(address(leaseController), type(uint256).max);
        vm.stopPrank();
    }

    function _lpMint(address who, uint256 liq) internal returns (uint256 tokenId) {
        vm.startPrank(who);
        (tokenId,) = positionManager.mint(
            leasePoolKey,
            TickMath.minUsableTick(60),
            TickMath.maxUsableTick(60),
            liq,
            type(uint256).max,
            type(uint256).max,
            who,
            block.timestamp,
            Constants.ZERO_BYTES
        );
        vm.stopPrank();
    }

    function _lpBurn(address who, uint256 tokenId) internal {
        uint256 liq = positionManager.getPositionLiquidity(tokenId);
        vm.startPrank(who);
        positionManager.decreaseLiquidity(tokenId, liq, 0, 0, who, block.timestamp, Constants.ZERO_BYTES);
        vm.stopPrank();
    }

    function _pending() internal view returns (uint256 p) {
        (,,,,,, p) = leaseController.getPoolLeaseState(leasePoolId);
    }

    /// @dev The auditors' timeline. Lessee A rents at 1e18 while no LP is in range, so five horizons
    ///      of rent park in the pending bucket. With `attack`, a second lessee then enters at the
    ///      minimum price, raises its (refundable) price tenfold and exits in the same block, which
    ///      used to set the bucket's release pace to one horizon of rent at the raised price. An
    ///      attacker-controlled LP is then the sole in-range LP for about one horizon, followed by an
    ///      honest LP for two. Returns both takes (bucket releases while each was the only LP) and
    ///      both parties' final token1 balances.
    function _run(bool attack)
        internal
        returns (uint256 attTake, uint256 honTake, uint256 attBal1, uint256 honBal1)
    {
        attacker = makeAddr("attacker");
        honestLP = makeAddr("honestLP");
        _fund(attacker);
        _fund(honestLP);

        _startLease(lesseeA, address(lesseeSwapper), 1e18, 0.8e18);
        _removeAllFullRangeLiquidity();
        // via-ir treats block.timestamp as loop-invariant, so drive time from a local accumulator
        uint256 t = block.timestamp + 5 * DRIP_HORIZON;
        vm.warp(t);
        leaseController.drip(leasePoolKey);
        vm.prank(lesseeA);
        leaseController.exitLease(leasePoolKey);

        if (attack) {
            vm.startPrank(attacker);
            leaseController.startLease(leasePoolKey, address(lesseeSwapper), 1, MIN_RENT_SECONDS);
            leaseController.setPrice(leasePoolKey, 10e18);
            leaseController.exitLease(leasePoolKey);
            vm.stopPrank();
        }

        // phase 1: the attacker is the only in-range LP for ~one horizon
        uint256 hold = MIN_DRIP + 1;
        uint256 attId = _lpMint(attacker, ATTACKER_LIQ);
        uint256 p0 = _pending();
        for (uint256 i = 0; i < PHASE1_DRIPS; i++) {
            t += hold;
            vm.warp(t);
            leaseController.drip(leasePoolKey);
        }
        attTake = p0 - _pending();
        _lpBurn(attacker, attId);
        attBal1 = token1.balanceOf(attacker);

        // phase 2: the honest long-term LP arrives and stays for two horizons
        uint256 honId = _lpMint(honestLP, HONEST_LIQ);
        uint256 p1 = _pending();
        for (uint256 i = 0; i < PHASE2_DRIPS; i++) {
            t += hold;
            vm.warp(t);
            leaseController.drip(leasePoolKey);
        }
        honTake = p1 - _pending();
        _lpBurn(honestLP, honId);
        honBal1 = token1.balanceOf(honestLP);
    }

    /// @notice V4LE-10: an exit at a raised price no longer re-paces the whole bucket. The attacker's
    ///         contribution (one minimum commitment at the entry price) can raise the pace by at most
    ///         its own size, so the LP in range right after the exit takes what the rent rate allows
    ///         and the honest LP who arrives later keeps its share of the parked rent.
    function testV4LE10_ExitAtRaisedPriceDoesNotRedistributeParkedRent() public {
        uint256 snap = vm.snapshotState();
        (uint256 cAtt, uint256 cHon, uint256 cAttBal, uint256 cHonBal) = _run(false);
        vm.revertToState(snap);
        (uint256 aAtt, uint256 aHon, uint256 aAttBal, uint256 aHonBal) = _run(true);

        uint256 rpsA = _ceilRentPerSecond(1e18);
        // the documented bound: rent rate over the holding interval, rounded up once per drip
        uint256 entitlement = rpsA * PHASE1_DRIPS * (MIN_DRIP + 1) + PHASE1_DRIPS;
        assertLe(cAtt, entitlement, "control: phase-1 LP is bounded by the rent rate over its hold");
        assertGt(cHon, 0, "control: the honest LP receives parked rent");

        // the PoC outcome, inverted: the phase-1 LP take is bounded by the rent rate over its hold
        // (plus the attacker's own contribution), and the later honest LP is not shorted
        assertLe(aAtt, entitlement + ATTACKER_COMMITMENT, "attacker LP cannot take more than the rent rate over its hold");
        assertLe(aAtt, cAtt + ATTACKER_COMMITMENT, "attacker LP takes no more than in the control");
        assertGe(aHon + ATTACKER_COMMITMENT, cHon, "honest long-term LP keeps its share of the parked rent");
        // real token balances: the attack run already includes the attacker's nonrefundable lease cost
        assertLe(aAttBal, cAttBal, "the raise-and-exit does not pay for itself");
        assertGe(aHonBal + ATTACKER_COMMITMENT, cHonBal, "honest LP is not made poorer");
        // and the pace the bucket accrued at was raised by at most the attacker's own contribution
        assertLe(
            leaseController.getPendingReleasePerHorizon(leasePoolId),
            rpsA * DRIP_HORIZON + ATTACKER_COMMITMENT,
            "release pace stays at the rate the bucket accrued at"
        );
    }
}
