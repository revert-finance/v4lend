# Revert v4lend

`v4lend` is a Uniswap v4-native lending and automation codebase.

It includes:

- a lending vault that accepts Uniswap v4 LP NFTs as collateral,
- a two-source oracle for valuing LP positions with Chainlink-compatible feeds and Uniswap v3 TWAP verification,
- a Uniswap v4 hook for on-swap automation,
- standalone automators for operator-driven execution,
- transformers for vault-managed position changes,
- liquidation helpers and shared planning / swap utilities.

The system is designed around Uniswap v4 positions as the core primitive: positions can be valued, financed, transformed, and automatically managed.

## Hookathon demo

This repo includes a working end-to-end hook demo for judges in [script/demo](script/demo).

Quick start:

```sh
git clone https://github.com/revert-finance/v4lend.git
cd v4lend
forge build
forge test
forge script script/demo/UnichainForkHookathonE2E.s.sol:UnichainForkHookathonE2E -vv
```

The fork-only end-to-end demo in [UnichainForkHookathonE2E.s.sol](script/demo/UnichainForkHookathonE2E.s.sol) does the following:

- deploys the full local demo stack on top of a Unichain fork,
- deploys and wires the oracle, hook, vault, and transformer contracts,
- initializes a hooked demo pool,
- mints one wide ambient liquidity position so the pool stays swappable,
- mints one narrow hooked position and moves it into the vault with zero debt,
- configures `MODE_AUTO_RANGE | MODE_AUTO_LEVERAGE | MODE_AUTO_EXIT`,
- verifies that configuration itself immediately triggers `AUTO_LEVERAGE` from zero debt,
- pushes price upward until `AUTO_RANGE` remints the position into a new range,
- then swaps price back down until the reminted position is fully unwound by `AUTO_EXIT`.

Notes:

- this script is a local fork demo, not a broadcast deployment flow,
- it uses mock ERC20s and demo-only single-source Chainlink-style feeds for the demo pool while still using live Unichain v4 infrastructure,
- a successful run logs the immediate config-time leverage rebalance from zero debt, then the `AUTO_RANGE` remint, and finally the lower-side `AUTO_EXIT` unwind.

### Partner integrations

This project was built for use with Unichain.

## Main modules

### `V4Vault`

[src/vault/V4Vault.sol](src/vault/V4Vault.sol)

An ERC4626 lending vault for a single borrow/lend asset. Users deposit the vault asset to lend, and borrowers post Uniswap v4 LP positions as collateral.

Main responsibilities:

- ERC4626 deposits, mints, withdrawals, and redeems
- borrowing and repayment against LP collateral
- liquidation and reserve accounting
- transformer-based atomic collateral management
- hook allowlisting and collateral token configuration

### `V4Oracle`

[src/oracle/V4Oracle.sol](src/oracle/V4Oracle.sol)

Values Uniswap v4 LP positions using Chainlink-compatible feeds plus Uniswap v3 TWAP verification. The normal production mode is `CHAINLINK_TWAP_VERIFY`: Chainlink-compatible prices are used for valuation, Uniswap v3 TWAPs verify that source, and the live v4 pool spot price is still checked against the derived oracle price.

Main responsibilities:

- price normalization into a common reference asset
- Chainlink-compatible and Uniswap v3 TWAP source-deviation checks
- LP value and fee valuation
- pool price vs oracle price deviation checks
- emergency oracle source-mode switching
- L2 sequencer uptime guard support

### `RevertHook`

[src/RevertHook.sol](src/RevertHook.sol)

A Uniswap v4 hook that automates LP management from swap callbacks.

The public hook entrypoint lives at the top level, while the hook implementation is split under [src/hook](src/hook):

- views and admin/config logic
- callback flow
- trigger bookkeeping
- immediate execution logic
- execution delegates for position, auto-lend, and auto-leverage actions

Supported hook-side automation modes include:

- auto exit
- auto range
- auto collect
- auto lend
- auto leverage

### Arbitrage auction (`HookAuctionController`)

[src/hook/HookAuctionController.sol](src/hook/HookAuctionController.sol)

A per-pool auction that converts arbitrage value (LVR) into LP income on dynamic-fee pools using `RevertHook`:

- Searchers bid during epoch N (English auction, timestamp-based epochs) for a discounted-LP-fee executor slot in epoch N + 1.
- The winner is the contract that calls `PoolManager.swap` directly (its registered executor); it pays `normalLpFee` reduced by `feeDiscountPpm`, everyone else pays the baseline.
- The winning bid, minus a protocol fee, is dripped to in-range LPs via `PoolManager.donate()`, vested linearly over the epoch with throttled anti-JIT release.
- Outbid and refunded bids are escrowed pull-based (`claimRefund`). A bid is consumed once its epoch starts: the discount right is self-serve under lazy sync (the winner's first swap promotes and discounts), so a no-show winner's bid drips to LPs deterministically - never dependent on third-party touches. Only wind-down refunds a queued, not-yet-started bid.
- Per-pool wind-down via `setBiddingEnabled(false)`: new bids stop, the running epoch is honored, vested proceeds finish dripping.
- Staged launch: `configurePool` with `biddingEnabled: false` mirrors the baseline fee without opening bidding - a dynamic-fee pool otherwise trades at the v4 default of 0% LP fee until configured. Create the pool, configure it staged (ideally in the same script), and flip `setBiddingEnabled(true)` when the bidder ecosystem is ready. (`HookLeaseController` supports the same via `leasingEnabled: false`.)
- Bidding is permissionless; an owner-managed executor denylist (`setExecutorDenied`) blocks shared routers so a bidder cannot hand the discount to all router traffic.
- A bid names the epoch it is for: `nextBidQuote(poolId)` returns `(targetEpoch, minBid)` and `bidNext(key, executor, expectedEpoch, amount)` reverts `StaleEpoch(expected, actual)` when the pool has rolled past the quoted epoch (a transaction included after the boundary no longer lands as an opening bid for the epoch after). `minNextBid(poolId)` remains as a wrapper around the quote; `BidPlaced` reports the target epoch.

Auctioned pools must be created with `LPFeeLibrary.DYNAMIC_FEE_FLAG`. The hook calls the controller directly from `beforeSwap` / `beforeAddLiquidity` / `beforeRemoveLiquidity`; the controller's hook entrypoints are non-reverting by construction, and a misbehaving auction currency (blacklist, fee-on-transfer) only pauses dripping - it cannot block swaps, liquidity changes, or liquidations.

### Harberger lease (`HookLeaseController`) - alternative mechanism

[src/hook/HookLeaseController.sol](src/hook/HookLeaseController.sol)

An alternative to the epoch auction that sells the same discounted-fee executor slot as a continuous Harberger lease instead of per-epoch bids:

- One lessee holds the slot at a time. They self-assess a price (escrowed as a deposit) and pay rent on it continuously at a per-second tax rate; the rent, minus a protocol fee, drips to in-range LPs with the same throttled anti-JIT release.
- Every start or buyout commits a nonrefundable minimum rent of the initial rent-per-second rate times `minRentDepositSeconds`. Time-accrued rent counts toward that commitment; an exit, buyout, or eviction charges any unpaid remainder before refunding escrow. Lowering the price does not reduce the existing commitment, and the extra early-termination charge is distributed through the throttled pending-donation bucket after the protocol fee.
- Anyone can take the slot at any time by buying it out at the self-assessed price plus `minBuyoutBumpPpm`; the old lessee's deposit and rent remaining after the minimum charge go to pull-refund escrow. Self-assessing low invites a cheap buyout, self-assessing high costs more rent - the classic Harberger honesty incentive.
- The discount is active only while the prepaid rent covers the current time; when it runs out the discount stops automatically (no eviction needed for correctness).
- Per-pool wind-down via `setLeasingEnabled(false)`: no new leases, buyouts, rent top-ups or price raises; the running lease is honored while its prepaid rent lasts, and `evictLease` can clear a rent-insolvent lease whose lessee never exits.
- Rent parked in the pending bucket (no in-range liquidity, failed donate, early-termination charge) releases at a pace of one `dripHorizonSeconds` of rent at the lease price, and a contribution can raise that pace by at most its own size: entering at the minimum price, raising the refundable price and exiting no longer re-paces the whole bucket.
- A lease action inside a drip window (`fundRent`, `setPrice`, ...) accrues the rent due into `throttledRent(poolId)` instead of the slow pending stream; it is donated as fresh rent at the next unthrottled touch and folded into the exit bucket on exit, buyout or eviction, so dusting the lease with 1-wei top-ups cannot divert the live rent stream.

Both controllers implement the same hook-facing `IHookAuctionController` interface with the same safety construction (non-reverting entrypoints, isolated donate leg, exact-transfer checks, executor denylist). A deployment chooses the mechanism by wiring ONE of the two as the hook's immutable auction controller; the deploy scripts wire the epoch auction by default.

### Standalone automators

[src/automators](src/automators)

Operator-driven contracts that execute one automation strategy at a time:

- [AutoCollect.sol](src/automators/AutoCollect.sol)
- [AutoExit.sol](src/automators/AutoExit.sol)
- [AutoLend.sol](src/automators/AutoLend.sol)
- [AutoLeverage.sol](src/automators/AutoLeverage.sol)
- [AutoRange.sol](src/automators/AutoRange.sol)
- [AuctionArbExecutor.sol](src/automators/AuctionArbExecutor.sol) - an owner-operated arbitrage router intended to be registered as an auction winner's executor

These are useful when automation should be triggered by operators or keepers instead of fully inside the hook path.

Behaviour worth knowing when operating them (Cantina remediation):

- Vault remints follow the loan. An automator answers `supportsVaultRemint()` with `true` (AutoLend: `false`, its lending state is keyed by the NFT and must be exited first); the vault tracks such targets per loan when they are approved with `approveTransform` - at most 8 per loan, the ninth approval reverts `InvalidConfig` - and after a remint by another transformer calls `migrateVaultPosition(oldTokenId, newTokenId)` on each. The config moves to the replacement inside the same pool (`ConfigMigrated`); a replacement in another pool (a `V4Utils` CHANGE_RANGE into another fee tier or hook) retires the config (`ConfigRetired`) because its tick thresholds refer to the original pool, and the owner reconfigures the new token if wanted. The vault copies the target approval to the replacement in both cases.
- `AutoLend.deposit` refuses an NFT with an active standalone `AutoExit` config (`ActiveAutoExit`): a lent position cannot be exited and an armed exit cannot be lent. Deactivate one of the two first.
- `AutoLend.withdraw` refuses a RevertHook remint-migration claim (36-byte tagged `hookData`) on a partial redeem that mints a new NFT (`PartialRemintClaim`): the hook honours such a claim once, so operators mint non-final tranches untagged and tag only the final tranche, which then carries the hook config.
- `AutoLeverage` deleverage sizes the removal with conversion costs included (`AutoLeverageLib.removalToTarget`): the owner's `maxSwapSlippageBps` in bounded mode, a fixed 300 bps when oracle slippage is disabled (`maxSwapSlippageBps == 10000`). Bounded mode budgets the full bound for the whole removal even when only part of it needs converting or the realised cost is lower, so a deleverage lands at or below target inside the band rather than above it.

### Vault transformers

[src/vault/transformers](src/vault/transformers)

Atomic position-management helpers used directly or through `V4Vault.transform(...)`:

- [V4Utils.sol](src/vault/transformers/V4Utils.sol) for range changes, compounding, swaps, and mint/increase flows
- [LeverageTransformer.sol](src/vault/transformers/LeverageTransformer.sol) for leverage up/down and leveraged entry

### Liquidation helper

[src/vault/liquidation/FlashloanLiquidator.sol](src/vault/liquidation/FlashloanLiquidator.sol)

A helper that uses a flash loan to liquidate vault loans and route the seized collateral through swaps.

## Repository layout

```text
src/
  RevertHook.sol
  automators/
  hook/
    interfaces/
    lib/
  oracle/
    interfaces/
  shared/
    math/
    planning/
    swap/
  vault/
    interfaces/
    liquidation/
    transformers/

test/
  automators/
    utils/
  hook/
    invariants/
    lib/
  oracle/
  shared/
    math/
    planning/
  utils/
    libraries/
  vault/
    invariants/
    support/
    transformers/
```

A few useful conventions in the current tree:

- `src/hook/` contains hook internals; only `RevertHook.sol` stays at top level.
- `src/shared/` contains reusable math, planning, and swap helpers.
- `src/vault/` contains the lending system, its interfaces, transformers, and liquidation helpers.
- the test tree mirrors the source tree closely.

## Development setup

### Requirements

- [Foundry](https://book.getfoundry.sh/getting-started/installation)
- git

### Clone and install

```sh
git clone https://github.com/revert-finance/v4lend.git
cd v4lend
forge build
```

On a fresh clone, the first `forge build` will automatically fetch the missing dependencies.

If you want to prefetch them yourself instead:

```sh
git submodule update --init --recursive
forge build
```

## Testing

A large part of the suite runs against a mainnet fork at a fixed block and needs an archive RPC.
GitHub CI holds no RPC credential and runs only the local (non-fork) suites; the fork suites are
run locally before merging.

Fork tests read `MAINNET_RPC_URL` and fall back to `https://ethereum-rpc.publicnode.com`, which
rate-limits and is not an archive endpoint, so set your own:

```sh
MAINNET_RPC_URL=<your archive RPC URL> forge test
```

The fork suites are the `AutomatorTestBase` suites (`test/automators/Auto*.t.sol` and
`test/automators/CantinaFixesAutomators.t.sol`),
`test/oracle/V4OracleTest.t.sol`, and the `V4ForkTestBase` suites (`test/vault/V4Vault.t.sol`,
`test/vault/V4VaultHook.t.sol`, `test/vault/transformers/V4Utils*Test.sol`). To run only what CI
runs, exclude them with the same glob as `.github/workflows/test.yml`:

```sh
forge test --no-match-path "{test/automators/Auto*.t.sol,test/automators/CantinaFixesAutomators.t.sol,test/oracle/V4OracleTest.t.sol,test/vault/V4Vault.t.sol,test/vault/V4VaultHook.t.sol,test/vault/transformers/V4Utils*Test.sol}"
```

Run the Cantina regressions, swap gas profiles and production runtime-size check with the same compiler settings as CI. Use the archive RPC for regressions that exercise fork fixtures.

```sh
forge test --match-test 'testV4LE[0-9]+_'
forge test --match-contract SwapGasProfileTest -vv
forge build --sizes --skip test script
```

The [Cantina findings ledger](docs/audit-cantina-findings.md) maps contest IDs to the relevant regression names.

Run with traces:

```sh
forge test -vvv
```

Useful targeted suites:

```sh
forge test --match-path test/hook/RevertHook.t.sol
forge test --match-path test/vault/V4Vault.t.sol
forge test --match-path test/oracle/V4OracleTest.t.sol
forge test --match-path test/automators/AutoRange.t.sol
```

Invariant-heavy areas also have dedicated suites under:

- [test/hook/invariants](test/hook/invariants)
- [test/vault/invariants](test/vault/invariants)

Check contract sizes:

```sh
forge build --sizes
```

## Deployment scripts

Deployment scripts live in [script/](script).

Main entrypoints:

- [DeployBase.s.sol](script/DeployBase.s.sol): full Base deployment for oracle, vault, hook, and related contracts
- [DeployArbitrum.s.sol](script/DeployArbitrum.s.sol): full Arbitrum deployment for oracle, vault, hook, and related contracts
- [DeployUnichain.s.sol](script/DeployUnichain.s.sol): full Unichain deployment for oracle, vault, hook, and related contracts
- [DeployMainnet.s.sol](script/DeployMainnet.s.sol): full Ethereum mainnet deployment for oracle, vault, hook, and related contracts
- [DeployV4Utils.s.sol](script/DeployV4Utils.s.sol): standalone deployment for `V4Utils`

Example pattern:

```sh
forge script script/DeployBase.s.sol:DeployBase \
  --rpc-url <RPC_URL> \
  --chain-id <CHAIN_ID> \
  --broadcast
```

The hook deployment scripts mine a CREATE2 salt so the deployed hook address has the required Uniswap v4 hook flags.

Production deployment scripts configure two-source oracle mode for lendable/collateralizable tokens. Unichain uses USDC-referenced v3 TWAP pools for its USDC vault deployment and skips WBTC collateral in production until a suitable WBTC/USDC TWAP pool exists. `ALLOW_SINGLE_SOURCE_ORACLE=true` is reserved for explicit non-production or emergency deployments.

See [docs/deployment-checklist.md](docs/deployment-checklist.md) for the deployment checklist.

## Configuration model

Token and feature support is configuration-dependent.

### Oracle configuration is required for

- vault loan valuation and health checks,
- hook value checks and oracle-distance guardrails,
- automator slippage checks when slippage is not disabled.

Default production oracle config:

- `mode`: `CHAINLINK_TWAP_VERIFY`
- `twapSeconds`: `30 minutes` for production TWAPs; `0` uses the v3 pool spot price, matching the old V3Oracle behavior
- source deviation: `200` basis points unless the asset needs a stricter limit
- v4 pool spot deviation: `MAX_POOL_PRICE_DIFFERENCE = 200`

A token is lendable/collateralizable only when both oracle sources are configured and healthy. Native ETH is priced through a WETH TWAP alias. `TWAP_CHAINLINK_VERIFY` is the inverted two-source mode (TWAP valuation verified against the Chainlink-compatible feed); `CHAINLINK` and `TWAP` are temporary single-source emergency modes, not normal deployment modes.

Relevant admin calls:

- `V4Oracle.setTokenConfig(...)`
- `V4Oracle.setOracleMode(...)`
- `V4Oracle.setEmergencyAdmin(...)`
- `V4Oracle.setMaxPoolPriceDifference(...)`
- `V4Oracle.setSequencerUptimeFeed(...)`

### Vault configuration is required for

- accepted collateral tokens,
- collateral factors and value limits,
- allowed position hooks,
- allowed transformer contracts.

Only positions whose hook is explicitly allowlisted can be deposited as collateral. Non-hooked positions require allowlisting `address(0)`; the production deployment scripts allowlist only the `RevertHook`, so plain (non-hooked) v4 positions are not accepted as collateral unless an admin additionally allowlists `address(0)`.

Relevant admin calls:

- `V4Vault.setTokenConfig(...)`
- `V4Vault.setHookAllowList(...)`
- `V4Vault.setTransformer(...)`
- `V4Vault.setLimits(...)`

### Hook / automation configuration is required for

- protocol fee controller parameters,
- protocol-managed swap routes,
- oracle-distance limits,
- minimum position value,
- per-position automation mode settings,
- per-position swap protection settings,
- auto-lend token-to-vault routing,
- per-pool arbitrage auctions (epoch length, winner discount, reserve, bump, protocol fee),
- the auction executor denylist.

Relevant admin calls:

- `HookFeeController.setProtocolFeeRecipient(...)`
- `HookFeeController.setLpFeeBps(...)`
- `HookFeeController.setAutoLendFeeBps(...)`
- `HookFeeController.setDefaultSwapFeeBps(...)`
- `HookFeeController.setPoolOverrideSwapFeeBps(...)`
- `HookRouteController.setRoute(...)`
- `HookRouteController.clearRoute(...)`
- `RevertHook.setSwapProtectionConfig(...)`
- `RevertHook.setPositionConfig(...)`
- `RevertHook.setMaxTicksFromOracle(...)`
- `RevertHook.setMinPositionValueNative(...)`
- `RevertHook.setAutoLendVault(...)`
- `HookAuctionController.configurePool(...)`
- `HookAuctionController.setBiddingEnabled(...)`
- `HookAuctionController.setNormalLpFee(...)` (only while no bid is outstanding)
- `HookAuctionController.setExecutorDenied(...)`
- `HookAuctionController.sweepPendingDonation(...)` (rescue, only after wind-down)

## Operational notes

- `RevertHook` should be treated as an oracle-enabled-pool system. In practice, active hook automation depends on oracle pricing for position valuation and oracle-bounded trigger processing.
- Long-tail pairs can still work in some automation flows when oracle-based slippage checks are intentionally disabled with `10000` bps and only `amountOutMin` is enforced.
- That long-tail mode applies to selected standalone automator flows, not to the hook in the same way.
- Vault lending and borrowing always depend on the oracle and token configuration being set correctly.
- Production vault collateral should not be enabled until the token has a healthy Chainlink-compatible feed, a healthy Uniswap v3 TWAP pool against the oracle reference token, and passing fork validation.
- The hook and the automators are intentionally separate execution models. The hook is for swap-time automation; the automators are for operator-triggered workflows.
- Delegatecall targets under [src/hook](src/hook) are execution helpers for the hook, not standalone products.
- Auction executors must call `PoolManager.swap` directly. Registering a shared router as an executor would give every trader routing through it the discounted fee; deploy scripts seed the denylist with each chain's UniversalRouter, and operators should extend it with other shared routers or aggregators used on the chain.
- Hook automation follows a reminted position through `V4Vault.transform` automatically, and through a direct `V4Utils` range change when the caller opts in by setting `increaseLiquidityHookData` to `abi.encodePacked(REMINT_MIGRATION_TAG, oldTokenId)` (tag: `bytes4(keccak256("RevertHookRemintMigration(uint256)"))`); the hook checks that claim against the caller's ERC721 authority over the old token. Without the opt-in the replacement NFT starts with no automation config and the owner calls `RevertHook.setPositionConfig(...)` on it; the old NFT stays with the owner, so its config and any auto-lend shares remain reachable. The tag is for direct (non-vault) range changes only: a `V4Utils` instruction executed through `V4Vault.transform` must leave `increaseLiquidityHookData` empty, because the vault's own `migrateVaultPosition` notification already migrates the automation and the hook refuses a second, tagged claim on a vault-held token by reverting the whole transform.
- Hook-managed swaps have no default output floor. They are bounded by the oracle window (`setMaxTicksFromOracle`, 100 ticks at deploy) and by the oracle's own pool-deviation guard, not by an `amountOutMin`; owners of large positions should set `RevertHook.setSwapProtectionConfig(...)`. Trigger-driven actions inherit that window from swap traversal; permissionless `autoCollect` is price-checked against it directly, since it never traverses. The assumptions and worst case are recorded at `AUDIT-ACCEPTED-HOOK-SWAP-NO-SLIPPAGE-FLOOR` in [src/hook/RevertHookSwapActions.sol](src/hook/RevertHookSwapActions.sol).
- The auction's drip distribution is point-in-time to in-range liquidity (like v4 swap fees), with throttled release bounding JIT capture; it is not time-weighted per position.

## Security model

This codebase is built around a few important trust assumptions:

- owners/admins are trusted to configure feeds, TWAP pools, emergency modes, collateral factors, hook allowlists, and transformers correctly,
- oracle sources are trusted subject to staleness, source-deviation, and v4 pool spot-deviation checks,
- transformer contracts are privileged and must be audited before allowlisting,
- swap data for router-based operations is supplied off-chain and must be validated by the caller or operator.

The source contains additional contract-level security notes in:

- [src/vault/V4Vault.sol](src/vault/V4Vault.sol)
- [src/oracle/V4Oracle.sol](src/oracle/V4Oracle.sol)
- [src/vault/transformers/V4Utils.sol](src/vault/transformers/V4Utils.sol)
- [src/vault/transformers/LeverageTransformer.sol](src/vault/transformers/LeverageTransformer.sol)

## License

Most protocol contracts are released under `BUSL-1.1`. See individual file headers and [LICENSE](LICENSE) for details.
