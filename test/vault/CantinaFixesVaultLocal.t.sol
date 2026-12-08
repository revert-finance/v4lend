// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {Constants as V4Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {EasyPosm} from "test/utils/libraries/EasyPosm.sol";
import {MockV4Oracle} from "test/utils/MockV4Oracle.sol";
import {IVault} from "src/vault/interfaces/IVault.sol";
import {Swapper} from "src/shared/swap/Swapper.sol";
import {
    FlashloanLiquidator, IUniswapV3Pool, IUniswapV3FlashCallback
} from "src/vault/liquidation/FlashloanLiquidator.sol";
import {V4VaultLocalBase} from "test/vault/support/V4VaultLocalBase.sol";

// ====================================================================================================
// V4LE-270 sibling: the reserve write-down resizes the day's debt quota too
// ====================================================================================================

/// @notice Reviewer finding (V4LE-270 sibling): `_handleReserveLiquidation` shrinks the settled supply
///         (lender write-down) and capped only the lend quota, leaving the debt quota sized on claims that
///         were just written off. The same cap applies to `dailyDebtIncreaseLimitLeft`.
contract CantinaV4LE270ReserveWriteDownTest is V4VaultLocalBase {
    uint256 internal constant Q96 = 2 ** 96;

    function testV4LE270_ReserveWriteDownCapsRemainingDailyDebtQuota() public {
        _deposit(lender, 2000e18);
        oracle.setMockPositionValue(2000e18);
        uint256 y = _createLoan(10e18);
        _borrow(y, 400e18);
        // settle the deposit, then size the daily quotas on the supply: 10% of 2000 = 200
        vm.warp(block.timestamp + 1 days);
        vault.setLimits(0, 1e30, 1e30, 1, 1);
        assertApproxEqRel(vault.dailyDebtIncreaseLimitLeft(), 200e18, 1e12, "quota sized on the pre-write-down supply");

        // reserve branch with zero true reserves: lenders absorb 390 of the 400 debt
        oracle.setMockPositionValue(50e18);
        (uint256 debt,,, uint256 cost,) = vault.loanInfo(y);
        assertApproxEqRel(cost, 10e18, 1e12, "reserve branch: value minus the maximum penalty");
        _liquidateAs(liquidator, y, liquidator);
        assertLt(vault.lastLendExchangeRateX96(), Q96, "write-down happened");

        (, uint256 lent,,,,) = vault.vaultInfo();
        assertApproxEqRel(lent, 1610e18, 1e12);
        // the quota is capped at a fresh day's allowance on the surviving supply, plus the repaid debt
        uint256 allowance = lent * vault.MAX_DAILY_DEBT_INCREASE_X32() / Q32;
        assertApproxEqAbs(vault.dailyDebtIncreaseLimitLeft(), allowance + debt, 2, "debt quota resized");
        assertLt(vault.dailyDebtIncreaseLimitLeft(), 200e18 + debt, "not the stale quota");
    }
}
