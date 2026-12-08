// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {AutoExit} from "./AutoExit.sol";
import {SafeERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IPermit2} from "@uniswap/v4-periphery/lib/permit2/src/interfaces/IPermit2.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";

import {IV4Oracle} from "../oracle/interfaces/IV4Oracle.sol";
import {AutoLendLib} from "../shared/planning/AutoLendLib.sol";
import {Automator} from "./Automator.sol";

/// @title AutoLend
/// @notice When a position goes out of range, removes all liquidity and deposits idle token into ERC4626 vault.
/// When near range again, withdraws and re-enters liquidity (or mints one-sided position if range changed too much).
/// Only supports non-vault-owned positions.
contract AutoLend is Automator {
    /// @notice A pool currency is a registered lend vault share token; executing on it could sweep custodied shares
    error ShareTokenPool();
    /// @notice The lend vault currently permits no redemption for this contract (`maxRedeem == 0`); retry later
    error NoRedeemableShares();

    event SetAutoLendVault(address indexed token, IERC4626 vault);
    event AutoLendDeposit(uint256 indexed tokenId, address token, uint256 amount, uint256 shares);
    event AutoLendWithdraw(uint256 indexed tokenId, uint256 newTokenId, address token, uint256 amount, uint256 shares);
    event AutoLendForceExit(uint256 indexed tokenId, address token, uint256 amount, uint256 shares);
    event PositionConfigured(
        uint256 indexed tokenId,
        bool isActive,
        int24 lowerTickZone,
        int24 upperTickZone,
        int24 lowerTickZoneWithdraw,
        int24 upperTickZoneWithdraw,
        uint64 maxRewardX64
    );

    struct PositionConfig {
        bool isActive;
        int24 lowerTickZone;
        int24 upperTickZone;
        int24 lowerTickZoneWithdraw;
        int24 upperTickZoneWithdraw;
        uint64 maxRewardX64;
    }

    AutoExit public immutable autoExit;
    error ActiveAutoExit();
    error PartialRemintClaim();

    function supportsVaultRemint() external pure override returns (bool) { return false; }

    struct LendState {
        address lentToken;
        uint256 shares;
        uint256 amount;
        address vault;
        uint64 rewardX64;
    }

    /// @notice Owner-configured ERC4626 vaults per token address
    mapping(address => IERC4626) public autoLendVaults;

    /// @notice Tracks active lend positions referencing each vault (vault token == share token)
    mapping(address => uint256) public vaultPositionCount;

    /// @notice Set of all addresses ever registered as lend vaults (never cleared)
    mapping(address => bool) public isKnownVault;

    /// @notice Total vault shares held on behalf of lent positions, per vault (share token)
    /// @dev Sum of `lendStates[*].shares` for each vault. Balance sweeps never touch this amount, so the
    /// shares custodied for one position can never be paid out as leftovers of another execution.
    mapping(address => uint256) public custodiedShares;

    /// @notice Per-position configuration
    mapping(uint256 => PositionConfig) public positionConfigs;

    /// @notice Per-position lending state
    mapping(uint256 => LendState) public lendStates;

    struct DepositParams {
        uint256 tokenId;
        uint256 amountRemoveMin0;
        uint256 amountRemoveMin1;
        uint256 deadline;
        bytes hookData;
        uint64 rewardX64;
    }

    struct WithdrawParams {
        uint256 tokenId;
        uint256 deadline;
        bytes hookData;
        uint64 rewardX64;
    }

    constructor(
        IPositionManager _positionManager,
        address _universalRouter,
        address _zeroxAllowanceHolder,
        IPermit2 _permit2,
        IV4Oracle _v4Oracle,
        address _operator,
        address protocolFeeRecipient_, AutoExit autoExit_
    )
        Automator(
            _positionManager,
            _universalRouter,
            _zeroxAllowanceHolder,
            _permit2,
            _v4Oracle,
            _operator,
            protocolFeeRecipient_
        )
    {
        if (address(autoExit_).code.length == 0 || autoExit_.positionManager() != _positionManager) revert InvalidConfig();
        autoExit = autoExit_;
    }

    /// @notice Owner configures which ERC4626 vault to use per token
    function setAutoLendVault(address token, IERC4626 vault) external onlyOwner {
        if (address(vault) != address(0)) {
            // Native ETH positions are wrapped to WETH before vault deposit.
            address expectedAsset = token == address(0) ? address(weth) : token;
            address vaultAsset;
            try vault.asset() returns (address assetAddress) {
                vaultAsset = assetAddress;
            } catch {
                revert InvalidConfig();
            }
            if (vaultAsset != expectedAsset) {
                revert InvalidConfig();
            }
        }
        autoLendVaults[token] = vault;
        if (address(vault) != address(0)) {
            isKnownVault[address(vault)] = true;
        }
        emit SetAutoLendVault(token, vault);
    }

    /// @notice Operator triggers deposit when position is out of range
    /// @dev Protocol fees are charged from LP fees only, not principal liquidity.
    function deposit(DepositParams calldata params) external nonReentrant {
        if (!operators[msg.sender]) {
            revert Unauthorized();
        }

        PositionConfig memory config = positionConfigs[params.tokenId];
        if (!config.isActive) {
            revert NotConfigured();
        }
        if (lendStates[params.tokenId].shares > 0) {
            revert InvalidConfig();
        }

        address posOwner = _requireNonVaultPosition(params.tokenId);
        if (autoExit.isActive(params.tokenId)) revert ActiveAutoExit();

        (PoolKey memory poolKey, PositionInfo positionInfo) = positionManager.getPoolAndPositionInfo(params.tokenId);
        _requireNoShareTokenPool(poolKey);
        (, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(poolKey));

        bool isAbove = _validateDepositTrigger(config, positionInfo.tickLower(), positionInfo.tickUpper(), currentTick);

        // Get full liquidity
        uint128 liquidity = positionManager.getPositionLiquidity(params.tokenId);
        if (liquidity == 0) {
            revert NoLiquidity();
        }

        // Collect fees first (decrease by 0), then remove all liquidity
        (uint256 feeAmount0, uint256 feeAmount1) =
            _decreaseLiquidity(params.tokenId, 0, 0, 0, params.deadline, params.hookData);
        (uint256 liquidityAmount0, uint256 liquidityAmount1) = _decreaseLiquidity(
            params.tokenId,
            liquidity,
            params.amountRemoveMin0,
            params.amountRemoveMin1,
            params.deadline,
            params.hookData
        );

        uint256 amount0 = feeAmount0 + liquidityAmount0;
        uint256 amount1 = feeAmount1 + liquidityAmount1;

        if (params.rewardX64 > config.maxRewardX64) {
            revert ExceedsMaxReward();
        }

        uint256 protocolFee0;
        uint256 protocolFee1;
        (amount0, amount1, protocolFee0, protocolFee1) =
            _quoteProtocolFees(feeAmount0, feeAmount1, amount0, amount1, true, params.rewardX64);
        amount0 = _netBalanceAfterReserved(poolKey.currency0, protocolFee0);
        amount1 = _netBalanceAfterReserved(poolKey.currency1, protocolFee1);

        // Determine idle token (token0 if tick below range, token1 if above)
        Currency idleToken = isAbove ? poolKey.currency1 : poolKey.currency0;
        uint256 idleAmount = isAbove ? amount1 : amount0;

        address idleTokenAddr = Currency.unwrap(idleToken);
        IERC4626 lendVault = _resolveAutoLendVault(idleToken);

        // Deposit into ERC4626 vault (wrap native ETH to WETH first if needed)
        address depositTokenAddr = idleTokenAddr;
        if (idleToken.isAddressZero()) {
            weth.deposit{value: idleAmount}();
            depositTokenAddr = address(weth);
        }
        SafeERC20.forceApprove(IERC20(depositTokenAddr), address(lendVault), idleAmount);
        uint256 shares = lendVault.deposit(idleAmount, address(this));
        SafeERC20.forceApprove(IERC20(depositTokenAddr), address(lendVault), 0);
        if (shares == 0) {
            revert InvalidConfig();
        }

        lendStates[params.tokenId] =
            LendState({lentToken: idleTokenAddr, shares: shares, amount: idleAmount, vault: address(lendVault), rewardX64: config.maxRewardX64});
        vaultPositionCount[address(lendVault)]++;
        custodiedShares[address(lendVault)] += shares;

        _sendProtocolFees(poolKey.currency0, poolKey.currency1, protocolFee0, protocolFee1);
        _sendSweepableBalances(posOwner, poolKey.currency0, poolKey.currency1);

        emit AutoLendDeposit(params.tokenId, idleTokenAddr, idleAmount, shares);
    }

    /// @notice Operator triggers withdrawal when position is near range again
    /// @dev Protocol fees are charged from generated vault yield only.
    function withdraw(WithdrawParams calldata params) external nonReentrant {
        if (!operators[msg.sender]) {
            revert Unauthorized();
        }

        LendState memory state = lendStates[params.tokenId];
        if (state.shares == 0) {
            revert NotConfigured();
        }

        PositionConfig memory config = positionConfigs[params.tokenId];
        // deactivation revokes the operator's authority for both strategy legs; the owner-only
        // forceExit remains the recovery path for an already-lent position
        if (!config.isActive) {
            revert NotConfigured();
        }
        // the re-entry mint / increase forwards this hookData: a hook remint claim may only name this position
        _checkRemintClaim(params.hookData, params.tokenId);

        address posOwner = _requireNonVaultPosition(params.tokenId);

        (PoolKey memory poolKey, PositionInfo positionInfo) = positionManager.getPoolAndPositionInfo(params.tokenId);
        _requireNoShareTokenPool(poolKey);
        int24 tickLower = positionInfo.tickLower();
        int24 tickUpper = positionInfo.tickUpper();
        (uint160 sqrtPriceX96, int24 currentTick,,) = StateLibrary.getSlot0(poolManager, PoolIdLibrary.toId(poolKey));

        bool isToken0Lent =
            _validateWithdrawTrigger(config, poolKey.currency0, state.lentToken, tickLower, tickUpper, currentTick);

        // A compliant ERC4626 vault may cap maxRedeem below the balance (withdrawal limit, cooldown,
        // queue). Redeem what it permits now and keep the rest custodied for a later withdraw or the
        // owner's forceExit instead of asking for everything and reverting (V4LE-96).
        uint256 sharesToRedeem = _redeemableShares(state);
        if (sharesToRedeem == 0) {
            revert NoRedeemableShares();
        }
        uint256 principalRedeemed = _principalFor(state, sharesToRedeem);

        // @custom:accepted-risk AUDIT-ACCEPTED-AUTOLEND-REDEEM-FLOOR
        // Standalone AutoLend withdraw accepts current ERC4626 redeem value without a
        // minimum-assets guard; operator/vault selection is trusted for this path.
        custodiedShares[state.vault] -= sharesToRedeem;
        uint256 redeemedAmount = IERC4626(state.vault).redeem(sharesToRedeem, address(this), address(this));

        if (params.rewardX64 > state.rewardX64) {
            revert ExceedsMaxReward();
        }

        Currency lendCurrency = Currency.wrap(state.lentToken);
        uint256 protocolFee;
        {
            uint256 yieldAmount = redeemedAmount > principalRedeemed ? redeemedAmount - principalRedeemed : 0;
            (redeemedAmount, protocolFee) = _calculateProtocolFee(redeemedAmount, yieldAmount, params.rewardX64);
        }

        // If lent token is native ETH (stored as WETH in vault), unwrap the full redeemed amount so
        // protocol fees and the re-entry amount are both handled in native ETH.
        if (state.lentToken == address(0)) {
            weth.withdraw(redeemedAmount + protocolFee);
        }

        uint256 newTokenId;
        (bool addToExisting, int24 newLower, int24 newUpper) =
            AutoLendLib.planOneSidedReentry(currentTick, poolKey.tickSpacing, tickLower, tickUpper, isToken0Lent);

        if (addToExisting) {
            _handleApproval(permit2, isToken0Lent ? poolKey.currency0 : poolKey.currency1, redeemedAmount);
            _increaseLiquidityOnExisting(
                params.tokenId,
                poolKey,
                positionInfo,
                isToken0Lent ? redeemedAmount : 0,
                isToken0Lent ? 0 : redeemedAmount,
                sqrtPriceX96,
                params.deadline,
                params.hookData
            );
        } else {
            (newLower, newUpper) = _normalizeRange(newLower, newUpper, poolKey.tickSpacing);
            if (newLower >= newUpper) {
                revert InvalidConfig();
            }
            _handleApproval(permit2, isToken0Lent ? poolKey.currency0 : poolKey.currency1, redeemedAmount);
            if (sharesToRedeem < state.shares && params.hookData.length == 36 && bytes4(params.hookData) == REMINT_MIGRATION_TAG) {
                revert PartialRemintClaim();
            }
            newTokenId = _mintOneSidedPosition(
                poolKey,
                newLower,
                newUpper,
                isToken0Lent ? redeemedAmount : 0,
                isToken0Lent ? 0 : redeemedAmount,
                sqrtPriceX96,
                params.deadline,
                params.hookData
            );
        }

        // Clear the lend state and release the vault reference only once every share is redeemed; a
        // residual stays recorded (and custodied) on this token so a later withdraw or forceExit can
        // still reach it.
        bool fullyRedeemed = sharesToRedeem == state.shares;
        if (fullyRedeemed) {
            vaultPositionCount[state.vault]--;
            delete lendStates[params.tokenId];
        } else {
            lendStates[params.tokenId].shares = state.shares - sharesToRedeem;
            lendStates[params.tokenId].amount = state.amount - principalRedeemed;
        }

        if (newTokenId > 0) {
            // Configuration must follow the migrated position. While a residual is outstanding the
            // original token keeps its config too: the operator's follow-up withdraw is gated on it.
            positionConfigs[newTokenId] = config;
            if (fullyRedeemed) {
                delete positionConfigs[params.tokenId];
            }
            // transferFrom avoids safeTransfer callback requirements on recipient contracts
            IERC721(address(positionManager)).transferFrom(address(this), posOwner, newTokenId);
        }

        _sendProtocolFee(lendCurrency, protocolFee);
        _sendSweepableBalances(posOwner, poolKey.currency0, poolKey.currency1);

        emit AutoLendWithdraw(params.tokenId, newTokenId, state.lentToken, redeemedAmount, sharesToRedeem);
    }

    /// @notice Position owner force-exits an active lend: redeems all vault shares and sends proceeds to the owner.
    /// @dev Escape hatch so funds are never dependent on operators or on price returning to the withdraw zone.
    /// Charges the configured max protocol fee on generated vault yield only and deactivates the position config.
    /// @dev Authority is strictly the CURRENT NFT owner (via ownerOf), so a transferred position is always
    /// exitable by its new owner. We deliberately do not fall back to a recorded depositor when ownerOf reverts:
    /// the position may have changed hands after the deposit, and paying a stale depositor would misdirect funds
    /// that belong to the current owner. Consequently, burning a lent position locks its vault shares
    /// (self-inflicted) - owners must forceExit or withdraw before burning the empty position NFT.
    /// @dev Deliberately NOT gated by `_requireNoShareTokenPool`: the escape hatch must stay callable for
    /// positions whose pool currency became a registered share token after they were lent (their `withdraw`
    /// is blocked). It never reads the pool key and only sweeps the lent currency net of custodied shares.
    /// @dev Shares the vault does not let this contract redeem right now (a withdrawal limit or cooldown,
    /// `maxRedeem` below the recorded balance) are transferred to the owner as vault shares instead, so the
    /// entitlement is never stranded behind the vault's limit (V4LE-96). No protocol fee is taken on them.
    function forceExit(uint256 tokenId) external nonReentrant {
        LendState memory state = lendStates[tokenId];
        if (state.shares == 0) {
            revert NotConfigured();
        }

        address posOwner = IERC721(address(positionManager)).ownerOf(tokenId);
        if (posOwner != msg.sender) {
            revert Unauthorized();
        }

        Currency lendCurrency = Currency.wrap(state.lentToken);

        uint256 sharesToRedeem = _redeemableShares(state);
        uint256 residualShares = state.shares - sharesToRedeem;

        // @custom:accepted-risk AUDIT-ACCEPTED-AUTOLEND-REDEEM-FLOOR
        // Accepts current ERC4626 redeem value without a minimum-assets guard; the owner
        // explicitly opts into exiting at the vault's current rate.
        // All custody is released here: the redeemed part becomes assets, the residual leaves as shares.
        custodiedShares[state.vault] -= state.shares;
        uint256 redeemedAmount =
            sharesToRedeem > 0 ? IERC4626(state.vault).redeem(sharesToRedeem, address(this), address(this)) : 0;

        uint256 protocolFee;
        {
            uint256 principalRedeemed = _principalFor(state, sharesToRedeem);
            uint256 yieldAmount = redeemedAmount > principalRedeemed ? redeemedAmount - principalRedeemed : 0;
            (redeemedAmount, protocolFee) =
                _calculateProtocolFee(redeemedAmount, yieldAmount, state.rewardX64);
        }

        // If lent token is native ETH (stored as WETH in vault), unwrap the full redeemed amount so
        // protocol fees and owner proceeds are both handled in native ETH.
        if (state.lentToken == address(0) && redeemedAmount + protocolFee > 0) {
            weth.withdraw(redeemedAmount + protocolFee);
        }

        // Clear all position state before external sends
        vaultPositionCount[state.vault]--;
        delete lendStates[tokenId];
        delete positionConfigs[tokenId];

        // Redemption only produces the lent currency, so sweeping it covers all proceeds without
        // depending on the position's pool key.
        _sendProtocolFee(lendCurrency, protocolFee);
        _sendSweepableBalance(posOwner, lendCurrency);
        if (residualShares > 0) {
            SafeERC20.safeTransfer(IERC20(state.vault), posOwner, residualShares);
        }

        emit AutoLendForceExit(tokenId, state.lentToken, redeemedAmount, sharesToRedeem);
        emit PositionConfigured(tokenId, false, 0, 0, 0, 0, 0);
    }

    /// @dev Shares of a lend position the vault lets this contract redeem right now.
    function _redeemableShares(LendState memory state) internal view returns (uint256) {
        uint256 maxRedeem = IERC4626(state.vault).maxRedeem(address(this));
        return maxRedeem < state.shares ? maxRedeem : state.shares;
    }

    /// @dev The recorded principal attributable to `shares` of a lend position (the fee base is yield only).
    function _principalFor(LendState memory state, uint256 shares) internal pure returns (uint256) {
        return shares == state.shares ? state.amount : Math.mulDiv(state.amount, shares, state.shares);
    }

    function _requireNonVaultPosition(uint256 tokenId) internal view returns (address posOwner) {
        posOwner = IERC721(address(positionManager)).ownerOf(tokenId);
        if (vaults[posOwner]) {
            revert Unauthorized();
        }
    }

    /// @dev Execution-time twin of the `configToken` share-token check. A config stored before its pool
    /// currency was registered via `setAutoLendVault` stays in storage, so the pool must be re-checked
    /// on every pool-key-based execution (deposit / withdraw), not only when the config is written.
    function _requireNoShareTokenPool(PoolKey memory poolKey) internal view {
        if (isKnownVault[Currency.unwrap(poolKey.currency0)] || isKnownVault[Currency.unwrap(poolKey.currency1)]) {
            revert ShareTokenPool();
        }
    }

    /// @dev Sweepable balance of `token`: the whole self-balance, minus the shares custodied for lent
    /// positions when `token` is a registered lend vault share token. Keeps the whole-balance sweep model
    /// while guaranteeing custodied shares are never paid out.
    function _sweepableBalance(Currency token) internal view returns (uint256 amount) {
        amount = token.balanceOfSelf();
        address tokenAddr = Currency.unwrap(token);
        if (isKnownVault[tokenAddr]) {
            uint256 reserved = custodiedShares[tokenAddr];
            amount = amount > reserved ? amount - reserved : 0;
        }
    }

    function _sendSweepableBalance(address recipient, Currency token) internal {
        _transferToken(recipient, token, _sweepableBalance(token));
    }

    function _sendSweepableBalances(address recipient, Currency token0, Currency token1) internal {
        _sendSweepableBalance(recipient, token0);
        _sendSweepableBalance(recipient, token1);
    }

    function _validateDepositTrigger(PositionConfig memory config, int24 tickLower, int24 tickUpper, int24 currentTick)
        internal
        pure
        returns (bool isAbove)
    {
        isAbove = currentTick >= tickUpper + config.upperTickZone;
        bool isBelow = currentTick < tickLower - config.lowerTickZone;
        if (!isAbove && !isBelow) {
            revert NotReady();
        }
    }

    function _validateWithdrawTrigger(
        PositionConfig memory config,
        Currency currency0,
        address lentToken,
        int24 tickLower,
        int24 tickUpper,
        int24 currentTick
    ) internal pure returns (bool isToken0Lent) {
        isToken0Lent = lentToken == Currency.unwrap(currency0);
        if (isToken0Lent) {
            if (currentTick < tickLower - config.lowerTickZoneWithdraw) {
                revert NotReady();
            }
        } else if (currentTick >= tickUpper + config.upperTickZoneWithdraw) {
            revert NotReady();
        }
    }

    function _resolveAutoLendVault(Currency idleToken) internal view returns (IERC4626 lendVault) {
        lendVault = autoLendVaults[Currency.unwrap(idleToken)];
        if (address(lendVault) == address(0) && idleToken.isAddressZero()) {
            lendVault = autoLendVaults[address(weth)];
        }
        if (address(lendVault) == address(0)) {
            revert NotConfigured();
        }
    }

    function _normalizeRange(int24 tickLower, int24 tickUpper, int24 tickSpacing)
        internal
        pure
        returns (int24 normalizedLower, int24 normalizedUpper)
    {
        normalizedLower = tickLower < TickMath.MIN_TICK ? TickMath.minUsableTick(tickSpacing) : tickLower;
        normalizedUpper = tickUpper > TickMath.MAX_TICK ? TickMath.maxUsableTick(tickSpacing) : tickUpper;
    }

    function _increaseLiquidityOnExisting(
        uint256 tokenId,
        PoolKey memory poolKey,
        PositionInfo positionInfo,
        uint256 amount0,
        uint256 amount1,
        uint160 sqrtPriceX96,
        uint256 deadline,
        bytes calldata hookData
    ) internal {
        uint128 liquidity = _calculateLiquidity(
            sqrtPriceX96, positionInfo.tickLower(), positionInfo.tickUpper(), amount0, amount1
        );

        uint256 nativeValue = _getNativeAmount(poolKey.currency0, poolKey.currency1, amount0, amount1);
        (bytes memory actions, bytes[] memory paramsArray) =
            _buildActionsForIncreasingLiquidity(uint8(Actions.INCREASE_LIQUIDITY), poolKey.currency0, poolKey.currency1, nativeValue);
        paramsArray[0] = abi.encode(tokenId, liquidity, type(uint128).max, type(uint128).max, hookData);

        positionManager.modifyLiquidities{value: nativeValue}(
            abi.encode(actions, paramsArray), deadline
        );
    }

    function _mintOneSidedPosition(
        PoolKey memory poolKey,
        int24 tickLower,
        int24 tickUpper,
        uint256 amount0,
        uint256 amount1,
        uint160 sqrtPriceX96,
        uint256 deadline,
        bytes calldata hookData
    ) internal returns (uint256 newTokenId) {
        uint128 liquidity = _calculateLiquidity(sqrtPriceX96, tickLower, tickUpper, amount0, amount1);

        uint256 nativeValue = _getNativeAmount(poolKey.currency0, poolKey.currency1, amount0, amount1);
        (bytes memory actions, bytes[] memory paramsArray) =
            _buildActionsForIncreasingLiquidity(uint8(Actions.MINT_POSITION), poolKey.currency0, poolKey.currency1, nativeValue);
        paramsArray[0] = abi.encode(
            poolKey, tickLower, tickUpper, liquidity, type(uint128).max, type(uint128).max, address(this), hookData
        );

        positionManager.modifyLiquidities{value: nativeValue}(
            abi.encode(actions, paramsArray), deadline
        );

        newTokenId = positionManager.nextTokenId() - 1;
    }

    /// @notice Position owner configures auto-lend
    function configToken(uint256 tokenId, PositionConfig calldata config) external {
        address owner = IERC721(address(positionManager)).ownerOf(tokenId);

        // Non-vault positions only
        if (vaults[owner]) {
            revert Unauthorized();
        }
        if (owner != msg.sender) {
            revert Unauthorized();
        }

        if (
            config.lowerTickZone < 0 || config.upperTickZone < 0 || config.lowerTickZoneWithdraw < 0
                || config.upperTickZoneWithdraw < 0
        ) {
            revert InvalidConfig();
        }

        if (config.isActive) {
            // Disallow positions whose pool tokens are lend vault share tokens
            (PoolKey memory poolKey,) = positionManager.getPoolAndPositionInfo(tokenId);
            if (isKnownVault[Currency.unwrap(poolKey.currency0)] || isKnownVault[Currency.unwrap(poolKey.currency1)]) {
                revert InvalidConfig();
            }
        }

        positionConfigs[tokenId] = config;

        emit PositionConfigured(
            tokenId,
            config.isActive,
            config.lowerTickZone,
            config.upperTickZone,
            config.lowerTickZoneWithdraw,
            config.upperTickZoneWithdraw,
            config.maxRewardX64
        );
    }
}
