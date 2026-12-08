// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

library AutoLeverageLib {
    uint256 internal constant BPS_DENOMINATOR = 10_000;

    function currentRatio(uint256 currentDebt, uint256 collateralValue) internal pure returns (uint256) {
        return collateralValue > 0 ? currentDebt * BPS_DENOMINATOR / collateralValue : 0;
    }

    function isWithinThreshold(
        uint256 currentRatioBps,
        uint256 targetRatioBps,
        uint256 thresholdBps
    ) internal pure returns (bool) {
        uint256 lowerBound = targetRatioBps > thresholdBps ? targetRatioBps - thresholdBps : 0;
        return currentRatioBps > lowerBound && currentRatioBps < targetRatioBps + thresholdBps;
    }

    function borrowAmountToTarget(
        uint256 currentDebt,
        uint256 fullValue,
        uint256 collateralValue,
        uint256 targetRatioBps
    ) internal pure returns (uint256 borrowAmount) {
        uint256 targetCollateral = collateralValue * targetRatioBps;
        uint256 currentDebtBps = currentDebt * BPS_DENOMINATOR;
        if (fullValue == 0 || currentDebtBps >= targetCollateral) {
            return 0;
        }

        // Borrowed value increases full position value 1:1, but borrowing
        // capacity only increases by the position's effective collateral
        // factor (collateralValue / fullValue). Solve
        //   (D + B) / (C + B*C/F) = target
        // rather than assuming the collateral factor is always 100%.
        uint256 denominator = BPS_DENOMINATOR * fullValue - targetCollateral;
        if (denominator == 0) {
            return 0;
        }

        borrowAmount = Math.mulDiv(targetCollateral - currentDebtBps, fullValue, denominator);
    }

    /// @notice Post-condition for one hook-driven leverage adjustment.
    /// @dev Deleverage is a risk improvement whenever it lowers the debt ratio, even if execution
    ///      lands below target. Leverage-up must raise the ratio and must not cross the target by
    ///      more than `overshootToleranceBps`: overshoot means more leverage than the user asked
    ///      for, and since hook-managed swaps have no default price floor a bad fill is not bounded
    ///      to rounding dust. The tolerance keeps 1-wei landings above target from reverting.
    ///      The hook performs its own swaps through protocol-managed routes, so a deleverage that
    ///      only partially reaches target cannot have diverted proceeds. Operator-driven execution
    ///      with operator-supplied swap routing must use `landsWithinTolerance` instead.
    ///      A fully repaid loan is a valid terminal state even when no collateral is left (a
    ///      deleverage sized above the remaining principal removes everything and repays it all),
    ///      so `debtAfter == 0` is judged as a zero ratio instead of being rejected (V4LE-149).
    function improvesTowardTarget(
        uint256 debtBefore,
        uint256 collateralBefore,
        uint256 debtAfter,
        uint256 collateralAfter,
        uint256 targetRatioBps,
        uint256 overshootToleranceBps
    ) internal pure returns (bool) {
        if (!_hasDefinedRatios(collateralBefore, debtAfter, collateralAfter)) return false;
        uint256 ratioBefore = currentRatio(debtBefore, collateralBefore);
        uint256 ratioAfter = currentRatio(debtAfter, collateralAfter);

        if (ratioBefore > targetRatioBps) {
            return ratioAfter < ratioBefore;
        }
        return ratioAfter > ratioBefore && ratioAfter <= targetRatioBps + overshootToleranceBps;
    }

    /// @notice Strict post-condition for one operator-driven leverage adjustment.
    /// @dev The ratio must move toward the target and land at or below `targetRatioBps + toleranceBps`
    ///      in both directions. For deleverage this binds settlement to the plan: liquidity removal is
    ///      sized to reach the target, so any execution that lands above the band either did not swap
    ///      the removed tokens or did not deliver the swap output to the automator, and is rejected
    ///      rather than accepted as "some" improvement. Landing below target is allowed: removal is
    ///      sized on-chain, so a lower landing only reflects favorable fills. As above, a landing with
    ///      no debt left is a zero ratio whether or not collateral remains (V4LE-149).
    function landsWithinTolerance(
        uint256 debtBefore,
        uint256 collateralBefore,
        uint256 debtAfter,
        uint256 collateralAfter,
        uint256 targetRatioBps,
        uint256 toleranceBps
    ) internal pure returns (bool) {
        if (!_hasDefinedRatios(collateralBefore, debtAfter, collateralAfter)) return false;
        uint256 ratioBefore = currentRatio(debtBefore, collateralBefore);
        uint256 ratioAfter = currentRatio(debtAfter, collateralAfter);

        bool movedTowardTarget = ratioBefore > targetRatioBps ? ratioAfter < ratioBefore : ratioAfter > ratioBefore;
        return movedTowardTarget && ratioAfter <= targetRatioBps + toleranceBps;
    }

    /// @dev Both post-conditions need a defined starting ratio (collateral before) and a defined landing:
    ///      remaining debt against zero collateral is undefined and rejected; zero debt is ratio zero.
    function _hasDefinedRatios(uint256 collateralBefore, uint256 debtAfter, uint256 collateralAfter)
        private
        pure
        returns (bool)
    {
        return collateralBefore != 0 && (collateralAfter != 0 || debtAfter == 0);
    }

    function repayAmountToTarget(
        uint256 currentDebt,
        uint256 fullValue,
        uint256 collateralValue,
        uint256 targetRatioBps
    ) internal pure returns (uint256 repayAmount) {
        return removalToTarget(currentDebt, fullValue, collateralValue, targetRatioBps, 0);
    }

    /// @dev Solve D - R*(1-cost) = target*(C - R*C/F) for gross collateral removal R.
    function removalToTarget(
        uint256 currentDebt, uint256 fullValue, uint256 collateralValue, uint256 targetRatioBps, uint256 costBps
    ) internal pure returns (uint256) {
        uint256 debtBps = currentDebt * BPS_DENOMINATOR;
        uint256 targetCollateral = collateralValue * targetRatioBps;
        if (fullValue == 0 || debtBps <= targetCollateral) return 0;
        uint256 grossProceeds = fullValue * (BPS_DENOMINATOR - costBps);
        if (debtBps >= grossProceeds) return fullValue;
        return Math.mulDiv(debtBps - targetCollateral, fullValue, grossProceeds - targetCollateral);
    }

    function liquidityToRemove(
        uint128 currentLiquidity,
        uint256 removeValue,
        uint256 totalValue
    ) internal pure returns (uint128 liquidity) {
        if (currentLiquidity == 0 || removeValue == 0 || totalValue == 0) {
            return 0;
        }

        // forge-lint: disable-next-line(unsafe-typecast)
        if (removeValue >= totalValue) return currentLiquidity;
        liquidity = uint128(Math.mulDiv(currentLiquidity, removeValue, totalValue));
    }
}
