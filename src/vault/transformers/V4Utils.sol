// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {SafeERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";

import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IPermit2} from "@uniswap/v4-periphery/lib/permit2/src/interfaces/IPermit2.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";

import {Swapper} from "../../shared/swap/Swapper.sol";
import {NativeAssetLib} from "../../shared/NativeAssetLib.sol";
import {Transformer} from "./Transformer.sol";

/// @title V4Utils v1.0
/// @notice Utility contract for Uniswap V4 position management operations
/// @dev Provides atomic operations for position management: compound fees, change range, withdraw and swap.
///      Stateless contract - does not hold any ERC20 or NFTs between transactions.
/// @custom:security Trust Model:
///   - Acts as a transformer when used with V4Vault - can borrow during transform mode
///   - Uses external swap routers (Universal Router, 0x) - swap data must be validated off-chain
/// @custom:security Slippage Protection:
///   - amountRemoveMin0/1: Minimum amounts when decreasing liquidity
///   - amountAddMin0/1: Minimum amounts when adding liquidity
///   - amountOutMin: Minimum output for swaps
/// @custom:security MEV Exposure:
///   - Swap operations may be subject to sandwich attacks
///   - Users should use appropriate slippage parameters and deadline
contract V4Utils is Transformer, Swapper, IERC721Receiver {
    using SafeCast for uint256;

    /// @notice Permit2 contract
    IPermit2 public immutable permit2;

    /// @dev Prevents callbacks from re-entering execute() while this contract has temporary NFT custody.
    bool private executing;

    /// @dev Tag of a RevertHook remint-migration claim in mint / increase hookData
    ///      (`abi.encodePacked(REMINT_MIGRATION_TAG, oldTokenId)`, 36 bytes; RevertHookState.REMINT_MIGRATION_TAG).
    ///      The hook honours such a claim when the PositionManager locker - this contract - is approved on the
    ///      old token, so this contract must only forward a claim for the token its caller is authorized on.
    bytes4 internal constant REMINT_MIGRATION_TAG = bytes4(keccak256("RevertHookRemintMigration(uint256)"));

    // events
    event CompoundFees(uint256 indexed tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
    event ChangeRange(uint256 indexed tokenId, uint256 newTokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
    event WithdrawAndCollectAndSwap(uint256 indexed tokenId, uint128 liquidity, address token, uint256 amount);
    event SwapAndMint(uint256 indexed tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
    event SwapAndIncreaseLiquidity(uint256 indexed tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);

    /// @notice Action which should be executed on provided NFT
    enum WhatToDo {
        CHANGE_RANGE,
        WITHDRAW_AND_COLLECT_AND_SWAP,
        COMPOUND_FEES
    }

    /// @notice Complete description of what should be executed on provided NFT - different fields are used depending on specified WhatToDo
    struct Instructions {
        // what action to perform on provided Uniswap v4 position
        WhatToDo whatToDo;
        // target token for swaps (address(0) for native ETH)
        Currency targetToken;
        // for removing liquidity slippage
        uint256 amountRemoveMin0;
        uint256 amountRemoveMin1;
        // amountIn0 is used for swap and also as minAmount0 for decreased liquidity + collected fees
        uint256 amountIn0;
        // if token0 needs to be swapped to targetToken - set values
        uint256 amountOut0Min;
        bytes swapData0; // encoded data for swap (0x or universal router)
        // amountIn1 is used for swap and also as minAmount1 for decreased liquidity + collected fees
        uint256 amountIn1;
        // if token1 needs to be swapped to targetToken - set values
        uint256 amountOut1Min;
        bytes swapData1; // encoded data for swap (0x or universal router)
        // for creating new positions with CHANGE_RANGE
        uint24 fee;
        int24 tickSpacing;
        int24 tickLower;
        int24 tickUpper;
        // remove liquidity amount for COMPOUND_FEES (in this case should be probably 0) / CHANGE_RANGE / WITHDRAW_AND_COLLECT_AND_SWAP
        uint128 liquidity;
        // for adding liquidity slippage
        uint256 amountAddMin0;
        uint256 amountAddMin1;
        // for all uniswap deadlineable functions
        uint256 deadline;
        // left over tokens will be sent to this address
        address recipient;
        // recipient of newly minted nft (the incoming NFT will ALWAYS be returned to from)
        address recipientNFT;
        // data sent with returned token to IERC721Receiver (optional)
        bytes returnData;
        // data sent with minted token to IERC721Receiver (optional)
        bytes swapAndMintReturnData;
        // hook address for CHANGE_RANGE operations (optional)
        address hook;
        // hook data for all operations which decrease liquidity (optional)
        bytes decreaseLiquidityHookData;
        // hook data for all operations which mint / increase liquidity (optional)
        bytes increaseLiquidityHookData;
    }

    /// @notice Params for swap() function
    /// Renamed because of conflict with SwapParams in PoolOperation.sol
    struct SwapParamsV4 {
        Currency tokenIn;
        Currency tokenOut;
        uint256 amountIn;
        uint256 minAmountOut;
        address recipient; // recipient of tokenOut and leftover tokenIn (if any leftover)
        bytes swapData;
    }

    /// @notice Params for swapAndMint() function
    struct SwapAndMintParams {
        Currency token0;
        Currency token1;
        uint24 fee;
        int24 tickSpacing;
        int24 tickLower;
        int24 tickUpper;
        // how much is provided of token0 and token1
        uint256 amount0;
        uint256 amount1;
        address recipient; // recipient of leftover tokens
        address recipientNFT; // recipient of nft
        uint256 deadline;
        // source token for swaps (maybe either address(0) for native ETH, token0, token1 or another token)
        // if swapSourceToken is another token than token0 or token1 -> amountIn0 + amountIn1 of swapSourceToken are expected to be available
        Currency swapSourceToken;
        // if swapSourceToken needs to be swapped to token0 - set values
        uint256 amountIn0;
        uint256 amountOut0Min;
        bytes swapData0; // encoded data for swap (0x or universal router)
        // if swapSourceToken needs to be swapped to token1 - set values
        uint256 amountIn1;
        uint256 amountOut1Min;
        bytes swapData1; // encoded data for swap (0x or universal router)
        // min amount to be added after swap
        uint256 amountAddMin0;
        uint256 amountAddMin1;
        // data to be sent along newly created NFT when transfered to recipientNFT (sent to IERC721Receiver callback)
        bytes returnData;
        // hook address for the pool (optional)
        address hook;
        // hook data (optional)
        bytes mintHookData;
    }

    /// @notice Params for swapAndIncreaseLiquidity() function
    struct SwapAndIncreaseLiquidityParams {
        uint256 tokenId;
        // how much is provided of token0 and token1
        uint256 amount0;
        uint256 amount1;
        address recipient; // recipient of leftover tokens
        uint256 deadline;
        // source token for swaps (maybe either address(0), token0, token1 or another token)
        // if swapSourceToken is another token than token0 or token1 -> amountIn0 + amountIn1 of swapSourceToken are expected to be available
        Currency swapSourceToken;
        // if swapSourceToken needs to be swapped to token0 - set values
        uint256 amountIn0;
        uint256 amountOut0Min;
        bytes swapData0; // encoded data for swap (0x or universal router)
        // if swapSourceToken needs to be swapped to token1 - set values
        uint256 amountIn1;
        uint256 amountOut1Min;
        bytes swapData1; // encoded data for swap (0x or universal router)
        // min amount to be added after swap
        uint256 amountAddMin0;
        uint256 amountAddMin1;
        // hook data for all operations which decrease liquidity (optional)
        bytes decreaseLiquidityHookData;
        // hook data for all operations which increase liquidity (optional)
        bytes increaseLiquidityHookData;
    }

    /// @notice Constructor
    /// @param _positionManager Uniswap v4 position manager
    /// @param _universalRouter Uniswap Universal Router (for v3/v2 swaps)
    /// @param _zeroxAllowanceHolder 0x Protocol AllowanceHolder contract
    /// @param _permit2 Permit2 contract
    constructor(
        IPositionManager _positionManager,
        address _universalRouter,
        address _zeroxAllowanceHolder,
        IPermit2 _permit2
    ) Swapper(_positionManager, _universalRouter, _zeroxAllowanceHolder) Ownable(msg.sender) {
        permit2 = _permit2;
    }

    /// @notice Execute instruction accessing approved NFT instead of direct safeTransferFrom call from owner
    /// @dev This function can only be called by the position manager after NFT approval.
    ///      It decreases liquidity, collects fees, and executes the requested action (compound fees, change range, or withdraw and swap).
    /// @param tokenId The token ID of the Uniswap V4 position NFT to process
    /// @param instructions The instructions struct containing all parameters for the operation
    /// @return newTokenId The ID of the newly created position (only set if whatToDo is CHANGE_RANGE, otherwise 0)
    function execute(uint256 tokenId, Instructions memory instructions) external returns (uint256 newTokenId) {
        _validateCaller(positionManager, tokenId);
        newTokenId = _executeGuarded(tokenId, instructions);
    }

    /// @dev Shared by the public entry (after the caller check) and the safe-transfer callback, whose
    ///      authority is the transfer itself: the callback runs against the token it just received.
    function _executeGuarded(uint256 tokenId, Instructions memory instructions) internal returns (uint256 newTokenId) {
        if (executing) {
            revert Reentrancy();
        }
        executing = true;

        newTokenId = _execute(tokenId, instructions);

        executing = false;
    }

    function _execute(uint256 tokenId, Instructions memory instructions) internal returns (uint256 newTokenId) {
        // a remint claim in the mint / increase hookData may only name the token this call is draining
        _checkRemintClaim(instructions.increaseLiquidityHookData, tokenId);

        // Get position info from V4 PositionManager
        (PoolKey memory poolKey,) = positionManager.getPoolAndPositionInfo(tokenId);

        // Decrease liquidity and collect fees/tokens
        (uint256 amount0, uint256 amount1) = _decreaseLiquidity(
            tokenId,
            instructions.liquidity,
            instructions.amountRemoveMin0,
            instructions.amountRemoveMin1,
            instructions.deadline,
            instructions.decreaseLiquidityHookData
        );

        // Validate sufficient tokens for swaps
        if (amount0 < instructions.amountIn0 || amount1 < instructions.amountIn1) {
            revert AmountError();
        }

        // Execute the requested action
        if (instructions.whatToDo == WhatToDo.COMPOUND_FEES) {
            _executeCompoundFees(tokenId, poolKey, amount0, amount1, instructions);
        } else if (instructions.whatToDo == WhatToDo.CHANGE_RANGE) {
            newTokenId = _executeChangeRange(tokenId, poolKey, amount0, amount1, instructions);
        } else if (instructions.whatToDo == WhatToDo.WITHDRAW_AND_COLLECT_AND_SWAP) {
            _executeWithdrawAndSwap(tokenId, poolKey, amount0, amount1, instructions);
        } else {
            revert NotSupportedWhatToDo();
        }
    }

    /// @notice Execute compound fees operation - swap tokens and increase liquidity
    function _executeCompoundFees(
        uint256 tokenId,
        PoolKey memory poolKey,
        uint256 amount0,
        uint256 amount1,
        Instructions memory instructions
    ) internal {
        uint128 liquidity;
        (
            Currency swapSource,
            uint256 amountIn0,
            uint256 amountOut0Min,
            bytes memory swapData0,
            uint256 amountIn1,
            uint256 amountOut1Min,
            bytes memory swapData1
        ) = _getSwapParams(poolKey, instructions);

        SwapAndIncreaseLiquidityParams memory increaseParams = _buildSwapAndIncreaseParams(
            tokenId,
            instructions,
            amount0,
            amount1,
            swapSource,
            amountIn0,
            amountOut0Min,
            swapData0,
            amountIn1,
            amountOut1Min,
            swapData1
        );

        (liquidity, amount0, amount1) = _swapAndIncrease(increaseParams, poolKey.currency0, poolKey.currency1);

        emit CompoundFees(tokenId, liquidity, amount0, amount1);
    }

    /// @dev Helper to build SwapAndIncreaseLiquidityParams - extracted to reduce stack depth
    function _buildSwapAndIncreaseParams(
        uint256 tokenId,
        Instructions memory instructions,
        uint256 amount0,
        uint256 amount1,
        Currency swapSource,
        uint256 amountIn0,
        uint256 amountOut0Min,
        bytes memory swapData0,
        uint256 amountIn1,
        uint256 amountOut1Min,
        bytes memory swapData1
    ) internal pure returns (SwapAndIncreaseLiquidityParams memory params) {
        params.tokenId = tokenId;
        params.amount0 = amount0;
        params.amount1 = amount1;
        params.recipient = instructions.recipient;
        params.deadline = instructions.deadline;
        params.swapSourceToken = swapSource;
        params.amountIn0 = amountIn0;
        params.amountOut0Min = amountOut0Min;
        params.swapData0 = swapData0;
        params.amountIn1 = amountIn1;
        params.amountOut1Min = amountOut1Min;
        params.swapData1 = swapData1;
        params.amountAddMin0 = instructions.amountAddMin0;
        params.amountAddMin1 = instructions.amountAddMin1;
        params.decreaseLiquidityHookData = bytes("");
        params.increaseLiquidityHookData = instructions.increaseLiquidityHookData;
    }

    /// @notice Execute change range operation - swap tokens and mint new position
    function _executeChangeRange(
        uint256 tokenId,
        PoolKey memory poolKey,
        uint256 amount0,
        uint256 amount1,
        Instructions memory instructions
    ) internal returns (uint256 newTokenId) {
        uint128 liquidity;
        (
            Currency swapSource,
            uint256 amountIn0,
            uint256 amountOut0Min,
            bytes memory swapData0,
            uint256 amountIn1,
            uint256 amountOut1Min,
            bytes memory swapData1
        ) = _getSwapParams(poolKey, instructions);

        SwapAndMintParams memory mintParams = _buildSwapAndMintParams(
            poolKey,
            instructions,
            amount0,
            amount1,
            swapSource,
            amountIn0,
            amountOut0Min,
            swapData0,
            amountIn1,
            amountOut1Min,
            swapData1
        );

        (newTokenId, liquidity, amount0, amount1) = _swapAndMint(mintParams);

        // @custom:accepted-risk AUDIT-ACCEPTED-NONVAULT-REMINT-AUTOMATION-LOSS
        // A range change made directly by a position owner (not through `V4Vault.transform`) carries
        // RevertHook automation to the replacement only when the caller opts in: this contract
        // forwards `increaseLiquidityHookData` as the mint hookData, and a tagged value naming the old
        // token id (`abi.encodePacked(REMINT_MIGRATION_TAG, tokenId)`) makes the hook migrate config, swap protection,
        // carried fee and triggers under the same ERC721 authority that allowed this removal (see
        // RevertHookAutoLeverageActions.afterAddLiquidity). Without it the new token starts with no
        // position config and no triggers, and the owner re-enables automation with
        // `setPositionConfig`. That default is accepted as fail-safe rather than made implicit:
        //   - the outcome is "no automation", never automation running against the wrong position;
        //   - the owner initiated the remint and ends up holding both NFTs, so nothing becomes
        //     unreachable - this contract never burns the old token, and its config plus any
        //     auto-lend ERC4626 shares stay addressable. The recorded depositor can force
        //     exit using the old token ID even after transferring that NFT.
        //   - the drained old position has its triggers removed and is deactivated by the hook's
        //     `afterRemoveLiquidity`, so no stale nodes are left in the pool's tick lists.
        // Vault-held positions are the case that must not silently lose protection, because the
        // loan moves to the replacement; that is why only that path is wired through the hook.
        emit ChangeRange(tokenId, newTokenId, liquidity, amount0, amount1);
    }

    /// @dev Helper to build SwapAndMintParams - extracted to reduce stack depth
    function _buildSwapAndMintParams(
        PoolKey memory poolKey,
        Instructions memory instructions,
        uint256 amount0,
        uint256 amount1,
        Currency swapSource,
        uint256 amountIn0,
        uint256 amountOut0Min,
        bytes memory swapData0,
        uint256 amountIn1,
        uint256 amountOut1Min,
        bytes memory swapData1
    ) internal pure returns (SwapAndMintParams memory params) {
        params.token0 = poolKey.currency0;
        params.token1 = poolKey.currency1;
        params.fee = instructions.fee;
        params.tickSpacing = instructions.tickSpacing;
        params.tickLower = instructions.tickLower;
        params.tickUpper = instructions.tickUpper;
        params.amount0 = amount0;
        params.amount1 = amount1;
        params.recipient = instructions.recipient;
        params.recipientNFT = instructions.recipientNFT;
        params.deadline = instructions.deadline;
        params.swapSourceToken = swapSource;
        params.amountIn0 = amountIn0;
        params.amountOut0Min = amountOut0Min;
        params.swapData0 = swapData0;
        params.amountIn1 = amountIn1;
        params.amountOut1Min = amountOut1Min;
        params.swapData1 = swapData1;
        params.amountAddMin0 = instructions.amountAddMin0;
        params.amountAddMin1 = instructions.amountAddMin1;
        params.returnData = instructions.swapAndMintReturnData;
        params.hook = instructions.hook;
        params.mintHookData = instructions.increaseLiquidityHookData;
    }

    /// @dev Helper to build SwapAndMintParams for _swapAndIncrease - extracted to reduce stack depth
    function _buildSwapAndMintParamsForIncrease(
        SwapAndIncreaseLiquidityParams memory params,
        Currency token0,
        Currency token1
    ) internal pure returns (SwapAndMintParams memory mintParams) {
        mintParams.token0 = token0;
        mintParams.token1 = token1;
        mintParams.fee = 0;
        mintParams.tickSpacing = 0;
        mintParams.tickLower = 0;
        mintParams.tickUpper = 0;
        mintParams.amount0 = params.amount0;
        mintParams.amount1 = params.amount1;
        mintParams.recipient = params.recipient;
        mintParams.recipientNFT = params.recipient;
        mintParams.deadline = params.deadline;
        mintParams.swapSourceToken = params.swapSourceToken;
        mintParams.amountIn0 = params.amountIn0;
        mintParams.amountOut0Min = params.amountOut0Min;
        mintParams.swapData0 = params.swapData0;
        mintParams.amountIn1 = params.amountIn1;
        mintParams.amountOut1Min = params.amountOut1Min;
        mintParams.swapData1 = params.swapData1;
        mintParams.amountAddMin0 = params.amountAddMin0;
        mintParams.amountAddMin1 = params.amountAddMin1;
        mintParams.returnData = bytes("");
        mintParams.hook = address(0);
        mintParams.mintHookData = bytes("");
    }

    /// @notice Gets swap parameters based on target token direction
    /// @dev Extracts the common swap parameter logic from instructions
    /// The swap params in SwapAndMintParams/SwapAndIncreaseLiquidityParams are:
    /// - amountIn0/amountOut0Min/swapData0: for swapping TO token0
    /// - amountIn1/amountOut1Min/swapData1: for swapping TO token1
    function _getSwapParams(PoolKey memory poolKey, Instructions memory instructions)
        internal
        pure
        returns (
            Currency swapSource,
            uint256 amountIn0,
            uint256 amountOut0Min,
            bytes memory swapData0,
            uint256 amountIn1,
            uint256 amountOut1Min,
            bytes memory swapData1
        )
    {
        Currency targetToken = instructions.targetToken;

        // When targetToken is currency0, we swap FROM currency1 TO get more currency0
        // So we use instructions' token1 swap params (which define swap from token1)
        // and place them in amountIn0/swapData0 (swap TO token0 params in the struct)
        if (targetToken == poolKey.currency0) {
            swapSource = poolKey.currency1;
            // Swap from currency1 to get currency0 - use amountIn1/swapData1 from instructions
            // but place into amountIn0/swapData0 slots (which are "swap TO token0" params)
            amountIn0 = instructions.amountIn1;
            amountOut0Min = instructions.amountOut1Min;
            swapData0 = instructions.swapData1;
        } else if (targetToken == poolKey.currency1) {
            swapSource = poolKey.currency0;
            // Swap from currency0 to get currency1 - use amountIn0/swapData0 from instructions
            // but place into amountIn1/swapData1 slots (which are "swap TO token1" params)
            amountIn1 = instructions.amountIn0;
            amountOut1Min = instructions.amountOut0Min;
            swapData1 = instructions.swapData0;
        } else {
            swapSource = CurrencyLibrary.ADDRESS_ZERO;
        }
    }

    /// @notice Execute withdraw, collect and swap operation
    function _executeWithdrawAndSwap(
        uint256 tokenId,
        PoolKey memory poolKey,
        uint256 amount0,
        uint256 amount1,
        Instructions memory instructions
    ) internal {
        uint256 targetAmount;
        Currency targetToken = instructions.targetToken;

        // Swap token0 to target if needed
        if (!(poolKey.currency0 == targetToken)) {
            (uint256 amountInDelta, uint256 amountOutDelta) = _routerSwap(
                Swapper.RouterSwapParams(
                    poolKey.currency0,
                    targetToken,
                    instructions.amountIn0,
                    instructions.amountOut0Min,
                    instructions.swapData0
                )
            );
            // Return any leftover token0
            if (amountInDelta < amount0) {
                poolKey.currency0.transfer(instructions.recipient, amount0 - amountInDelta);
            }
            targetAmount += amountOutDelta;
        } else {
            targetAmount += amount0;
        }

        // Swap token1 to target if needed
        if (!(poolKey.currency1 == targetToken)) {
            (uint256 amountInDelta, uint256 amountOutDelta) = _routerSwap(
                Swapper.RouterSwapParams(
                    poolKey.currency1,
                    targetToken,
                    instructions.amountIn1,
                    instructions.amountOut1Min,
                    instructions.swapData1
                )
            );
            // Return any leftover token1
            if (amountInDelta < amount1) {
                poolKey.currency1.transfer(instructions.recipient, amount1 - amountInDelta);
            }
            targetAmount += amountOutDelta;
        } else {
            targetAmount += amount1;
        }

        // Transfer complete target amount to recipient
        if (targetAmount > 0) {
            targetToken.transfer(instructions.recipient, targetAmount);
        }

        emit WithdrawAndCollectAndSwap(tokenId, instructions.liquidity, Currency.unwrap(targetToken), targetAmount);
    }

    /// @notice ERC721 callback function. Called on safeTransferFrom and does manipulation as configured in encoded Instructions parameter.
    /// @dev At the end the NFT (and any newly minted NFT) is returned to sender. The leftover tokens are sent to instructions.recipient.
    ///      Only accepts NFTs from the position manager contract.
    /// @param from The address which previously owned the token
    /// @param tokenId The token ID being transferred
    /// @param data Encoded Instructions struct containing operation parameters
    /// @return The function selector to confirm successful receipt
    function onERC721Received(
        address,
        /*operator*/
        address from,
        uint256 tokenId,
        bytes calldata data
    )
        external
        override
        returns (bytes4)
    {
        // only Uniswap v4 NFTs allowed
        if (msg.sender != address(positionManager)) {
            revert WrongContract();
        }

        // not allowed to send to itself
        if (from == address(this)) {
            revert SelfSend();
        }

        Instructions memory instructions = abi.decode(data, (Instructions));

        // the transfer that triggered this callback is the authority: it executes only against the token
        // just received (and never through the public caller check, which does not treat custody as authority)
        _executeGuarded(tokenId, instructions);

        IERC721(address(positionManager)).safeTransferFrom(address(this), from, tokenId, instructions.returnData);

        return IERC721Receiver.onERC721Received.selector;
    }

    /// @notice Swaps amountIn of tokenIn for tokenOut - returning at least minAmountOut
    /// @dev Any leftover tokenIn that wasn't swapped is returned to the recipient.
    /// @param params Swap configuration containing tokenIn, tokenOut, amountIn, minAmountOut, recipient, and swapData
    /// @return amountOut The output amount of tokenOut received from the swap
    function swap(SwapParamsV4 calldata params) external payable returns (uint256 amountOut) {
        if (params.tokenIn == params.tokenOut) {
            revert SameToken();
        }

        _prepareAddApproved(
            params.tokenIn, CurrencyLibrary.ADDRESS_ZERO, CurrencyLibrary.ADDRESS_ZERO, params.amountIn, 0, 0
        );

        uint256 amountInDelta;
        (amountInDelta, amountOut) = _routerSwap(
            Swapper.RouterSwapParams(
                params.tokenIn, params.tokenOut, params.amountIn, params.minAmountOut, params.swapData
            )
        );

        // send swapped amount of tokenOut
        if (amountOut > 0) {
            params.tokenOut.transfer(params.recipient, amountOut);
        }

        // if not all was swapped - return leftovers of tokenIn
        uint256 leftOver = params.amountIn - amountInDelta;
        if (leftOver > 0) {
            params.tokenIn.transfer(params.recipient, leftOver);
        }
    }

    /// @notice Does 1 or 2 swaps from swapSourceToken to token0 and token1 and adds as much as possible liquidity to a newly minted position
    /// @dev Newly minted NFT is sent to recipientNFT and leftover tokens are sent to recipient.
    ///      The swapSourceToken can be token0, token1, or a third token. If it's a third token, two swaps are performed.
    /// @param params Swap and mint configuration containing pool parameters, amounts, swap parameters, and recipient addresses
    /// @return tokenId The ID of the token that represents the minted position
    /// @return liquidity The amount of liquidity added to the position
    /// @return amount0 The amount of token0 actually added to the position
    /// @return amount1 The amount of token1 actually added to the position
    function swapAndMint(SwapAndMintParams calldata params)
        external
        payable
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        if (params.token0 == params.token1) {
            revert SameToken();
        }
        // permissionless mint: nothing here authorizes the caller on any existing position
        _checkRemintClaim(params.mintHookData, 0);

        _prepareAddApproved(
            params.token0,
            params.token1,
            params.swapSourceToken,
            params.amount0,
            params.amount1,
            params.amountIn0 + params.amountIn1
        );

        (tokenId, liquidity, amount0, amount1) = _swapAndMint(params);
    }

    /// @notice Does 1 or 2 swaps from swapSourceToken to token0 and token1 and adds as much as possible liquidity
    /// @dev First collects fees from the position, then performs swaps and adds liquidity.
    ///      Sends any leftover tokens to recipient. The swapSourceToken can be token0, token1, or a third token.
    /// @param params Swap and increase liquidity configuration containing tokenId, amounts, swap parameters, and recipient
    /// @return liquidity The amount of liquidity added to the position
    /// @return amount0 The amount of token0 actually added to the position
    /// @return amount1 The amount of token1 actually added to the position
    function swapAndIncreaseLiquidity(SwapAndIncreaseLiquidityParams memory params)
        external
        payable
        returns (uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        // Only the position owner (direct or via vault transform) may operate on the position.
        // Without this, anyone could call this on a position that granted V4Utils a standing
        // approval, collect its fees, and redirect leftovers to an arbitrary recipient (H-1).
        _validateCaller(positionManager, params.tokenId);
        // an increase replaces nothing: a remint claim has no token this caller is draining
        _checkRemintClaim(params.increaseLiquidityHookData, 0);

        if (executing) {
            revert Reentrancy();
        }
        executing = true;

        // first fees must be removed
        (uint256 fees0, uint256 fees1) =
            _decreaseLiquidity(params.tokenId, 0, 0, 0, params.deadline, params.decreaseLiquidityHookData);

        // Get position info from V4 PositionManager
        (PoolKey memory poolKey,) = positionManager.getPoolAndPositionInfo(params.tokenId);

        _prepareAddApproved(
            poolKey.currency0,
            poolKey.currency1,
            params.swapSourceToken,
            params.amount0,
            params.amount1,
            params.amountIn0 + params.amountIn1
        );

        // if native token special handling - see _decreaseLiquidity()
        params.amount0 = params.amount0 + fees0;
        params.amount1 = params.amount1 + fees1;

        (liquidity, amount0, amount1) = _swapAndIncrease(params, poolKey.currency0, poolKey.currency1);

        executing = false;
    }

    // Internal helper functions

    /// @dev Refuses a tagged remint claim unless it names `allowedOldTokenId` (0: no claim allowed). The hook
    ///      only checks that the locker is approved on the old token, and this contract is the locker for
    ///      every caller: without this, anyone could claim the automation of a drained position whose owner
    ///      once approved this contract (a normal post-range-change state) through the permissionless mint
    ///      (V4LE-9). Untagged hookData is passed through untouched.
    function _checkRemintClaim(bytes memory hookData, uint256 allowedOldTokenId) internal pure {
        if (hookData.length != 36 || bytes4(hookData) != REMINT_MIGRATION_TAG) {
            return;
        }
        uint256 claimed;
        assembly ("memory-safe") {
            claimed := mload(add(hookData, 36))
        }
        if (allowedOldTokenId == 0 || claimed != allowedOldTokenId) {
            revert Unauthorized();
        }
    }

    function _prepareAddApproved(
        Currency token0,
        Currency token1,
        Currency otherToken,
        uint256 amount0,
        uint256 amount1,
        uint256 amountOther
    ) internal {
        // Process each token
        _prepareAddApprovedToken(token0, amount0);
        _prepareAddApprovedToken(token1, amount1);
        if (!(otherToken == token0) && !(otherToken == token1)) {
            _prepareAddApprovedToken(otherToken, amountOther);
        }
        // if msg.value > 0, then one of the tokens must be ether with amount > 0
        if (
            msg.value > 0 && !(token0.isAddressZero() && amount0 > 0) && !(token1.isAddressZero() && amount1 > 0)
                && !(otherToken.isAddressZero() && amountOther > 0)
        ) {
            revert NoEtherToken();
        }
    }

    function _prepareAddApprovedToken(Currency token, uint256 amount) internal {
        if (amount == 0) return;

        if (!token.isAddressZero()) {
            SafeERC20.safeTransferFrom(IERC20(Currency.unwrap(token)), msg.sender, address(this), amount);
        } else {
            if (msg.value != amount) {
                revert IncorrectNativeBalance();
            }
        }
    }

    // swap and mint logic
    function _swapAndMint(SwapAndMintParams memory params)
        internal
        returns (uint256 tokenId, uint128 liquidity, uint256 added0, uint256 added1)
    {
        (uint256 total0, uint256 total1) = _swapAndPrepareAmounts(params);

        // V4 uses different approach - need to create PoolKey and use modifyLiquidities
        PoolKey memory poolKey = PoolKey({
            currency0: params.token0,
            currency1: params.token1,
            fee: params.fee,
            tickSpacing: params.tickSpacing, // Use dynamic tickSpacing from params
            hooks: IHooks(params.hook) // Use hook from params
        });

        uint256 pmNativeBefore = _pmNativeBefore(NativeAssetLib.balanceIfNative(params.token0, params.token1));
        (tokenId, liquidity) = _mintPosition(poolKey, params, total0, total1);

        // Transfer NFT to recipient (with optional return data)
        // @custom:accepted-risk AUDIT-ACCEPTED-SAFE-TRANSFER-BEFORE-REFUND
        // The ERC721 callback happens before leftover accounting. These public helpers
        // intentionally use whole-balance accounting and are expected to finish empty.
        IERC721(address(positionManager))
            .safeTransferFrom(address(this), params.recipientNFT, tokenId, params.returnData);

        // Whole-balance accounting is intentional here: these helpers are expected to end each
        // successful call with no retained token balances, so final balances represent the
        // complete leftover amounts to return to the caller.
        // Calculate consumption and return leftovers
        uint256 finalBalance0 = poolKey.currency0.balanceOfSelf();
        uint256 finalBalance1 = poolKey.currency1.balanceOfSelf();

        // Calculate amounts actually added
        added0 = _amountSpent(poolKey.currency0, total0, finalBalance0, pmNativeBefore);
        added1 = _amountSpent(poolKey.currency1, total1, finalBalance1, pmNativeBefore);

        // Check minimum amounts were added
        if (added0 < params.amountAddMin0) {
            revert InsufficientAmountAdded();
        }
        if (added1 < params.amountAddMin1) {
            revert InsufficientAmountAdded();
        }

        emit SwapAndMint(tokenId, liquidity, added0, added1);

        // Return leftover tokens
        if (finalBalance0 > 0) {
            params.token0.transfer(params.recipient, finalBalance0);
        }
        if (finalBalance1 > 0) {
            params.token1.transfer(params.recipient, finalBalance1);
        }
    }

    /// @notice Mints a new position with the specified parameters
    /// @param poolKey The pool key for the position
    /// @param params The parameters for the minting
    /// @param total0 The amount of token0 to add
    /// @param total1 The amount of token1 to add
    /// @return tokenId The ID of the newly minted position
    /// @return liquidity The amount of liquidity added
    function _mintPosition(PoolKey memory poolKey, SwapAndMintParams memory params, uint256 total0, uint256 total1)
        internal
        returns (uint256 tokenId, uint128 liquidity)
    {
        uint256 nativeValue = NativeAssetLib.balanceIfNative(params.token0, params.token1);
        (bytes memory actions, bytes[] memory paramsArray) =
            _buildActionsForIncreasingLiquidity(uint8(Actions.MINT_POSITION), params.token0, params.token1, nativeValue);

        // Calculate liquidity from amounts
        liquidity = _calculateLiquidity(params.tickLower, params.tickUpper, poolKey, total0, total1);

        paramsArray[0] = abi.encode(
            poolKey,
            params.tickLower,
            params.tickUpper,
            liquidity, // liquidity
            total0, // amount0Max
            total1, // amount1Max
            address(this), // recipient
            params.mintHookData // hookData
        );

        positionManager.modifyLiquidities{value: nativeValue}(
            abi.encode(actions, paramsArray), params.deadline
        );

        // Get the newly minted token ID
        tokenId = positionManager.nextTokenId() - 1;
    }

    // swap and increase logic
    // this method needs that fees are already removed from the position
    function _swapAndIncrease(SwapAndIncreaseLiquidityParams memory params, Currency token0, Currency token1)
        internal
        returns (uint128 liquidity, uint256 added0, uint256 added1)
    {
        SwapAndMintParams memory swapParams = _buildSwapAndMintParamsForIncrease(params, token0, token1);
        (uint256 total0, uint256 total1) = _swapAndPrepareAmounts(swapParams);

        // Get position info to determine currencies for TAKE_PAIR
        (PoolKey memory poolKey, PositionInfo info) = positionManager.getPoolAndPositionInfo(params.tokenId);

        // Build actions for native ETH if needed
        uint256 nativeValue = NativeAssetLib.balanceIfNative(poolKey.currency0, poolKey.currency1);
        (bytes memory actions, bytes[] memory paramsArray) =
            _buildActionsForIncreasingLiquidity(uint8(Actions.INCREASE_LIQUIDITY), poolKey.currency0, poolKey.currency1, nativeValue);

        // Calculate liquidity from amounts
        liquidity = _calculateLiquidity(info.tickLower(), info.tickUpper(), poolKey, total0, total1);

        paramsArray[0] = abi.encode(params.tokenId, liquidity, total0, total1, params.increaseLiquidityHookData);

        uint256 pmNativeBefore = _pmNativeBefore(nativeValue);
        positionManager.modifyLiquidities{value: nativeValue}(
            abi.encode(actions, paramsArray), params.deadline
        );

        // Whole-balance accounting is intentional here: these helpers are expected to end each
        // successful call with no retained token balances, so final balances represent the
        // complete leftover amounts to return to the caller.
        // Calculate consumption and return leftovers
        {
            uint256 finalBalance0 = poolKey.currency0.balanceOfSelf();
            uint256 finalBalance1 = poolKey.currency1.balanceOfSelf();

            // Calculate amounts actually added
            added0 = _amountSpent(poolKey.currency0, total0, finalBalance0, pmNativeBefore);
            added1 = _amountSpent(poolKey.currency1, total1, finalBalance1, pmNativeBefore);

            // Check minimum amounts were added
            if (added0 < params.amountAddMin0) {
                revert InsufficientAmountAdded();
            }
            if (added1 < params.amountAddMin1) {
                revert InsufficientAmountAdded();
            }

            emit SwapAndIncreaseLiquidity(params.tokenId, liquidity, added0, added1);

            // Return leftover tokens
            if (finalBalance0 > 0) {
                token0.transfer(params.recipient, finalBalance0);
            }
            if (finalBalance1 > 0) {
                token1.transfer(params.recipient, finalBalance1);
            }
        }
    }

    // swaps available tokens and prepares max amounts to be added to positionManager
    function _swapAndPrepareAmounts(SwapAndMintParams memory params) internal returns (uint256 total0, uint256 total1) {
        Currency swapSource = params.swapSourceToken;
        if (swapSource == params.token0) {
            if (params.amount0 < params.amountIn1) {
                revert AmountError();
            }
            _routerSwap(
                Swapper.RouterSwapParams(
                    params.token0, params.token1, params.amountIn1, params.amountOut1Min, params.swapData1
                )
            );
        } else if (swapSource == params.token1) {
            if (params.amount1 < params.amountIn0) {
                revert AmountError();
            }

            _routerSwap(
                Swapper.RouterSwapParams(
                    params.token1, params.token0, params.amountIn0, params.amountOut0Min, params.swapData0
                )
            );
        } else {
            (uint256 amountInDelta0,) = _routerSwap(
                Swapper.RouterSwapParams(
                    swapSource, params.token0, params.amountIn0, params.amountOut0Min, params.swapData0
                )
            );
            (uint256 amountInDelta1,) = _routerSwap(
                Swapper.RouterSwapParams(
                    swapSource, params.token1, params.amountIn1, params.amountOut1Min, params.swapData1
                )
            );

            // return third token leftover if any
            uint256 leftOver = params.amountIn0 + params.amountIn1 - amountInDelta0 - amountInDelta1;

            if (leftOver > 0) {
                swapSource.transfer(params.recipient, leftOver);
            }
        }

        total0 = params.token0.balanceOfSelf();
        total1 = params.token1.balanceOfSelf();

        _handleApproval(permit2, params.token0, total0);
        _handleApproval(permit2, params.token1, total1);
    }
}
