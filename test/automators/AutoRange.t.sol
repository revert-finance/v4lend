// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";

import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {IV4Router} from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {Swapper} from "src/shared/swap/Swapper.sol";
import {Vm} from "forge-std/Vm.sol";

import {AutoExit} from "../../src/automators/AutoExit.sol";
import {AutoRange} from "../../src/automators/AutoRange.sol";
import {Constants} from "src/shared/Constants.sol";
import {AutomatorTestBase} from "./AutomatorTestBase.sol";

contract AutoRangeTest is AutomatorTestBase {
    AutoRange public autoRange;

    function setUp() public override {
        super.setUp();

        autoRange =
            new AutoRange(positionManager, address(swapRouter), EX0x, permit2, v4Oracle, operator, protocolFeeRecipient);
        autoRange.setVault(address(vault));
        vault.setTransformer(address(autoRange), true);
    }

    function _execute(AutoRange.ExecuteParams memory params) internal {
        vm.prank(operator);
        autoRange.execute(params);
        _assertNoAutomatorDust(address(autoRange), "AutoRange");
    }

    function _executeWithVault(AutoRange.ExecuteParams memory params) internal {
        vm.prank(operator);
        autoRange.executeWithVault(params, address(vault));
        _assertNoAutomatorDust(address(autoRange), "AutoRange");
    }

    // --- Access Control ---

    function test_RevertWhenNonOperatorCallsExecute() public {
        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: 1,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: 0
        });

        address randomUser = makeAddr("random");
        vm.prank(randomUser);
        vm.expectRevert(Constants.Unauthorized.selector);
        autoRange.execute(params);
    }

    // --- Config Tests ---

    function test_ConfigToken() public {
        PoolKey memory poolKey = _createPool();
        uint256 tokenId = _createNarrowPosition(poolKey);

        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 0,
            upperTickLimit: 0,
            lowerTickDelta: -120,
            upperTickDelta: 120,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);

        (int32 lowerTickLimit,,,,,,,) = autoRange.positionConfigs(tokenId);
        assertEq(lowerTickLimit, 0);
    }

    function test_RevertWhenNonOwnerConfigures() public {
        PoolKey memory poolKey = _createPool();
        uint256 tokenId = _createNarrowPosition(poolKey);

        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 0,
            upperTickLimit: 0,
            lowerTickDelta: -120,
            upperTickDelta: 120,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });

        address randomUser = makeAddr("random");
        vm.prank(randomUser);
        vm.expectRevert(Constants.Unauthorized.selector);
        autoRange.configToken(tokenId, address(0), config);
    }

    // --- Execute Tests ---

    function testV4LE443_RemintUsesPostSwapPoolPrice() public {
        PoolKey memory key = _createPool();
        _createFullRangePosition(key);
        uint256 id = _createNarrowPosition(key);
        vm.startPrank(WHALE_ACCOUNT);
        autoRange.configToken(id, address(0), AutoRange.PositionConfig(1, 1, -120, 120, 10000, 10000, 0, false));
        IERC721(address(positionManager)).setApprovalForAll(address(autoRange), true);
        vm.stopPrank();
        _swapExactInputSingle(key, true, 10000e6, 0);

        // The old position is below range. Its token1 at remint comes from this same-pool swap.
        uint128 sold = 1e5;
        bytes[] memory args = new bytes[](3);
        args[0] = abi.encode(IV4Router.ExactInputSingleParams(key, true, sold, 0, ""));
        args[1] = abi.encode(key.currency0, sold, false);
        args[2] = abi.encode(key.currency1, address(autoRange), uint256(0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE), uint8(Actions.TAKE)), args);
        AutoRange.ExecuteParams memory params;
        params.tokenId = id;
        params.swap0To1 = true;
        params.amountIn = sold;
        params.swapData = abi.encode(address(swapRouter), abi.encode(Swapper.UniversalRouterData(hex"10", inputs, block.timestamp)));
        params.deadline = block.timestamp;
        (uint160 beforePrice,,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(key));
        vm.recordLogs();
        _execute(params);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 bought;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(autoRange) && logs[i].topics[0] == keccak256("Swap(address,address,uint256,uint256)")) {
                (, bought) = abi.decode(logs[i].data, (uint256, uint256));
            }
        }
        uint256 newId = positionManager.nextTokenId() - 1;
        (, PositionInfo info) = positionManager.getPoolAndPositionInfo(newId);
        (uint160 livePrice,,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(key));
        assertLt(livePrice, beforePrice);
        assertGt(bought, 0);
        assertEq(positionManager.getPositionLiquidity(newId),
            LiquidityAmounts.getLiquidityForAmount1(TickMath.getSqrtPriceAtTick(info.tickLower()), livePrice, bought));
    }

    function test_ExecuteRangeChange() public {
        PoolKey memory poolKey = _createPool();
        // Need full-range position for swap liquidity
        _createFullRangePosition(poolKey);
        uint256 tokenId = _createNarrowPosition(poolKey);

        // Configure auto-range: trigger when 1 tick out of range
        // New range: above current tick (one-sided token0 position, no swap needed)
        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: 60, // +1 tick spacing above current
            upperTickDelta: 300, // +5 tick spacings above current
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);

        // Approve NFT
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(autoRange), true);

        // Move price to trigger range change (large swap to move tick far enough)
        _swapExactInputSingle(poolKey, true, 10000e6, 0);

        // Execute range change
        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: 0
        });

        _execute(params);

        // Verify original position has 0 liquidity
        uint128 oldLiquidity = positionManager.getPositionLiquidity(tokenId);
        assertEq(oldLiquidity, 0, "Old position should have 0 liquidity");

        // Verify new position was created
        uint256 newTokenId = positionManager.nextTokenId() - 1;
        assertGt(newTokenId, tokenId, "New tokenId should be greater");

        uint128 newLiquidity = positionManager.getPositionLiquidity(newTokenId);
        assertGt(newLiquidity, 0, "New position should have liquidity");

        // Verify new position is owned by original owner
        assertEq(IERC721(address(positionManager)).ownerOf(newTokenId), WHALE_ACCOUNT);

        // Verify config was copied to new position
        (int32 lowerTickLimit,,,,,,,) = autoRange.positionConfigs(newTokenId);
        assertEq(lowerTickLimit, 1, "Config should be copied to new position");
    }

    function test_ExecuteRangeChangeSweepsDustedBalances() public {
        PoolKey memory poolKey = _createPool();
        _createFullRangePosition(poolKey);
        uint256 tokenId = _createNarrowPosition(poolKey);

        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: 60,
            upperTickDelta: 300,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(autoRange), true);

        uint256 dustAmount = 54321;
        deal(address(usdc), address(autoRange), dustAmount);

        _swapExactInputSingle(poolKey, true, 10000e6, 0);

        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: 0
        });

        _execute(params);

        assertEq(usdc.balanceOf(address(autoRange)), 0, "dusted USDC should be swept out by range change");
        assertEq(weth.balanceOf(address(autoRange)), 0, "no extra WETH should remain");
    }

    function test_RevertWhenSwapExceedsMaxSlippage() public {
        PoolKey memory poolKey = _createPool();
        _createFullRangePosition(poolKey);
        uint256 tokenId = _createNarrowPosition(poolKey);

        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: 60,
            upperTickDelta: 300,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);

        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(autoRange), true);

        config.token0SlippageBps = 1;
        config.token1SlippageBps = 1;
        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);

        _swapExactInputSingle(poolKey, true, 10000e6, 0);

        bytes memory swapData = _createSwapDataWithRecipient(USDC_ADDRESS, WETH_ADDRESS, address(autoRange));

        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: true,
            amountIn: 1e5,
            amountOutMin: 0,
            swapData: swapData,
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: 0
        });

        vm.prank(operator);
        vm.expectRevert(Constants.SlippageError.selector);
        autoRange.execute(params);
    }

    function test_RevertWhenRewardConsumesAllRangeLiquidity() public {
        PoolKey memory poolKey = _createPool();
        _createFullRangePosition(poolKey);

        _approveWhaleTokens();
        int24 currentTick = _getCurrentTick(poolKey);
        int24 tickSpacing = poolKey.tickSpacing;
        int24 tickLower = (currentTick / tickSpacing - 2) * tickSpacing;
        int24 tickUpper = (currentTick / tickSpacing + 2) * tickSpacing;
        uint256 tokenId = _mintPosition(poolKey, tickLower, tickUpper, 1);

        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: 60,
            upperTickDelta: 300,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: type(uint64).max,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).approve(address(autoRange), tokenId);

        _swapExactInputSingle(poolKey, true, 10000e6, 0);

        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: type(uint64).max
        });

        vm.prank(operator);
        vm.expectRevert(Constants.NoLiquidity.selector);
        autoRange.execute(params);
    }

    function test_RevertWhenNotReady() public {
        PoolKey memory poolKey = _createPool();
        _createFullRangePosition(poolKey);
        uint256 tokenId = _createNarrowPosition(poolKey);

        // Configure with large tick limits (position needs to be very out of range)
        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 10000,
            upperTickLimit: 10000,
            lowerTickDelta: -120,
            upperTickDelta: 120,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);

        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).approve(address(autoRange), tokenId);

        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: 0
        });

        vm.prank(operator);
        vm.expectRevert(Constants.NotReady.selector);
        autoRange.execute(params);
    }

    function test_RevertWhenSameRange() public {
        PoolKey memory poolKey = _createPool();
        _createFullRangePosition(poolKey);
        uint256 tokenId = _createNarrowPosition(poolKey);

        (, PositionInfo posInfo) = positionManager.getPoolAndPositionInfo(tokenId);

        // Move price out of range first (so NotReady check passes)
        _swapExactInputSingle(poolKey, true, 10000e6, 0);

        int24 currentTick = _getCurrentTick(poolKey);
        int24 tickSpacing = poolKey.tickSpacing;
        int24 baseTick = (currentTick / tickSpacing) * tickSpacing;
        if (currentTick < 0 && currentTick % tickSpacing != 0) {
            baseTick -= tickSpacing;
        }

        // Configure deltas so that new range (baseTick + delta) equals old range
        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: int32(posInfo.tickLower() - baseTick),
            upperTickDelta: int32(posInfo.tickUpper() - baseTick),
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);

        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).approve(address(autoRange), tokenId);

        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: 0
        });

        vm.prank(operator);
        vm.expectRevert(Constants.SameRange.selector);
        autoRange.execute(params);
    }

    // --- Native ETH Position Tests ---

    function test_ExecuteRangeChangeETH() public {
        PoolKey memory poolKey = _createEthPool();
        _createFullRangePositionEth(poolKey);
        uint256 tokenId = _createNarrowPositionEth(poolKey);

        // Configure auto-range: trigger when 1 tick out of range
        // New range above current tick (one-sided, no swap needed)
        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: 60,
            upperTickDelta: 300,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(autoRange), true);

        // Move price out of range (large ETH sell)
        _swapExactInputSingleEth(poolKey, true, 10e18, 0);

        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: 0
        });

        _execute(params);

        // Verify original position has 0 liquidity
        uint128 oldLiquidity = positionManager.getPositionLiquidity(tokenId);
        assertEq(oldLiquidity, 0, "Old ETH position should have 0 liquidity");

        // Verify new position was created with liquidity
        uint256 newTokenId = positionManager.nextTokenId() - 1;
        assertGt(newTokenId, tokenId, "New tokenId should be greater");
        uint128 newLiquidity = positionManager.getPositionLiquidity(newTokenId);
        assertGt(newLiquidity, 0, "New ETH position should have liquidity");

        // Verify new position owned by original owner
        assertEq(IERC721(address(positionManager)).ownerOf(newTokenId), WHALE_ACCOUNT);
    }

    /// @dev V4LE-228: a mint that attaches native value appends SWEEP, which returns the
    ///      PositionManager's WHOLE native balance. The added-amount subtraction used to underflow
    ///      (`Panic(0x11)`) as soon as the parked balance exceeded the native amount the one-sided
    ///      ETH range consumed, so 1 ether parked in the manager blocked every native range change.
    ///      Now the subtraction saturates and the foreign ether ends up with the position owner.
    function testV4LE228_NativeRangeChangeWithValueSweepsParkedEtherToOwner() public {
        PoolKey memory poolKey = _createEthPool();
        _createFullRangePositionEth(poolKey);
        uint256 tokenId = _createNarrowPositionEth(poolKey);

        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: 60,
            upperTickDelta: 300,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });
        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(autoRange), true);

        // price below the old range: the replacement range sits above it and holds only ETH
        _swapExactInputSingleEth(poolKey, true, 10e18, 0);

        // anyone can park native value in the manager (settle + take through the PoolManager)
        vm.deal(address(positionManager), 1 ether);
        uint256 ownerEthBefore = WHALE_ACCOUNT.balance;

        _execute(_rangeParams(tokenId));

        uint256 newTokenId = positionManager.nextTokenId() - 1;
        assertEq(positionManager.getPositionLiquidity(tokenId), 0);
        assertGt(positionManager.getPositionLiquidity(newTokenId), 0, "range change went through");
        assertEq(address(positionManager).balance, 0, "the attached-value mint swept the parked ether");
        assertGe(WHALE_ACCOUNT.balance, ownerEthBefore + 1 ether, "parked ether ends with the owner, not reverted");
    }

    /// @dev V4LE-228: SWEEP used to be appended for every native pool, value attached or not, so a
    ///      mint that consumed no ETH (replacement range below the price, USDC only) still swept the
    ///      manager's parked wei into the automator and `added0 = 0 - swept` underflowed. SWEEP is now
    ///      conditional on attached value: the parked wei stays where it is and the mint succeeds.
    function testV4LE228_NativeRangeChangeWithoutValueIgnoresParkedWei() public {
        PoolKey memory poolKey = _createEthPool();
        _createFullRangePositionEth(poolKey);
        uint256 tokenId = _createNarrowPositionEth(poolKey);

        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: -300,
            upperTickDelta: -60,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });
        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(autoRange), true);

        // price above the old range: the position holds only USDC and so does the replacement range
        _swapExactInputSingleEth(poolKey, false, 10000e6, 0);

        vm.deal(address(positionManager), 1);
        uint256 ownerEthBefore = WHALE_ACCOUNT.balance;

        _execute(_rangeParams(tokenId));

        uint256 newTokenId = positionManager.nextTokenId() - 1;
        assertEq(positionManager.getPositionLiquidity(tokenId), 0);
        assertGt(positionManager.getPositionLiquidity(newTokenId), 0, "range change went through");
        assertEq(address(positionManager).balance, 1, "no value attached: nothing is swept");
        assertEq(WHALE_ACCOUNT.balance, ownerEthBefore, "owner balance untouched");
    }

    function _rangeParams(uint256 tokenId) internal view returns (AutoRange.ExecuteParams memory) {
        return AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: 0
        });
    }

    function test_RewardSentToProtocolFeeRecipientInETH() public {
        PoolKey memory poolKey = _createEthPool();
        _createFullRangePositionEth(poolKey);
        uint256 tokenId = _createNarrowPositionEth(poolKey);

        uint64 maxReward = uint64(Q64 * 10 / 100);
        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: 60,
            upperTickDelta: 300,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: maxReward,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(autoRange), true);

        _swapExactInputSingleEth(poolKey, true, 10e18, 0);

        uint256 recipientEthBefore = protocolFeeRecipient.balance;
        uint256 recipientUsdcBefore = usdc.balanceOf(protocolFeeRecipient);

        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: maxReward
        });

        _execute(params);

        assertEq(address(autoRange).balance, 0, "contract should not retain native protocol fees");
        assertEq(usdc.balanceOf(address(autoRange)), 0, "contract should not retain USDC protocol fees");
        assertGt(protocolFeeRecipient.balance, recipientEthBefore, "recipient should receive native ETH protocol fees");
        assertEq(usdc.balanceOf(protocolFeeRecipient), recipientUsdcBefore, "recipient should not receive USDC here");
    }

    function test_ExecuteWithVaultETH() public {
        v4Oracle.setMaxPoolPriceDifference(10000);

        PoolKey memory poolKey = _createEthPool();
        _createFullRangePositionEth(poolKey);
        uint256 tokenId = _createNarrowPositionEth(poolKey);

        // Add to vault
        _depositToVault(200000000, WHALE_ACCOUNT);
        _addPositionToVault(tokenId);

        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(tokenId, address(autoRange), true);

        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: 60,
            upperTickDelta: 300,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(vault), config);

        // Move price out of range
        _swapExactInputSingleEth(poolKey, true, 10e18, 0);

        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: 0
        });

        _executeWithVault(params);

        // Old position should have 0 liquidity
        assertEq(positionManager.getPositionLiquidity(tokenId), 0);

        // New position should be owned by vault
        uint256 newTokenId = positionManager.nextTokenId() - 1;
        assertEq(IERC721(address(positionManager)).ownerOf(newTokenId), address(vault));
    }

    // --- Reward Retention Test ---

    function test_RewardSentToProtocolFeeRecipient() public {
        PoolKey memory poolKey = _createPool();
        _createFullRangePosition(poolKey);
        uint256 tokenId = _createNarrowPosition(poolKey);

        // Generate fees so there's something to take reward from
        _generateFees(poolKey);

        // Configure a 10% protocol fee on total proceeds.
        uint64 maxReward = uint64(Q64 * 10 / 100);
        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: 60,
            upperTickDelta: 300,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: maxReward,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(0), config);
        vm.prank(WHALE_ACCOUNT);
        IERC721(address(positionManager)).setApprovalForAll(address(autoRange), true);

        // Move price to trigger range change
        _swapExactInputSingle(poolKey, true, 10000e6, 0);

        uint256 recipientUsdcBefore = usdc.balanceOf(protocolFeeRecipient);
        uint256 recipientWethBefore = weth.balanceOf(protocolFeeRecipient);

        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: maxReward
        });

        _execute(params);

        uint256 contractUsdcAfter = usdc.balanceOf(address(autoRange));
        uint256 contractWethAfter = weth.balanceOf(address(autoRange));
        assertTrue(
            usdc.balanceOf(protocolFeeRecipient) > recipientUsdcBefore
                || weth.balanceOf(protocolFeeRecipient) > recipientWethBefore,
            "recipient should receive protocol fees"
        );
        assertEq(contractUsdcAfter, 0, "contract should not retain USDC protocol fees");
        assertEq(contractWethAfter, 0, "contract should not retain WETH protocol fees");
    }

    // --- Vault Tests ---

    function testV4LE842_ExecuteWithVaultPreservesIndependentExit() public {
        // Increase oracle tolerance for large swap price impact
        v4Oracle.setMaxPoolPriceDifference(10000);

        PoolKey memory poolKey = _createPool();
        _createFullRangePosition(poolKey);
        uint256 tokenId = _createNarrowPosition(poolKey);

        // Add to vault
        _depositToVault(200000000, WHALE_ACCOUNT);
        _addPositionToVault(tokenId);

        AutoExit exit = new AutoExit(positionManager, address(swapRouter), EX0x, permit2, v4Oracle, operator, protocolFeeRecipient);
        exit.setVault(address(vault));
        vault.setTransformer(address(exit), true);
        AutoExit.PositionConfig memory exitConfig;
        exitConfig.isActive = true;
        exitConfig.token1TriggerTick = 1;
        vm.startPrank(WHALE_ACCOUNT);
        exit.configToken(tokenId, exitConfig);
        vault.approveTransform(tokenId, address(exit), true);
        vm.stopPrank();

        // Approve transform
        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(tokenId, address(autoRange), true);

        // Configure auto-range (one-sided range above current tick, no swap needed)
        AutoRange.PositionConfig memory config = AutoRange.PositionConfig({
            lowerTickLimit: 1,
            upperTickLimit: 1,
            lowerTickDelta: 60,
            upperTickDelta: 300,
            token0SlippageBps: 10000,
            token1SlippageBps: 10000,
            maxRewardX64: 0,
            onlyFees: false
        });

        vm.prank(WHALE_ACCOUNT);
        autoRange.configToken(tokenId, address(vault), config);

        // Move price out of range (large swap)
        _swapExactInputSingle(poolKey, true, 10000e6, 0);

        AutoRange.ExecuteParams memory params = AutoRange.ExecuteParams({
            tokenId: tokenId,
            swap0To1: false,
            amountIn: 0,
            amountOutMin: 0,
            swapData: bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            decreaseLiquidityHookData: bytes(""),
            mintHookData: bytes(""),
            rewardX64: 0
        });

        _executeWithVault(params);

        // Old position should have 0 liquidity
        assertEq(positionManager.getPositionLiquidity(tokenId), 0);

        // New position should be owned by vault
        uint256 newTokenId = positionManager.nextTokenId() - 1;
        assertTrue(exit.isActive(newTokenId));
        assertFalse(exit.isActive(tokenId));
        assertTrue(vault.transformApprovals(WHALE_ACCOUNT, newTokenId, address(exit)));
        assertEq(IERC721(address(positionManager)).ownerOf(newTokenId), address(vault));
    }
}
