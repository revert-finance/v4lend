// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";

import {Automator} from "../../src/automators/Automator.sol";
import {AutoExit} from "../../src/automators/AutoExit.sol";
import {V4Utils} from "../../src/vault/transformers/V4Utils.sol";
import {AutomatorTestBase} from "./AutomatorTestBase.sol";

/// @notice Regression tests for the Cantina review follow-ups on the standalone automators' vault
///         remint listener (`Automator.migrateVaultPosition`, V4LE-842). Fork suite.
contract CantinaFixesAutomatorsTest is AutomatorTestBase {
    AutoExit public autoExit;
    V4Utils public v4Utils;

    function setUp() public override {
        super.setUp();

        autoExit =
            new AutoExit(positionManager, address(swapRouter), EX0x, permit2, v4Oracle, operator, protocolFeeRecipient);
        autoExit.setVault(address(vault));
        vault.setTransformer(address(autoExit), true);

        v4Utils = new V4Utils(positionManager, address(swapRouter), EX0x, permit2);
        vault.setTransformer(address(v4Utils), true);
    }

    /// @dev A vault loan (no debt) with an armed standalone AutoExit config and the exit approved as
    ///      a transform target, so the vault tracks it as a remint-aware target.
    function _armedVaultLoan(PoolKey memory poolKey) internal returns (uint256 tokenId) {
        _createFullRangePosition(poolKey);
        tokenId = _createNarrowPosition(poolKey);
        _depositToVault(200000000, WHALE_ACCOUNT);
        _addPositionToVault(tokenId);

        AutoExit.PositionConfig memory exitConfig;
        exitConfig.isActive = true;
        exitConfig.token1TriggerTick = 1;
        vm.startPrank(WHALE_ACCOUNT);
        autoExit.configToken(tokenId, exitConfig);
        vault.approveTransform(tokenId, address(autoExit), true);
        vm.stopPrank();
        assertTrue(autoExit.isActive(tokenId));
    }

    /// @dev The owner moves the whole position into `(fee, tickSpacing)` of the same pair with the
    ///      same ticks through V4Utils CHANGE_RANGE under the vault; the new NFT replaces the loan.
    function _changeRange(uint256 tokenId, uint24 fee, int24 tickSpacing) internal returns (uint256 newTokenId) {
        (, PositionInfo positionInfo) = positionManager.getPoolAndPositionInfo(tokenId);
        V4Utils.Instructions memory inst = V4Utils.Instructions({
            whatToDo: V4Utils.WhatToDo.CHANGE_RANGE,
            targetToken: Currency.wrap(address(usdc)),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountIn0: 0,
            amountOut0Min: 0,
            swapData0: "",
            amountIn1: 0,
            amountOut1Min: 0,
            swapData1: "",
            fee: fee,
            tickSpacing: tickSpacing,
            tickLower: positionInfo.tickLower(),
            tickUpper: positionInfo.tickUpper(),
            liquidity: positionManager.getPositionLiquidity(tokenId),
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp,
            recipient: WHALE_ACCOUNT,
            recipientNFT: address(vault),
            returnData: "",
            swapAndMintReturnData: "",
            hook: address(0),
            decreaseLiquidityHookData: "",
            increaseLiquidityHookData: ""
        });
        vm.prank(vault.ownerOf(tokenId));
        newTokenId = vault.transform(tokenId, address(v4Utils), abi.encodeCall(V4Utils.execute, (tokenId, inst)));
    }

    /// @notice A V4Utils CHANGE_RANGE that moves a loan into another fee tier used to revert inside
    ///         `Automator.migrateVaultPosition` (`InvalidConfig` on the pool mismatch) for every loan
    ///         with an approved remint-aware automator, so the owner could not change pools without
    ///         first revoking the approval. The listener now retires the config instead, like the hook.
    function testV4LE842_RemintIntoAnotherPoolRetiresTheConfig() public {
        PoolKey memory poolKey = _createPool();
        uint256 tokenId = _armedVaultLoan(poolKey);

        // a second USDC/WETH pool of another fee tier, at the live price of the first one
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(poolKey));
        PoolKey memory otherPool = PoolKey({
            currency0: poolKey.currency0,
            currency1: poolKey.currency1,
            fee: 7777,
            tickSpacing: poolKey.tickSpacing,
            hooks: IHooks(address(0))
        });
        poolManager.initialize(otherPool, sqrtPriceX96);

        uint256 expectedNewTokenId = positionManager.nextTokenId();
        vm.expectEmit(true, true, false, true, address(autoExit));
        emit Automator.ConfigRetired(tokenId, expectedNewTokenId);
        uint256 newTokenId = _changeRange(tokenId, otherPool.fee, otherPool.tickSpacing);

        assertEq(newTokenId, expectedNewTokenId);
        assertEq(IERC721(address(positionManager)).ownerOf(newTokenId), address(vault));
        assertEq(positionManager.getPositionLiquidity(tokenId), 0);
        assertGt(positionManager.getPositionLiquidity(newTokenId), 0);
        (PoolKey memory newPoolKey,) = positionManager.getPoolAndPositionInfo(newTokenId);
        assertEq(newPoolKey.fee, otherPool.fee, "loan moved to the other fee tier");

        // the exit config cannot follow into another pool: retired on the old token, not armed on the new one
        assertFalse(autoExit.isActive(tokenId));
        assertFalse(autoExit.isActive(newTokenId));
        assertFalse(vault.transformApprovals(WHALE_ACCOUNT, newTokenId, address(autoExit)));
        uint256 nextId = _changeRange(newTokenId, otherPool.fee, otherPool.tickSpacing);
        assertFalse(vault.transformApprovals(WHALE_ACCOUNT, nextId, address(autoExit)), "retired listener stays retired");
        assertFalse(vault.transformApprovals(WHALE_ACCOUNT, tokenId, address(autoExit)));
    }

    function testV4LE842_ListenerFailureRollsBackThenOwnerRevokesAndRetries() public {
        PoolKey memory key = _createPool();
        uint256 id = _armedVaultLoan(key);
        AutoExit second = new AutoExit(
            positionManager, address(swapRouter), EX0x, permit2, v4Oracle, operator, protocolFeeRecipient
        );
        // The second listener has not registered this vault and rejects migration.
        vault.setTransformer(address(second), true);
        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(id, address(second), true);
        uint256 nextId = positionManager.nextTokenId();
        uint128 liquidity = positionManager.getPositionLiquidity(id);
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        this.changeRangeForTest(id, key.fee, key.tickSpacing);
        assertEq(positionManager.nextTokenId(), nextId);
        assertEq(positionManager.getPositionLiquidity(id), liquidity);
        assertTrue(autoExit.isActive(id));
        assertFalse(autoExit.isActive(nextId));
        assertTrue(vault.transformApprovals(WHALE_ACCOUNT, id, address(autoExit)));
        assertTrue(vault.transformApprovals(WHALE_ACCOUNT, id, address(second)));
        assertFalse(vault.transformApprovals(WHALE_ACCOUNT, nextId, address(autoExit)));

        vm.prank(WHALE_ACCOUNT);
        vault.approveTransform(id, address(second), false);
        assertEq(_changeRange(id, key.fee, key.tickSpacing), nextId);
        assertTrue(autoExit.isActive(nextId));
        assertTrue(vault.transformApprovals(WHALE_ACCOUNT, nextId, address(autoExit)));
        assertFalse(vault.transformApprovals(WHALE_ACCOUNT, nextId, address(second)));
    }

    // Keep setup reads outside the expectRevert boundary.
    function changeRangeForTest(uint256 id, uint24 fee, int24 spacing) external {
        _changeRange(id, fee, spacing);
    }

    function testV4LE842_LoanTransferDoesNotCarryFormerOwnersListener() public {
        PoolKey memory key = _createPool();
        uint256 id = _armedVaultLoan(key);
        address buyer = makeAddr("buyer");
        vm.prank(WHALE_ACCOUNT);
        vault.transferLoan(id, buyer);
        assertFalse(vault.transformApprovals(buyer, id, address(autoExit)));
        uint256 replacement = _changeRange(id, key.fee, key.tickSpacing);
        assertEq(vault.ownerOf(replacement), buyer);
        assertFalse(vault.transformApprovals(buyer, replacement, address(autoExit)));
        assertFalse(vault.transformApprovals(WHALE_ACCOUNT, replacement, address(autoExit)));
        assertFalse(autoExit.isActive(replacement));
    }

    /// @notice A config the vault moves to the replacement token used to leave no on-chain trail
    ///         (`PositionConfigured` is only emitted by the owner's own `configToken`); operators
    ///         indexing config events could not see that the new token is armed.
    function testV4LE842_RemintInTheSamePoolEmitsConfigMigrated() public {
        PoolKey memory poolKey = _createPool();
        uint256 tokenId = _armedVaultLoan(poolKey);

        uint256 expectedNewTokenId = positionManager.nextTokenId();
        vm.expectEmit(true, true, false, true, address(autoExit));
        emit Automator.ConfigMigrated(tokenId, expectedNewTokenId);
        uint256 newTokenId = _changeRange(tokenId, poolKey.fee, poolKey.tickSpacing);

        assertEq(newTokenId, expectedNewTokenId);
        assertEq(IERC721(address(positionManager)).ownerOf(newTokenId), address(vault));
        assertTrue(autoExit.isActive(newTokenId), "config followed the loan");
        assertFalse(autoExit.isActive(tokenId));
        assertTrue(vault.transformApprovals(WHALE_ACCOUNT, newTokenId, address(autoExit)));
    }
}
