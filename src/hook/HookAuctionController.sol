// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {HookExecutorRegistry} from "./HookExecutorRegistry.sol";
import {IHookAuctionController} from "./interfaces/IHookAuctionController.sol";

/// @notice Hook entrypoint used to mirror the configured baseline fee into the pool's
///         stored dynamic LP fee (PoolManager only accepts fee updates from the pool's hook).
interface IRevertHookDynamicFee {
    function updateDynamicLPFee(PoolKey calldata key, uint24 newDynamicLPFee) external payable;
}

/// @title HookAuctionController
/// @notice Fixed-period auction that sells a discounted-LP-fee executor slot per epoch.
///         Bids placed during epoch N buy the discount for epoch N + 1. The winning bid
///         (minus a protocol fee) is dripped to in-range LPs via PoolManager.donate(),
///         vested linearly over the epoch.
/// @dev Design notes:
///      - All epoch accounting uses block.timestamp (Arbitrum block.number tracks L1 blocks).
///      - The winner is recognized as the address that calls PoolManager.swap directly
///        (its registered executor). Shared routers must never be registered as executors.
///      - Refunds of outbid bids are escrowed (pull-based) so a reverting token transfer
///        can never block the auction.
///      - Hook-facing entry points (beforeSwap / beforeLiquidityChange) are non-reverting by
///        construction: they early-return for configured-but-idle pools, and the only
///        externally-dependent step - donating to LPs in the config-chosen auction currency,
///        which could blacklist / fee-on-transfer - is isolated inside this contract's own donate
///        try/catch. The hook therefore calls them directly (no wholesale fail-open wrapper), so a
///        misbehaving auction currency still cannot block swaps, liquidity changes, or liquidations.
///      - The auction currency must be an ERC20 side of the pool. Pools with a native
///        currency0 are supported by auctioning in the ERC20 currency1.
contract HookAuctionController is HookExecutorRegistry, IHookAuctionController, IUnlockCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;

    // ==================== Constants ====================

    uint32 internal constant PPM = 1_000_000;
    uint16 internal constant BPS_DENOMINATOR = 10_000;
    uint16 internal constant MAX_PROTOCOL_FEE_BPS = 2_000;
    uint32 internal constant MIN_EPOCH_SECONDS = 300;
    uint32 internal constant MAX_EPOCH_SECONDS = 30 days;
    uint256 internal constant MAX_BID_AMOUNT = uint256(uint128(type(int128).max));

    // Salt for the per-pool same-TRANSACTION memo slot (EIP-1153 transient storage is cleared
    // after every transaction). Epoch sync and drip checks are idempotent within a timestamp,
    // so once a pool was synced+dripped in this transaction, later touches (aggregator
    // split-routes, multi-hop routes, and the 2-3 controller pings of every automation action
    // in a trigger cascade) skip straight to the winner check.
    bytes32 internal constant _TX_MEMO_SALT = keccak256("HookAuctionController.txMemo");

    // ==================== Structs ====================

    /// @dev Field order is gas-deliberate: slot 0 carries everything the swap hot path needs
    ///      (configured-gate, epoch sync, drip throttle, winner fee), so beforeSwap serves
    ///      non-winner and winner swaps from a single cold SLOAD. Bid-time and claim-time
    ///      fields live in slots 1-2, read only on the cold paths.
    struct PoolAuctionConfig {
        // slot 0 - swap hot path
        uint64 epochStartTime; // unix seconds
        uint32 epochLengthSeconds; // nonzero doubles as the "configured" flag
        uint32 minDripSeconds; // drip throttle inside an epoch
        uint24 normalLpFee; // baseline LP fee, mirrored into the pool's stored dynamic fee
        uint32 feeDiscountPpm; // winner discount on normalLpFee; 1_000_000 = zero-fee winner
        bool biddingEnabled; // false = deactivated: no new bids, running epoch is honored
        // slot 1 - bid time
        Currency auctionCurrency; // ERC20 side of the pool used for bids, drips and protocol fees
        uint32 minBidBumpPpm; // relative outbid increment
        uint16 protocolFeeBps; // share of the winning bid sent to protocolFeeRecipient
        // slot 2 - materialize/claim time
        address protocolFeeRecipient;
        uint96 openingBidReserve; // minimum first bid of an epoch (uint96 keeps it packed; far above any sane reserve)
    }

    struct EpochAuction {
        address bidder;
        address executor;
        uint128 bid;
        // set once by _materializeEpoch; nonzero totalDrip doubles as the "materialized" flag
        // (protocolFeeBps is capped at 20%, so any nonzero bid materializes to a nonzero drip)
        uint128 totalDrip;
        uint128 donated;
        uint64 lastDripTime;
    }

    /// @dev Slot 0 packs everything beforeSwap needs after the config gate: the epoch-sync
    ///      check, the winner check, and the two drip gates resolve from ONE cold SLOAD.
    ///      activeExecutor / activeHasBid / hasPending are MIRRORS of active.executor,
    ///      active.bid != 0 and pendingDonation != 0 (the structs stay the storage of record);
    ///      every write to those fields maintains the mirror, and the invariant suite checks
    ///      they never diverge.
    struct PoolAuctionState {
        // slot 0 - swap hot path
        bool epochsSynced; // set on the first pool touch; NOT "configured" - see isConfigured()
        uint64 activeEpoch;
        address activeExecutor; // mirror of active.executor
        bool activeHasBid; // mirror of active.bid != 0
        bool hasPending; // mirror of pendingDonation != 0
        EpochAuction active;
        EpochAuction next;
        // Vested value not yet donated (e.g. zero-liquidity periods). uint256 so carrying many
        // near-MAX_BID_AMOUNT epochs can never overflow and brick _syncPool.
        uint256 pendingDonation;
        uint64 pendingLastDripTime; // throttles gradual release of the pending bucket
        // Release pace of the pending bucket: the largest single-epoch totalDrip that fed it.
        // Bounds every release to what that epoch would have dripped over the same interval, so
        // the slice a JIT position can capture does not grow with the number of carried epochs.
        // Shares pendingLastDripTime's slot; reset to 0 whenever the bucket drains.
        uint128 pendingReleasePerEpoch;
    }

    // ==================== State ====================

    IPoolManager public immutable poolManager;

    // Emergency admission denylist, additional to the mandatory reviewed executor registry.
    // Changes affect new bids; already purchased epochs retain their agreed terms.
    mapping(address executor => bool denied) public executorDenied;

    mapping(PoolId poolId => PoolAuctionConfig config) internal _poolConfigs;
    mapping(PoolId poolId => PoolAuctionState state) internal _poolStates;
    mapping(Currency currency => mapping(address account => uint256 amount)) public refunds;
    mapping(Currency currency => mapping(address account => uint256 amount)) public protocolFeesAccrued;

    // ==================== Events ====================

    event PoolAuctionConfigured(PoolId indexed poolId, PoolAuctionConfig config);
    event BiddingEnabledSet(PoolId indexed poolId, bool enabled);
    event BidPlaced(
        PoolId indexed poolId,
        uint64 indexed epoch,
        address indexed bidder,
        address executor,
        uint256 amount,
        address previousBidder,
        uint256 previousAmount
    );
    event EpochMaterialized(
        PoolId indexed poolId, uint64 indexed epoch, address indexed executor, uint256 bid, uint256 protocolFee
    );
    event EpochDripped(PoolId indexed poolId, uint64 indexed epoch, uint256 amount, uint256 totalDonated);
    event PendingDonationDripped(PoolId indexed poolId, uint256 amount, uint256 pendingRemaining);
    event RefundEscrowed(PoolId indexed poolId, Currency indexed currency, address indexed account, uint256 amount);
    event RefundClaimed(Currency indexed currency, address indexed account, address recipient, uint256 amount);
    event ProtocolFeesClaimed(Currency indexed currency, address indexed account, address recipient, uint256 amount);
    event NormalLpFeeSet(PoolId indexed poolId, uint24 normalLpFee);
    event PendingDonationSwept(PoolId indexed poolId, Currency indexed currency, address recipient, uint256 amount);
    event DonateFailed(PoolId indexed poolId, uint256 amount);
    event ExecutorDeniedSet(address indexed executor, bool denied);

    // ==================== Errors ====================

    error InvalidConfig();
    error PoolNotConfigured();
    error PoolStateNotClean();
    error BidsOutstanding();
    error AuctionNotStarted();
    error BiddingDisabled();
    error InvalidBid();
    error StaleEpoch(uint64 expected, uint64 actual);
    error InvalidExecutor();
    error ExactTransferFailed();
    error NothingToClaim();
    error OnlyPoolManager();

    constructor(address hook_, IPoolManager poolManager_) HookExecutorRegistry(hook_) {
        if (address(poolManager_) == address(0)) {
            revert InvalidConfig();
        }
        poolManager = poolManager_;
    }

    modifier onlyHook() {
        _checkHook();
        _;
    }

    function _checkHook() internal view {
        if (msg.sender != hook) {
            revert Unauthorized();
        }
    }

    // ==================== Hook-facing entry points ====================

    /// @inheritdoc IHookAuctionController
    /// @dev Non-reverting by construction (the hook calls it directly): early-returns for idle
    ///      pools, and the donate leg is isolated in _donate's own try/catch. Runs inside the
    ///      hook's beforeSwap, i.e. while the PoolManager is unlocked, so donations settle directly.
    ///      Integration note: that settlement re-syncs the PoolManager's single synced-currency
    ///      slot inside the caller's unlock - see donateExternal (AUDIT-ACCEPTED-CONTROLLER-DRIP-SYNC).
    function beforeSwap(PoolKey calldata key, address sender) external onlyHook returns (uint24 lpFeeOverride) {
        PoolId poolId = key.toId();
        // single cold SLOAD to skip the full struct copy on the many pools that never run an auction
        if (_poolConfigs[poolId].epochLengthSeconds == 0 || block.timestamp < _poolConfigs[poolId].epochStartTime) {
            return 0;
        }
        PoolAuctionConfig storage config = _poolConfigs[poolId];

        // same-transaction memo: sync + drip are idempotent per timestamp, only the winner
        // check remains for repeat touches
        bytes32 memoSlot = PoolId.unwrap(poolId) ^ _TX_MEMO_SALT;
        bool memoHit;
        assembly ("memory-safe") {
            memoHit := eq(tload(memoSlot), timestamp())
        }
        if (memoHit) {
            PoolAuctionState storage memoState = _poolStates[poolId];
            if (memoState.activeHasBid && sender == memoState.activeExecutor && !executorDenied[sender]) {
                return _winnerLpFee(config) | LPFeeLibrary.OVERRIDE_FEE_FLAG;
            }
            return 0;
        }

        PoolAuctionState storage state = _syncPool(poolId, config);

        // Compute the delivered obligation (the winner's fee override) from state alone, BEFORE
        // the best-effort drip. The override must survive a drip/token failure - the winner paid
        // for it. The denylist is re-read on the winner's own swaps only (short-circuit): admission
        // binds address + code hash, which cannot bind a proxy's implementation, so a denial is the
        // live cut-off for an executor that changed behaviour mid-epoch (V4LE-105).
        if (state.activeHasBid && sender == state.activeExecutor && !executorDenied[sender]) {
            lpFeeOverride = _winnerLpFee(config) | LPFeeLibrary.OVERRIDE_FEE_FLAG;
        }

        _dripAvailable(key, poolId, config, state);
        assembly ("memory-safe") {
            tstore(memoSlot, timestamp())
        }
    }

    /// @inheritdoc IHookAuctionController
    /// @dev Same integration note as beforeSwap: the drip may sync/settle inside the caller's
    ///      unlock (AUDIT-ACCEPTED-CONTROLLER-DRIP-SYNC, see donateExternal).
    function beforeLiquidityChange(PoolKey calldata key) external onlyHook {
        PoolId poolId = key.toId();
        if (_poolConfigs[poolId].epochLengthSeconds == 0 || block.timestamp < _poolConfigs[poolId].epochStartTime) {
            return;
        }
        bytes32 memoSlot = PoolId.unwrap(poolId) ^ _TX_MEMO_SALT;
        bool memoHit;
        assembly ("memory-safe") {
            memoHit := eq(tload(memoSlot), timestamp())
        }
        if (memoHit) {
            return; // already synced + dripped at this timestamp in this transaction
        }
        PoolAuctionConfig storage config = _poolConfigs[poolId];
        PoolAuctionState storage state = _syncPool(poolId, config);
        _dripAvailable(key, poolId, config, state);
        assembly ("memory-safe") {
            tstore(memoSlot, timestamp())
        }
    }

    // ==================== Bidding ====================

    /// @notice Places a bid for the next epoch of a pool. Outbid bids are escrowed and
    ///         claimable via claimRefund.
    /// @param key The pool key
    /// @param executor The contract that will call PoolManager.swap and receive the fee
    ///        discount if this bid wins. Must be governance-admitted and not denied.
    /// @param amount The bid amount in the pool's auction currency
    function bidNext(PoolKey calldata key, address executor, uint64 expectedEpoch, uint256 amount) external nonReentrant {
        if (
            executor == address(0) || executor == address(poolManager) || executor == address(this) || executor == hook
                || executorDenied[executor] || !_executorAdmitted(executor)
        ) {
            revert InvalidExecutor();
        }

        PoolId poolId = key.toId();
        PoolAuctionConfig storage config = _poolConfigs[poolId];
        if (!_isConfigured(config)) {
            revert PoolNotConfigured();
        }
        if (!config.biddingEnabled) {
            revert BiddingDisabled();
        }
        if (block.timestamp < config.epochStartTime) {
            revert AuctionNotStarted();
        }

        PoolAuctionState storage state = _syncPool(poolId, config);
        uint64 targetEpoch = state.activeEpoch + 1;
        if (expectedEpoch != targetEpoch) revert StaleEpoch(expectedEpoch, targetEpoch);
        EpochAuction storage auction = state.next;

        uint256 minBid = _minNextBid(config, auction.bid);
        if (amount < minBid || amount > MAX_BID_AMOUNT) {
            revert InvalidBid();
        }

        address previousBidder = auction.bidder;
        uint256 previousAmount = auction.bid;

        // effects before the token pull; the previous bid stays escrowed for pull-based claims
        auction.bidder = msg.sender;
        auction.executor = executor;
        auction.bid = uint128(amount);
        if (previousBidder != address(0)) {
            refunds[config.auctionCurrency][previousBidder] += previousAmount;
            emit RefundEscrowed(poolId, config.auctionCurrency, previousBidder, previousAmount);
        }

        IERC20 token = IERC20(Currency.unwrap(config.auctionCurrency));
        uint256 balanceBefore = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) - balanceBefore != amount) {
            revert ExactTransferFailed();
        }

        emit BidPlaced(poolId, targetEpoch, msg.sender, executor, amount, previousBidder, previousAmount);
    }

    /// @notice Drips any vested auction proceeds of a pool to its in-range LPs.
    /// @dev Also runs lazily on every swap and liquidity change of the pool.
    function drip(PoolKey calldata key) external nonReentrant returns (uint256 amountDonated) {
        bytes memory result = poolManager.unlock(abi.encode(key));
        amountDonated = abi.decode(result, (uint256));
    }

    /// @notice Distribute earned proceeds before a registered vault values collateral.
    function checkpointLiquidation(PoolKey calldata key) external nonReentrant duringLiquidationCheckpoint {
        poolManager.unlock(abi.encode(key));
    }

    /// @dev Unlock callback for drip().
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) {
            revert OnlyPoolManager();
        }
        PoolKey memory key = abi.decode(data, (PoolKey));
        PoolId poolId = key.toId();
        PoolAuctionConfig storage config = _poolConfigs[poolId];
        if (!_isRunning(config)) {
            return abi.encode(uint256(0));
        }
        PoolAuctionState storage state = _syncPool(poolId, config);
        uint256 amountDonated = _dripAvailable(key, poolId, config, state);
        return abi.encode(amountDonated);
    }

    // ==================== Claims ====================

    /// @notice Claims escrowed refunds of outbid or deactivated bids.
    /// @dev Recipient-side transfer fees are deliberately NOT checked: the claimant bears the
    ///      token's own fee - the same haircut any holder takes on any transfer - and claiming is
    ///      voluntary and deferrable; enforcing recipient exactness would make claims permanently
    ///      unclaimable for genuinely fee-charging tokens. The CONTROLLER's debit, however, must
    ///      be exact: a sender-side surcharge would consume funds backing other claimants'
    ///      refunds and the protocol fees, so an over-debit reverts to protect third parties.
    function claimRefund(Currency currency, address recipient) external nonReentrant returns (uint256 amount) {
        amount = refunds[currency][msg.sender];
        if (amount == 0) {
            revert NothingToClaim();
        }
        refunds[currency][msg.sender] = 0;
        _transferOutExact(currency, recipient, amount);
        emit RefundClaimed(currency, msg.sender, recipient, amount);
    }

    /// @notice Claims accrued protocol fees. Callable by the configured recipient account.
    /// @dev Fee-on-transfer semantics as in claimRefund: the claimant bears any recipient-side
    ///      token fee, while a sender-side surcharge on the controller's balance reverts.
    function claimProtocolFees(Currency currency, address recipient) external nonReentrant returns (uint256 amount) {
        amount = protocolFeesAccrued[currency][msg.sender];
        if (amount == 0) {
            revert NothingToClaim();
        }
        protocolFeesAccrued[currency][msg.sender] = 0;
        _transferOutExact(currency, recipient, amount);
        emit ProtocolFeesClaimed(currency, msg.sender, recipient, amount);
    }

    /// @dev Transfers `amount` out, reverting unless this contract's balance decreases by exactly
    ///      `amount` - a sender-side surcharge would silently consume funds backing the other
    ///      escrowed obligations (refunds, protocol fees, pending donations).
    function _transferOutExact(Currency currency, address recipient, uint256 amount) internal {
        IERC20 token = IERC20(Currency.unwrap(currency));
        uint256 balanceBefore = token.balanceOf(address(this));
        token.safeTransfer(recipient, amount);
        if (balanceBefore - token.balanceOf(address(this)) != amount) {
            revert ExactTransferFailed();
        }
    }

    // ==================== Owner configuration ====================

    /// @notice Configures (or reconfigures) the auction for a pool. The pool must be
    ///         initialized, use the dynamic fee flag and this controller's hook.
    /// @dev Reconfiguration requires a clean state: no active or pending bids and no
    ///      undistributed donations. Use setBiddingEnabled(false) first to wind down.
    function configurePool(PoolKey calldata key, PoolAuctionConfig memory config) external {
        _checkOwner();

        PoolId poolId = key.toId();
        if (address(key.hooks) != hook || key.fee != LPFeeLibrary.DYNAMIC_FEE_FLAG) {
            revert InvalidConfig();
        }
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(poolManager, poolId);
        if (sqrtPriceX96 == 0) {
            revert InvalidConfig();
        }
        if (
            config.auctionCurrency.isAddressZero()
                || (!(config.auctionCurrency == key.currency0) && !(config.auctionCurrency == key.currency1))
        ) {
            revert InvalidConfig();
        }
        if (
            config.normalLpFee > 10_000 || config.feeDiscountPpm > PPM
                || config.protocolFeeBps > MAX_PROTOCOL_FEE_BPS || config.protocolFeeRecipient == address(0)
                // fees credit protocolFeesAccrued[currency][recipient] and are pulled by the recipient
                // via claimProtocolFees; the controller can never call that as itself, so crediting
                // its own address would strand every protocol fee of the pool. The same holds for
                // the other immutables of this system, hook and PoolManager; any other recipient is
                // the owner's responsibility (a contract must be able to call claimProtocolFees)
                || config.protocolFeeRecipient == address(this) || config.protocolFeeRecipient == hook
                || config.protocolFeeRecipient == address(poolManager)
        ) {
            revert InvalidConfig();
        }
        if (
            config.epochLengthSeconds < MIN_EPOCH_SECONDS || config.epochLengthSeconds > MAX_EPOCH_SECONDS
                || config.minDripSeconds == 0 || config.minDripSeconds > config.epochLengthSeconds
                || config.minBidBumpPpm == 0 || config.minBidBumpPpm > PPM || config.openingBidReserve == 0
        ) {
            // a zero reserve or zero bump would let a 1-wei bid win, so both have a positive floor
            // (uint96 type-bounds the reserve far below MAX_BID_AMOUNT, so it is always meetable)
            revert InvalidConfig();
        }
        if (config.epochStartTime == 0) {
            config.epochStartTime = uint64(block.timestamp);
        }
        if (config.epochStartTime < block.timestamp) {
            revert InvalidConfig();
        }

        PoolAuctionState storage state = _poolStates[poolId];
        if (state.active.bid != 0 || state.next.bid != 0 || state.pendingDonation != 0) {
            revert PoolStateNotClean();
        }
        delete _poolStates[poolId];

        _poolConfigs[poolId] = config;

        // mirror the baseline fee into the pool's stored dynamic fee so all non-winner swaps use it
        IRevertHookDynamicFee(hook).updateDynamicLPFee(key, config.normalLpFee);

        emit PoolAuctionConfigured(poolId, config);
    }

    /// @notice Enables or disables bidding for a pool. Disabling refunds any standing
    ///         next-epoch bid to escrow and stops new bids immediately; the running epoch
    ///         is honored until its end and vested proceeds continue to drip.
    function setBiddingEnabled(PoolKey calldata key, bool enabled) external {
        _checkOwner();

        PoolId poolId = key.toId();
        PoolAuctionConfig storage config = _poolConfigs[poolId];
        if (!_isConfigured(config)) {
            revert PoolNotConfigured();
        }

        if (!enabled) {
            PoolAuctionState storage state =
                block.timestamp >= config.epochStartTime ? _syncPool(poolId, config) : _poolStates[poolId];
            EpochAuction storage auction = state.next;
            if (auction.bidder != address(0)) {
                refunds[config.auctionCurrency][auction.bidder] += auction.bid;
                emit RefundEscrowed(poolId, config.auctionCurrency, auction.bidder, auction.bid);
                delete state.next;
            }
        }

        config.biddingEnabled = enabled;
        emit BiddingEnabledSet(poolId, enabled);
    }

    /// @notice Denies (or re-allows) an executor. A denied executor can never be registered via
    ///         bidNext, and a standing winner's executor loses its fee override at once for the
    ///         rest of the epoch (the bid is not refunded). Use it to block known shared routers
    ///         while keeping bidding permissionless, and to cut off an admitted executor whose code
    ///         changed behind its code hash (e.g. an upgraded proxy, see HookExecutorRegistry).
    function setExecutorDenied(address executor, bool denied) external {
        _checkOwner();
        executorDenied[executor] = denied;
        emit ExecutorDeniedSet(executor, denied);
    }

    /// @notice Updates the baseline LP fee of a configured pool and re-mirrors it into the
    ///         pool's stored dynamic fee so the stored fee and _winnerLpFee cannot drift apart.
    /// @dev The owner must change the baseline through here rather than calling the hook's
    ///      updateDynamicLPFee directly (which is controller-only) - otherwise the winner, who
    ///      pays _winnerLpFee(normalLpFee), could end up quoted a different fee than everyone else.
    function setNormalLpFee(PoolKey calldata key, uint24 newNormalLpFee) external {
        _checkOwner();
        if (newNormalLpFee > 10_000) {
            revert InvalidConfig();
        }
        PoolId poolId = key.toId();
        PoolAuctionConfig storage config = _poolConfigs[poolId];
        if (!_isConfigured(config)) {
            revert PoolNotConfigured();
        }

        // Freeze the fee terms while any bid is outstanding. A live or queued winner paid for an
        // exclusive discount priced against the current baseline; moving normalLpFee (and hence
        // _winnerLpFee) mid-auction would erode or invert the advantage they paid for. The owner
        // can change the baseline once no bid is active or queued (call drip() to force a rollover
        // that clears a just-ended winner if needed).
        PoolAuctionState storage state = _poolStates[poolId];
        if (state.active.bid != 0 || state.next.bid != 0) {
            revert BidsOutstanding();
        }

        config.normalLpFee = newNormalLpFee;
        IRevertHookDynamicFee(hook).updateDynamicLPFee(key, newNormalLpFee);
        emit NormalLpFeeSet(poolId, newNormalLpFee);
    }

    /// @notice Owner rescue for pending-donation value that can no longer be delivered - e.g.
    ///         a pool that sat at zero in-range liquidity so donate() never fired, or a bucket
    ///         stuck behind a now-broken auction currency. Only callable once the pool's
    ///         bidding has been wound down, so it cannot pre-empt normal dripping to LPs.
    /// @dev Credits the amount to the refund escrow of `recipient` instead of transferring, so
    ///      the sweep also works for a currency whose transfers from this contract currently
    ///      revert (e.g. a blacklisting token): the accounting is cleared now - unblocking
    ///      configurePool, which requires pendingDonation == 0 - and the tokens stay claimable
    ///      via claimRefund whenever transfers work again.
    function sweepPendingDonation(PoolKey calldata key, address recipient)
        external
        nonReentrant
        returns (uint256 amount)
    {
        _checkOwner();
        if (recipient == address(0)) {
            revert InvalidConfig();
        }
        PoolId poolId = key.toId();
        PoolAuctionConfig storage config = _poolConfigs[poolId];
        if (!_isConfigured(config)) {
            revert PoolNotConfigured();
        }
        if (config.biddingEnabled) {
            revert BiddingDisabled();
        }

        // Roll epochs forward first so a just-ended winner is cleared (and its undonated
        // remainder carried into pending). Only sweep once no bid is active or queued: otherwise
        // the owner could pull an in-flight winner's parked proceeds while beforeSwap is still
        // honoring the discount they paid for. The owner must wait for the active epoch to end.
        PoolAuctionState storage state = _poolStates[poolId];
        if (block.timestamp >= config.epochStartTime) {
            state = _syncPool(poolId, config);
        }
        if (state.active.bid != 0 || state.next.bid != 0) {
            revert BidsOutstanding();
        }

        amount = state.pendingDonation;
        if (amount == 0) {
            revert NothingToClaim();
        }
        state.pendingDonation = 0;
        state.hasPending = false;
        state.pendingReleasePerEpoch = 0;
        refunds[config.auctionCurrency][recipient] += amount;
        emit PendingDonationSwept(poolId, config.auctionCurrency, recipient, amount);
    }

    // ==================== Views ====================

    function getPoolAuctionConfig(PoolId poolId) external view returns (PoolAuctionConfig memory) {
        return _poolConfigs[poolId];
    }

    function getPoolAuctionState(PoolId poolId)
        external
        view
        returns (bool epochsSynced, uint64 activeEpoch, uint256 pendingDonation)
    {
        PoolAuctionState storage state = _poolStates[poolId];
        return (state.epochsSynced, state.activeEpoch, state.pendingDonation);
    }

    /// @notice Throttle clock and release pace of the pool's pending-donation bucket.
    function getPendingRelease(PoolId poolId)
        external
        view
        returns (uint64 pendingLastDripTime, uint128 pendingReleasePerEpoch)
    {
        PoolAuctionState storage state = _poolStates[poolId];
        return (state.pendingLastDripTime, state.pendingReleasePerEpoch);
    }

    /// @notice Whether a pool has an auction configuration (independent of any activity).
    function isConfigured(PoolId poolId) external view returns (bool) {
        return _isConfigured(_poolConfigs[poolId]);
    }

    /// @notice The slot-0 hot-path mirrors (see PoolAuctionState). Exposed so the invariant
    ///         suite and off-chain monitoring can verify they never diverge from the structs.
    function getHotPathMirrors(PoolId poolId)
        external
        view
        returns (address activeExecutor, bool activeHasBid, bool hasPending)
    {
        PoolAuctionState storage state = _poolStates[poolId];
        return (state.activeExecutor, state.activeHasBid, state.hasPending);
    }

    /// @notice Rollover-aware view of the winner whose executor receives the fee discount RIGHT
    ///         NOW, matching what beforeSwap would apply after its sync. Use this (not the raw
    ///         getEpochAuction) to identify the current winner across untouched epoch boundaries.
    function getActiveWinner(PoolId poolId)
        external
        view
        returns (address bidder, address executor, uint256 bid, uint24 lpFee)
    {
        PoolAuctionConfig storage config = _poolConfigs[poolId];
        if (!_isRunning(config)) {
            return (address(0), address(0), 0, 0);
        }
        PoolAuctionState storage state = _poolStates[poolId];
        EpochAuction storage auction = state.active;
        if (_rolloverPending(config, state)) {
            if (_currentEpoch(config) == state.activeEpoch + 1) {
                // a single-epoch advance promotes the queued bid to active
                auction = state.next;
            } else {
                // multi-epoch skip: the queued bid's epoch already ended (it is consumed to the
                // LPs' pending bucket at the next sync), nobody is the winner now
                return (address(0), address(0), 0, 0);
            }
        }
        if (auction.bid == 0) {
            return (address(0), address(0), 0, 0);
        }
        return (auction.bidder, auction.executor, auction.bid, _winnerLpFee(config));
    }

    /// @notice Returns the raw stored auction slot of the currently active or the next epoch.
    /// @dev Values reflect stored state; call drip() or wait for a pool action to sync epochs
    ///      (or use getActiveWinner / minNextBid, which are rollover-aware).
    function getEpochAuction(PoolId poolId, bool nextEpoch)
        external
        view
        returns (
            address bidder,
            address executor,
            uint256 bid,
            uint256 totalDrip,
            uint256 donated,
            uint64 lastDripTime,
            bool materialized
        )
    {
        // materialized is derived: a nonzero bid materializes to a nonzero totalDrip
        PoolAuctionState storage state = _poolStates[poolId];
        EpochAuction storage auction = nextEpoch ? state.next : state.active;
        return (
            auction.bidder,
            auction.executor,
            auction.bid,
            auction.totalDrip,
            auction.donated,
            auction.lastDripTime,
            auction.totalDrip != 0
        );
    }

    function currentEpoch(PoolId poolId) external view returns (uint64) {
        PoolAuctionConfig storage config = _poolConfigs[poolId];
        if (!_isConfigured(config)) {
            revert PoolNotConfigured();
        }
        if (block.timestamp < config.epochStartTime) {
            revert AuctionNotStarted();
        }
        return _currentEpoch(config);
    }

    /// @notice Minimum accepted bid for the next epoch of a pool.
    /// @dev Accounts for a not-yet-synced epoch rollover: once the current epoch has advanced
    ///      past the stored one, bidNext will reset the next slot, so the effective current bid
    ///      to beat is 0 (the opening reserve). Reading the raw stored next.bid here would quote
    ///      the previous epoch's winning bid and make a keeper overpay.
    function minNextBid(PoolId poolId) external view returns (uint256) {
        (, uint256 amount) = nextBidQuote(poolId);
        return amount;
    }

    /// @notice Epoch and minimum bid to submit together. Before launch the first target is epoch one.
    function nextBidQuote(PoolId poolId) public view returns (uint64 targetEpoch, uint256 minBid) {
        PoolAuctionConfig storage config = _poolConfigs[poolId];
        if (!_isConfigured(config)) {
            revert PoolNotConfigured();
        }
        PoolAuctionState storage state = _poolStates[poolId];
        uint128 effectiveNextBid = _rolloverPending(config, state) ? 0 : state.next.bid;
        targetEpoch = block.timestamp < config.epochStartTime ? 1 : _currentEpoch(config) + 1;
        minBid = _minNextBid(config, effectiveNextBid);
    }

    /// @dev True when a bidNext call would sync the pool to a later epoch, resetting the next slot.
    function _rolloverPending(PoolAuctionConfig storage config, PoolAuctionState storage state)
        internal
        view
        returns (bool)
    {
        return
            state.epochsSynced && block.timestamp >= config.epochStartTime && _currentEpoch(config) > state.activeEpoch;
    }

    /// @notice The LP fee the epoch winner's executor pays on this pool.
    function winnerLpFee(PoolId poolId) external view returns (uint24) {
        PoolAuctionConfig storage config = _poolConfigs[poolId];
        if (!_isConfigured(config)) {
            revert PoolNotConfigured();
        }
        return _winnerLpFee(config);
    }

    // ==================== Internal: epoch machine ====================

    function _isConfigured(PoolAuctionConfig storage config) internal view returns (bool) {
        return config.epochLengthSeconds != 0;
    }

    function _isRunning(PoolAuctionConfig storage config) internal view returns (bool) {
        return _isConfigured(config) && block.timestamp >= config.epochStartTime;
    }

    function _currentEpoch(PoolAuctionConfig storage config) internal view returns (uint64) {
        return uint64((block.timestamp - config.epochStartTime) / config.epochLengthSeconds);
    }

    function _winnerLpFee(PoolAuctionConfig storage config) internal view returns (uint24) {
        return uint24(uint256(config.normalLpFee) - uint256(config.normalLpFee) * config.feeDiscountPpm / PPM);
    }

    function _minNextBid(PoolAuctionConfig storage config, uint128 currentBid) internal view returns (uint256) {
        if (currentBid == 0) {
            return config.openingBidReserve; // validated nonzero in configurePool
        }
        uint256 bump = uint256(currentBid) * config.minBidBumpPpm / PPM;
        // saturate at the bid cap (same as HookLeaseController.minBuyoutPrice): a standing bid at
        // or bumped past the cap stays contestable at the cap itself - equal amount - so no bid
        // can make the next epoch un-outbiddable
        uint256 required = uint256(currentBid) + (bump > 0 ? bump : 1);
        return required > MAX_BID_AMOUNT ? MAX_BID_AMOUNT : required;
    }

    /// @dev Rolls the stored epoch state forward to the current epoch. Fully vests and
    ///      carries skipped epochs into the pending-donation bucket.
    function _syncPool(PoolId poolId, PoolAuctionConfig storage config)
        internal
        returns (PoolAuctionState storage state)
    {
        state = _poolStates[poolId];
        uint64 current = _currentEpoch(config);
        if (!state.epochsSynced) {
            state.epochsSynced = true;
            state.activeEpoch = current;
            return state;
        }
        if (current <= state.activeEpoch) {
            return state;
        }

        _carryEpoch(poolId, config, state, state.activeEpoch, state.active);
        if (current == state.activeEpoch + 1) {
            EpochAuction storage promoted = state.next;
            // maintain the slot-0 mirrors before the struct copy consumes `next`
            state.activeExecutor = promoted.executor;
            state.activeHasBid = promoted.bid != 0;
            state.active = promoted;
            delete state.next;
        } else {
            // More than one epoch skipped: the epoch-N+1 winner's discount right was live for
            // all of epoch N+1 regardless of promotion - sync is lazy, so their executor's
            // first swap would have promoted the bid and received the discount. A no-show bid
            // is therefore consumed like any other won epoch: materialized and carried to the
            // LPs' pending bucket. (Refunding it instead would make the outcome depend on
            // whether any third party touched the pool mid-epoch - a permissionless drip()
            // could then decide between refund and distribution - and would hand every winner
            // a free option to bid, squat the epoch, and be made whole if they never swap.)
            _carryEpoch(poolId, config, state, state.activeEpoch + 1, state.next);
            delete state.active;
            delete state.next;
            state.activeExecutor = address(0);
            state.activeHasBid = false;
        }
        state.activeEpoch = current;
    }

    function _carryEpoch(
        PoolId poolId,
        PoolAuctionConfig storage config,
        PoolAuctionState storage state,
        uint64 epoch,
        EpochAuction storage auction
    ) internal {
        if (auction.bid == 0) {
            return;
        }
        _materializeEpoch(poolId, config, epoch, auction);

        uint128 remaining = auction.totalDrip - auction.donated;
        if (remaining == 0) {
            return;
        }
        auction.donated = auction.totalDrip;
        _addPending(state, remaining, auction.totalDrip);
    }

    /// @dev Adds to the pending-donation bucket, (re)initializing the throttle clock whenever the
    ///      bucket transitions from empty to non-empty. Without this, a stale pendingLastDripTime
    ///      left over from a previously-drained bucket would let the first drip of a fresh bucket
    ///      compute a full-epoch elapsed interval and release the whole thing to a same-block JIT.
    ///      `epochDrip` is the totalDrip of the epoch the value came from; the bucket releases at
    ///      the pace of the largest contributing epoch (see pendingReleasePerEpoch).
    function _addPending(PoolAuctionState storage state, uint256 amount, uint128 epochDrip) internal {
        if (amount == 0) {
            return;
        }
        if (state.pendingDonation == 0) {
            state.pendingLastDripTime = uint64(block.timestamp);
            state.hasPending = true;
        }
        if (epochDrip > state.pendingReleasePerEpoch) {
            state.pendingReleasePerEpoch = epochDrip;
        }
        state.pendingDonation += amount;
    }

    /// @dev Splits the winning bid into protocol fee and drip amount, exactly once per epoch.
    function _materializeEpoch(
        PoolId poolId,
        PoolAuctionConfig storage config,
        uint64 epoch,
        EpochAuction storage auction
    ) internal {
        // callers guard on a nonzero bid (directly or via the activeHasBid mirror), and a
        // materialized nonzero bid always has a nonzero totalDrip (protocol fee is capped at
        // 20%), so totalDrip doubles as the materialized flag
        if (auction.totalDrip != 0) {
            return;
        }

        uint256 protocolFee = uint256(auction.bid) * config.protocolFeeBps / BPS_DENOMINATOR;
        auction.totalDrip = auction.bid - uint128(protocolFee);
        if (protocolFee != 0) {
            protocolFeesAccrued[config.auctionCurrency][config.protocolFeeRecipient] += protocolFee;
        }
        emit EpochMaterialized(poolId, epoch, auction.executor, auction.bid, protocolFee);
    }

    // ==================== Internal: dripping ====================

    function _dripAvailable(
        PoolKey memory key,
        PoolId poolId,
        PoolAuctionConfig storage config,
        PoolAuctionState storage state
    ) internal returns (uint256 amountDonated) {
        // both gates come from state slot 0 (already warm after _syncPool), so an idle
        // configured pool pays no auction-struct or pending-bucket SLOADs at all
        if (state.hasPending) {
            amountDonated = _dripPending(key, poolId, config, state);
        }
        if (state.activeHasBid) {
            amountDonated += _dripActiveEpoch(key, poolId, config, state);
        }
    }

    /// @dev Releases the pending-donation bucket gradually rather than in one lump. donate()
    ///      credits whoever is in range at that instant, so dumping the whole bucket at once
    ///      lets a single-block JIT position capture all of it. Each release is throttled by
    ///      minDripSeconds and bounded to (elapsed / epochLength) of pendingReleasePerEpoch - the
    ///      largest single epoch's drip that fed the bucket - with the catch-up window capped at
    ///      one epoch. The bound is deliberately NOT a fraction of the whole bucket: the bucket
    ///      aggregates every carried epoch, so a fraction of it would hand a dust LP that appears
    ///      after a long zero-liquidity stretch a slice that grows with the number of epochs
    ///      carried. Pacing by one epoch's drip keeps the per-slice exposure identical to the
    ///      active-epoch drip, whatever the aggregate; a bucket of N epochs takes ~N epochs to
    ///      drain. Crucially, whenever the pool has no in-range liquidity the throttle clock is
    ///      advanced, so an idle zero-liquidity stretch is NOT later paid out as one large
    ///      catch-up slice to the first LP that reappears (which would be the sole in-range
    ///      recipient of the whole accrued bucket). A JIT therefore has to hold liquidity for at
    ///      least minDripSeconds to receive even one bounded slice. This bounds, but does not
    ///      fully eliminate, point-in-time JIT exposure - a known tradeoff of donate-based
    ///      distribution.
    function _dripPending(
        PoolKey memory key,
        PoolId poolId,
        PoolAuctionConfig storage config,
        PoolAuctionState storage state
    ) internal returns (uint256 amountToDonate) {
        uint256 pending = state.pendingDonation;
        if (pending == 0) {
            return 0;
        }

        // Cannot donate without in-range liquidity; advance the clock so the gap cannot become a
        // giant catch-up slice once liquidity returns.
        if (StateLibrary.getLiquidity(poolManager, poolId) == 0) {
            state.pendingLastDripTime = uint64(block.timestamp);
            return 0;
        }

        uint64 last = state.pendingLastDripTime;
        if (last != 0 && block.timestamp < uint256(last) + config.minDripSeconds) {
            return 0;
        }

        uint256 elapsed = last == 0 ? config.minDripSeconds : block.timestamp - last;
        if (elapsed > config.epochLengthSeconds) {
            elapsed = config.epochLengthSeconds; // cap the catch-up at one epoch's worth
        }
        // Pace by the largest contributing epoch's drip, never by the aggregate. Round UP so
        // every release moves at least one base unit - the bucket self-drains without a
        // flush-on-zero branch, which for a small bucket against a long epoch (e.g. low-decimal
        // currencies) would dump the whole bucket to the first LP.
        uint256 pace = state.pendingReleasePerEpoch;
        if (pace > pending) {
            pace = pending; // legacy or dust bucket: never release faster than the old whole-bucket rule
        }
        uint256 release = FullMath.mulDivRoundingUp(pace, elapsed, config.epochLengthSeconds);
        if (release > pending) {
            release = pending;
        }
        if (release > MAX_BID_AMOUNT) {
            release = MAX_BID_AMOUNT; // keep each donate within int128 range
        }

        amountToDonate = _donate(key, poolId, config, release);
        if (amountToDonate == 0) {
            // donate failed (e.g. broken auction currency): back off for minDripSeconds instead
            // of re-attempting - and re-paying the failed transfer's gas - on every pool touch
            state.pendingLastDripTime = uint64(block.timestamp);
            return 0;
        }
        uint256 pendingRemaining = pending - amountToDonate;
        state.pendingDonation = pendingRemaining;
        if (pendingRemaining == 0) {
            state.hasPending = false;
            state.pendingReleasePerEpoch = 0;
        }
        state.pendingLastDripTime = uint64(block.timestamp);
        emit PendingDonationDripped(poolId, amountToDonate, pendingRemaining);
    }

    function _dripActiveEpoch(
        PoolKey memory key,
        PoolId poolId,
        PoolAuctionConfig storage config,
        PoolAuctionState storage state
    ) internal returns (uint256 amountToDonate) {
        // caller gates on state.activeHasBid, so active.bid != 0 here
        EpochAuction storage auction = state.active;

        // Throttle FIRST: a throttled touch then pays only this slot's SLOAD - not the
        // bid/totalDrip slot and not the PoolManager liquidity read. Vesting is computed from
        // epochStart and `donated`, so returning early loses nothing; the zero-liquidity parking
        // below is deferred by at most one throttle window, i.e. one bounded slice - exactly the
        // granularity the anti-JIT throttle already accepts.
        if (!liquidationCheckpoint && auction.lastDripTime != 0 && block.timestamp < uint256(auction.lastDripTime) + config.minDripSeconds) {
            return 0;
        }

        uint64 epoch = state.activeEpoch;
        // every caller runs _syncPool first, so epochStart <= block.timestamp < epochEnd holds
        uint256 epochStart = uint256(config.epochStartTime) + uint256(epoch) * uint256(config.epochLengthSeconds);

        _materializeEpoch(poolId, config, epoch, auction);

        // totalDrip is nonzero after materializing a nonzero bid (protocol fee capped at 20%);
        // the >= also safely covers the fully-donated epoch
        uint128 totalDrip = auction.totalDrip;
        if (auction.donated >= totalDrip) {
            return 0;
        }

        uint256 vested = uint256(totalDrip) * (block.timestamp - epochStart) / config.epochLengthSeconds;
        uint256 claimable = vested - auction.donated;
        if (claimable == 0) {
            return 0;
        }

        // No in-range liquidity: park the newly-vested slice into the pending bucket (anti-JIT
        // gradual release) instead of letting it dump to the first LP that reappears, and mark
        // it donated so it is not counted twice. Mirrors _dripPending's zero-liquidity handling.
        if (StateLibrary.getLiquidity(poolManager, poolId) == 0) {
            auction.donated += uint128(claimable);
            _addPending(state, claimable, totalDrip);
            return 0;
        }

        amountToDonate = _donate(key, poolId, config, claimable);
        if (amountToDonate == 0) {
            // donate failed (e.g. blacklisting auction currency): park the vested slice into the
            // pending bucket, exactly like the zero-liquidity branch, and back off for
            // minDripSeconds. Leaving it claimable instead would let it keep accruing across the
            // whole outage and pay out in ONE lump - the entire epoch's drip so far - to whoever
            // is in range the moment donates work again, i.e. to a JIT position that entered
            // during the outage. Parked value recovers through _dripPending's paced release
            // (one epoch's drip per epoch length, throttled), the same anti-JIT bound as a
            // zero-liquidity gap. The active epoch keeps vesting from `donated`, so nothing is
            // counted twice.
            auction.donated += uint128(claimable);
            auction.lastDripTime = uint64(block.timestamp);
            _addPending(state, claimable, totalDrip);
            return 0;
        }

        auction.donated += uint128(amountToDonate);
        auction.lastDripTime = uint64(block.timestamp);
        emit EpochDripped(poolId, epoch, amountToDonate, auction.donated);
    }

    /// @dev Donates `amount` of the auction currency to the pool's in-range liquidity.
    ///      Returns 0 (keeping the value pending) while the pool has no active liquidity, and
    ///      also returns 0 - without reverting - if the donate/settle leg reverts (e.g. a
    ///      blacklisting or fee-on-transfer auction currency). Isolating the failure this way
    ///      guarantees a misbehaving currency can neither brick pool swaps/liquidity ops nor
    ///      void a winner's fee override; the undonated value simply stays pending.
    function _donate(PoolKey memory key, PoolId poolId, PoolAuctionConfig storage config, uint256 amount)
        internal
        returns (uint256 amountToDonate)
    {
        if (amount == 0 || amount > MAX_BID_AMOUNT || StateLibrary.getLiquidity(poolManager, poolId) == 0) {
            return 0;
        }

        // External self-call so a revert in donate/sync/transfer/settle is caught here and
        // rolls back only this donation (the delta it created is undone with it).
        try this.donateExternal(key, config.auctionCurrency, amount) {
            amountToDonate = amount;
        } catch {
            if (liquidationCheckpoint) revert LiquidationDistributionFailed();
            emit DonateFailed(poolId, amount);
            return 0;
        }
    }

    /// @dev Self-only executor for a single donation, so `_donate` can wrap it in try/catch.
    ///      Runs inside the same PoolManager unlock as the caller.
    ///
    ///      @custom:accepted-risk AUDIT-ACCEPTED-CONTROLLER-DRIP-SYNC
    ///      The drip pays its donate debt with sync -> transfer -> settle INSIDE the integrator's
    ///      unlock (reached from the hook's beforeSwap / beforeAddLiquidity / beforeRemoveLiquidity).
    ///      PoolManager.sync records ONE synced currency plus its reserves in transient storage and
    ///      settle() consumes and clears that record. A caller using the PRE-payment ordering
    ///      `sync(X) -> transfer X -> swap/modifyLiquidity -> settle()` finds its record overwritten
    ///      and cleared by the drip: its settle() then runs the native branch (paid = msg.value = 0),
    ///      its X delta stays open and the unlock reverts CurrencyNotSettled. Failure mode: that
    ///      caller's transaction reverts atomically - no funds move, nothing is stranded, and the
    ///      pool is not blocked for anyone else (the drip is throttled per pool and memoized per
    ///      transaction, so a retry with the standard ordering succeeds).
    ///      Assumption accepted: integrators sync immediately before paying (the post-action
    ///      ordering `swap -> sync -> transfer -> settle`, or ERC-6909 burn / native value), which is
    ///      what every Uniswap router, the PositionManager and this hook's own actions do.
    ///      Not restructured: donate() needs its delta settled within the same unlock, and paying it
    ///      from ERC-6909 claims instead of sync/settle would require pre-minted claim inventory per
    ///      auction currency - a larger surface than the documented constraint.
    function donateExternal(PoolKey calldata key, Currency currency, uint256 amount) external {
        if (msg.sender != address(this)) {
            revert Unauthorized();
        }
        bool isCurrency0 = currency == key.currency0;
        poolManager.donate(key, isCurrency0 ? amount : 0, isCurrency0 ? 0 : amount, "");

        // Deliberately NOT CurrencySettler.settle: it discards PoolManager's credited amount.
        // If the auction currency takes a transfer fee, the PoolManager receives less than
        // `amount` and the donate's debt stays partially unsettled - without this check the
        // self-call would return success, _donate's catch would not fire, and the outer unlock
        // would revert CurrencyNotSettled outside the isolation, blocking the pool's swaps and
        // liquidity ops whenever a drip is attempted. Reverting here instead rolls the whole
        // donation back through the existing catch (DonateFailed + retry back-off).
        poolManager.sync(currency);
        IERC20 token = IERC20(Currency.unwrap(currency));
        uint256 balanceBefore = token.balanceOf(address(this));
        token.safeTransfer(address(poolManager), amount);
        if (poolManager.settle() != amount) {
            revert ExactTransferFailed();
        }
        // Also verify OUR debit: a sender-side surcharge (controller debited amount + fee while
        // the PoolManager is credited exactly amount) would pass the settle check but silently
        // consume funds backing refunds and protocol fees, making the controller insolvent.
        if (balanceBefore - token.balanceOf(address(this)) != amount) {
            revert ExactTransferFailed();
        }
    }
}
