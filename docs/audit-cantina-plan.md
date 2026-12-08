# Cantina competition findings — remediation plan

Scope: the 78 client-recommended findings (8 High, 70 Medium, all `confirmed`) of the Cantina public
contest "Revert v4lend Competition", exported 2026-12-07 to `docs/cantina-recommended-findings.{md,json}`
(gitignored, regenerate with `script/cantina-export-findings.py`). Audited commit: `f6d0fb4` = `origin/main`.
Cantina contest numbers (`V4LE-<n>`) are a different numbering from the Scan #1/#2 ledgers
(`docs/audit-scan2-findings.md`, `docs/audit-deferred-findings.md`); where a finding cites an earlier
round, the plan says so.

Per-finding code mapping and fix assessments that back this plan are in the five area reports produced
during planning (hook-walk, hook-triggers, hook-actions, calculator, oracle-vault, automators-controllers);
their conclusions are folded in below. Every finding is addressed with a code change; none is re-accepted.

## 1. Baseline and constraints

Sizes on `f6d0fb4` (`forge build --sizes`, runtime bytes / headroom to 24,576):

| Contract | Size | Headroom |
|---|---|---|
| RevertHook (core) | 24,060 | 516 |
| RevertHookPositionActions | 24,177 | 399 |
| RevertHookAutoLendActions | 22,142 | 2,434 |
| RevertHookAutoLeverageActions | 18,675 | 5,901 |
| RevertHookMigrationActions | 13,484 | 11,092 |
| RevertHookSwapActions | 6,559 | 18,017 |
| V4Vault | 23,498 | 1,078 |
| V4Oracle | 16,928 | 7,648 |
| LiquidityCalculator | 11,970 | 12,606 |
| HookAuctionController / HookLeaseController | 14,411 / 15,770 | ~10k / ~8.8k |

Constraints that shape every workstream:

- The core hook and `RevertHookPositionActions` are full. `RevertHookActionBase` and `RevertHookTriggers`
  are inherited by every sidecar, so bytes added there land in each of them. The plan therefore starts
  with two **relocations** (section 3, S7) that free room before feature work lands.
- Hook storage spine is append-only (`docs/hook-hierarchy.md`); new persistent state goes at the end of
  `RevertHookState` or into free bytes of existing structs; transient storage is free to use anywhere.
- Fork suites run locally only (`MAINNET_RPC_URL`, see README "Testing"); CI runs the non-fork glob.
- The previously accepted risk `AUDIT-ACCEPTED-HOOK-TRIGGER-CONSUME` is the sink of about 20 findings.
  It stays only for genuine, position-intrinsic action failures; every attacker-steerable or
  environmental route into it is closed (section 2, S2).

## 2. Structural decisions (what subsumes most findings)

Fixing the findings one by one would not fit in the hook and would leave the root causes in place.
Seven structural changes cover roughly 60 of the 78 findings; the rest are local fixes.

**S1 — No untrusted code runs inside the trigger walk.**
Every native-ETH push from a hook action (`_sendLeftoverTokens`, `_payCollectRewards`,
`_sendLendingProtocolFee`, `autoLendForceExit` unwrap) pays **WETH** instead (the hook already holds
`weth`; `_repayDebtToVault` already wraps). PositionManager-**subscribed** NFTs are refused at
`validatePositionConfig` and skipped+disabled at dispatch (owners can subscribe after configuring).
After S1 the only external code reachable from inside `afterSwap` is PoolManager, PositionManager,
registered vaults, the oracle, WETH9, owner-curated route pools and the pool tokens (ERC777/1363 stay
documented as unsupported). Closes the vehicle for 250, 3810, 2808, 538, 2147, 4099, 3410, 3197(hook half).

**S2 — Dispatcher relocation + failure taxonomy + "consume only the fired node".**
Move `_dispatchAutomationAction`, the five `_handle*`, `_executePositionAction`, `_transformViaVault`
and `_calculateExitTick` out of `RevertHookExecution` into a new sidecar `RevertHookDispatchActions`
(see S7) called via `_delegatecallPassthrough`; expected core saving 1–2 KB. The dispatcher returns a
status:

| Status | Meaning | Walk action |
|---|---|---|
| EXECUTED | action ran | fired node consumed |
| CONSUMED | intrinsic failure (position/config/owner/planner) | fired node consumed, other nodes untouched; deactivate (+`AutomationDisarmed`) only when no node remains |
| DEFERRED | environmental, expected to clear | requeue the entry, stop the walk at this tick with the cursor before it (existing `leftWindow` bookkeeping) |

Environmental = DEFERRED: PositionManager locked (22, checked in `_afterSwap` before popping), vault
`transformedTokenId != 0` (14), route pool outside the oracle window (3896), vault cash/debt-limit
shortfall (6531, 3), unsettled PoolManager reserves (794), insufficient gas for the action budget (392),
vault closing `PriceDifferenceExceeded`/`SourceNotRecovered` (2224, 95). Intrinsic = CONSUMED:
`NotApproved`, `InvalidConfig`, `NoImprovement`, planner failures, zero amounts, and anything
unclassified (so a permanently reverting action still cannot re-fire every swap). Transport: core
pre-checks return the status; sidecar pre-flights `tstore` a status and return without reverting;
`_transformViaVault` becomes `catch (bytes)` and classifies selectors. A `uint8 deferrals` counter in
the free bytes of `PositionState` bounds griefing (N consecutive deferrals ⇒ CONSUMED).
Handlers stop calling `_removePositionTriggersWithConfig` before the action: only the popped node is
consumed; on success the action owns the list (`_finishAutoExit`/`_migrateRemintedPosition` remove the
rest). Invariant: `_isActivated ⇔ at least one armed node` (fee clock stops exactly when protection
stops). Covers 307, 3663, 1424(part 2), 22, 14, 3896, 6531, 794, 2224, and the sink of 551/1181/5957/...

**S3 — Per-action gas budget, transient walk guard, dispatch gate.**
`_tryDelegatecall{gas: budget}` / `transform{gas: budget}` (assembly, no returndata copy), with
`gasleft() < budget*64/63 + reserve` ⇒ DEFERRED (revert `InsufficientGasForAutomation` when nothing has
executed yet, so the trigger is never consumed by an under-gassed swap). Budget ~3M, calibrated after the
planner caps (S4) from new per-action rows in `SwapGasProfile.t.sol`. One transient "action active"
slot (set by the walk and by `unlockCallback`): nested third-party swaps skip the walk (2147); the
permissionless entries `autoCollect`, `autoLendForceExit`, `setPositionConfig` revert while set (538);
`afterAddLiquidity` exempts the V4LE-70 checks only when this slot is set instead of
`msgSender()==hook` (740, 1708). A dispatch gate re-derives the position's live trigger ticks and skips
an id whose live trigger is not the popped tick/direction (4099), skips subscribed NFTs (S1), and skips
ids armed in the same block (`lastArmedBlock` packed into `PositionState`, 2347). Covers 392, 875/6521
(walk half), 2147, 538, 4099, 2347, 740, 1708.

**S4 — Planner postconditions (pure library).**
`LiquidityCalculator` gets stated, fuzz-tested postconditions: input ≤ held (5957, 3769), zero
input-side ⇒ no swap and cast-free below/above-range tails (470, 6299), gross-up rounds up (3769),
bisection never returns a zero-output plan when a positive one exists (1181, 1424 part 1), all walkers
take a `sqrtPriceStop` = per-position price limit ∩ range bound (6441, 875), one per-plan storage-read
budget shared by both walkers with "zero liquidity and nothing initialised ahead ends the quote" (6521,
875), and at the cap return the largest fully-quotable plan instead of `Quote_Truncated` (3270; reverses
the V4LE-114 stance). `autoRange` **reverts** when the replacement cannot be minted instead of swapping
back (6543), which also deletes the restore branch's trigger wipe and frees 300–500 B in
PositionActions.

**S5 — Oracle sqrt-space price pipeline.**
Every source price becomes a `sqrtPriceX96` as early as possible; comparison, cross price, TWAP
inversion and valuation happen in sqrt space with two successive `mulDiv`s per leg, so the only flooring
left is in output units. Deletes `_priceX96FromSqrtPriceX96` / `_sqrtPriceX96FromPriceX96`. Interface:
`PositionState` and the `getValue`/`getLiquidityForValue` returns carry sqrt prices; the only consumer is
`V4Vault._sendPositionValue`. The same `_netValues` rewrite aggregates the hook fee obligation in quote
value (1454) and replaces the `HookChargeUnfundable` revert with "unfundable ⇒ total liquidation" (2985).
Covers 509, 511, 512, 1146, 1454, 2985.

**S6 — Vault accounting from the ledger, not the balance; remint is not admission.**
Utilization from `lent − debt` instead of `balanceOf` (94); global liquidation lock and native share
paid last (15); daily debt quota capped on settled-supply drop (270); `MIN_LEND_EXCHANGE_RATE` deposit
floor (1214); remint re-checks the token cap only for a token the old position did not hold (132);
`validateRiskChange(..., reminted)` forces `validateBorrow` for a debt-bearing remint during recovery
(95); zero-debt transforms skip the valuation (2949); collateral admission bounds the pool LP fee (4);
controller `drip` before the liquidation health check via a vault-side dripper registry (1121).

**S7 — Size strategy: new, properly named sidecars (decision 24, settled).**
Code moves only into a contract whose name says what it does; nothing is parked in a sidecar just
because it has room. (a) New sidecar `RevertHookDispatchActions` (spine up to `RevertHookLookupBase`,
like the other action targets) hosts the dispatcher: `_dispatchAutomationAction`, the five `_handle*`,
`_executePositionAction`, `_transformViaVault`, `_calculateExitTick`, the S3 dispatch gate and the S2
status/taxonomy logic. Core pays one immutable plus one passthrough call (~80 B) and saves 1–2 KB.
(b) New sidecar `RevertHookCollectActions` hosts `executeAutoCollect`, `_payCollectRewards` and the
consolidated autoCollect gate (WS-D); `_executeAutoCollect` repoints to it (~80 B core, PositionActions
−1.5–2 KB). (c) 6543 revert (PositionActions −300–500 B). The debt-bearing exit (295/1479/829) stays in
`RevertHookPositionActions`, its proper home, using the room (b) and (c) free. Each new sidecar needs the
byte-identical `forge inspect storage-layout` check, a constructor-wired immutable on the hook, entries
in `docs/hook-hierarchy.md`, and deployment in every `Deploy*` script and `DeployBaseHookUpgrade`.
Re-measure after each workstream; nothing lands in the core beyond S2/S3's pre-checks and the walk
changes. If V4Vault runs out of room, move `_payLiquidationProceeds`/`_tryTransfer` into
`V4VaultPositionActions`.

## 3. Workstreams

Each workstream is one branch/PR off `origin/main`, one commit per finding (subject carries the
`V4LE-<n>` id, regression tests named `testV4LE<n>_...`), reviewed with Codex as before, and recorded
in a ledger `docs/audit-cantina-findings.md` (disposition + test names per finding). Phase 1 workstreams
are independent and run in parallel worktrees; Phase 2 ones depend on Phase 1 as noted.

### Phase 1 — foundations (parallel)

**WS-A1 Hook dispatcher: relocation, failure taxonomy, fired-node consumption** (S2, S7a)
- Findings: 307, 3663, 1424(p2), 22, 14, 3896, 6531, 794, 2224 (+ the hook side of 95, 2949 as DEFERRED classes).
- Files: `RevertHookExecution.sol` (shrinks), `RevertHookCallbacks.sol` (`_afterSwap` status handling,
  PositionManager-lock pre-check), new `src/hook/RevertHookDispatchActions.sol` (dispatcher sidecar),
  `RevertHookBase.sol` (immutable + passthrough), `script/Deploy*.s.sol` (deploy and wire it),
  `RevertHookTriggers.sol`, `RevertHookState.sol` (`deferrals` in free struct bytes),
  `RevertHookPositionActions.sol` (sidecar pre-flights for route window; `_decreaseLiquidity` returns the
  balance delta so repayment/consolidation swaps size from the action's own proceeds, 2224),
  `RevertHookAutoLendActions.sol` / `RevertHookAutoLeverageActions.sol` (pre-flights: `maxRedeem`, vault
  cash and limits), `RevertHookSwapActions.sol` (classify v4-core transfer failures as DEFERRED, 794).
- Tests: `test/hook/RevertHook.t.sol` + a new `RevertHookDispatchTaxonomy.t.sol` (one test per
  environmental cause proving the node survives and fires on the next swap; intrinsic failure keeps the
  other side's exit node; activation invariant). Existing tests to re-check are listed in the
  hook-triggers report (`:1091`, `:3156`, `:6571`, `:5852`, `:6027`).
- Done when: core hook ≤ 22.5 KB, all existing suites green, `HookActionFailed` carries mode/side/tick.

**WS-B TickLinkedList rework** (245, 401, 2432)
- One data-structure change: append `prev` and `slotOf` (index+1) mappings to `List`; O(1) unlink,
  O(1) membership with swap-remove, LIFO `popTokenIds` with per-entry `pop()` (no deferred drain),
  arm the replacement before removing the retired token's nodes in `_migrateRemintedPosition`.
  Add a per-list cap on distinct tick nodes enforced on external arming (policy value, see §5).
- Files: `src/hook/lib/TickLinkedList.sol`; call sites in `RevertHookTriggers.sol`,
  `RevertHookExecution.sol` (requeue), `RevertHookCallbacks.sol`, `RevertHookImmediate.sol`,
  `RevertHookAutoLendActions.sol`, `RevertHookViews.sol`.
- Tests: `test/hook/lib/TickLinkedList.t.sol` gas-constancy tests (tail unlink, 1,000-entry tick,
  110 rounds of arm/pop), invariant `tokenIds[tick].length == distinct armed ids`,
  `V4VaultHook.t.sol` liquidation behind 500 dust nodes under a fixed gas budget.
- Independent of WS-A1 except the LIFO order assumption (2151 is fixed at dispatch, so FIFO is not relied on).

**WS-C Planner hardening** (S4) — 470, 1181, 1424(p1), 3769, 5957, 6299, 6441, 6521, 875, 3270, 6543, 443
- Files: `src/shared/math/LiquidityCalculator.sol` (all overloads), `RevertHookSwapActions.sol`
  (`planExternalRoute` clamp + price-stop helper), `RevertHookActionBase._buildSwapPlan` (pass
  `tokenId`), `RevertHookPositionActions.autoRange` (revert on failed remint, delete restore branch),
  `src/automators/AutoRange.sol` (443: size the mint at the live price).
- Order inside: postconditions 1–4 → 6299 tails → 6543 revert → read budget / exhaustion stop /
  no-revert-at-cap → price-stop plumbing (only this touches PositionActions ABI) → 443.
- Tests: new `test/shared/math/LiquidityCalculatorProperties.t.sol` with a pool-state fuzzer and
  properties P1–P7 (executable, total, realizes, bounded gas, limit-consistent, differential across the
  three overloads, monotone); a parameterised hook test pinning the crossing swap at offsets
  {0, 1, 1e13, one tick} from the new range bound with a co-armed AUTO_EXIT; the 6543 double-fee test on
  both the direct and the vault path.

**WS-E Oracle precision and fee obligations** (S5) — 509, 511, 512, 1146, 1454, 2985, 95 (oracle half), 4 (controller fee bound)
- Files: `src/oracle/V4Oracle.sol` (`_getChainlinkPriceX96`/`_normalizeChainlinkPrice` →
  `_sqrtPriceFromRatio`, `_getReferencePoolPriceX96`, `_getTWAPPriceX96`, `_requireMaxDifference`,
  `_loadPositionState`, `_netValues`, `getLiquidityForValue`, `_quoteTokenPrice`, `getPoolSqrtPriceX96`,
  `validateRiskChange(+bool reminted)`), `IV4Oracle.sol`, `V4Vault._sendPositionValue` (consumer of the
  new returns), `HookAuctionController`/`HookLeaseController` `normalLpFee` bound (4).
- Domain analysis to document: feed answers < 2^128, decimal gap ≤ 36, staged sqrt for ratios > 2^64.
- Tests: new `test/oracle/V4OraclePricePrecision.t.sol` (the four PoC shapes, both v3 orderings, TWAP
  and zero-window, third-token quote in (1,2) at 200 bps, full-domain fuzz asserting
  `|getValue − exact| ≤ 2 units`); extend `V4OracleFeeObligation.t.sol` (owed > leg ⇒ aggregate
  deduction; unfundable ⇒ full liquidity); keep `V4OracleSqrtBoundary`, `V4OracleExtremeTickValue`,
  `V4OracleChainlinkNormalization`, `V4VaultLiquidationCap` green; `V4OracleRecovery.t.sol` remint
  during recovery reverts `SourceNotRecovered`.

### Phase 2 — builds on Phase 1

**WS-A2 Hook walk safety** (S1, S3) — 250, 3810, 392, 2808, 538, 2147, 4099, 2347, 3410, 3197(hook half), 875/6521 (walk half)
- Depends on WS-A1 (dispatcher sidecar hosts the gate) and WS-C (gas budget calibration).
- Files: `RevertHookActionBase.sol` (`_sendLeftoverTokens` WETH, re-read currency1 after the first leg,
  `lastArmedBlock` stamp in `_copyPositionConfig`), `RevertHookPositionActions.sol` (reward after
  `_increaseLiquidity`, WETH reward), `RevertHookAutoLendActions.sol` (subscriber check in
  `validatePositionConfig`, exact-redeem payout in `autoLendForceExit`, WETH fee),
  `RevertHookMigrationActions.sol` (stamp, dispatch gate), `RevertHookBase.sol` (`_tryDelegatecall{gas}`),
  `RevertHookCallbacks.sol` (gas floor pre-pop/pre-dispatch, transient walk slot),
  `RevertHookExecution.sol` (`unlockCallback` sets the slot), `RevertHookConfig.sol` (stamp; revert while
  an action is active), `RevertHookAccess.sol` (slot constant).
- Tests: `RevertHookNativeAutoLend.t.sol` gas-burner owner (three at one bucket, swap succeeds, owners
  hold WETH), `MockSubscriber` burn/revert (config refused; post-config subscribe skipped+disabled),
  `InsufficientGasForAutomation` window test and requeue-at-budget test, nested-swap-from-callback test,
  stale-popped-id test (4099), one-remint-per-block whipsaw test (2347), `autoLendForceExit` from a
  callback reverts, keeper repricing test (3410), invariant `balanceOf(hook) ≥ _custodiedShares[token]`
  and PoolManager delta count unchanged across hooked swaps. `SwapGasProfile.t.sol` rows per action type.

**WS-A3 Trigger semantics** — 2151, 2047, 63, 961, 551
- Depends on WS-A1 (dispatcher sidecar).
- Exit wins over a farther range/leverage node when already satisfied (2151); carry
  `autoLeverageBaseTick` across the hook's own remint and run leverage after a range action when due
  (2047); reject `AUTO_LEND|AUTO_RANGE` (63; 11→9 valid combinations); shift range-lower and
  relative-exit-lower nodes one spacing down in `_computeTriggerTicksCore` and `_calculateExitTick`,
  re-derive the V4LE-16 "already satisfied" algebra (961; absolute AUTO_EXIT and AUTO_LEVERAGE lower
  unchanged); require `isApprovedForAll` for reminting modes on direct positions and leave a replacement
  unarmed with an event when authority is missing (551).
- Tests to update are enumerated in the hook-triggers report (`testBasicAutoRange`, mode-matrix tests,
  `:5516`, `:2762`, `:6343`, `:5702`, AuditFixes `:787`, ~38 `approve(hook,id)` sites).

**WS-D Hook actions and fee clock** (S7b) — 236, 194, 259, 740, 787, 1376, 2201, 1708, 238, 352, 783, 295, 1479, 829, 3, 45(hook half), 2999
- Depends on WS-A1 (walk slot for 740/1708; `_decreaseLiquidity` delta) and WS-A2's transient slot.
- Create `src/hook/RevertHookCollectActions.sol` and relocate `executeAutoCollect` +
  `_payCollectRewards` into it first (S7b; wire the immutable, deploy scripts, hierarchy doc), then:
  - PositionManager hygiene in SwapActions: refuse a batch when the PositionManager carries a foreign
    delta on either currency (236, both `TAKE_PAIR` and `SETTLE_PAIR` builders); count
    `address(positionManager).balance` in the before-balance when native value is attached (194).
  - One consolidated `autoCollect` gate: `hasAutoCollect && mode != NONE && _isActivated &&
    poolKey.hooks == this`, unconditional oracle-window check before any collection (1376), swap
    price-limited at the nearest armed trigger in the swap direction so it can never cross a peer's
    node (259); validation requires `hasAutoCollect(flags) == (mode != NONE)` and `hooks == this`
    (787, 2201).
  - Fee clock (238, 352, 1708): settle the protocol cut on deactivation (fee-only collect from
    `setPositionConfig` MODE_NONE; the removal callback already has the amounts), fresh interval on
    activation, `feeTime == 0 && active ⇒ full rate`; `_migrateMintedPosition` returns `migrated` and a
    non-migrating tagged add falls through to activation (or reverts, see §5); mirror in
    `HookFeeController.quoteProtocolFees`.
  - Controller checkpoint before every hook-owned swap of a dynamic-fee pool in
    `RevertHookSwapActions.executeSwap` via `beforeLiquidityChange` (783; controller immutable passed
    to the sidecar constructor).
  - Debt-bearing exits: exact-output shortfall swap (`executeSwapExactOut` in SwapActions, 295), repay
    again after the consolidation swap and cap a lend-token-input consolidation at
    `balance − remainingDebt` (1479), `minLoanSize` clamp in `_repayDebtToVault` with
    `IVault.minLoanSize()` (829). The debt-exit branch stays in PositionActions (room freed by S7b/c).
  - AutoLend: `maxRedeem`-bounded partial redeem with residual state that follows a remint
    (`_migratePositionState` carries `autoLendShares/Amount`); `autoLendForceExit` transfers residual
    shares to the owner (3); a tag naming an already-migrated or vault-held token reverts (45 hook
    half); recorded lend owner (one appended mapping) and skip when `ownerOf` differs (2999).
- Tests: `RevertHookDebtExit.t.sol` (295/1479/829 sequences, partial fill via swap protection),
  `RevertHookNativeAutoLend.t.sol` (194, 3, 2999), `HookFeeController.t.sol` + `RevertHookTest`
  (238/352: 1 active day + 30 idle days charges the full cut; two ops in one block), `RevertHookTest`
  for each gate (259 partial swap stops at the peer's tick; 740 inactive position is a no-op; 787/2201
  config reverts; 1376 out-of-window reverts), `HookAuctionController.t.sol` + lease twin for 783.

**WS-F Vault** (S6) — 15, 94, 270, 132, 1214, 2949, 1121, 4 (vault half), 95 (vault half), 3197 (FlashloanLiquidator)
- Depends on WS-E for the `IV4Oracle` signature changes (`validateRiskChange(reminted)`, sqrt returns).
- Files: `src/vault/V4Vault.sol`, `IVault.sol` (`minLoanSize`, dripper registry),
  `src/vault/liquidation/FlashloanLiquidator.sol` (transient-storage bound callback: expected pool +
  `keccak256(data)`, cleared before `vault.liquidate`, `nonReentrant liquidate`).
- Order: 94 → 15 → 1214 → 270 (accounting, no new storage) → 4 → 132 → 95 → 2949 (admission/remint, one
  PR touching `_handleErc721Received`, `transform`, `_checkHookAllowed`) → 1121 last (new storage,
  largest bytes; re-measure, relocate payout helpers if needed) → 3197.
- Tests: `V4VaultLocalBase` two-loan reentrancy (15), `V4VaultAuditFixes.t.sol` donation checkpoint
  (94), `V4VaultTemporaryDepositCap.t.sol` withdraw-then-borrow (270), `V4VaultLiquidationMath.t.sol`
  rate floor (1214), `V4VaultHook.t.sol` fee bound / same-pool remint above cap / zero-debt stale feed
  (4, 132, 2949), `V4VaultLiquidationDrip.t.sol` drip-restores-health ⇒ `NotLiquidatable` (1121),
  `FlashloanLiquidatorSelfLiquidation.t.sol` direct/nested/forged callback (3197); invariant
  `lent ≤ balance + debt` after any liquidation.

**WS-G Standalone automators** — 62, 228, 581, 842, 45 (standalone half), 6031
- Independent of the hook workstreams (except 45/842's remint-propagation decision).
- `Automator._resolveLendCurrency` mirroring the hook's WETH alias, used by AutoExit and AutoLeverage
  (62); saturating subtraction at the five sites (V4Utils ×2, AutoLeverage, AutoRange, AutoCollect) and a
  conditional SWEEP in `Swapper._buildActionsForIncreasingLiquidity` (228); `rewardX64` recorded in
  `LendState` at deposit (581); gross up the planned deleverage repayment by the owner's cost bound in
  bounded mode and a documented constant in 10000 mode, hook twin grosses up by pool fee + hook swap fee
  (6031); residual AutoLend state follows the replacement / `_checkRemintClaim` accepts the recorded
  replacement, or refuse a tag on a non-final partial remint (45); remint propagation for separately
  armed standalone automators (842, see §5 — enumerable approved targets + `migrateVaultPosition`
  listener on `Automator`, or documented refusal).
- Tests: `AutoExit.t.sol` (fork) WETH-vault over native pool; `V4UtilsSimple.t.sol` (local) parked-wei
  probe; `AutoLend.t.sol` reward rewrite while lent; `AutoLeverage.t.sol` (fork) near-liquidation
  deleverage lands in band; `AutoRange.t.sol` executeWithVault with AutoExit co-armed.

**WS-H Controllers** — 10, 1942, 1137 (+ docs for 783/1121's use of `beforeLiquidityChange`/`drip`)
- Independent. `HookLeaseController`: `throttledRent` field, throttled lease-action accrual stays in the
  direct stream, termination paths fold it into `_settleMinimumRent`, `_addPending` caps the pace raise
  at the contribution (10, 1942). `HookAuctionController`: `bidNext(key, executor, expectedEpoch,
  amount)` + `nextBidQuote` (1137; 13 test call sites listed in the automators-controllers report).
- Tests: port the reporters' PoCs inverted; keep the 13 lease tests that pin current behaviour green.

### Phase 3 — integration

1. Merge order: WS-B, WS-C, WS-E, WS-A1 → WS-A2, WS-A3, WS-D, WS-F, WS-G, WS-H. Resolve docs/snapshot
   conflicts once; regenerate `snapshots/`.
2. Full verification: `forge build --sizes` (record all hook-family sizes in the ledger), CI glob
   locally, every fork suite with `MAINNET_RPC_URL` (blastapi), invariant suites, `SwapGasProfile`
   rows for the gas budget.
3. Docs: update `docs/audit-handoff.md` (accepted-risk list: narrow HOOK-TRIGGER-CONSUME, drop the
   FLASH-CALLBACK-ORIGIN note, WETH payout policy, subscribed NFTs unsupported, gas requirements for
   trigger-crossing swaps), `docs/hook-hierarchy.md` (the two new sidecars `RevertHookDispatchActions`
   and `RevertHookCollectActions`, now seven delegatecall targets), `docs/deployment-checklist.md`
   (two more sidecar deployments, new constructor args for SwapActions, vault dripper registry,
   controller fee bounds, hook redeploy + migration), README testing section.
4. Ledger `docs/audit-cantina-findings.md` with per-finding disposition and test names; post the
   dispositions on Cantina (the export script's `/findings/<n>/events` endpoint records sponsor replies).
5. Request an external re-review of the hook walk changes (S1–S3) before deployment: they change
   user-visible behaviour (WETH payouts, gas floor, durable approval) and the hook address (new deploy).

## 4. Finding → workstream index

| # | Sev | WS | Fix in one line |
|---|---|---|---|
| 4 | H | E/F | Collateral admission rejects static LP fee > bound; controllers bound `normalLpFee` |
| 15 | H | F | Global liquidation lock; native liquidator share paid last |
| 236 | H | D | Refuse a hook batch while the PositionManager carries a foreign delta |
| 250 | H | A2 | WETH payouts (S1) + gas budget (S3) |
| 538 | H | A2 | S1 + transient action guard + exact-redeem payout + re-read second leg |
| 2347 | H | A2 | One arming per position per block via `lastArmedBlock` gate |
| 2808 | H | A2 | S1 (no callback can leave a PoolManager credit) |
| 3810 | H | A2 | Refuse subscribed NFTs at config and at dispatch; gas budget |
| 3 | M | D | `maxRedeem`-bounded partial redeem, residual follows the remint |
| 10 | M | H | `_addPending` pace raise capped at the contribution |
| 14 | M | A1 | DEFER when `vault.transformedTokenId() != 0` |
| 22 | M | A1 | Skip the walk while the PositionManager is locked |
| 45 | M | D/G | Hook reverts an unhonourable tag; standalone residual follows the replacement |
| 62 | M | G | Shared WETH-alias lend-currency resolver in `Automator` |
| 63 | M | A3 | Reject `AUTO_LEND|AUTO_RANGE` |
| 94 | M | F | Utilization from `lent − debt`, never from `balanceOf` |
| 95 | M | E/F | `validateRiskChange(reminted)` ⇒ `validateBorrow` on debt-bearing remint |
| 132 | M | F | Remint checks the token cap only for newly held tokens |
| 194 | M | D | Count PositionManager ETH in the before-balance when sending value |
| 228 | M | G | Saturate five added-amount subtractions; conditional SWEEP |
| 238 | M | D | Settle the fee on deactivation, fresh interval on activation |
| 245 | M | B | `prev` pointers, O(1) unlink |
| 259 | M | D | AutoCollect swap price-limited at the nearest armed peer trigger |
| 270 | M | F | Cap the daily debt quota when settled supply drops |
| 295 | M | D | Exact-output swap for the debt shortfall |
| 307 | M | A1 | Consume only the fired node |
| 352 | M | D | Zero-length window while active charges the full rate |
| 392 | M | A2 | Fixed per-action gas budget; DEFER/revert when unfunded |
| 401 | M | B | O(1) membership index, swap-remove |
| 443 | M | C | Size the AutoRange mint at the post-swap price |
| 470 | M | C | Zero input side ⇒ no swap; no unchecked underflow in traversal |
| 509 | M | E | Sqrt-space cross price (S5) |
| 511 | M | E | Sqrt-space third-token quote (S5) |
| 512 | M | E | Invert TWAP in sqrt space (S5) |
| 551 | M | A3 | Durable approval required for reminting modes; unarmed replacement otherwise |
| 581 | M | G | Yield fee rate recorded at deposit |
| 740 | M | D | AutoCollect requires `_isActivated`; walk-only V4LE-70 exemption |
| 783 | M | D | Controller checkpoint before every hook-owned dynamic-pool swap |
| 787 | M | D | Gate on the AUTO_COLLECT bit; flag/mode equivalence validated |
| 794 | M | A1 | Classify v4-core transfer failure as DEFERRED |
| 829 | M | D | `minLoanSize` clamp in `_repayDebtToVault` |
| 842 | M | G | Remint propagation for standalone automators (decision §5) |
| 875 | M | C/A2 | Quote stops at range/exhausted liquidity; read budget; gas budget |
| 961 | M | A3 | Lower range / relative-exit nodes shifted one spacing down |
| 1121 | M | F | `drip` before the liquidation health check (vault dripper registry) |
| 1137 | M | H | `bidNext(expectedEpoch)` + `nextBidQuote` |
| 1146 | M | E | Sqrt after scaling (S5) |
| 1181 | M | C | Bisection returns the smallest input that buys one unit next to a bound |
| 1214 | M | F | Deposit floor on the lend exchange rate (wind-down mode) |
| 1376 | M | D | Unconditional oracle-window check at AutoCollect entry |
| 1424 | M | C/A1 | Same as 1181; restore branch no longer strips triggers |
| 1454 | M | E | Aggregate quote-denominated fee obligation |
| 1479 | M | D | Repay again after the consolidation swap |
| 1708 | M | D | Non-migrating tagged add activates (or reverts) |
| 1942 | M | H | Throttled lease-action rent stays in the direct stream |
| 2047 | M | A3 | Carry `autoLeverageBaseTick` across remint; leverage after range when due |
| 2147 | M | A2 | Transient walk guard; S1 |
| 2151 | M | A3 | Satisfied exit wins at dispatch |
| 2201 | M | D | `poolKey.hooks == this` required at config |
| 2224 | M | A1 | Actions size swaps from their own proceeds (`_decreaseLiquidity` delta) |
| 2432 | M | B | Pop from the end; no deferred drain |
| 2949 | M | F | Zero-debt transform skips the valuation |
| 2985 | M | E | Unfundable charge ⇒ total liquidation, no revert |
| 2999 | M | D | Recorded lend owner; skip when `ownerOf` differs |
| 3197 | M | F/A2 | Transient-bound flash callback; S1 on the hook side |
| 3270 | M | C | Largest fully-quotable plan at the cap instead of `Quote_Truncated` |
| 3410 | M | A2 | Reward paid after the liquidity add; WETH |
| 3663 | M | A1 | Deactivate only when no node remains (activation invariant) |
| 3769 | M | C | Gross-up rounds up |
| 3896 | M | A1 | Route pool outside the window ⇒ DEFER (sidecar pre-flight) |
| 4099 | M | A2 | Dispatch gate verifies the live trigger equals the popped tick |
| 5957 | M | C | Plan clamped to the held amount; zero-side guard |
| 6031 | M | G | Deleverage repayment grossed up by the cost bound (+ hook twin) |
| 6299 | M | C | Cast-free range tails |
| 6441 | M | C | Planner takes the position's price limit as its stop |
| 6521 | M | C/A2 | Per-plan read budget on the zero-fee walker; gas budget |
| 6531 | M | A1 | Vault cash/limit shortfall ⇒ DEFER (sidecar pre-flight) |
| 6543 | M | C | `autoRange` reverts instead of swapping back |

## 5. Decisions (settled 2026-12-07)

All 25 items are settled with the recommendation listed first in each item, except item 24, which was
changed (named sidecars). Where an item left a value open, the settled value is:

| Item | Settled value |
|---|---|
| 3 | Gas budget is a constant (no owner setter); starting value 3M, calibrated from `SwapGasProfile` rows |
| 5 | Deferral budget N = 4 consecutive deferrals, then the node is consumed |
| 13 | Enumerable approved targets + `migrateVaultPosition` listener; AutoLend `deposit` refuses an NFT with an active standalone AutoExit config |
| 14 | 300 bps assumed cost in 10000-slippage mode |
| 15 | Constant `MAX_COLLATERAL_LP_FEE = 10_000` (1%) |
| 20 | Vault-driven remints keep recentering `autoLeverageBaseTick`; only the hook's own remint carries it |
| 21 | Per-list cap of 256 distinct tick nodes on external arming; hint-based insert only if the gas profile demands it |
| 22 | Accept the ~bps²/4 looseness of the sqrt-space comparison (documented) |
| 23 | Accept utilization without reserves in the denominator |
| 25 | `V4Vault.transform` keeps `TransformFailed()`; the hook uses sidecar pre-flights |

The items, kept as the record of what was chosen and why:

Policy / user-visible:
1. **Native payouts as WETH** from all hook automation (recommended) vs pull-escrow. Changes native-pool UX and the AutoLend "fees in ETH" tests/docs.
2. **Subscribed NFTs unsupported** by hook automation (refuse at config, disable at dispatch).
3. **Gas budget** ~3M and the rule "revert when the first action cannot be funded": trigger-crossing swaps need ~`budget*64/63 + swap` gas; integrators must raise limits. Constant vs owner setter (core bytes).
4. **Durable approval** (`setApprovalForAll`) required for AUTO_RANGE/AUTO_LEND on direct positions (551).
5. **Deferral semantics**: requeue and stop the walk at the tick; deferral budget N (suggest 4) after which the node is consumed.
6. **Planner at the step cap**: partial plan with leftovers swept (recommended) vs keep `Quote_Truncated` (3270 vs V4LE-114).
7. **Mode 10/11** (`AUTO_LEND|AUTO_RANGE`): reject (recommended) vs merge.
8. **961 scope**: shift only range-lower and relative-exit-lower (recommended); absolute AUTO_EXIT and AUTO_LEVERAGE lower stay bucket-inclusive.
9. **Donations** after 2224: paid to the beneficiary with the leftovers (recommended) vs stranded.
10. **Tagged remint that cannot be honoured** (45/1708): revert the mint (recommended, matches the handoff doc) vs fall through to plain activation.
11. **AutoLend output recipient** (2999): recorded depositor (recommended, one appended mapping) vs current `ownerOf`.
12. **Fee settlement on deactivation** (238): fee-only collect inside `setPositionConfig` MODE_NONE (recommended) vs carry in `PendingProtocolFee`.
13. **Remint propagation for standalone automators** (842/45): enumerable approved targets in V4Vault + `migrateVaultPosition` listener on `Automator` (recommended) vs documented refusal; plus whether AutoLend `deposit` refuses an NFT with an active AutoExit.
14. **6031 in 10000 mode**: which assumed cost (300 bps?) sizes the removal, since that mode has no on-chain floor by design.
15. **Collateral LP-fee bound** (4): constant 1% vs governance parameter ≤ the oracle band.
16. **1214 floor** `Q96 >> 32` ⇒ vault becomes deposit-closed after a > 99.99999998% loss; confirm the wind-down policy.
17. **2985**: "unfundable ⇒ total liquidation" for every hook (recommended) vs a per-hook strictness flag.
18. **Recovery gating of remints** (95): hook AUTO_RANGE on debt-bearing loans defers during the post-restart window.
19. **1121 wiring**: vault-side dripper registry (recommended, no hook bytes) vs a public controller getter on the hook.
20. **Vault remint leverage base** (2047): keep recentering on vault-driven remints or carry.
21. **TickLinkedList node cap** per list (256–512) and/or hint-based insert.
22. **Oracle source-comparison tolerance** in sqrt space: accept ~bps²/4 looseness or pay for the exact cross-product check.
23. **Utilization without reserves** in the denominator (94): rates rise slightly at equal balance.

Sequencing / process:
24. **Decided 2026-12-07:** relocated code goes into new, properly named sidecars (`RevertHookDispatchActions`, `RevertHookCollectActions`), never into an existing sidecar chosen for its spare room. Each costs ~80 B of core, paid for by the dispatcher move.
25. Whether `V4Vault.transform` may bubble transformer revert data (~40 B) instead of `TransformFailed()`; the plan assumes sidecar pre-flights instead.

## 7. Integration rules (binding for every workstream)

Semantic rules, found by checking the workstreams against each other:

1. **Two transient slots, not one.** `WALK` is set only by the `_afterSwap` walk and the immediate
   dispatch, and is the only thing that exempts a liquidity add from the V4LE-70 cursor/satisfied checks
   (740, 1708). `ACTION` is set by every walk and every hook `unlockCallback` and blocks the
   permissionless entries `autoCollect`, `autoLendForceExit`, `setPositionConfig` while set (538, 2147).
   Both constants live in `RevertHookAccess` next to `_HOOK_TRANSFORM_TOKEN_SLOT`; WS-A1 defines both
   and sets them around the walk; WS-A2 and WS-D consume them.
2. **`PositionState` free bytes are allocated in order.** Slot 3 holds `autoLendVault` + `autoLeverageBaseTick`
   (23 B). WS-A1 appends `uint8 deferrals`; WS-A2 then appends `lastArmedBlock` (implemented as `uint48`; slot 3 = 30 B). No other field goes there.
3. **Gas budget calibration** (WS-A2) is measured only on a tree that already contains WS-B and WS-C.
4. **Test rules for every new test:** use `setApprovalForAll` (never per-token `approve`) when configuring
   AUTO_RANGE or AUTO_LEND; assert "fires strictly below / at-or-above the threshold" rather than a
   literal bucket, because WS-A3 shifts the lower nodes (961) and requires durable approval (551).
5. **1424 part 2 belongs to WS-C** (the 6543 revert deletes the restore branch).

Ownership and order on shared files:

| Shared file / area | Writers, in merge order |
|---|---|
| `RevertHookSwapActions.sol` | C (clamp, price stop) → A1 (classify transfer failures) → D (delta guard, exact-out swap, controller checkpoint, constructor) |
| `RevertHookPositionActions.autoRange` | C only (6543; deletes the restore branch) |
| `RevertHookMigrationActions._migratePositionState` | D (lend shares, tag revert, `migrated`) → A2 (block stamp) |
| `_payCollectRewards`, `autoLendForceExit` | D relocates/rewrites first → A2 edits payout currency and amounts |
| `V4Vault._sendPositionValue` | E (sqrt-return adaptation) only; F owns the rest of V4Vault and all `IVault` additions (incl. `minLoanSize()` for D) |
| `RevertHookAutoLendActions.validatePositionConfig` | A3 (63, 551) → D (787, 2201) |
| `script/Deploy*.s.sol`, `DeployBaseHookUpgrade` | each workstream changes only what it needs to compile and deploy its own sidecar; final wiring once in Phase 3 |
| `snapshots/*.json` | never committed by a workstream; regenerated once in Phase 3 |
| Test bases (`RevertHook.t.sol`, `RevertHookAuditFixes.t.sol`, `RevertHookNativeAutoLend.t.sol`) | new tests go in new files per workstream; edit a base only to fix an assertion the workstream invalidates |

Resulting order: Phase 1 = B, C, E, A1, G, H in parallel (G and H are independent of the hook
workstreams); integrate as B, C, E, A1, G, H. Phase 2 = D, A3, F in parallel off the integrated tree;
then A2 last (needs D's relocations and B/C for calibration).

## 6. Risks and mitigations

- **Hook redeploy.** S1–S3 change behaviour and constructor wiring (SwapActions gets the controller
  address); the hook must be redeployed and positions migrated (`DeployBaseHookUpgrade`). The
  deployment checklist and the legacy fee quoter path (2985/1454) must be exercised on a fork.
- **Bytecode.** Every workstream re-measures; the merge order puts the size-freeing changes first. If
  the core still overflows after S2, the next candidates are `_calculateExitTick` folding into the
  dispatch gate and moving `setPositionConfig`'s remaining validation into the sidecar.
- **Semantics drift between planner and execution.** The price-stop plumbing (6441) makes both use the
  same stopping rule; the differential property test (P6) guards the three overloads against each other.
- **Oracle representation change.** Full-domain fuzz plus every existing boundary test; a shadow
  comparison script on a fork (old vs new `getValue` on live positions) before cutover.
- **Vault headroom.** 1,078 B must absorb ~500 B of fixes; the liquidation payout helpers move into
  `V4VaultPositionActions` if needed.
- **Fork suites.** Several regressions (62, 6031, 443) live in fork-only bases; run them locally before
  each merge, as the README requires.
