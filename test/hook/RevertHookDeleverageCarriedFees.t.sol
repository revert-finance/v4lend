// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {NativeWrapper} from "@uniswap/v4-periphery/src/base/NativeWrapper.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {AutoLeverageLib} from "src/shared/planning/AutoLeverageLib.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {Vm} from "forge-std/Vm.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";

import {EasyPosm} from "test/utils/libraries/EasyPosm.sol";
import {RevertHookTest} from "test/hook/RevertHook.t.sol";
import {RevertHookState} from "src/hook/RevertHookState.sol";
import {PositionModeFlags} from "src/hook/lib/PositionModeFlags.sol";
import {V4Vault} from "src/vault/V4Vault.sol";
import {InterestRateModel} from "src/vault/InterestRateModel.sol";

/// @notice External audit: a hook-driven deleverage removes liquidity first and only then learns
///         what it can repay. When the position carries deferred protocol fees (from earlier
///         fee-only collections) equal to the one-sided principal the decrease returns,
///         the whole TAKE_PAIR credit goes to the fee recipient, `_decreaseLeverage` saw `(0, 0)`
///         and soft-failed without restoring anything, and the vault transform committed reduced
///         collateral against unchanged debt because it only checks loan health. The action must
///         roll back instead.
/// @dev Fork-free (local PoolManager, real hook + V4Vault). The carried fee is written directly into
///      the hook's per-position pending slot: reaching it organically needs LP protocol fees larger
///      than the planner's removal, which is exactly the "carried fees larger than the principal
///      delta" precondition the finding names, only slower to set up.
contract RevertHookDeleverageCarriedFeesTest is RevertHookTest {
    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;
    using stdStorage for StdStorage;

    StdStorage internal stdstore_;

    function testDeleverageRollsBackWhenCarriedFeesConsumeTheRemoval() public {
        PoolKey memory key = PoolKey({
            currency0: currency0, currency1: currency1, fee: 500, tickSpacing: 10, hooks: IHooks(address(hook))
        });
        poolManager.initialize(key, Constants.SQRT_PRICE_1_1);
        v4Oracle.setPoolKey(Currency.unwrap(currency0), Currency.unwrap(currency1), key);

        positionManager.mint(
            key,
            TickMath.minUsableTick(key.tickSpacing),
            TickMath.maxUsableTick(key.tickSpacing),
            40e18,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );
        // Collateral sits BELOW the current price and the trigger swap moves the price up, so the
        // position earns no LP fees during the swap: the only credit a removal can produce is
        // principal, which is exactly what the carried fee consumes.
        (uint256 leveredTokenId,) = positionManager.mint(
            key,
            -12 * key.tickSpacing,
            -6 * key.tickSpacing,
            18000e18,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        // lend currency0; the position is levered slightly above target so the trigger deleverages
        V4Vault lendVault = _deployLendVault(currency0);
        IERC20(Currency.unwrap(currency0)).approve(address(lendVault), 2e18);
        lendVault.deposit(2e18, address(this));
        IERC721(address(positionManager)).approve(address(lendVault), leveredTokenId);
        lendVault.create(leveredTokenId, address(this));
        lendVault.approveTransform(leveredTokenId, address(hook), true);

        (,, uint256 collateralValue,,) = lendVault.loanInfo(leveredTokenId);
        // Land exactly on target before arming; a one-wei shortfall would trigger an immediate adjustment.
        lendVault.borrow(leveredTokenId, (collateralValue * 7490 + 9999) / 10000);
        hook.setPositionConfig(leveredTokenId, _autoLeverageConfig(7490));
        assertFalse(hook.autoLeverageNeedsAttention(leveredTokenId));
        lendVault.borrow(leveredTokenId, collateralValue / 1000);

        // Use a payable carry equal to the removal's token1 proceeds. The fee-first collect
        // can settle against the later decrease so the zero-net rollback path is reached.
        (uint256 debt, uint256 fullValue, uint256 collateral,,) = lendVault.loanInfo(leveredTokenId);
        uint256 removal = AutoLeverageLib.removalToTarget(debt, fullValue, collateral, 7490, key.fee / 100);
        uint128 liquidityRemoved = AutoLeverageLib.liquidityToRemove(
            positionManager.getPositionLiquidity(leveredTokenId), removal, fullValue
        );
        uint128 carried = uint128(SqrtPriceMath.getAmount1Delta(
            TickMath.getSqrtPriceAtTick(-120), TickMath.getSqrtPriceAtTick(-60), liquidityRemoved, false
        ));
        assertGt(carried, 0);
        uint256 slot = stdstore_.target(address(hook)).sig(hook.pendingProtocolFees.selector).with_key(leveredTokenId)
            .find();
        vm.store(address(hook), bytes32(slot), bytes32(uint256(carried) << 128));
        (uint128 pending0, uint128 pending1) = hook.pendingProtocolFees(leveredTokenId);
        assertEq(pending0, 0);
        assertEq(pending1, carried);

        uint128 liquidityBefore = positionManager.getPositionLiquidity(leveredTokenId);
        (uint256 debtBefore,, uint256 collateralBefore,,) = lendVault.loanInfo(leveredTokenId);
        uint256 recipient0Before = IERC20(Currency.unwrap(currency0)).balanceOf(protocolFeeRecipient);
        uint256 recipient1Before = IERC20(Currency.unwrap(currency1)).balanceOf(protocolFeeRecipient);

        // The public crossing occurs in a later block than registration.
        vm.roll(vm.getBlockNumber() + 1);
        vm.expectCall(address(poolManager), abi.encodeCall(IPoolManager.modifyLiquidity, (
            key, ModifyLiquidityParams(-120, -60, -int256(uint256(liquidityRemoved)), bytes32(leveredTokenId)), bytes("")
        )));
        vm.recordLogs();
        swapRouter.swapExactTokensForTokens({
            amountIn: 25e16,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: key,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        });
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(_sawActionFailed(logs, leveredTokenId), "the action fails instead of committing");
        assertFalse(_sawAutoLeverageExecuted(logs, leveredTokenId), "no deleverage is recorded as executed");
        assertEq(
            positionManager.getPositionLiquidity(leveredTokenId), liquidityBefore, "no liquidity leaves the position"
        );
        (uint256 debtAfter,, uint256 collateralAfter,,) = lendVault.loanInfo(leveredTokenId);
        assertEq(debtAfter, debtBefore, "debt untouched");
        assertGe(collateralAfter, collateralBefore, "collateral not reduced by a failed deleverage");
        assertEq(
            IERC20(Currency.unwrap(currency0)).balanceOf(protocolFeeRecipient),
            recipient0Before,
            "no principal paid out as carried fee"
        );
        assertEq(IERC20(Currency.unwrap(currency1)).balanceOf(protocolFeeRecipient), recipient1Before);
        (pending0, pending1) = hook.pendingProtocolFees(leveredTokenId);
        assertEq(pending0, 0, "carried fee still owed, not settled from removed collateral");
        assertEq(pending1, carried);
    }

    function _deployLendVault(Currency lendCurrency) internal returns (V4Vault lendVault) {
        InterestRateModel interestRateModel = new InterestRateModel(0, 0, 0, 0);
        lendVault = new V4Vault(
            "Local lending vault",
            "lLOCAL",
            Currency.unwrap(lendCurrency),
            positionManager,
            interestRateModel,
            v4Oracle,
            NativeWrapper(payable(address(positionManager))).WETH9()
        );
        uint32 collateralFactor = uint32(uint256(2 ** 32) * 9 / 10);
        lendVault.setTokenConfig(Currency.unwrap(currency0), collateralFactor, type(uint32).max);
        lendVault.setTokenConfig(Currency.unwrap(currency1), collateralFactor, type(uint32).max);
        lendVault.setHookAllowList(address(hook), true);
        lendVault.setTransformer(address(hook), true);
        lendVault.setLimits(0, 10e18, 10e18, 10e18, 10e18);
        hook.setVault(address(lendVault));
    }

    function _autoLeverageConfig(uint16 targetBps) internal pure returns (RevertHookState.PositionConfig memory) {
        return RevertHookState.PositionConfig({
            modeFlags: PositionModeFlags.MODE_AUTO_LEVERAGE,
            autoCollectMode: RevertHookState.AutoCollectMode.NONE,
            autoExitIsRelative: false,
            autoExitTickLower: type(int24).min,
            autoExitTickUpper: type(int24).max,
            autoExitSwapOnLowerTrigger: true,
            autoExitSwapOnUpperTrigger: true,
            autoRangeLowerLimit: 0,
            autoRangeUpperLimit: 0,
            autoRangeLowerDelta: 0,
            autoRangeUpperDelta: 0,
            autoLendToleranceTick: 0,
            autoLeverageTargetBps: targetBps
        });
    }

    function _sawActionFailed(Vm.Log[] memory logs, uint256 forTokenId) internal pure returns (bool) {
        // a consumed dispatch emits the detailed form only (mode, side, tick)
        bytes32 topic = keccak256("HookActionFailed(uint256,uint8,bool,int24)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 1 && logs[i].topics[0] == topic && uint256(logs[i].topics[1]) == forTokenId) {
                return true;
            }
        }
        return false;
    }

    function _sawAutoLeverageExecuted(Vm.Log[] memory logs, uint256 forTokenId) internal pure returns (bool) {
        bytes32 topic = RevertHookState.AutoLeverage.selector;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 1 && logs[i].topics[0] == topic && uint256(logs[i].topics[1]) == forTokenId) {
                return true;
            }
        }
        return false;
    }
}
