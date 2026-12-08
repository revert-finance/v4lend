# Cantina competition findings — per-finding analysis (backing notes for audit-cantina-plan.md)

Generated 2026-12-07 against origin/main f6d0fb4. Six area reports; line references are to that commit. See docs/audit-cantina-plan.md for the plan these feed.


---

# Area: hook-walk — afterSwap trigger walk, gas isolation, untrusted callbacks inside the walk

Analysed on origin/main = f6d0fb4 (read-only). All file paths are relative to the worktree
`/Users/kalinbas/Code/v4lend/.claude/worktrees/cantina-audit-findings-plan-81aee7`.

Shared facts used throughout (so each finding can stay short):

- Walk: `src/hook/RevertHookCallbacks.sol` `_afterSwap` L95-238. Own swaps skipped at L101-103
  (`caller == address(this)`). Oracle window fixed once at L120-124, re-checked at L145 and after every
  action at L200. Pop at L161-162 (`popTokenIds`, memory copy of up to 32 ids), dispatch loop L170-212,
  requeue of the unexecuted tail at L203 (`_requeueTokenIdsAtTick`), cursor "rest one bucket short" at
  L221-223, cursor written back from locals once at L235-236.
- Gas isolation: `RevertHookBase._tryDelegatecall` L108-110 is `target.delegatecall(data)` with no gas
  cap; `RevertHookExecution._transformViaVault` L271-277 is `try IVault.transform(...)` with no gas cap;
  `_executePositionAction` L254-264 picks one of the two. `_delegatecallPassthrough` L98-106 bubbles.
- Untrusted-code vehicles inside the walk: (1) v4-core `CurrencyLibrary.transfer` for native currency
  (`call(gas(), ...)`) used by `_sendLeftoverTokens` (`RevertHookActionBase.sol` L468-474),
  `_payCollectRewards` (`RevertHookPositionActions.sol` L321-337) and `_sendLendingProtocolFee`
  (`RevertHookAutoLendActions.sol` L479-499); (2) v4-periphery `Notifier._notifyModifyLiquidity`
  (`lib/.../Notifier.sol`, `_call` = `call(gas(), ...)`, revert bubbled) fired by every
  `modifyLiquiditiesWithoutUnlock` the hook issues through `_modifyLiquiditiesWithPair`
  (`RevertHookActionBase.sol` L302-317 -> `RevertHookSwapActions.modifyLiquiditiesWithPair` L42-69),
  including the fee-first `INCREASE(0)` prelude, DECREASE, INCREASE, MINT and BURN. Only
  `notifyUnsubscribe` is gas-capped in periphery; `notifyBurn` failure reverts the burn.
- Trigger consumption: `_handleAutoExit` L96-99 and `_handleAutoRange` L136-139 remove the position's
  triggers *before* the action (AUDIT-ACCEPTED-HOOK-TRIGGER-CONSUME); a failed action only emits
  `HookActionFailed`. `_handleAutoLend` L111-127 and `_handleAutoLeverage` L151-163 do not remove
  triggers but the node was already popped.
- Sizes: V4LE-392 measured RevertHook at 24,060 B on f6d0fb4 (516 B under EIP-170); my notes from later
  work put the core at ~71 B headroom after subsequent PRs, so re-measure before landing anything in the
  core. `RevertHookActionBase` is compiled into every sidecar, so a change there costs bytes in
  PositionActions (also tight) as well as in the roomier AutoLend/AutoLeverage/Migration/Swap sidecars.
- `.forge-snapshots/` does not exist in the worktree; gas numbers below are the findings' own
  measurements on f6d0fb4 plus `test/hook/SwapGasProfile.t.sol` (scenarios only, no committed numbers).

Fix labels used below: **F1** = remove attacker code from the walk (WETH payout + subscriber refusal),
**F2** = per-action gas budget with defer-not-pop, **F3** = transient action/walk guard, **F4** =
dispatch gate (live-trigger match + subscriber + same-block re-arm), **F5** = exact-amount payouts /
payout-last ordering.

---

## V4LE-250 — gas-burning native owner blocks swaps (high -> triaged medium)

**Status on f6d0fb4.** Confirmed. AUTO_EXIT ends in `_finishAutoExit`
(`RevertHookPositionActions.sol` L97-109) -> `_sendLeftoverTokens` (`RevertHookActionBase.sol` L468-474)
-> `currency0.transfer(recipient, amount0)` which for native is `call(gas(), ...)`. The dispatch chain
`_dispatchAutomationAction` -> `_handleAutoExit` (`RevertHookExecution.sol` L89-109) ->
`_tryDelegatecallPositionActions` / `_transformViaVault` forwards all remaining gas, so three gas-burning
owners at one bucket leave the walk with <1/64^3 of the swap's gas; the swap reverts, the revert restores
the popped nodes, and every later swap crossing that bucket fails. No mitigation on this commit: the
per-swap cap (`_MAX_EXECUTIONS_PER_SWAP = 32`) bounds count, not gas per action.

**Root cause.** The walk hands unbounded gas to code chosen by a position owner (native `receive()`),
and a revert anywhere re-arms the attacker's nodes.

**Fix assessment.** The reporter's minimal 50k cap on the native push works but keeps a callback in the
walk (538/2147/2808/3197/3410/4099 all ride the same call). Recommended: **F1** — in a hook action, pay
native proceeds as WETH (`weth` immutable exists in both `RevertHookBase` L28 and `RevertHookActionBase`
L52; `_repayDebtToVault` L546-562 already does `weth.deposit{value}`), plus **F2** as defence in depth
(a bounded callee cannot drain the walk even if a token with transfer hooks or a route-pool hook
misbehaves). Side effects: users of native pools receive WETH from automation (documented policy
change; `RevertHookNativeAutoLend` tests that assert ETH payouts change); no storage or interface change.
Alternative: pull-escrow (`claimable[recipient][currency]`) — more storage and bytes, no advantage over
WETH. Do not add `gasleft()` reserve logic to `_sendLeftoverTokens` itself; the budget belongs at the
dispatch boundary (F2).

**Size/placement.** F1 payout: `RevertHookActionBase._sendLeftoverTokens` (+~80-120 B in each sidecar
that inlines it; share the deposit code with `_repayDebtToVault` to keep PositionActions growth minimal);
`_payCollectRewards` (PositionActions, small); `_sendLendingProtocolFee` (AutoLend, small). Core
unchanged. F2 is in the core (see 392).

**Overlaps.** 3810 (same effect via subscriber), 392, 2808, 538, 2147, 3197, 3410, 4099 (all use the
same native-push callback), 15 (vault-side native payout reentrancy), 62/194 (WETH alias handling must
agree with the new payout currency), 307/3663 (consumed-trigger sink).

**Tests.** Extend `test/hook/RevertHookNativeAutoLend.t.sol` (native pool fixture, `receive()` at L57/L90)
with a `GasBurnerOwner` contract whose `receive()` loops; three positions at one bucket; assert the swap
succeeds at 30M, that the owners received WETH, and that no trigger remains. Gas profile row in
`SwapGasProfile.t.sol` for "AUTO_EXIT with native owner". No fork test needed.

---

## V4LE-3810 — gas-burning PositionManager subscriber (high)

**Status on f6d0fb4.** Confirmed, and it is pool-agnostic (ERC20/ERC20 too). Every hook-issued
`modifyLiquiditiesWithoutUnlock` (`RevertHookSwapActions.sol` L63, reached via
`RevertHookActionBase._modifyLiquiditiesWithPair` L302-317 from `_decreaseLiquidity` L405-431,
`_increaseLiquidity` L320-351, `_mintPosition` L354-390 and the burn in `autoRange`) makes the
PositionManager call `ISubscriber.notifyModifyLiquidity` with `call(gas())` and bubble its revert
(`Notifier._notifyModifyLiquidity`/`_call`). Nothing on this commit checks `PositionInfo.hasSubscriber()`
(`lib/.../PositionInfoLibrary.sol` L65) at config or dispatch. A subscriber can therefore (i) burn the
walk's gas (thresholds 1/2/3/4 positions at 500k/1M/30M/100M) or (ii) simply revert, failing the action
(falls into the consumed-trigger sink).

**Root cause.** The hook automates NFTs whose liquidity changes notify owner-chosen code with all gas,
and nothing refuses subscribed NFTs.

**Fix assessment.** Both of the reporter's options are needed. **F1(b)**: refuse subscribed positions
at config time (`validatePositionConfig` in `RevertHookAutoLendActions`, read
`positionManager.positionInfo(tokenId).hasSubscriber()`) **and** at dispatch (owner can subscribe after
configuring: `subscribe` is `onlyIfApproved` and runs while the PoolManager is locked). At dispatch, skip
the id and disable the config (same shape as `AutoExitIncompatibleVaultAsset`, V4LE-51) so the node is
not left dangling. **F2** remains necessary: the dispatch check is a snapshot, and a subscriber can still
be attached between the check and the modify call only by the owner inside a callback — which F1(a)
removes — so with F1(a)+F1(b) the window is closed and F2 is the backstop. Vault-held positions: the
vault is the NFT owner, so only the vault could subscribe; still check.

**Size/placement.** Config-time check: AutoLend sidecar (small). Dispatch-time check: put it in the
dispatch gate **F4** (sidecar delegatecall, see 4099) so the core only pays the gate call; otherwise ~60 B
in `RevertHookLookupBase._tryGetOwner` or `_dispatchAutomationAction`.

**Overlaps.** 250, 392, 2808 (subscriber as the credit-leaving callback), 3197 (subscriber as reentry
vehicle), 307/3663 (reverting subscriber = failed action).

**Tests.** `RevertHookScan2FixesTest`/`RevertHookAuditFixesTest` (both extend `RevertHookTest`): a
`MockSubscriber` that burns gas / reverts; assert `setPositionConfig` reverts with
`SubscribedPositionNotSupported`; subscribe after config and assert the walk skips+disables and the
swap succeeds. No fork test.

---

## V4LE-392 — gas starvation of fail-open action (medium)

**Status on f6d0fb4.** Confirmed. `_tryDelegatecall` (`RevertHookBase.sol` L108-110) and
`_transformViaVault` (`RevertHookExecution.sol` L271-277) forward all gas; by EIP-150 the callee gets
63/64 and the walk keeps 1/64, so a swapper can choose a tx gas limit where the action OOGs but the
remaining walk + swap settle succeed. The trigger was removed before the action (`_handleAutoExit`
L96-99, `_handleAutoRange` L136-139) so it is silently consumed. Windows the reporter measured: vault
AUTO_EXIT+debt 597k-682k, vault deleverage 654k-816k, direct AUTO_RANGE 1.013M-1.385M; `eth_estimateGas`
can land inside. No mitigation on this commit; this is the accepted-risk sink being driven on purpose.

**Root cause.** The walk never checks that it holds enough gas to run an action before consuming its
trigger, and the action's cost is unbounded by design.

**Fix assessment.** The reporter's design is sound and is **F2**: `_ACTION_GAS_BUDGET`,
`_MIN_GAS_TO_DISPATCH = budget*64/63 + reserve`, `delegatecall{gas: budget}` and `transform{gas: budget}`,
and in the walk: if `gasleft() < min` then (executedActions == 0 ? revert `InsufficientGasForAutomation`
: requeue the rest and break). Refinements: (i) check once before `popTokenIds` (L161) as well as before
each dispatch, so a short swap does not pay the pop/requeue SSTORE churn (2432); (ii) the defer branch is
exactly the existing `leftWindow` bookkeeping at L200-210 (requeue from `i`, `tickDrained = false`,
break; the outer `if (!directionReversed && !tickDrained) break;` at L230 then exits with the cursor
still before `tick`, so the next swap re-finds the bucket); (iii) use assembly for the delegatecall and
do not copy returndata (return-bomb through bubbled revert data); (iv) make the budget an owner setter
only if bytes allow — a constant sized from (b) in the area summary is acceptable; (v) the budget must
exceed the heaviest legitimate action *after* the planner caps (875/6521) land, or legitimate actions
fail into the sink. Interaction with the vault guard: `transform{gas}` still reaches `transformer.call`
inside the vault, fine. The revert-when-nothing-executed rule means a swap that crosses a trigger needs
roughly `budget*64/63 + swap` gas — integrator-facing policy (see decisions).

**Size/placement.** Core: `RevertHookBase._tryDelegatecall` (+~30 B), `RevertHookExecution._transformViaVault`
(+~10 B), `_afterSwap` (+~90 B per the reporter's measurement). Cannot be moved to a sidecar (it is the
walk itself).

**Overlaps.** 875/6521 (gas-bounding aspect), 250/3810 (bounded callee), 307/3663/22/14 (sink), 2432
(requeue churn).

**Tests.** `RevertHookScan2FixesTest`: `vm.expectRevert(InsufficientGasForAutomation)` at a gas limit
in the measured window; at `min + epsilon` with two queued ids assert the second is requeued (list
still holds it, cursor unchanged) and runs on the next swap. Add `SwapGasProfile` rows per action type.
No fork test.

---

## V4LE-2808 — payout callback leaves a PoolManager credit (high)

**Status on f6d0fb4.** Confirmed. The native payout in `_sendLeftoverTokens` (`RevertHookActionBase.sol`
L471-472) or a subscriber runs while the swapper's unlock is open; `sync + settle{value:1}` from the
callback creates a credit under the attacker's address; the PoolManager's end-of-unlock
`NonzeroDeltaCount` check reverts the whole swap with `CurrencyNotSettled`; the revert restores the
attacker's nodes. Credits cannot be cleared by third parties (`settleFor` only pays debits). Because
the oracle window is still satisfied, every crossing swap fails; `setPositionConfig` for others reverts
`TriggerCursorStale` (`RevertHookTriggers.sol` L351-360) because the cursor lags. No mitigation.

**Root cause.** Untrusted code runs inside the swapper's unlock and can leave flash-accounting state the
hook can neither detect reliably nor repair.

**Fix assessment.** The only real fix is to stop executing attacker code inside the unlock: **F1**
(WETH payout; subscriber refusal at config and dispatch). Pull-claim (the reporter's first option) is
equivalent but heavier. Residual after F1: ERC777-style tokens and route-pool hooks (owner-curated via
the route controller) — document as unsupported/trusted. A `getNonzeroDeltaCount` before/after each
dispatch (question (d)) cannot prevent the revert: a foreign credit still fails the unlock; equal counts
do not prove no new credit; the hook can only `take` a credit that is its own. I recommend it only as an
invariant-test assertion, not production code.

**Size/placement.** Same as 250/3810 (ActionBase + sidecars). No core bytes.

**Overlaps.** 250, 3810, 538, 2147, 3197, 3410, 4099 (same vehicle); 236 (foreign delta via
PositionManager TAKE_PAIR — different delta owner, same CurrencyNotSettled sink); 22 (swap inside locked
PositionManager).

**Tests.** `RevertHookNativeAutoLend.t.sol` fixture: owner contract whose `receive()` does
`sync+settle{value:1}`; after F1 assert the swap succeeds and owner holds WETH. Invariant in
`test/hook/invariants/RevertHookInvariants.t.sol`: `poolManager.getNonzeroDeltaCount()` unchanged across a
hooked swap. No fork test.

---

## V4LE-538 — nested autoLendForceExit via native callbacks (high)

**Status on f6d0fb4.** Confirmed, both variants. `autoLendForceExit` (`RevertHookAutoLendActions.sol`
L271-298) is owner-gated only (L272-273) and ends in `_sendLeftoverTokens(..., owner)` L290, which
sweeps the hook's *whole* balance (`_sweepableBalance` L457-463) — so a nested call during another
position's `executeAutoCollect` (fees held in the hook between `_decreaseLiquidity` L287 and
`_increaseLiquidity` L311, reward paid at L306 via native `transfer`) steals the in-flight fees. Second
variant: `_sendLeftoverTokens` computes `amount1` before transferring `amount0` (L470-472); the native
leg's callback can change the currency1 balance (e.g. by force-exiting a position whose share token is
currency1), so the stale `amount1` overpays from the `_custodiedShares` reserve. Only `transform`'s
`transformedTokenId` mutex (`V4Vault.sol` L679-682) exists, and it covers vault positions only.

**Root cause.** Whole-balance sweep accounting plus a callback that lets a second hook action start
before the first has settled; no hook-level action boundary.

**Fix assessment.** F1 removes the vehicle; still land the reporter's structural asks because they are
cheap and make the accounting robust to any future callback: **F5** — `autoLendForceExit` pays exactly
the `assets` returned by `IERC4626.redeem` (L284) rather than sweeping; `_sendLeftoverTokens` re-reads
`_sweepableBalance(currency1)` after the currency0 transfer (ordering change, byte-neutral); and **F3**
— a transient `_HOOK_ACTION_ACTIVE` slot (next to `_HOOK_TRANSFORM_TOKEN_SLOT` in `RevertHookAccess`)
set by the walk and by `unlockCallback`, with the permissionless entries `autoCollect`,
`autoLendForceExit` (and `setPositionConfig`) reverting while it is set. The vault continuation entries
(`autoExit/autoRange/autoLeverage/autoCollectForVault/migrateVaultPosition`) are authenticated by
`_requireAuthorization`/`_vaults[msg.sender]` and must *not* be gated, or the vault transform path breaks.
The `balanceOf(hook) >= _custodiedShares[token]` invariant belongs in the invariant suite.

**Size/placement.** F5: AutoLend sidecar (small), ActionBase reorder (neutral). F3 set/clear: core
`_afterSwap` and `unlockCallback` (~60-80 B, tload/tstore); the entry checks live in the sidecars
(`RevertHookPositionActions.autoCollect`, `RevertHookAutoLendActions.autoLendForceExit`, small) except
`setPositionConfig` (`RevertHookConfig`, core, ~30 B).

**Overlaps.** 2147 (same guard slot, different symptom), 4099, 250/2808 (vehicle), 15 (vault native
payout), 2999 (AUTO_LEND withdraw during V4Utils custody — same "second action during custody" family),
3 (AutoLend partial maxRedeem interacts with exact-amount payout).

**Tests.** `RevertHookNativeAutoLend.t.sol`: attacker owner `receive()` calls `autoLendForceExit`; after
the fix expect revert `HookActionActive` (or WETH, no callback) and victim fees intact; second test with a
pool whose currency1 is the lend-vault share token asserting `_custodiedShares` is never paid out.
Invariant test for the custody bound. No fork test.

---

## V4LE-2147 — nested walk via native payout (medium)

**Status on f6d0fb4.** Confirmed. `_afterSwap` keeps `cursor`/`oppositeCursor` in locals (L106-107) and
writes them back at L235-236. A callback that swaps the same pool re-enters `_afterSwap` with
`caller != address(this)` (the skip at L101 only covers the hook's own swaps); the nested walk reads the
*stored* (stale) cursor, may execute and re-arm positions, and writes its cursors; the outer frame then
overwrites them with its locals, stranding re-armed nodes behind the cursor until a full recross.

**Root cause.** Walk state is cached in memory across untrusted external calls, and nested walks are not
prevented.

**Fix assessment.** The reporter's transient `_TRIGGER_WALK_SLOT` flag around the loop (nested entries
return early, cursor untouched) is correct and cheap; make it the same slot as **F3** so one guard
serves 538 and 2147. Placement details are in (c) of the area summary: the flag must be set for the
walk (L125-233) and for `unlockCallback` dispatches (immediate action / auto-collect), and must not gate
the vault's continuation calls back into the hook. With F1 the nested walk is unreachable, so F3 is
defence in depth — I still recommend it because it is ~120 B and converts any future callback vector
into a no-op swap rather than cursor corruption. Alternative (write the cursor back before each
dispatch and re-read after) is more bytes and more SSTOREs per action; reject.

**Size/placement.** Core `_afterSwap` (+~118 B measured by the reporter, 24,060 -> 24,178) plus the
`unlockCallback` arm (~30 B). Not movable.

**Overlaps.** 538, 4099 (same reentry; 4099's symptom survives a cursor-only fix, so F4 is still needed),
2151 (exit priority — different), 2432.

**Tests.** `RevertHookScan2FixesTest` + native fixture: owner `receive()` performs a same-pool swap;
assert the nested `afterSwap` did not walk (cursor equals the outer frame's result; the victim's re-armed
node is found by the next swap). No fork test.

---

## V4LE-4099 — stale popped id executes an uncrossed AutoRange (medium, judge-confirmed 2026-12-01)

**Status on f6d0fb4.** Confirmed. `popTokenIds` (`TickLinkedList.sol` L212-247) copies ids to memory
and the loop dispatches `tokenIdsAtTick[i]` with the popped `tick` (L172-181). `_dispatchAutomationAction`
(`RevertHookExecution.sol` L21-62) verifies the live trigger only for AUTO_EXIT (`tick == exitTick`
L35); `_handleAutoRangeOrLeverage` L165-187 compares range vs leverage ticks but never against `tick`,
and `_handleAutoRange`/`_handleAutoLeverage` have no check. If a callback re-arms the victim mid-batch
(nested Leverage recentres it), the outer frame runs a Range whose new trigger was never crossed. The
reviewer thread agrees the bug is real and the fix valid; severity settled at medium.

**Root cause.** The walk trusts a cached id/tick pair instead of the position's live trigger state at
dispatch time.

**Fix assessment.** Reporter's recommendation (verify the live trigger equals the popped tick and
direction; skip stale copies without deleting the newly armed triggers) is right and is **F4**. Implement
it generically: at the top of dispatch compute
`_computeTriggerTicks(tokenId, key, config, posInfo.tickLower(), posInfo.tickUpper())` and require
`increasing ? (t[2]==tick || t[3]==tick) : (t[0]==tick || t[1]==tick)`; else return without touching
triggers. This also subsumes the AUTO_EXIT `_calculateExitTick` recompute (exit iff `t[1]`/`t[3]` ==
tick), which can offset bytes, and the same `posInfo` load serves the subscriber check (3810) and the
same-block re-arm check (2347). With F1 the stale-id condition is unreachable; keep F4 anyway — it is the
walk's correctness invariant and it turns a future vector into a skipped action rather than a mis-fire.

**Size/placement.** Core `RevertHookExecution._dispatchAutomationAction` (+~120 B, minus ~80 B if
`_calculateExitTick` is folded). If the core cannot absorb it, implement the gate as a sidecar view
`migrationActions.dispatchGate(...)` reached by delegatecall (~60 B core, ~3k gas per dispatch).

**Overlaps.** 2147/538 (reentry), 2347 (gate shares the posInfo load), 961 (lower triggers fire one
spacing early — the comparison must use the same bucket convention), 2151, 3146-style window-edge
remint loss (not in list).

**Tests.** `RevertHookScan2FixesTest`: arm A (donor, native owner) and B (vault, AUTO_RANGE|AUTO_LEVERAGE)
at one bucket; A's callback re-arms B (after F1, simulate via a test-only re-arm path or pre-F1 fixture);
assert B's Range does not run and B's new node is intact. The reporter's Base fork PoC can be kept as a
local-only fork regression (`fork` suite) but a unit test is sufficient.

---

## V4LE-3410 — AutoCollect native reward callback repricing (medium)

**Status on f6d0fb4.** Confirmed. `executeAutoCollect` (`RevertHookPositionActions.sol` L275-316) pays the
caller reward at L306 (`_payCollectRewards` L321-337, native `transfer`) *before* `_increaseLiquidity`
L311, whose `_calculateLiquidityForRange` (`RevertHookActionBase.sol` L285-300) reads live `slot0`.
The unlock is open (`autoCollect` L245-261 -> `poolManager.unlock(AUTO_COLLECT)`), so the keeper's
`receive()` can swap the pool to Q, let the add be sized at Q, and swap back; `_validateSwapPoolPrice`
(L268-281) only runs when a balancing swap happened (L251), and never after the reward payout.

**Root cause.** A payout callback sits between the sizing swap's price validation and the liquidity add
that uses the live price.

**Fix assessment.** F1 removes the callback. Independently, apply the reporter's first option as **F5**:
compute `reward0/1`, call `_increaseLiquidity(fees - reward)` first, then transfer rewards, then
`_sendLeftoverTokens`. This is a reorder of existing code (byte-neutral in a tight contract). The second
option (snapshot slot0 and revert if it moved) costs bytes and gas for no extra benefit once the
callback is after the add. Interaction with 1376 (zero-swap AutoCollect skips the oracle window) is
unchanged: sizing at the live price without any check is a separate gap owned by the other agent; after
F5 the live price at sizing time is the post-swap price that `_validateSwapPoolPrice` checked.

**Size/placement.** `RevertHookPositionActions.executeAutoCollect` (neutral/small).

**Overlaps.** 1376, 259 (AutoCollect swap crosses stop-loss), 740, 787, 538 (same entry point).

**Tests.** `RevertHookNativeAutoLend`-style native fixture: keeper contract whose `receive()` moves the
price; assert the added liquidity equals the amount sized at the validated price and the keeper's
balance is only the 1% reward. No fork test.

---

## V4LE-3197 — FlashloanLiquidator callback unauthenticated (medium)

**Status on f6d0fb4.** Both halves confirmed. Helper: `uniswapV3FlashCallback`
(`src/vault/liquidation/FlashloanLiquidator.sol` L96-150) has no `msg.sender` check and no active-flag
(AUDIT-ACCEPTED-FLASH-CALLBACK-ORIGIN L97-100); all payout parameters come from calldata (`data.vault`,
`data.asset`, `data.liquidator`, fee0/fee1 at L124, leftovers L132/L138/L147). The V4LE-97 owner refusal
lives only in `liquidate` L65-67. Hook: during the honest liquidation the helper holds proceeds while
`_routerSwap` (L120-121) goes through a hooked pool; an attacker's dust AUTO_EXIT native payout
(`_sendLeftoverTokens`) re-enters the helper with forged data and drains it. Variant D (borrower claws
back penalty via its own residual AUTO_EXIT through `vault.transform`) rides the same path.

**Root cause.** The helper trusts its caller and its calldata while holding funds; the hook gives an
attacker a mid-transaction execution slot to exploit that.

**Fix assessment.** Reporter's recommendation is correct and complete for the helper: in `liquidate`
store expected pool, liquidator, vault, asset in transient storage and set an active flag; in the
callback require `msg.sender == expectedPool && active` and read the payout parameters from transient
storage (ignore calldata for them); refuse nested entry (active already set); clear at the end. That also
closes the direct-call bypass of the V4LE-97 check and Variant D. Hook side: **F1**. Keep the
accepted-risk comment only for genuinely stray balances outside an active liquidation. No interface
change (same `LiquidateParams`).

**Size/placement.** `FlashloanLiquidator` is standalone (no EIP-170 pressure). Hook side as in 250.

**Overlaps.** 15 (cross-token liquidation reentrancy via native payout — vault side), 6531 (flashloan
borrow fails others' automation), 250/2808 (vehicle), 1121.

**Tests.** `test/vault/FlashloanLiquidatorSelfLiquidation.t.sol`: direct `uniswapV3FlashCallback` call
reverts; nested callback from inside an honest liquidation reverts; forged `data.liquidator` ignored.
The reporter's mainnet fork PoC can be a local-only fork regression; not required.

---

## V4LE-875 — bisection quote walks to the domain bound (medium) — gas-bounding aspect only

**Status on f6d0fb4.** The planner side (bitmap walk to the domain bound, ~16.5M gas per plan at
spacing 1 with nonzero hook swap fee) belongs to the planner agent. The walk side is confirmed as in 392:
nothing bounds what an action may spend, so three such actions exceed Base's 2^24 cap and revert the
swap, and an under-gassed swap consumes the trigger without a rebalance.

**Root cause (walk side).** Same as 392: unbounded per-action gas and no pre-dispatch gas floor.

**Fix assessment.** **F2** exactly as in 392. Sequencing matters: F2 alone would turn this from
"swap reverts" into "action fails, trigger consumed" (the 307/3663 sink) whenever a legitimate plan costs
more than the budget, so the planner caps must land first or together and the budget must be sized above
the planner's bounded worst case (see (b)). A budget sized without the planner cap would need to be
>16M, which defeats the purpose.

**Size/placement.** Core (F2). Planner changes in `LiquidityCalculator` (library, no hook bytes).

**Overlaps.** 392, 6521, 3270, 6441, 5957/6299 (planner family), 307/3663.

**Tests.** Gas row in `SwapGasProfile.t.sol` for an AUTO_RANGE whose plan hits the planner cap; assert the
action completes under `_ACTION_GAS_BUDGET`. Unit test with a mocked expensive sidecar (vm.mockCall or a
test sidecar) proving the walk defers rather than consumes. No fork test.

---

## V4LE-6521 — zero-fee traversal uncapped (medium) — gas-bounding aspect only

**Status on f6d0fb4.** `planExternalRoute` (`RevertHookSwapActions.sol` L96-97) uses the fee-less
`calculateSamePool` -> legacy `_traverseTicks` (uncapped) when `hookFeeController.swapFeeBps == 0`;
~3.6M gas per quote over 500 ticks, seven AUTO_RANGEs revert a swap at 16,777,216. Walk side: as 392.

**Root cause (walk side).** Same as 392/875.

**Fix assessment.** **F2**; same sequencing caveat as 875 (cap the traversal first, then the budget can
be sized sanely). Also note that `_MAX_EXECUTIONS_PER_SWAP = 32` x budget will exceed any block limit, so
after F2 the per-swap bound is effectively gas-driven; the deferral path (not the cap) is the normal
exit, and the cursor bookkeeping must be correct for it (it is the existing `leftWindow` path).

**Size/placement.** Core (F2). Planner: `LiquidityCalculator`.

**Overlaps.** 392, 875, 3270, 1181.

**Tests.** As 875, with the zero-fee route configuration.

---

## V4LE-2347 — unlimited remints per transaction (high)

**Status on f6d0fb4.** Confirmed. `autoRange` plans the replacement from the live tick and
`_migrateRemintedPosition` -> `_copyPositionConfig` (`RevertHookActionBase.sol` L135-147) ->
`_addPositionTriggers` (`RevertHookTriggers.sol` L317-341) arms it immediately, with no
`_requireTriggerCursorFresh` (by design, comment at L343-350). The walk keeps both directional cursors so
a reversal (`directionReversed` L194, cursor rest at L221-223) continues and finds the fresh node in the
same swap. An attacker whipsawing between the window edges in one unlock fires 13 remints per tx (9.6%
loss). Swap-protection and deep routes do not stop it; the oracle window bounds each remint's price but
not the count.

**Root cause.** A replacement is armed at once with triggers that can sit inside the oracle window, so
one transaction can fire the same position repeatedly.

**Fix assessment.** Reporter's per-block guard is sound: stamp the block when a position is (re-)armed and
refuse to dispatch it again in the same block. Implementation choice: instead of a new mapping, append
`uint32 lastArmedBlock` to `PositionState` — it packs into the existing fourth slot after
`autoLeverageBaseTick`, so no new storage slot (struct extension inside a mapping is append-safe). Stamp
in `_copyPositionConfig` (hook remint), `_migratePositionState` (vault remint, `RevertHookMigrationActions`
L260-348), the tagged-mint path, and `_setPositionConfig` (user re-arm; the immediate execution in the
same tx is fine because it runs before the walk would). Check in the dispatch gate **F4**: a same-block id
is skipped and requeued at `tick` with `tickDrained = false` so the walk halts before the bucket (the
reporter's exact bookkeeping). Residual: the halt is a one-block, one-bucket griefing window (an attacker
remints itself to stop a walk at its own bucket for the rest of the block) — acceptable; alternative that
keeps walking is to drop the stamped id from this swap but keep the node (requeue only id `i`,
continue): the cursor would then pass the bucket and strand it until a recross, so prefer the halt.
Hardening the reporter suggests (plan the remint from the oracle tick / refuse when live tick is far from
oracle) is a design decision for the team; it also interacts with 443 (sizing at pre-swap price) and the
accepted no-slippage-floor note.

**Size/placement.** Stamps: ActionBase (`_copyPositionConfig`, +~20 B in each sidecar that inlines it),
MigrationActions, Config (core, ~20 B). Check: core `_afterSwap`/gate (~60 B) or inside the sidecar gate.

**Overlaps.** 95 (remints bypass post-sequencer recovery), 132 (remint re-runs per-token debt cap),
2047 (remint resets base tick), 6543 (failed remint swaps back), 443, 2432 (requeue piling), 551, 1708.

**Tests.** `RevertHookScan2FixesTest`: one swap tx that whipsaws across both new triggers; assert exactly
one `AutoRange` event per block and the second node survives into the next block. Fork regression from
the reporter's PoC optional.

---

# Area summary

## Common root causes

1. **Attacker code runs inside the walk/unlock.** Every "high" here (250, 3810, 2808, 538, 2147, 4099,
   3197, 3410) needs one of two vehicles: v4-core's native `transfer` (`call(gas())`) to a position owner
   / keeper, or the PositionManager's subscriber notification. Both are removable.
2. **No per-action gas isolation.** `_tryDelegatecall` and `_transformViaVault` forward all gas and the
   walk consumes triggers before checking it can afford the action (392, 875, 6521, and the DoS half of
   250/3810).
3. **The walk trusts cached state.** Ids and the cursor live in memory across external calls (4099, 2147)
   and a re-armed replacement is immediately dispatchable (2347).
4. **Whole-balance sweeps** (`_sendLeftoverTokens`, `_sweepableBalance`) assume one action at a time
   (538, 3410).

## (a) One structural change

Yes: **pay native proceeds as WETH inside hook actions and refuse PositionManager-subscribed NFTs at config
time and at dispatch (F1).** After F1 the only external code reachable from inside the walk is: the
PoolManager, the PositionManager, the registered vaults (trusted), the oracle, WETH9, the owner-curated
route pools' hooks, and the pool tokens themselves (ERC777/ERC1363 tokens remain a documented exclusion).

Every site that pushes native ETH or triggers a subscriber notification inside `afterSwap`,
`afterAddLiquidity`, `afterRemoveLiquidity` or a permissionless entry point:

Native pushes (`CurrencyLibrary.transfer`, all-gas call, untrusted recipient):
- `RevertHookActionBase._sendLeftoverTokens` L468-474, called from: `_finishAutoExit`
  (PositionActions L105, recipient = owner / debt-exit beneficiary), `autoRange` success L235 and
  remint-fail restore L223, `executeAutoCollect` L315 (`_getOwner`), `autoLendForceExit` (AutoLend L290,
  owner), `autoLendDeposit` L356, `_processLendWithdraw` L458, `_restoreAutoLendPosition` L538,
  `_increaseLeverage` (AutoLeverage L141, L149, `vault.ownerOf`), `_decreaseLeverage` L210, L231.
- `RevertHookPositionActions._payCollectRewards` L332-333 (recipient = permissionless `autoCollect` caller).
- `RevertHookAutoLendActions._sendLendingProtocolFee` L488 (recipient = owner-set `protocolFeeRecipient`;
  trusted, but convert to WETH for uniformity).
- PoolManager-side pushes: `poolManager.take(native, protocolFeeRecipient, ...)` in
  `RevertHookSwapActions._settleSwapDeltas` L228/L244 and `RevertHookAutoLendActions.takeProtocolFees`
  L201-204 (trusted recipient; leave), and takes to `address(this)` (hook `receive()`, trusted).
- `autoLendForceExit` L286 `NativeAssetLib.unwrapIfNative` + `_repayDebtToVault`/`_increaseLeverage`
  `weth.withdraw` L118 send ETH to the hook itself (trusted); with F1 the unwrap in force-exit is dropped.

Subscriber notifications (`Notifier._notifyModifyLiquidity`, all-gas call, revert bubbled): every
`modifyLiquiditiesWithoutUnlock` issued via `RevertHookSwapActions.modifyLiquiditiesWithPair` L63 —
`_decreaseLiquidity` (incl. the fees-only path used by `executeAutoCollect` and the `INCREASE(0)` fee
prelude), `_increaseLiquidity`, `_mintPosition`, and the BURN in `autoRange` (which uses `notifyBurn`,
whose failure reverts the burn). Reached from AUTO_EXIT, AUTO_RANGE, AUTO_LEND deposit/withdraw/restore,
AUTO_LEVERAGE, and `autoCollect`/`autoLendForceExit`. `afterAddLiquidity`/`afterRemoveLiquidity`
themselves issue no pushes and no notifications; they only (re)arm or deactivate.

Other external calls inside the walk that are *trusted* and stay: `IVault.transform` (the vault calls
back the hook's authenticated continuation entries), `IVault.notifyERC721Received` in `_mintPosition`
L383, `IVault.repay/borrow`, oracle reads, `weth.deposit/withdraw`.

## (b) Fixed per-action gas budget

Heaviest legitimate actions measured on f6d0fb4 (findings' numbers; `SwapGasProfile.t.sol` only covers
no-trigger swaps and has no committed snapshot): direct AUTO_EXIT ~563k, vault AUTO_EXIT with debt
repayment ~736k, vault deleverage ~866k, direct AUTO_RANGE with remint ~1.39M (392); control swap ~567k
(3810). Pathological planner cases: ~3.6M per zero-fee quote over 500 ticks (6521), ~16.5M per bisection
plan at spacing 1 (875) — both must be capped by the planner agent's fixes. With the planner bounded,
an AUTO_RANGE through a route pool with a bounded quote should sit at ~2-2.5M; a vault AUTO_LEVERAGE with
oracle risk checks ~1-1.5M. Proposal: `_ACTION_GAS_BUDGET = 3_000_000` (make it an owner setter if the
core can afford ~80 B, else a constant), `_MIN_GAS_TO_DISPATCH = budget * 64 / 63 + 150_000` (the reserve
covers requeue of up to 31 ids — one array push each — plus the cursor write and event). Calibrate by
adding per-action rows to `SwapGasProfile.t.sol` and keeping the budget >= 1.5x the largest row.

Defer-not-pop mapping: (1) before `popTokenIds` (L161): `if (gasleft() < min) { if (executedActions == 0)
revert InsufficientGasForAutomation(); break; }` — cursor untouched, nothing popped. (2) inside the loop
before each dispatch (L172): same test, but with `executedActions > 0` guaranteed on `i > 0`; on failure
`_requeueTokenIdsAtTick(list, tick, tokenIdsAtTick, i); tickDrained = false; break;` — this is the
`leftWindow` branch at L200-210 verbatim; the outer loop then hits `!directionReversed && !tickDrained`
at L230 and exits with the cursor still before `tick`, so the next in-window swap re-finds the bucket.
No new bookkeeping is introduced. Note `_requeueTokenIdsAtTick` uses `insert` (dedupe scan + push), so
deferred ids move to the end of the bucket array — ordering is not preserved (fine; 2432/401 own the
array growth).

## (c) Transient guards

F3 slot (`_HOOK_ACTION_ACTIVE`, tstore in `RevertHookAccess` beside `_HOOK_TRANSFORM_TOKEN_SLOT`):
- Set/clear around the walk loop in `_afterSwap` (L125-233) and in `unlockCallback`
  (`RevertHookExecution.sol` L216-242) for `AUTO_COLLECT`, `IMMEDIATE_ACTION`, `IMMEDIATE_AUTO_LEVERAGE`.
- `_afterSwap` returns early (after the `caller == address(this)` skip) when set: nested third-party
  swaps do not walk. The hook's own swaps are already skipped by L101, so the immediate path
  (`_checkAndExecuteImmediate` -> `poolManager.unlock` -> `_executeImmediateActionUnlocked` L117-132 ->
  action swap) is unaffected; a third-party swap from a callback inside an immediate action is now also a
  no-walk swap, which is the desired behaviour.
- Permissionless entries revert when set: `autoCollect`, `autoLendForceExit` (sidecars) and
  `setPositionConfig` (core). The vault continuation entries called from inside `IVault.transform`
  (`autoExit`, `autoRange`, `autoLeverage`, `autoCollectForVault`, `migrateVaultPosition`) are NOT gated:
  they run while the flag is set by design and are authenticated by `_requireAuthorization`
  (`_hookTransformToken() == tokenId`) or `_vaults[msg.sender]`.
- Remint migration: `_migrateRemintedPosition`/`_copyPositionConfig` (hook remint inside the walk) and
  `migrateVaultPosition` -> `_migratePositionState` (vault-driven, inside `transform`, possibly inside the
  walk) keep working because neither is gated. The tagged-mint `afterAddLiquidity` path
  (`RevertHookMigrationActions.sol` L160-163) is also ungated; the `TriggerCursorStale`/
  `TriggerAlreadySatisfied` checks for third-party adds (L180-200) remain the guard there.

F4 same-block arm guard (`lastArmedBlock`): stamped in `_copyPositionConfig`, `_migratePositionState`,
tagged mint, `_setPositionConfig`; checked only in the walk's dispatch gate (not in the immediate path:
`setPositionConfig` arms and may execute immediately in the same tx by design, then the replacement is
stamped and protected for the rest of the block). It does not interact with the vault mutex: a vault
remint inside `transform` stamps the new id, and the walk skips it until the next block.

## (d) `getNonzeroDeltaCount` post-check for 2808

Not worth production bytes after F1. The check cannot repair a foreign credit (only the delta owner can
`take` it), equal counts do not prove absence of a new credit, and the unlock will revert with
`CurrencyNotSettled` anyway; the only gain would be a clearer error for a bug in our own sidecars or in a
route-pool hook. Put it in `RevertHookInvariants` (delta count unchanged across any hooked swap and any
permissionless entry) and in the F1 regression tests instead.

## Recommended order (foundational first)

1. **F1** — WETH payout in `_sendLeftoverTokens` / `_payCollectRewards` / `_sendLendingProtocolFee` /
   force-exit; subscriber refusal in `validatePositionConfig` and at dispatch. Closes the vehicle for 250,
   3810, 2808, 538, 2147, 3197 (hook half), 3410, 4099. All bytes in sidecars/ActionBase.
2. **FlashloanLiquidator** callback authentication + nested refusal (3197 helper half). Standalone.
3. **Planner caps** (875/6521, other agent) **then F2** — gas budget, pre-pop and pre-dispatch floor,
   defer via the existing requeue path, assembly delegatecall without returndata copy. Core bytes.
4. **F4** dispatch gate — live-trigger match (4099), subscriber snapshot (3810), same-block re-arm (2347);
   one `posInfo` load; sidecar-hosted if the core is full.
5. **F3** transient action guard (2147/538) — small core bytes, gates `autoCollect`,
   `autoLendForceExit`, `setPositionConfig`.
6. **F5** accounting hardening — exact redeem payout in force-exit, re-read currency1 after the first leg,
   reward-after-add in `executeAutoCollect`; custody invariant in the invariant suite.
7. Re-measure core and PositionActions bytes after each step; if the core overflows, host F4 in
   `RevertHookMigrationActions` and fold `_calculateExitTick` into the generic trigger match.

## Decisions for the protocol team

- **Native payout currency**: WETH for all automation payouts (recommended) vs pull-escrow. Changes
  user-visible behaviour on native pools and the AutoLend "protocol fees in ETH" tests/docs.
- **Subscribed NFTs are unsupported** by hook automation (refuse at config, disable at dispatch).
- **Gas budget size and the revert-when-nothing-executed rule**: a swap crossing a trigger will need
  roughly `budget*64/63 + swap` gas (~3.7M at a 3M budget); integrators must raise gas limits; confirm
  Base/OP block limits and whether the budget is an owner setter (core bytes) or a constant.
- **Remint cadence**: one arm per position per block (recommended minimum) vs additionally planning the
  replacement from the oracle tick / refusing remints when the live tick is far from the oracle (2347
   hardening; interacts with 443 and the accepted no-slippage-floor note).
- **ERC777/ERC1363 and foreign route-pool hooks** remain trusted/unsupported after F1 — state it in the
  docs; F2/F3 are the backstop.
- **AUDIT-ACCEPTED-HOOK-TRIGGER-CONSUME** stays only for genuine action failures; with F1-F4 the
  attacker-driven routes into it (gas starvation, callback reverts, subscriber reverts) are closed, which
  is what the judge asked for. Whether to additionally re-arm on failure (307/3663) is another agent's
  area but should be decided together with F2's revert-when-zero semantics.

---

# Area: hook-triggers (Cantina findings on f6d0fb4)

Scope: trigger computation/arming/popping/consumption, the `_afterSwap` walk, the dispatcher, the remint
migration copy, `TickLinkedList`, and the vault transform mutex as seen from the hook.
Findings: 22, 14, 307, 3663, 551, 794, 3896, 2224, 6531, 63, 961, 2151, 2047, 245, 401, 2432, 1424 (part 2).

Sizes quoted below are the reporters' measurements of deployed runtime at f6d0fb4 (several reports agree):
`RevertHook` 24,060 B (516 B headroom), `RevertHookPositionActions` 24,177 B (399 B), `RevertHookAutoLendActions`
22,388 B, `RevertHookAutoLeverageActions` 18,918 B, `RevertHookMigrationActions` 13,484 B, `RevertHookSwapActions`
6,559 B. Verify with `forge build --sizes` before relying on them. Note the core hook's `_afterSwap`,
`RevertHookExecution` handlers, `RevertHookTriggers` and `RevertHookImmediate` all compile into the core
`RevertHook`; `RevertHookActionBase`/`RevertHookLookupBase`/`RevertHookTriggers` code is also compiled into every
sidecar that uses it, so a change in `RevertHookTriggers` costs bytes in the core AND in each sidecar.

---

## Cross-cutting facts (read first)

1. Consume-before-execute. `_handleAutoExit` (`src/hook/RevertHookExecution.sol:89-109`, removal at `:99`) and
   `_handleAutoRange` (`:129-149`, removal at `:139`) call `_removePositionTriggersWithConfig` for ALL four slots
   before `_executePositionAction`. The fired node itself was already popped by the walk
   (`src/hook/RevertHookCallbacks.sol:161-162`). `_handleAutoLend` (`:111-127`) and `_handleAutoLeverage`
   (`:151-163`) do not remove the other nodes but never re-arm the popped node on failure either.
2. All failure signals are lossy. `_tryDelegatecall` (`src/hook/RevertHookBase.sol:108-110`) drops returndata;
   `_transformViaVault` (`RevertHookExecution.sol:271-277`) is `catch {}`; and `V4Vault.transform`
   (`src/vault/V4Vault.sol:699-702`) replaces any transformer revert with `TransformFailed()`, so for vault-held
   positions the hook cannot even in principle see why an action inside the transform failed (e.g. `vault.borrow`
   at `RevertHookAutoLeverageActions.sol:~116` is called without try/catch). The vault's OWN checks that run
   after the transformer call (health `:738-739`, `validateRiskChange`, `Reentrancy` `:679-681`) do surface with
   their real selector.
3. The walk already has a "defer" mechanism: `leftWindow` at `RevertHookCallbacks.sol:200-210` requeues the
   not-yet-dispatched entries (`_requeueTokenIdsAtTick`, `RevertHookExecution.sol:287-300`), sets
   `tickDrained=false`, breaks, and leaves `cursor` BEFORE the tick (lines 214-232 only advance the cursor when
   `directionReversed || tickDrained`). Any new deferral can reuse exactly this bookkeeping.
4. Activation (`lastActivated`) is the fee clock (`_activatePosition`/`_deactivatePosition`,
   `src/hook/RevertHookTriggers.sol:294-307`) and the only automatic re-arm path is
   `RevertHookMigrationActions.afterAddLiquidity:170` which requires `!_isActivated`.
5. `TickLinkedList` (`src/hook/lib/TickLinkedList.sol`): singly linked (`next` only), `_unlinkTick` walks from
   the head (`:320-328`), per-tick membership is a linear scan of `[tokenIdStart, length)`
   (`_addToTickMapping :254-270`, `_removeFromTickMapping :278-299`), and `popTokenIds` only advances
   `tokenIdStart`, deleting the whole array on drain (`:238-246`).

---

## V4LE-22 — swap inside a locked PositionManager consumes triggers (ENVIRONMENTAL)

**Status.** Confirmed. `_afterSwap` never consults the PositionManager lock. Dispatch pops at
`RevertHookCallbacks.sol:161-162`, the handler strips all nodes at `RevertHookExecution.sol:99/:139`, the action
ends in `positionManager.modifyLiquiditiesWithoutUnlock` inside `RevertHookSwapActions.modifyLiquiditiesWithPair`
(`src/hook/RevertHookSwapActions.sol:63-67`), whose `catch` turns `ContractLocked()` into `return false`. Nothing
re-arms. The hook already reads the locker elsewhere (`IMsgSender(positionManager).msgSender()` at
`RevertHookMigrationActions.sol:180`), so the primitive is available. No mitigation on this commit.

**Root cause.** The hook destroys trigger state before verifying an environmental precondition it does not
control (the PositionManager's global transient lock), which any account can hold via a native `SWEEP` or an
`onERC721Received` callback.

**Fix.** Reporter's fix 1 is correct and cheap: at the top of `_afterSwap` (after the `hasTriggers` gate), if
`IMsgSender(address(positionManager)).msgSender() != address(0)` return without touching the cursor. Every
legitimate hook action goes through `poolManager.unlock` or `vault.transform`, never from inside a PositionManager
batch, so this cannot block an honest execution. Fix 2 (re-arm on `ContractLocked`) becomes unnecessary once the
general taxonomy (area summary (a)) exists, but the pre-check is strictly better because no gas is spent on a
doomed dispatch. Side effect: a swap executed from an ERC721 mint callback defers the walk by one swap, which is
the desired behaviour.

**Size.** Core `RevertHook` (`_afterSwap`), ~60-90 B (one staticcall + compare). `IMsgSender` is already imported
in the sidecars; the core needs the import.

**Overlaps.** Same sink as 14, 3896, 6531, 794, 2224, 3663, 307. Related: 2147/538 (nested walks via callbacks),
3810/250 (gas-burning callbacks).

**Tests.** `test/hook/RevertHook.t.sol` (extend `RevertHookTest`): a contract that opens
`modifyLiquidities{value:1}` with a native `SWEEP` to itself and swaps the hooked pool from `receive()`; assert
both lower nodes still registered, no `HookActionFailed`, and the stop-loss fires on the next ordinary swap. No
fork needed.

---

## V4LE-14 — vault transform mutex disarms other borrowers' triggers (ENVIRONMENTAL)

**Status.** Confirmed. `V4Vault.transform` is a vault-wide mutex (`src/vault/V4Vault.sol:679-682`). A borrower's
transform (V4Utils/LeverageTransformer router swap through the hooked pool) triggers `_afterSwap` with
`caller == router`; the victim's node is popped, `_handleAutoExit/_handleAutoRange` strip its nodes, then
`_executePositionAction` (`RevertHookExecution.sol:254-264`) → `_transformViaVault` → `vault.transform` reverts
`Reentrancy()` and is swallowed at `:273-275`. `_handleAutoLeverage` (`:151-163`) sets
`autoLeverageNeedsAttention` and loses the popped node. Nothing on this commit mitigates it; it also occurs
without an attacker on any ordinary transform whose swap crosses a trigger.

**Root cause.** Dispatch into a vault that is provably unable to accept a transform (its mutex is held) is
treated as an intrinsic action failure.

**Fix.** Pre-check, not post-classify: in `_executePositionAction`, for `_vaults[owner]`, if
`IVault(owner).transformedTokenId() != 0` return a DEFER status; the walk requeues the entry and stops at the
tick with the cursor left before it (the existing `leftWindow` bookkeeping). This also covers nested walks that
start inside the hook's own transform (2147/2151 vector) and the hook's own AUTO_COLLECT-for-vault path, because
in both cases `transformedTokenId != 0`. See area summary (d) for why this beats a per-token vault mutex.
Optional extra: `V4Vault.liquidate` runs with `liquidatingTokenId` set (`:956`, private); exposing it on `IVault`
and deferring on it too would stop a liquidator's payout-callback swap from consuming triggers (15/2808 family),
but that is a vault interface change and belongs to the vault agent.

**Size.** Core: one staticcall + status plumbing (~80-120 B if the dispatcher stays in core; see summary (a) on
moving the dispatcher to a sidecar). Vault: none.

**Overlaps.** 22, 3896, 6531, 3663, 307 (same sink); 2147/538/2151 (nested walk while
`transformedTokenId != 0`); 15/2808 (liquidation callbacks).

**Tests.** `test/vault/V4VaultHook.t.sol` or `RevertHookDebtExit.t.sol`: borrower A runs a V4Utils transform whose
router swap crosses borrower B's AUTO_EXIT; assert B's nodes remain, no `HookActionFailed`, and B's exit fires on
the next swap. Repeat for AUTO_LEVERAGE (assert `autoLeverageNeedsAttention` stays false).

---

## V4LE-307 — failed AUTO_RANGE/AUTO_EXIT strips the un-fired stop-loss (INTRINSIC sink, wrong blast radius)

**Status.** Confirmed. `_removePositionTriggersWithConfig` (`RevertHookTriggers.sol:384-404`) removes all four
slots computed by `_computeTriggerTicksCore` (`:523-633`); it is called at `RevertHookExecution.sol:99` and
`:139` outside the failure isolation. The PoC's cause (route pool outside the window,
`_validateSwapPoolPrice` `src/hook/RevertHookActionBase.sol:268`) is environmental, but the finding stands for
intrinsic failures as well: an un-fired, independent AUTO_EXIT node is destroyed by an unrelated AUTO_RANGE
failure, contradicting the handoff invariant "one action failure should not corrupt unrelated trigger state"
(`docs/audit-handoff.md:363`).

**Root cause.** Consumption granularity is "position" where it should be "fired node"; the handler recomputes and
deletes every slot because it has no record of which node fired.

**Fix.** Consume only the fired node. The walk already popped it, so the handlers should NOT call
`_removePositionTriggersWithConfig` before the action at all. On SUCCESS the action itself is responsible for the
list: `autoExit → _finishAutoExit → _disablePosition` must additionally remove the remaining nodes (today that
removal is done by the handler); `autoRange → _migrateRemintedPosition` must remove the old token's remaining
nodes before `_disablePosition(tokenId)`; `autoLeverage` already does `_removePositionTriggers` + `_addPositionTriggers`
(`RevertHookAutoLeverageActions.sol:83-91`). On INTRINSIC failure nothing else is touched: the other nodes stay
armed and the position stays activated; only if the position now has no node left (`_computeTriggerTicksCore`
yields all sentinels except the consumed one) call `_deactivatePosition` so the fee clock stops and
`afterAddLiquidity` can re-arm (this is the reconciliation with 3663). Emit a richer
`HookActionFailed(tokenId, mode, isUpperTrigger, tick, consumed)` so integrators can see which side was lost.
A subtle point for AUTO_EXIT: the exit node on the OTHER side must survive a failed exit on this side (today it
does not). Keep the `_disablePosition` semantics for the success path unchanged.

**Size.** Core: removes two calls (−40 B). Sidecars: `_finishAutoExit` and `_migrateRemintedPosition` gain a
`_removePositionTriggersWithConfig` call each (+40-60 B in PositionActions, AutoLend inherits).

**Overlaps.** 3663 (same state, fee angle), 1424 part 2 (restore path strips), 551, 22/14/3896/6531/794/2224
(causes). Subsumes the "defense in depth" half of 22.

**Tests.** `RevertHook.t.sol`: AUTO_RANGE|AUTO_EXIT with a forced range failure (unapproved hook or route pool off
window); assert lower list still holds the exit node, `lastActivated > 0`, and a later crash below the exit tick
exits. Existing tests that encode "all nodes gone" must change: `testAutoRangeRemintFailureRestoresOriginalNonVaultPosition`
(`:1091`, asserts only the fired node is consumed, still fine), `testAutoExit_NotApproved` (`:3156`, check its
list-size assertions), `testSameTickMixedSuccessAndFailure_ConsumeTriggerOnceEach` (`:6571`, asserts the failed
AUTO_LEND keeps its upper node, which is the NEW semantics already), `testAutoLendDepositFailure_*` (`:5852`),
`testAutoLendWithdrawFailure_*` (`:6027`), and the 3663 PoC test.

---

## V4LE-3663 — failed action leaves the position activated and paying the fee

**Status.** Confirmed. After `_handleAutoExit/_handleAutoRange` strip the nodes (`RevertHookExecution.sol:99/:139`)
nothing resets `lastActivated` (`_deactivatePosition` is only called from the remove callback
`RevertHookCallbacks.sol:328-334`, `_disablePosition`, and `autoRange`'s restore path
`src/hook/RevertHookPositionActions.sol:225-229`). Fee weighting by active time is in
`RevertHookAutoLendActions.takeProtocolFees`. The no-node-but-activated state is unique to this path.

**Root cause.** Activation and node presence are maintained by different code paths and the failure path
updates neither consistently.

**Fix.** Make `_isActivated(tokenId) ⇔ position has ≥1 armed node` an explicit invariant. With the 307 fix
(consume only the fired node) the usual outcome is "still armed, still activated, still paying" which is
justified: protection still exists on the remaining sides. When the consumed node was the last one, call
`_deactivatePosition` and emit `AutomationDisarmed(tokenId, mode)`; the position keeps its config so the owner's
next liquidity add re-arms it through `afterAddLiquidity:170` (subject to `TriggerAlreadySatisfied`), and
`setPositionConfig` still works. Do NOT pick 3663's stronger option ("deactivate on every failure") together
with 307's ("keep the other nodes"): they conflict; see area summary (a) for the recommendation.

**Size.** Core: +30-50 B (sentinel check + deactivate + event) in the handler, or in the dispatcher sidecar if
moved.

**Overlaps.** 307 (same fix), 238 (protocol fee dilution by waiting after deactivation: deactivating more often
interacts with that fee math; check with the fees agent), 740 (AutoCollect re-arms inactive position).

**Tests.** Port the reporter's `testAutoExit_FailureLeavesPositionActivatedWithoutTriggers` (RevertHook.t.sol)
with inverted expectations: single-sided exit failing intrinsically → no nodes, `lastActivated == 0`, fee on
later collect equals the control; two-sided exit failing on one side → other node armed, `lastActivated > 0`.

---

## V4LE-551 — AutoRange remint loses per-token approval, then consumes the replacement's protection

**Status.** Confirmed. `autoRange` mints to the owner (`RevertHookPositionActions.sol:201-204`),
`_migrateRemintedPosition` → `_copyPositionConfig` (`RevertHookActionBase.sol:135-147,156-167`) marks the
replacement active and arms it without checking authority. The next trigger fails in
`modifyLiquiditiesWithPair` (PositionManager `NotApproved`), caught at `RevertHookSwapActions.sol:63-67`.
`testBasicAutoRange` (`RevertHook.t.sol:219`) and the V4LE-130 regression use per-token `approve`. Vault
positions are unaffected (the vault approves the transformer per transform, `V4Vault.sol:697`).

**Root cause.** ERC721 per-token approval cannot follow a token id the protocol itself creates; the migration
arms protection the hook has no authority to execute.

**Fix.** Two layers. (1) Config-time: in `RevertHookAutoLendActions._validateModeFlags` (`:84-93`), for a
non-vault owner with AUTO_RANGE or AUTO_LEND (both remint: `autoLendWithdraw` re-entry mints), require
`IERC721(positionManager).isApprovedForAll(owner, address(this))`; revert `DurableApprovalRequired()`. This is a
product change (per-token approval stops being enough for reminting modes) and must be documented; the
standalone automators already require operator approval. (2) Migration-time: in `_copyPositionConfig` (or
`_migrateRemintedPosition`), if the new owner is not a vault and `!isApprovedForAll`, copy the config but do not
arm or activate; emit `AutomationNeedsApproval(newTokenId)`. The owner then approves and re-adds liquidity or
calls `setPositionConfig`. (2) without (1) still leaves a window where the config-time approval check passed
but the operator approval was revoked; (1) without (2) is enough for correctness but (2) is cheap insurance.
With the 307 fix the blast radius of the subsequent failure shrinks to the fired node anyway.

**Size.** (1) AutoLendActions ~60 B (has room). (2) ActionBase ~60-80 B, compiled into PositionActions
(tight) and AutoLendActions.

**Overlaps.** 1708 (remint-tag add skips activation), 307/3663 (what happens on the failure), 2347 (unlimited
remints), 6543 (failed remint swaps back).

**Tests.** `RevertHook.t.sol`: per-token approve + AUTO_RANGE|AUTO_EXIT → `setPositionConfig` reverts
`DurableApprovalRequired`; with `setApprovalForAll` the second remint executes and the exit survives. Update
`testBasicAutoRange` (`:219`) and every AUTO_RANGE/AUTO_LEND test that uses `approve(hook, id)` (38 call sites
in RevertHook.t.sol, many are AUTO_EXIT-only and can stay).

---

## V4LE-794 — mid-swap removal draws on unsettled PoolManager reserves (ENVIRONMENTAL, deterministic)

**Status.** Confirmed as a mechanism: the walk runs inside the swapper's lock before the swapper settles its
input; the action's fee-first `DECREASE → TAKE_PAIR` (`RevertHookSwapActions.modifyLiquiditiesWithPair`) calls
`poolManager.take`, which transfers real tokens, and reverts when the PoolManager's balance of the input
currency is short. The revert is swallowed at `:63-67` and the node is already consumed. The 100-tick window
does not prevent it. No mitigation on this commit (and `_MAX_EXECUTIONS_PER_SWAP` does not help).

**Root cause.** Synchronous dispatch inside an unsettled flash-accounting lock, combined with real-token
`take`.

**Fix.** Two viable designs. (A) Classify the failure as environmental: the catch at
`RevertHookSwapActions.sol:66` sees the raw reason (`ERC20TransferFailed()` / `NativeTransferFailed()` from
v4-core `CurrencyLibrary`); `modifyLiquiditiesWithPair` is a soft-failing call, so the sidecar can record
`DEFER` in a transient status slot before returning `false`; the action returns normally, the dispatcher reads
the slot and requeues the fired node. (B) Pre-flight in the sidecar: before the removal, estimate the position's
token amounts at the current price (`LiquidityAmounts.getAmountsForLiquidity` on the live sqrtPrice; one slot0
read + one position read) and compare against `currency.balanceOf(poolManager)`; if short, set DEFER and return
without touching anything. (B) is cleaner (no partial execution, no reliance on selector matching) but costs
~200 B in PositionActions/AutoLend; (A) is ~80 B in SwapActions (6.5 KB, lots of room) plus the shared status
plumbing. Recommend (A) first, (B) if PositionActions can afford it after the dispatcher move. Deferring here is
safe: the swapper settles at the end of its lock, so the next swap finds the balance present.

**Size.** SwapActions (small), plus the shared status mechanism (area summary (a)).

**Overlaps.** 22/14/3896/6531 (same deferral mechanism), 236 (TAKE_PAIR foreign PositionManager delta), 194
(foreign ETH SWEEP), 2808 (payout leaves PoolManager credit).

**Tests.** `RevertHook.t.sol`: a depth-ahead-of-price layout (passive range starting at the current tick holding
only token0) with an AUTO_EXIT crossing swap sized so that the exit's `take` exceeds the PoolManager's balance;
assert `HookModifyLiquiditiesFailed` with the transfer-failed selector today, and after the fix: node requeued,
exit executes on the following swap. No fork needed.

---

## V4LE-3896 — route pool outside the oracle window consumes the trigger (ENVIRONMENTAL, attacker-controlled)

**Status.** Confirmed. The walk checks only the position pool (`RevertHookCallbacks.sol:145-147`, `:200`); the
route pool is checked inside the action by `_validateSwapPoolPrice` (`RevertHookActionBase.sol:268-281`) after
the node was popped and the config nodes stripped. The reason (`SwapPoolPriceOutOfBounds`) reaches
`_tryDelegatecall` for direct positions but is masked by `TransformFailed()` for vault positions
(`V4Vault.sol:699-702`). Base deploy scripts set hookless ETH/USDC and WETH/USDC routes, so this is live on Base.

**Root cause.** Two different window rules for two pools the same action depends on: defer for the position
pool, consume for the route pool.

**Fix.** Pre-flight in the sidecar, not in the walk: at the start of `autoExit`/`autoRange`/`autoLeverage`
(after `_requireAuthorization`), resolve both route directions (`_resolveSwapPool`) and if a route pool is
external and outside the window, set the transient status to DEFER and return without state changes. The walk
then requeues the node and parks the cursor before the tick. This avoids adding route reads to the core walk
(reporter's option 1, ~150 B of core) and avoids the policy question of option 2 (fall back to the position pool,
which the window check at dispatch already validated but which may be the thin pool the route exists to avoid;
offer it to the team as an optional fallback behind a route-controller flag). Only the route direction the
action will actually use needs checking, which the sidecar knows (`_determineSwapDirection`).

**Size.** Sidecars: ~100 B each in PositionActions and AutoLeverageActions (route resolution helpers already
exist). Core: none beyond the shared status read.

**Overlaps.** 307 (its PoC uses this cause), 22/14/6531/794 (same deferral), 1376 (zero-swap AutoCollect skips
oracle window), 783 (hook-owned swap skips auction checkpoint).

**Tests.** `RevertHook.t.sol` with a route set via `HookRouteController`: move the route pool >100 ticks from the
oracle, cross the trigger in the hooked pool inside the window; assert node still armed and no
`HookActionFailed`; arbitrage the route back; next swap executes. Fork test optional (Base route config) but not
required.

---

## V4LE-2224 — token donation inflates the action swap past the oracle band (ENVIRONMENTAL, attacker-controlled)

**Status.** Confirmed. `_decreaseLiquidity` returns `_sweepableBalance` (`RevertHookActionBase.sol:405-431`,
`:457-463`), the debt-repayment and consolidation swaps re-read `_sweepableBalance`
(`RevertHookPositionActions.sol:130,141`), `_swapToLendToken` (`ActionBase:497-520`) likewise, and the hook's
swap has no price limit by default. For vault positions the closing `_requireLoanIsHealthy` (`V4Vault.sol:738`)
→ `V4Oracle.getValue` → `PriceDifferenceExceeded()` rolls the transform back; the node is gone. Direct
positions complete (oversized swap, but no rollback). The MinLoanSize second mode is the same sizing bug seen
through `_repayDebtToVault`.

**Root cause.** Action sizing from whole self-balance lets an outsider's transfer become the action's swap
input.

**Fix.** Size from own proceeds: make `_decreaseLiquidity` (and `_decreaseLiquidityPartial`) return the balance
DELTA across the removal (snapshot `_sweepableBalance` before the `modifyLiquidities`, subtract after), and make
the repayment/consolidation swaps use the amounts handed to them instead of re-reading `_sweepableBalance`
(`PositionActions:130,141`, `AutoLeverageActions:~214`, `ActionBase._swapToLendToken`). Keep
`_sendLeftoverTokens` as a whole-balance sweep: a donation then ends up with the beneficiary (attacker loses it,
"flat after success" preserved, V4LE-5 precedent). This is smaller than the reporter's per-action transient
baseline (which also changes who receives the donation) and touches one helper plus four call sites. Residual:
`PoolManager.donate` routes value through fees into the position's own proceeds; that is the position's money
and the attacker pays ~11x, acceptable. Also add the swap-size pre-check the reporter suggests only if bytes
allow.

**Size.** ActionBase ~80-120 B (compiled into PositionActions, AutoLend, AutoLeverage); PositionActions is
the constraint (399 B headroom at f6d0fb4).

**Overlaps.** 194/236 (foreign balances in the PositionManager), 228 (non-saturating subtractions), 2999
(AUTO_LEND withdraw during V4Utils custody), 6543; sink shared with 22/14/3896.

**Tests.** `test/hook/RevertHookDebtExit.t.sol` extended with the real `V4Oracle` and a mutable feed (the
reporter notes `MockV4Oracle` cannot revert `PriceDifferenceExceeded`): donate currency1 before the crossing,
assert the exit executes with the pre-donation swap size and the donation is paid to the beneficiary; the
deleverage/MinLoanSize cell likewise. No fork needed.

---

## V4LE-6531 — flashloan borrow makes someone else's automation fail (ENVIRONMENTAL, attacker-controlled)

**Status.** Confirmed. `V4Vault._withdraw` reverts `InsufficientLiquidity` (`V4Vault.sol:1231`); `borrow`
reverts `GlobalDebtLimit`/`DailyDebtIncreaseLimit` (`:792-795`). AUTO_LEND withdraw: `autoLendWithdraw`
(`RevertHookAutoLendActions.sol:378+`) catches the redeem failure at `:384` (soft, emits `HookAutoLendFailed`),
node already consumed. AUTO_LEVERAGE: `vault.borrow` in `_increaseLeverage` reverts → transform reverts
`TransformFailed()` → `autoLeverageNeedsAttention = true` (`RevertHookExecution.sol:160`) and the node is lost.
Judge split this from #3 and confirmed Medium.

**Root cause.** Transient vault liquidity/limit state (restorable within the same transaction) is treated as a
position-intrinsic failure.

**Fix.** Pre-flight in the sidecar: `autoLendWithdraw` checks `lendVault.maxRedeem(address(this)) >= shares`
(interplays with #3, the partial-redeem finding; whichever lands, a shortfall must DEFER, not consume);
`_increaseLeverage` checks cash (`vault.vaultInfo()`/`asset.balanceOf(vault)`) and
`dailyDebtIncreaseLimitLeft`/global limit against `borrowAmount` before touching the position, setting DEFER and
returning `false`-without-consume. Do not adopt the reporter's "no borrow and repay in one block": it breaks
legitimate flows and does not stop a two-block variant. Add the deferral budget (summary (a)) so a vault that
stays illiquid for days does not re-dispatch forever.

**Size.** AutoLendActions ~60 B, AutoLeverageActions ~100 B (both have room).

**Overlaps.** #3 (partial maxRedeem), 270 (lender withdrawal leaves borrow quota), 132 (remint re-runs debt
cap), 22/14/3896/794 (deferral mechanism).

**Tests.** `test/hook/RevertHookNativeAutoLend.t.sol`/`V4VaultHook.t.sol`: attacker borrows the vault dry inside
one tx, crosses the victim's withdraw trigger, repays; assert node requeued and the withdraw executes on the next
swap. Same for the leverage-up path.

---

## V4LE-63 — AUTO_LEND overwrites AUTO_RANGE trigger slots

**Status.** Confirmed. `_computeTriggerTicksCore` writes range ticks into slots 0/2 (`RevertHookTriggers.sol:572-574`)
and the AUTO_LEND block overwrites the same slots (`:609-632`, comment at `:608` wrongly says "mutually exclusive
... per validation"). `_validateModeFlags` (`RevertHookAutoLendActions.sol:84-93`) rejects LEND|LEVERAGE and
LEND|EXIT only. `_dispatchAutomationAction` (`RevertHookExecution.sol:49-52`) runs `_handleAutoRange` for any
fired node when the range flag is set, so AUTO_LEND never executes and range fires at lend-derived ticks.
`testModeCRL_FullAutomationCoverage` (`RevertHook.t.sol:4150`) only passes because limit 0 / tolerance 0 make
the two formulas nearly coincide.

**Root cause.** Slot-sharing without a merge rule for a combination the validator accepts.

**Fix.** Reject the combination (reporter's alternative 2). The merge option is not well-defined: once lent,
the position has zero liquidity and no range to re-range; after a remint by AUTO_RANGE the lend state must be
re-derived; and `_handleAutoRangeOrLeverage`-style tie-breaking would need a third handler. Add
`hasAutoLend && hasAutoRange → InvalidConfig` next to the two existing exclusions, fix the comment at `:608`,
and update `testModeMatrixSetup_AllValidNonVaultCombinations` (`RevertHook.t.sol:3811`, 11 → 9 valid) and
`testModeCRL_FullAutomationCoverage` (`:4150`, becomes a revert test or C|L only). Existing on-chain positions
in mode 10/11 (if any) keep their stale nodes until reconfigured; `_removePositionTriggersWithConfig` still
computes the same overwritten ticks, so disabling them stays consistent.

**Size.** AutoLendActions +20 B.

**Overlaps.** 961 (lower-trigger placement in the same function), 2047 (the other combined-mode dispatch).

**Tests.** The two updated tests above plus a revert test for mode 10 and mode 11 in
`testModeMatrixSetup_InvalidNonVaultCombinationsRevert` (`:3853`).

---

## V4LE-961 — lower-side AUTO_RANGE / relative AUTO_EXIT fire one spacing early

**Status.** Confirmed. The walk evaluates on the floored bucket (`RevertHookCallbacks.sol:115,127`); a lower node
at T fires for `tick ∈ [T, T+spacing)` while an upper node at T fires for `tick ≥ T`. Range lower =
`tickLower − limit` (`RevertHookTriggers.sol:76-78`), relative exit lower = `tickLower − offset` (`:585-587`),
AUTO_LEND corrects with `− tickSpacing` (`:629`, and `:620-626` for the lent state). The config-time path uses
the same inclusive compare (`RevertHookLookupBase.sol:106`), and `_calculateExitTick`
(`RevertHookExecution.sol:79-82`) reproduces the uncorrected tick. With limit 0 the lower trigger fires while the
position is in its lowest bucket; the upper side does not fire in its highest bucket.

**Root cause.** Bucket-floored evaluation needs a one-spacing shift on the lower side; only AUTO_LEND applies it.

**Fix.** Fixable inside `RevertHookTriggers` + `_calculateExitTick`: subtract `tickSpacing` in
`_calculateRangeTriggerTicks` (lower only) and in the relative-exit lower formula (both in
`_computeTriggerTicksCore` and `_calculateExitTick`, which must agree, V4LE-130). Because
`_calculateRangeTriggerTicks` also feeds `_validateRangeConfig` (`:176-200`) and `_handleAutoRangeOrLeverage`
(`RevertHookExecution.sol:169-171`), those follow automatically, but the V4LE-16 "already satisfied at B" algebra
in `_validateRangeConfig:155-163` shifts by one spacing (`lowerDelta >= lowerLimit` becomes
`lowerDelta > lowerLimit` in aligned ticks) and must be re-derived. Recommended semantics: absolute AUTO_EXIT
stays as is (the user names a bucket; firing when the price enters that bucket is defensible and the upper side
already means "at or above") and AUTO_LEVERAGE's lower offset stays (10 vs 9 spacings is immaterial and changing
it touches the overshoot tests). Document the convention ("lower triggers fire once the live bucket is strictly
below the threshold bucket; upper triggers once at or above").

**Size.** Core + every sidecar that links `RevertHookTriggers` (~20-40 B each).

**Overlaps.** 63 (same function), 1181/1424 (planner behaviour right at a bound: shifting the fire point one
spacing lower moves the remint away from the boundary-pin geometry, a mild mitigation), 2151.

**Tests to change.** `testImmediateExecution_AutoRangeTriggersAtExactLowerTick` (`RevertHook.t.sol:5516`,
sets the trigger equal to the current bucket; will no longer fire, move the price one more spacing),
`testBasicAutoExit_Relative` (`:2762`), `testAutoExitRelative_RecomputedAfterAutoRangeRemint` (`:6343`),
`testSetPositionConfig_AutoRangeLowerSideFutureSameRangeReverts` (`:5702`),
`testAutoRangeConfigRefusedWhenReplacementLowerTriggerIsSatisfiedAtOnce` (`RevertHookAuditFixes.t.sol:787`), and
any test reading `lowerTriggerAfterSwap().head` for a range config. New: the reporter's `[0,600]`/spacing-60
pair (tick 29 must not fire, tick −1 must), a symmetric upper/lower test, and a config-time test at tick 30.

---

## V4LE-2151 — satisfied stop-loss never wins over a farther AUTO_RANGE node

**Status.** Confirmed. `_dispatchAutomationAction` runs the exit only when `tick == exitTick`
(`RevertHookExecution.sol:31-39`); otherwise it falls through to range/leverage without checking whether the
exit is already satisfied. The immediate path does check (`_checkTriggerConditions`,
`RevertHookLookupBase.sol:65-97`, picks the nearest satisfied) and `testImmediateExecution_AutoExitWinsOverAutoRange_*`
(`RevertHook.t.sol:5407,5444`) pin it. The walk relies on list order; a nested walk (native payout in
`_sendLeftoverTokens`, `RevertHookActionBase.sol:468-474`, finding 2147) breaks the order, and
`_copyPositionConfig` then arms the absolute stop behind the cursor on the replacement.

**Root cause.** Priority between co-armed triggers is implied by list order instead of stated at dispatch.

**Fix.** Reporter's patch is right and self-contained: in `_dispatchAutomationAction`, if the position has an
exit on the fired side and `liveBucket` is at/past `exitTick`, run `_handleAutoExit` instead. ~100 B in core
(reporter measured 24,060 → 24,163). Independent of the nested-walk fix (2147) and of the 14 deferral (which
also blocks walks nested inside a hook transform because `transformedTokenId != 0`), but worth having on its own
since the natural "range drifts onto a deeper stop" case plus the per-swap cap can produce the same inversion.
Note that with the 307 design the handler must still remove the other nodes on a successful exit.

**Size.** Core ~100 B (or sidecar if the dispatcher moves).

**Overlaps.** 2147 (nested walk, primary), 538, 14, 2047 (combined-mode priority), 4099 (stale popped id
executes uncrossed AutoRange: same "dispatch without re-checking the live tick" family; the live-bucket check
here is the template for that fix too).

**Tests.** `RevertHook.t.sol`: AUTO_RANGE + absolute exit with the exit nearer than the range node; dispatch the
range node directly with the price past the exit (e.g. via the per-swap cap or a reentrant swapper) and assert
the exit executed and no replacement was minted. Port the reporter's `HeldBatchInversion` basic case.

---

## V4LE-2047 — AutoRange remint resets the AutoLeverage checkpoint

**Status.** Confirmed. `_copyPositionConfig` (`RevertHookActionBase.sol:141-144`) sets the replacement's
`autoLeverageBaseTick` to the current bucket; `_migratePositionState` does the same deliberately for vault remints
(`RevertHookMigrationActions.sol:321-324`, documented). `_handleAutoRangeOrLeverage` (`RevertHookExecution.sol:165-188`)
picks range when its trigger is nearer or tied, and `_computeTriggerTicksCore` publishes only the nearer trigger
per side (`:567-571`). A narrow range limit therefore resets the 10-spacing checkpoint before it is reached,
forever. Dedup target #132 is "remint re-runs per-token debt cap"; this is a distinct starvation.

**Root cause.** The leverage epoch is keyed to the token id instead of to the loan.

**Fix.** Carry `autoLeverageBaseTick` across the hook's own remint in `_copyPositionConfig` (one storage read
instead of the slot0 read, −bytes), AND in `_handleAutoRangeOrLeverage`, after a successful range action, if the
leverage trigger is due on the carried base (`|liveBucket − base| ≥ 10·spacing`) or the ratio is off target
(`_immediateAutoLeverageDue` already exists, `RevertHookImmediate.sol:146-166`), dispatch `_handleAutoLeverage`
on the NEW token id in a second `_transformViaVault` (the first transform has ended, so the mutex is free; the
new id comes from `transform`'s return value, so change `_transformViaVault` to `try ... returns (uint256)`).
If not due, the carried trigger is strictly beyond the live bucket by construction and is armed normally. Keep
the vault-remint recentering in `_migratePositionState` (user-initiated range change; documented model) or
align it for consistency — team decision. Also drop the tie preference for range when the leverage trigger is
equal: run leverage first (debt safety) then range.

**Size.** ActionBase −10 B; core `_handleAutoRangeOrLeverage` +100-150 B (another reason to move the dispatcher
to a sidecar).

**Overlaps.** 132, 2151 (priority), 1708, 829/6031 (deleverage sizing).

**Tests.** `test/vault/V4VaultHook.t.sol`: combined mode with 4-spacing upper range limit, walk the price 12
spacings in one direction through several remints; assert at least one `AutoLeverage` event and a debt ratio at
or below the leverage-only control. The reporter's fork PoC is not needed.

---

## V4LE-245 — O(n) unlink makes a bad-debt liquidation exceed the tx gas cap

**Status.** Confirmed. `_afterRemoveLiquidity` removes an activated position's nodes when the removal empties it
(`RevertHookCallbacks.sol:328-334`), `_removePositionTriggersWithConfig` → `TickLinkedList.remove` →
`_unlinkTick` walks from the head (`TickLinkedList.sol:320-328`), and head inserts are O(1) (`:113-118`). The
reserve branch of liquidation removes all liquidity. No size cap exists (`_MAX_EXECUTIONS_PER_SWAP` bounds
executions, not nodes). The liquidation OOG is a `WrappedError` from the hook; liquidation liveness is a stated
invariant (`RevertHookCallbacks.sol:73-75`).

**Root cause.** Singly linked list without back-pointers; removal cost is attacker-controlled.

**Fix.** Back-pointers (`prev`) make unlink O(1): see the combined structure in area summary (b). Additionally,
decouple liquidation from list bookkeeping: in `_afterRemoveLiquidity`, when the removal is a vault's
(`ownerOf == vault` or `transformedTokenId == 0 && _vaults[owner]`), only `_deactivatePosition` and leave node
cleanup to the next pop (a popped node whose position has no liquidity or `MODE_NONE` is skipped at dispatch,
which `_handleX` already does via `_tryGetOwner`/config checks). With O(1) unlink this second layer is
optional; it is the belt to the braces because `remove` still needs the O(1) membership index to find the entry.

**Size.** Library (compiled into core and into every sidecar that removes/inserts: Triggers users). `prev`
maintenance ~150 B per linking site.

**Overlaps.** 401, 2432 (same structure), 3270/6299 (dust liquidity), 4 (frozen pools).

**Tests.** `test/hook/lib/TickLinkedList.t.sol`: unlink-from-tail gas is constant for N ∈ {10, 1000}. Integration
in `V4VaultHook.t.sol`: 500 dust nodes ahead of the loan's nodes, liquidation gas within a fixed budget.

---

## V4LE-401 — linear per-tick scans let an attacker DoS crossing swaps

**Status.** Confirmed. `_removeFromTickMapping` (`TickLinkedList.sol:278-299`) scans `[tokenIdStart, length)`;
the fired node is already outside that region, so the scan at `RevertHookExecution.sol:99/:139` misses after a
full-tail walk, once per popped id (up to 32 per swap) → O(32·K). `_addToTickMapping` (`:254-270`) scans on
every insert including the walk's requeue (`:287-300`). No per-tick cap. Restoration requires the attacker.

**Root cause.** Array membership without an index.

**Fix.** O(1) membership index `mapping(int24 tick => mapping(uint256 tokenId => uint256 slotPlusOne))` plus
swap-remove, and LIFO pop (summary (b)). After the 307 fix the walk no longer calls
`_removePositionTriggersWithConfig` for the fired position at all, which removes the 32× multiplier even before
the structure change.

**Size.** Library; ~200 B across insert/remove/pop.

**Overlaps.** 245, 2432, 3810/250 (other per-swap gas sinks).

**Tests.** `TickLinkedList.t.sol`: insert/remove at a tick with 1,000 entries costs the same as with 1. Hook-level:
400 positions at one tick; a crossing swap stays under a fixed gas budget.

---

## V4LE-2432 — popped entries pile up until the tick drains

**Status.** Confirmed. `popTokenIds` advances `tokenIdStart` and leaves the slots (`TickLinkedList.sol:238-246`);
re-arming appends because dedup only checks the active region (`:254-270`, the comment at `:199-211` calls the
duplicates "accepted"); drain does `delete self.tokenIds[_tick]`, O(total slots) in one call, inside the swap.
Attack keeps one entry active with 33 positions and ~110 rounds. The required 2^24 cap and the 100-tick window
are both satisfied.

**Root cause.** Deferred cleanup whose cost is paid by an arbitrary later swapper.

**Fix.** Pop from the end (`tokenIds[tick].pop()` per entry, O(1) each, bounded by the per-swap cap) and drop the
`tokenIdStart` region concept; `drained == length == 0`. This removes the stale-slot accumulation, the
"duplicates accepted" caveat and the big `delete`. FIFO order is not a promised property (and 2151 is fixed at
dispatch, not by order). If FIFO must be kept, use the reporter's variant (zero each popped slot, reset length
with `sstore(slot, 0)` on drain).

**Size.** Library, net negative or neutral.

**Overlaps.** 401, 245 (combined fix), 4099 (stale popped id executes: with LIFO pop and membership delete on
pop the "popped but still listed" state disappears).

**Tests.** `TickLinkedList.t.sol`: after 110 rounds of 33-arm/32-pop, the final pop's gas is bounded;
invariant handler in `test/hook/invariants/RevertHookInvariants.t.sol`: `tokenIds[tick].length` equals the
number of distinct armed ids at the tick.

---

## V4LE-1424 (part 2 only) — `autoRange` restore path strips unrelated triggers and deactivates

**Status.** Confirmed. `RevertHookPositionActions.autoRange:206-232`: on `newTokenId == 0` it restores liquidity
via `_increaseLiquidity` (`:222`), then `_removePositionTriggers` + `_deactivatePosition` (`:225-226`) and returns
normally, so the transaction commits. Note one correction to the report: the restore's `afterAddLiquidity` does
NOT re-arm, because `lastActivated` is still set and `RevertHookMigrationActions.afterAddLiquidity:170` requires
`!_isActivated`; the explicit strip at `:225` is therefore a no-op on this commit (the handler already stripped
everything at `RevertHookExecution.sol:139`) and the deactivation is what remains. After the 307 fix the strip
would become harmful, so it must go. The post-deactivation `TriggerAlreadySatisfied` lockout on later adds
(`:196-201`) is real while `modeFlags` stays set and the price sits past the trigger.
`testAutoRangeRemintFailureRestoresOriginalNonVaultPosition` (`RevertHook.t.sol:1091`) pins the current
behaviour (fired node consumed, config kept).

**Root cause.** The restore path repeats the handler's whole-position consumption and additionally stops the
fee clock while leaving the config live.

**Fix.** In the `newTokenId == 0 && restored` branch: keep the remaining nodes and activation (delete lines
225-226); the fired range node is intrinsically consumed by the walk (with the deferral budget it may also be
requeued if the cause is the boundary pin, but that is part 1's job: once the calculator returns the dust swap,
this branch is only reached by genuine planner failures). In the `!restored` branch keep `_disablePosition`.
Emit `HookActionFailed(AUTO_RANGE)` as today.

**Size.** PositionActions −40 B.

**Overlaps.** 307/3663 (same semantics), 1181/875 (planner), 6543 (failed remint swaps back, double fees),
1708.

**Tests.** Extend `testAutoRangeRemintFailureRestoresOriginalNonVaultPosition` with a co-armed absolute exit:
after the failed remint the exit node remains, `lastActivated > 0`, and a top-up add does not revert with
`TriggerAlreadySatisfied`.

---

# Area summary

## Common root causes

1. One sink, many causes: triggers are destroyed before the hook knows whether the action CAN run, and every
   failure, whatever its cause, is reduced to a boolean (22, 14, 3896, 6531, 794, 2224, 307, 3663, 551, 1424).
2. Consumption granularity is "whole position" where it should be "fired node" (307, 3663, 1424, 551).
3. Priority between co-armed triggers is implicit in list order or in which formula wrote the slot last (2151,
   63, 2047).
4. Bucket-floored evaluation without the one-spacing lower correction (961).
5. A linked list whose per-operation cost is attacker-controlled (245, 401, 2432).

## (a) Failure taxonomy and the restore-vs-deactivate decision

Classify every dispatch outcome into three statuses, reported by the executed code to the walk:

| Status | Meaning | Walk action |
|---|---|---|
| EXECUTED | action ran (success or the action's own documented soft outcomes) | node consumed (already popped) |
| CONSUMED | intrinsic failure: the position/config/owner is the cause | node consumed; other nodes untouched; deactivate only if no node remains; emit |
| DEFERRED | environmental: something outside the position blocked execution, expected to clear | requeue the entry at its tick, finish the rest of the batch, then stop the walk at this tick with the cursor before it (existing `leftWindow` bookkeeping) |

ENVIRONMENTAL (DEFER): PositionManager locked (22, pre-check in `_afterSwap`); vault `transformedTokenId != 0`
(14, pre-check in `_executePositionAction`); route pool outside the window (3896, sidecar pre-flight); vault
cash / debt limits (6531 and #3, sidecar pre-flight); unsettled PoolManager reserves (794, catch-classify or
pre-flight); oracle unavailable (already a walk-level skip); out of gas inside the action (reason length 0 after a
try → treat as DEFER); and the vault's closing `PriceDifferenceExceeded`/`SourceNotRecovered` (classified by
selector in `_transformViaVault`'s catch, which must become `catch (bytes memory reason)`).

INTRINSIC (CONSUME): `NotApproved`/`Unauthorized` (551), `InvalidConfig`, `NoImprovement`, `RemovalConsumedByFees`,
`CollateralFail` after the action's own effect, planner failures (1181, 875, 1424 part 1), zero amounts,
`SharesOutstanding`, `AutoExitIncompatibleVaultAsset` (already disables), and anything unclassified. Unknown
stays CONSUME so a permanently reverting action cannot re-fire on every swap (the original accepted-risk
rationale is preserved).

Transport of the status: pre-checks in the core return the status directly. Sidecar pre-flights write a
transient slot (`tstore`) BEFORE returning without a revert; the dispatcher reads and clears it after the
delegatecall/transform returns. This works because a soft return keeps the transient write; a hard revert rolls
it back, which is exactly the "unclassified → CONSUME" default. For vault positions this requires one of: the
sidecar converts the expected environmental reverts into soft returns (preferred, pre-flight style), or
`V4Vault.transform` bubbles the transformer's revert data instead of `TransformFailed()` (small vault change,
~40 B, but changes an error others may expect; tests using `expectRevert(TransformFailed)` must update). Recommend
pre-flights; bubbling is a nice-to-have for diagnostics.

Griefing bound: a persistent environmental condition would otherwise re-dispatch on every crossing swap and
stall every node beyond that tick. Add a `uint8 deferrals` to `PositionState` (fits in the free bytes of its
last slot next to `autoLeverageBaseTick`, so no layout change); increment on DEFER, reset on EXECUTED; at N (say
4) consecutive deferrals treat as CONSUMED and emit. Cost per deferred attempt is bounded by the pre-checks
(they run before any state change), so the extra swap gas is small.

Restore vs deactivate on intrinsic failure (307 vs 3663): recommend (i) consume only the fired node, keep the
other nodes armed, keep the position activated; (ii) deactivate (stop the fee clock, emit
`AutomationDisarmed`) only when the consumed node was the last one, so `_isActivated ⇔ has ≥ 1 node` becomes an
invariant that `afterAddLiquidity`'s `!_isActivated` re-arm gate and the fee weighting both respect. This
satisfies 307 (unrelated protection survives), 3663 (no fee for a position with nothing armed), the handoff
invariant at `docs/audit-handoff.md:363`, and keeps the revert-loop protection (intrinsic failures still consume).
The alternative, deactivating on every failure, re-arms the whole position on the next liquidity add (including
the node that just failed intrinsically), which re-creates the loop the accepted risk was written to avoid.

Placement: the core `RevertHook` cannot absorb the taxonomy (516 B headroom, and 22/14/2151/2047 each want
60-150 B of core). The structural move that makes everything fit: relocate the dispatcher
(`_dispatchAutomationAction`, the five `_handle*`, `_executePositionAction`, `_transformViaVault`,
`_calculateExitTick`) from `RevertHookExecution` into a sidecar (MigrationActions has ~11 KB free), called via
`_delegatecallPassthrough` from the walk with a status return. Everything the dispatcher does already works under
delegatecall (`this.autoExit` encodes a selector of the hook, `_setHookTransformToken` is the hook's transient
storage, `IVault.transform` calls back into the hook). Expected core saving: 1-2 KB. Then 22's pre-check stays in
`_afterSwap` (core) and all other taxonomy code lands in the dispatcher sidecar.

## (b) TickLinkedList rework: one combined change

Storage. `List` lives in `RevertHookState` as `mapping(PoolId => TickLinkedList.List)` at fixed slots
(`src/hook/RevertHookState.sol:211-212`); each `List` value is at a keccak-derived base, so APPENDING fields to the
struct is layout-safe (new fields take base+4.. which were never written). Current layout: slot 0 packs
`increasing (1 B) | size (4 B) | head (3 B)`; slot 1 `next`; slot 2 `tokenIdStart`; slot 3 `tokenIds`. Append:

- `mapping(int24 => int24) prev` (slot 4): O(1) unlink (245).
- `mapping(int24 => mapping(uint256 => uint256)) slotOf` (slot 5): `index + 1` of a tokenId in `tokenIds[tick]`,
  0 = absent: O(1) membership for insert dedup and remove (401).
- `int24 tail` packed into slot 0 at byte offset 8 (optional; alternatively use the existing
  `tokenIds[next].length != 0` existence test from `getNext` to avoid writing `prev` of a stale `next`).
- `tokenIdStart` stays declared but unused once pop is LIFO (2432).

Operations.
- `insert(tick, id)`: if `slotOf[tick][id] != 0` return false; push, set `slotOf`; if the tick already had
  entries return true (O(1), no traversal: this is the requeue and same-tick re-arm path inside the walk);
  otherwise link the node, maintaining `prev`/`next` (ordered traversal remains O(#ticks); see residual).
- `remove(tick, id)`: index via `slotOf`; swap with last, fix the moved entry's `slotOf`, pop, delete `slotOf`;
  if empty, `_unlinkTick` in O(1) using `prev`.
- `popTokenIds(tick, max)`: pop from the end up to `max`, deleting `slotOf` per entry; `drained = length == 0`;
  unlink in O(1) when drained. No array-wide `delete`.
- `clearTick`: delete each entry's `slotOf` (bounded by the tick's size, only used by tests today) then unlink.
- `searchFirstAfter`/`getFirst`/`getNext`: unchanged.

Call sites that must change or be re-verified:
`src/hook/lib/TickLinkedList.sol` (all of the above);
`src/hook/RevertHookTriggers.sol:371-374` (`_insertTriggerTicks`), `:400-403` (`_removePositionTriggersWithConfig`),
`:465-468` (`_updateTriggerList`) — API unchanged, behaviour now O(1) for existing ticks;
`src/hook/RevertHookExecution.sol:287-300` (`_requeueTokenIdsAtTick`, now O(1) per entry);
`src/hook/RevertHookCallbacks.sol:152,161-162` (walk; `popTokenIds` contract unchanged, LIFO order);
`src/hook/RevertHookImmediate.sol:139-142` (`_consumeImmediateTrigger` → `remove`);
`src/hook/RevertHookAutoLendActions.sol:555-558` (direct `remove` of the lend deposit node);
`src/hook/RevertHookViews.sol:145-152` (reads `increasing/size/head`, unchanged; consider adding a per-tick
count view for tests);
tests: `test/hook/lib/TickLinkedList.t.sol` (constructs lists directly; any test touching `tokenIdStart` or
relying on FIFO pop order), `test/hook/invariants/RevertHookInvariants.t.sol` (handler), and the hook tests
that assert `lowerTriggerAfterSwap().size` (unchanged semantics). Remintion ordering to exploit O(1) existing-tick
inserts: in `_migrateRemintedPosition`, arm the replacement BEFORE removing the retired token's remaining nodes
so shared ticks (absolute exits) are appends, not unlink-then-relink.

Residual and policy decision: a NEW tick inserted from inside the walk (a remint's re-arm at ticks that did not
exist) still traverses O(#ticks) in the list, and 245-style dust can make that traversal cost millions of gas,
turning a remint into an (environmental) failure. Options for the team: (1) a per-list cap on distinct tick nodes
enforced only on external arming (`setPositionConfig`, `afterAddLiquidity` activation), e.g. 256-512, which
bounds the worst-case traversal at ~0.6-1.2M gas; (2) hint-based insertion starting from the fired tick using
`prev`/`next` (new triggers of a remint are usually within a few spacings); (3) raise `_minPositionValueNative`
per pool. (1)+(2) together are the robust answer; (1) alone is a one-line policy.

## (c) 63/961/2151/2047: fixable in Triggers/dispatcher alone?

- 63: yes, in `RevertHookAutoLendActions._validateModeFlags` (reject) — not in Triggers at all; the merge
  alternative would need Triggers + a new dispatch rule and is not well-defined once lent. Tests:
  `testModeMatrixSetup_AllValidNonVaultCombinations` (3811), `testModeCRL_FullAutomationCoverage` (4150),
  `testModeMatrixSetup_InvalidNonVaultCombinationsRevert` (3853).
- 961: yes, in `RevertHookTriggers` (`_calculateRangeTriggerTicks`, relative-exit lower in
  `_computeTriggerTicksCore`, the V4LE-16 algebra in `_validateRangeConfig`) + `_calculateExitTick`. Correct
  semantics: "lower fires when the live bucket is strictly below the threshold bucket" (shift by one spacing),
  mirroring the upper "at or above". Absolute AUTO_EXIT: do not shift (user names the bucket; both sides then
  mean "price entered the named bucket from inside the range"); state it in docs. AUTO_LEVERAGE lower: leave.
  Tests to change: 5516, 2762, 6343, 5702, AuditFixes 787, plus any head-value assertion.
- 2151: yes, in `_dispatchAutomationAction` (~100 B): exit wins when satisfied at the live bucket on the fired
  side. Existing tests 5407/5444 already express the rule for the immediate path; new walk-path tests needed.
- 2047: partly. Carrying the base is in `_copyPositionConfig` (ActionBase); "run leverage after range if due" is
  in `_handleAutoRangeOrLeverage` (dispatcher). Both are outside Triggers but inside the dispatcher sidecar once
  it exists.

## (d) 14: defer on `transformedTokenId != 0` vs per-token vault mutex

Defer in the hook is smaller and safer. `transformedTokenId` is not just a mutex: it names the token in
transform for `borrow`/`repay` authorization (`V4Vault.sol:768`), `notifyERC721Received` (`:508`), the
`decreaseLiquidityAndCollect` and `liquidate` guards (`:836`, `:910`), the remint migration (`:708-716`,
`_migrateHookState`), and the `transformOriginTokenId` transient. A per-token mutex would need a stack (a nested
hook transform resetting it to 0 would break the outer transform's `newTokenId = transformedTokenId` read at
`:708`), a re-audit of every transform-mode authorization under nesting (the outer transformer could `borrow`
against the nested token while `transformedTokenId` points at it), and V4Vault is itself within ~1.2 KB of the
limit. The hook-side check is one `staticcall` per vault-owned dispatch (~2.6k gas), reuses the existing
`leftWindow` requeue bookkeeping, and as a bonus defers walks nested inside the hook's OWN transform
(2147/2151's native-payout vector) because the hook's transform also sets `transformedTokenId`. Keep the vault's
global mutex as is.

## Recommended order (foundational first)

1. Dispatcher relocation into a sidecar + status return (unlocks core bytes; no behaviour change).
2. Consume-only-the-fired-node and the activation invariant (307, 3663, 1424 part 2; touches `_finishAutoExit`,
   `_migrateRemintedPosition`, the handlers).
3. Pre-checks in the walk/dispatcher: PositionManager lock (22), `transformedTokenId` (14); `_transformViaVault`
   `catch (bytes)` + selector classification; deferral budget field.
4. Sidecar pre-flights: route window (3896), vault cash/limits (6531, coordinate with #3), unsettled reserves
   (794); own-proceeds sizing (2224).
5. Dispatch priority: exit wins (2151); leverage-after-range with carried base (2047); reject LEND|RANGE (63).
6. Lower-trigger spacing shift (961) with the V4LE-16 re-derivation and test updates.
7. Durable approval for reminting modes (551) — product decision, can ship independently.
8. TickLinkedList rework (245/401/2432) — independent of 1-7, can run in parallel; land before the next
   deployment because it changes gas profiles (`SwapGasProfile.t.sol`).

## Decisions needed from the protocol team

- Deferral semantics: approve "requeue and stop the walk at the tick" plus a deferral budget (N) after which an
  environmental failure is consumed; pick N.
- Whether `V4Vault.transform` should bubble transformer revert data (diagnostics only if pre-flights are done).
- Per-token approval: require `setApprovalForAll` for AUTO_RANGE/AUTO_LEND on direct positions (551).
- Mode 10/11 (LEND|RANGE): reject (recommended) vs define a merge.
- Absolute AUTO_EXIT and AUTO_LEVERAGE lower thresholds: keep bucket-inclusive (recommended) or shift with 961.
- Vault remint (`_migratePositionState`) leverage base: keep recentering (documented) or carry like the hook's own
  remint (2047).
- Route pool out of window: defer (recommended) vs fall back to the position pool.
- Per-list tick-node cap and/or hint-based insert for the residual O(#ticks) new-tick insert inside the walk.
- Donation handling after 2224: pay donations to the beneficiary (recommended, smallest) vs strand/fee-recipient.

---

# Cantina findings analysis: hook-actions (exit / range / lend / collect, protocol fee, remint migration)

Audited commit: origin/main = f6d0fb4 (worktree /Users/kalinbas/Code/v4lend/.claude/worktrees/cantina-audit-findings-plan-81aee7). All line numbers below are from that tree. Read-only analysis; no build was run.

Size baseline used throughout (runtime bytes, from docs/audit-scan2-findings.md:60 and the deployed-instance measurement in docs/cantina-recommended-findings.md:32316): `RevertHook` 24,060 (516 B headroom), `RevertHookPositionActions` 24,177 (399 B), `RevertHookAutoLendActions` 22,388 (~2.2 KB), `RevertHookAutoLeverageActions` 18,918 (~5.6 KB), `RevertHookMigrationActions` 13,484 (~11 KB), `RevertHookSwapActions` 6,559 (~18 KB, no storage allowed). Bytes added to `RevertHookActionBase` land in EVERY sidecar that uses the helper (it is inherited), so ActionBase changes are costed against PositionActions.

Storage rule (docs/hook-hierarchy.md): new persistent state only appended after `autoLeverageNeedsAttention` in `RevertHookState.sol:228`; transient (EIP-1153) slots are safe anywhere (precedent: `_HOOK_TRANSFORM_TOKEN_SLOT`, RevertHookAccess.sol:28-63).

---

## V4LE-236 — TAKE_PAIR takes a foreign PositionManager delta (High)

**Status on f6d0fb4.** Confirmed. `RevertHookSwapActions.modifyLiquiditiesWithPair` (src/hook/RevertHookSwapActions.sol:42-69) always appends `TAKE_PAIR`/`SETTLE_PAIR` with `(currency0, currency1, address(this))` and never inspects the PositionManager's current transient delta. `PositionManager.modifyLiquiditiesWithoutUnlock` is permissionless inside any unlock (gated only by `isNotLocked`), and `TAKE_PAIR` uses `_getFullCredit`, i.e. the PositionManager's whole-unlock delta. `_decreaseLiquidity` (RevertHookActionBase.sol:405-431) and `_decreaseLiquidityPartial` (434-448) then read `_sweepableBalance` (457-463), so an attacker who first does a bare `TAKE` of X through the PositionManager inside his own unlock and then swaps across a victim trigger has the hook's `TAKE_PAIR` receive `P - X`; the victim's action proceeds with a shortfall (or fails and consumes the trigger). Nothing on this commit mitigates it; the fee-first `INCREASE(0)` prelude (V4LE-72) is in the same unlock and does not change the delta arithmetic.

**Root cause.** The hook settles its PositionManager operations with "whatever delta the PositionManager currently holds" instead of "the delta this operation produced", on a shared, permissionless contract.

**Fix assessment.** The reporter's guard is sound and minimal: before building the batch, read `TransientStateLibrary.currencyDelta(poolManager, address(positionManager), c0/c1)` and return `false` (same path as the existing `try/catch` → `HookModifyLiquiditiesFailed`) when either is non-zero. Side effects: (i) an honest integrator who legitimately holds a PositionManager delta mid-unlock and crosses a trigger gets a soft action failure and a consumed trigger (overlaps 22, 3663); that is strictly better than the current loss, and the walk re-check (`TriggerAlreadySatisfied`/re-arm) is the recovery; (ii) it must cover both the removal (`TAKE_PAIR`) and the add/mint (`SETTLE_PAIR`) builders, since a foreign positive delta would make the hook's `SETTLE_PAIR` pay the attacker's debt; (iii) hook-internal nesting: every hook batch starts and ends with the PositionManager flat, so the guard never trips on the hook's own sequences (fee-first prelude is inside the same batch). The "take exact amounts" alternative needs the removal amounts beforehand (a quote), is larger, and still leaves `SWEEP`; prefer the delta guard. For the ETH side see 194 (the delta guard does not cover ETH already sitting in the PositionManager as balance, only unlock deltas). No interface or storage changes.

**Size/placement.** `RevertHookSwapActions` only (small, ~80-120 B: two `exttload` reads + compare). No change to core hook or PositionActions.

**Overlaps.** 194 (same "shared PositionManager" root cause, ETH balance instead of delta), 22 (swap inside locked PositionManager), 2808 (payout callback leaves PoolManager credit – a related delta-hygiene issue on the PoolManager side), 228 (V4Utils/standalone whole-balance subtractions; those contracts do their own unlock so the attacker needs a different entry, but the audit should check V4Utils' `TAKE_PAIR` usage with the same lens), 3663.

**Tests.** Extend `RevertHookTest` (test/hook/RevertHook.t.sol:49): an attacker `IUnlockCallback` that does `modifyLiquiditiesWithoutUnlock(TAKE)` then swaps across an AUTO_EXIT trigger; assert the action fails soft, the victim's balances are untouched, and the attacker's unlock reverts `CurrencyNotSettled`. Mirror for SETTLE_PAIR with a pre-existing positive delta on an AUTO_RANGE remint. No fork needed.

---

## V4LE-194 — foreign ETH in PositionManager makes SWEEP underflow the before-balance (Medium)

**Status on f6d0fb4.** Confirmed. `modifyLiquiditiesWithPair` appends `SWEEP(address(0), address(this))` whenever `nativeValue > 0` (RevertHookSwapActions.sol:58-61); `SWEEP` sends the PositionManager's ENTIRE native balance. `_increaseLiquidity` snapshots `balance0Before = _sweepableBalance(c0)` before the call (RevertHookActionBase.sol:333-334) and computes `used = before - after` with checked subtraction (345-348); `_mintPosition` does the same on `amount0Used` (363-364, 380-381). Anyone can park ETH in the PositionManager via payable `modifyLiquidities` with empty actions; the next native-pool action's sweep returns more than it sent, `after > before`, Panic 0x11 → `HookActionFailed`, trigger consumed (AUTO_RANGE remint and the combined AUTO_EXIT node). Nothing mitigates it; the docs' "saturating subtraction" note (audit-handoff.md:409) applies to the leverage transformer, not here.

**Root cause.** The used-amount accounting assumes the sweep returns at most what the hook sent, but `SWEEP` returns a shared, externally fundable balance.

**Fix assessment.** The reporter's fix is right and I agree saturation is NOT enough: `used = 0` would make the add look like a no-op (`_processLendWithdraw` would treat a successful re-add as failed and fall through to `_disablePosition` or a remint; `_increaseLeverage` returns false and rolls back). Correct baseline: `balance0Before = _sweepableBalance(c0) + (nativeValue > 0 ? address(positionManager).balance : 0)` (and the same in `_mintPosition`). Then foreign ETH that the sweep hands to the hook is excluded from `used`, and ends up as leftover forwarded to the position owner via `_sendLeftoverTokens` (an accepted "whole-balance" outcome, documented in audit-handoff.md:230-243). A cleaner alternative is to replace `SWEEP` with a `TAKE`-style exact refund, but the PositionManager has no "sweep exactly N" action, so the balance baseline is the practical fix. Interaction with 236: both guards are needed; neither subsumes the other.

**Size/placement.** `RevertHookActionBase` (inherited by every sidecar; ~40-60 B each, two sites). Fits PositionActions' 399 B but counts against it; see the area summary for freeing bytes.

**Overlaps.** 236 (same root cause), 228 (the four non-saturating subtractions in V4Utils/AutoLeverage/AutoRange: same arithmetic pattern, different contracts; whoever fixes 228 should use the same baseline formula rather than saturation for the same "zero used" reason), 3410 (native reward callback repricing), 250/2147 (native payouts as reentry vectors).

**Tests.** `BaseTest` with a WETH-wired PositionManager (the PoC uses it): park 1 wei via `modifyLiquidities{value:1}("")`, then (a) AUTO_RANGE remint on a native pool, (b) AUTO_LEND withdraw re-add; assert success, `used` equals the hook's own contribution, and the 1 wei goes to the owner as leftover. Place in test/hook/RevertHookNativeAutoLend.t.sol (`RevertHookNativeAutoLendTest is BaseTest`, line 68). No fork.

---

## V4LE-3 — hook AutoLend redeems all shares, ignores `maxRedeem` (Low)

**Status on f6d0fb4.** Confirmed. `autoLendForceExit` (RevertHookAutoLendActions.sol:271-298) calls `redeem(shares, this, this)` for all shares at 284; `autoLendWithdraw` (378-387) wraps `redeem(all shares)` in try/catch and emits `HookAutoLendFailed`/`HookActionFailed`. A compliant ERC4626 with `maxRedeem(hook) < shares` reverts both: the withdraw trigger is consumed (`_handleAutoLend`, RevertHookExecution.sol:111-127, after the node was popped), and the owner's recovery path `autoLendForceExit` reverts too, so the position is stuck until the vault lifts its cap. The standalone `AutoLend` already fixed this (V4LE-96: `_redeemableShares`, AutoLend.sol:425-426, partial state carry at 325-335); the hook did not get the change.

**Root cause.** Whole-share redemption against an ERC4626 whose redeem capacity is caller-visible but ignored.

**Fix assessment.** Sound; mirror the standalone contract: `sharesToRedeem = min(shares, vault.maxRedeem(hook))`, revert/soft-fail only when it is zero, pro-rate `autoLendAmount` by `sharesToRedeem/shares`, keep the residual in `PositionState.autoLendShares/autoLendAmount` and `_custodiedShares`, and keep the withdraw trigger ARMED (do not `_resetAutoLendState` until fully redeemed). Interaction: `_processLendWithdraw` (390-461) currently resets state before the re-add (423) and then either increases the existing position or remints via `_mintPosition` + `_migrateRemintedPosition` (449-450). A partial withdraw that remints produces a second remint later for the remainder (finding 45's hook-side twin): the replacement token should become the new `tokenId` for the residual lend state (migrate `PositionState.autoLend*` along with config in `_migratePositionState`, RevertHookMigrationActions.sol:260-348, which today moves config/swap protection/pending fee but not `autoLendShares`). For `autoLendForceExit`, the reporter's "transfer residual shares to owner" is the right choice (it is owner-initiated and disables automation), reducing `_custodiedShares` accordingly. Storage: none new. Interface: none.

**Size/placement.** `RevertHookAutoLendActions` (medium, ~250-400 B; it has ~2.2 KB headroom) plus a small addition to `_migratePositionState` in `RevertHookMigrationActions` (ample headroom).

**Overlaps.** 45 (standalone twin + hook migration), 2999 (same `_handleAutoLend` entry; both want a pre-redeem gate), 538 (nested `autoLendForceExit`), 581.

**Tests.** test/hook/RevertHookNativeAutoLend.t.sol with a `LimitedRedeemERC4626Vault` (as in the 45 PoC) and test/hook/RevertHook.t.sol's `ConfigurableERC4626Vault` (line 7136): partial withdraw keeps residual shares, trigger re-fires and completes; `autoLendForceExit` under a cap transfers residual shares to the owner. No fork.

---

## V4LE-45 — tagged partial AutoLend withdrawals remint twice; second tag is ignored (Low)

**Status on f6d0fb4.** Confirmed on both sides. Standalone: `AutoLend.withdraw` redeems `_redeemableShares` (AutoLend.sol:259-266), forwards `params.hookData` into the mint (305-321) after `_checkRemintClaim` (246, Automator.sol:195-206 only checks the claim names `params.tokenId`), and keeps residual state on the OLD token (325-335). Hook side: first tagged mint → `_migrateMintedPosition` (RevertHookMigrationActions.sol:227-251) → `_migratePositionState` (260-348) moves config and triggers to NFT #1 and leaves the old token at MODE_NONE. Second partial withdraw remints NFT #2 with the same tag; `_migratePositionState` reads `isNone(config.modeFlags)` on the old token (306-308) and returns silently, so NFT #2 carries no AUTO_EXIT. Also `requireOldDrained` passes because the old token is already empty.

**Root cause.** The remint-migration protocol is one-shot (config moves out of the old token) while the standalone lend state is multi-shot (residual stays on the old token), and the hook's silent return on an already-migrated source hides the mismatch.

**Fix assessment.** Two coordinated changes. (1) Hook: make the second tagged mint explicit instead of silent: when the old token has MODE_NONE and no pending fee, either revert `NothingToMigrate` (consistent with "a tagged mint that cannot be honoured reverts the mint", audit-handoff.md:417) or emit an event; reverting is safer because the user asked for protection. (2) Standalone: after a partial withdraw that minted a NEW token, the residual lend state should follow the replacement (`lendStates[newTokenId] = residual`, `delete lendStates[tokenId]`), so the later withdraw remints from `newTokenId` with a tag naming `newTokenId`, whose config the hook now holds. The one-sided planner usually returns `addToExisting` for the residual once a replacement exists in range, in which case the hook's `afterAddLiquidity` path (not a mint) runs and needs no tag. If the team prefers not to move standalone state, the alternative is to make `withdraw` refuse a tagged `hookData` on a partial redeem (`sharesToRedeem < state.shares`), forcing the operator to wait for a full redeem. Interface: AutoLend `WithdrawParams` unchanged; `LendState` keyed move only.

**Size/placement.** `RevertHookMigrationActions` (small, <60 B; ample headroom). `AutoLend` standalone: small-medium (~100-200 B; not near the limit).

**Overlaps.** 3 (hook twin), 842 (standalone AutoRange strands AutoExit – same "replacement without automation" class), 2347 (unlimited remints per tx), 1708 (tag branch returns without activating), 551.

**Tests.** Reuse test/automators/AutoLendPartialHookMigrationPoC.t.sol's setup (LimitedRedeemERC4626Vault) in test/automators/AutoLend.t.sol: two partial withdraws with tags; assert the second mint either reverts or the residual migrated and NFT #2 is protected. Hook-only unit: tagged mint naming an already-migrated token reverts (test/hook/RevertHookAuditFixes.t.sol, `RevertHookAuditFixesTest is RevertHookTest`). No fork.

---

## V4LE-295 — debt auto-exit sells the whole opposite leg (Medium)

**Status on f6d0fb4.** Confirmed. `_autoExitWithDebtRepayment` (RevertHookPositionActions.sol:113-148) reads `currentDebt` (128) and, when `lendAmount < currentDebt`, calls `_swapToLendToken` (RevertHookActionBase.sol:497-518), which sells the ENTIRE other leg exact-input (`amount1`/`amount0`), not the shortfall. Then `_repayDebtToVault` (546-562) repays `min(available, debt)` and the surplus lend token is either (a) swapped back by the consolidation swap (137-145) when swap flags point to the other token (two hook swap fees via `_settleSwapDeltas`, RevertHookSwapActions.sol:206-257, plus two price impacts), or (b) paid out in lend token when flags are clear, against the owner's configuration. Nothing mitigates; the standalone AutoExit uses an operator-sized repay route (V4LE-134) and is not affected.

**Root cause.** `_swapToLendToken` is a "convert everything" helper reused where a "convert just the shortfall" is needed.

**Fix assessment.** The reporter's exact-output swap is the right tool: `executeSwap` currently hard-codes `amountSpecified: -int256(amountIn)` (RevertHookSwapActions.sol:188); add an exact-output variant (positive `amountSpecified`), with `amountSpecified = (shortfall * 10000 / (10000 - swapFeeBps)) + 1` because the protocol swap fee is taken from the OUTPUT leg in `_settleSwapDeltas`. Keep `_resolveSwapPool`/`_validateSwapPoolPrice`/price-limit handling identical; if the exact-output fill is short (price limit hit, `HookSwapPartial`), fall back to the whole-leg path so the repayment is at least maximal. Interactions: the oracle window is unaffected (smaller swap moves price less); the per-position swap protection applies the same multiplier; fee controller `swapFeeBps(mode)` must be read for the gross-up (already available to SwapActions via immutable controller). Interface: new `executeSwapExactOut(...)` on `RevertHookSwapActions` (sidecar-to-sidecar delegatecall through `_executeSwapResolved`, RevertHookActionBase.sol:238-262) – no storage.

**Size/placement.** `RevertHookSwapActions` (medium, ~300-500 B; ample headroom). `RevertHookActionBase` gains `_swapToExactLendAmount` (~150-250 B, inherited by PositionActions and AutoLeverageActions). This alone would roughly exhaust PositionActions' 399 B; combined with 1479 it does not fit. See 1479 for the placement proposal.

**Overlaps.** 1479 (same function, sequencing), 6543 (failed remint swaps back, double fees – same "round-trip fee" symptom), 829 (`_decreaseLeverage` uses the same whole-leg helper; an exact-output helper fixes its residual sizing too), 6031.

**Tests.** Extend test/hook/RevertHookDebtExit.t.sol (`RevertHookDebtExitTest is RevertHookTest`, real V4Vault): debt-bearing exit where lend leg is short by 10%; assert exactly one swap, the swap fee is charged once, and the owner receives the untouched remainder of the other leg (swap flags clear) or one consolidation (flags set). No fork.

---

## V4LE-1479 — AUTO_EXIT repays only before the consolidation swap (Medium)

**Status on f6d0fb4.** Confirmed. `_autoExitWithDebtRepayment` repays once at RevertHookPositionActions.sol:135, then runs the consolidation swap (137-145) whose output can be the lend token, then `_finishAutoExit` (97-109) forwards every balance to the owner. With per-position swap protection the first swap partial-fills (`HookSwapPartial`, RevertHookSwapActions.sol:195-197), debt `D' > 0` remains, consolidation produces lend token that goes to the owner, the vault's post-transform `_requireLoanIsHealthy` reverts, the transform is rolled back, and the trigger is consumed (`_handleAutoExit` consumes at RevertHookExecution.sol:96-99). The judge kept Medium. The standalone AutoExit got the "repay again after the swap" step in V4LE-134 (docs/audit-scan2-findings.md:25) but the hook, the model for that fix, did not.

**Root cause.** Repayment is sequenced before the last swap that can produce lend token; debt is not re-settled after consolidation.

**Fix assessment.** Recommended sequence for `_autoExitWithDebtRepayment` (answers area question (c)):
1. `_decreaseLiquidity` (already done by `autoExit`).
2. If `lendAmount < currentDebt`: exact-output swap for the shortfall (295); on partial fill fall back to whole-leg.
3. `_repayDebtToVault` (first repay).
4. Consolidation swap per `autoExitSwapOn{Lower,Upper}Trigger` — but if its OUTPUT is the lend token, run it BEFORE step 3 (one repay suffices); if its INPUT is the lend token, cap `amountIn` at `lendBalance - remainingDebt` so the swap never sells what is owed.
5. Re-read `vault.loanInfo` and `_repayDebtToVault` again if `debt > 0` and lend balance > 0 (the standalone mirror).
6. `_finishAutoExit`.
This ordering removes the deterministic failure and also fixes the mirror case (lend-token input consolidation selling debt coverage). Interactions: all inside one vault transform, so the vault reentrancy guard is not re-entered; `_repayDebtToVault` already handles the WETH wrap (V4LE-49). Interface/storage: none.

**Size/placement.** `RevertHookPositionActions` (medium, ~200-350 B for reorder + second repay + cap). With 295 (~150-250 B in ActionBase) this exceeds 399 B. Proposal: move the debt-exit branch (`_autoExitWithDebtRepayment`, `_shouldSwapOnAutoExit`, new exact-output helper) into `RevertHookAutoLeverageActions` (5.6 KB headroom; it already owns the only other vault-debt flows and `_repayDebtToVault`'s heaviest users) and have `autoExit` delegate to it via the existing sidecar-to-sidecar delegatecall pattern; or, bigger but cleaner, create `RevertHookVaultExitActions` (core hook cost: one immutable + one dispatch site, ~60-90 B of the 516 B). Alternative that avoids any core change: free PositionActions bytes by moving `executeAutoCollect` + `_payCollectRewards` (~1.5-2 KB) into `RevertHookAutoLendActions` (2.2 KB headroom) and repointing `_executeAutoCollect` (RevertHookExecution.sol:244-248) — core size unchanged, since `_tryDelegatecall` already exists.

**Overlaps.** 295, 829, 62 (AutoExit WETH alias), 14 (vault transform mutex), 6543.

**Tests.** test/hook/RevertHookDebtExit.t.sol: set swap protection so the first swap partial-fills; assert exit succeeds, debt is zero, and the owner receives the remainder; add the "consolidation input is lend token" case asserting debt coverage is never sold. No fork (the PoC used a test oracle; a fork variant is optional).

---

## V4LE-829 — deleverage leaves residual debt below `minLoanSize` (Low, dup #49)

**Status on f6d0fb4.** Confirmed. `_decreaseLeverage` (RevertHookAutoLeverageActions.sol:154-233) sizes `repayAmount` to target, sells the removed leg with `_swapToLendToken` (203-204) and calls `_repayDebtToVault` (207) with `min(available, debt)`. `V4Vault._repay` reverts `MinLoanSize()` when `remainingDebt < minLoanSize && preRepayDebt >= minLoanSize` (V4Vault.sol:1301-1305). Inside the hook's transform this surfaces as `TransformFailed` → `HookActionFailed` and `autoLeverageNeedsAttention` (41-64), trigger consumed. Partially mitigated only in that the owner can retry via `setPositionConfig` (V4LE-71 marker).

**Root cause.** The repay amount is sized from the ratio target without consulting the vault's minimum-loan rule.

**Fix assessment.** Sound and cheap: in `_repayDebtToVault` (RevertHookActionBase.sol:546-562), after computing `repaidAmount`, if `0 < debt - repaidAmount < vault.minLoanSize()` then either (a) repay the full debt when `available >= debt`, else (b) clamp `repaidAmount = debt - minLoanSize` (leave exactly the minimum). (b) is always possible and keeps the action successful; the leftover lend token then goes to the owner via `_sendLeftoverTokens` (210). With the 295 exact-output helper, `_decreaseLeverage` can instead size the swap to `min(repayAmount, debt - minLoanSize)` or to full debt, avoiding the leftover. `IVault` must expose `minLoanSize()` (it is a public state var on V4Vault, so just add it to the interface). Interaction with 6031 (deleverage band ignores swap cost): the clamp changes the landed ratio slightly; `improvesTowardTarget` (68-78) still passes. Interface: `IVault.minLoanSize()` added. Storage: none.

**Size/placement.** `RevertHookActionBase._repayDebtToVault` (small, ~60-90 B, inherited by PositionActions and AutoLeverageActions) — or, to spare PositionActions, do it only in `RevertHookAutoLeverageActions._decreaseLeverage` (small, ample headroom) and let the exit path rely on full repayment (an exit repays whole debt anyway, so the exit never hits the rule unless proceeds are short, in which case the position is underwater and `MinLoanSize` is not the binding failure).

**Overlaps.** 295/1479 (sizing helper), 6031, 1454, 2949.

**Tests.** test/hook/RevertHookDeleverageCarriedFees.t.sol base (`is RevertHookTest`, real vault with `minLoanSize`): target ratio whose repay would leave residual < min; assert success and residual == min (or 0). No fork.

---

## V4LE-2999 — AUTO_LEND withdraw during V4Utils custody strands the replacement NFT (Medium)

**Status on f6d0fb4.** Confirmed. `_handleAutoLend` (RevertHookExecution.sol:111-127) skips only `_vaults[owner]`; `autoLendWithdraw` → `_processLendWithdraw` (RevertHookAutoLendActions.sol:390-461) redeems, then on a remint calls `_mintPosition(..., owner)` where owner is the raw `ownerOf` (441-447). While `V4Utils.execute` holds the NFT (V4Utils.sol:43 custody mutex, 565-594 `onERC721Received`), `ownerOf` is V4Utils, so the replacement NFT is minted to V4Utils, which has no path to release it; the lend shares are gone and the original owner's position config was reset (`_resetAutoLendState` at 423, `_migrateRemintedPosition`). Judge kept Medium (not a dup of 3). Nothing mitigates; `_requireAuthorization` is not on this path (it is vault-caller/owner-only for the exit/range entries).

**Root cause.** The withdraw path trusts `ownerOf` as the beneficiary without checking the hook is allowed to act on the token at that moment, so a transient custodian receives the output.

**Fix assessment.** The reporter's gate is right: before redeeming, require that the position is in a state the hook may transform — concretely, `ownerOf(tokenId)` is an EOA/contract that is the recorded config owner, i.e. not a transformer in custody. Simplest robust test: `positionManager.getApproved(tokenId) == hook || isApprovedForAll(owner, hook)` is NOT how the hook normally operates (the hook acts because the position's pool hook is itself; PositionManager has no permission check for hooks). Pragmatic rule: refuse when the raw owner is a contract that is not the owner recorded at config time — store nothing new; instead resolve `_getOwner(tokenId, true)` and compare with the owner at `setPositionConfig` time... that needs storage. Cheaper: V4Utils already sets a transient custody mutex; the hook cannot read it. Recommended: in `_handleAutoLend`, skip (soft fail, shares stay custodied, trigger re-armable because `autoLendShares` stays non-zero and nodes are rebuilt on the next `_addPositionTriggers`) when `ownerOf(tokenId)` is a vault-registered transformer or when `ownerOf` has code and is not `_vaults`-registered AND differs from the recorded lend-deposit owner. The least invasive version that needs no storage: during a V4Utils custody the token's liquidity is about to be drained/burned; defer the withdraw whenever `positionManager.getPositionLiquidity(tokenId) == 0` is NOT yet true but the raw owner `!= _getOwner(tokenId, true)` resolution path… Since all these heuristics are fragile, the protocol decision should be: record `lendOwner` in `PositionState` on `autoLendDeposit` (append a new mapping `mapping(uint256 => address) internal _autoLendOwner` at the END of `RevertHookState`, not in the struct) and in `_processLendWithdraw` mint/re-add for `lendOwner` and skip if `ownerOf != lendOwner` (or `_vaults[ownerOf]`). This also closes "owner transferred the NFT while lent" (the shares follow the recorded depositor, a policy the team must confirm; alternative: follow the current owner but refuse contracts without `onERC721Received`-safe custody semantics).

**Size/placement.** `RevertHookAutoLendActions` (small-medium, ~100-150 B) + `RevertHookExecution` gate (small, ~40 B in core hook, within 516 B) + one appended storage mapping.

**Overlaps.** 3, 45, 842 (standalone AutoRange strands AutoExit), 551 (remint loses per-token approval), 2347.

**Tests.** test/hook/RevertHook.t.sol (`RevertHookTest`): V4Utils `execute` on a lent position whose withdraw trigger is crossed inside the same transaction; assert the hook skips, shares remain custodied, and a later withdraw completes to the original owner. No fork.

---

## V4LE-259 — standalone AutoCollect swap crosses a stop-loss without a walk (dup #21)

**Status on f6d0fb4.** Confirmed. `autoCollect` (RevertHookPositionActions.sol:245-261) runs outside the `_afterSwap` walk (own `poolManager.unlock(AUTO_COLLECT)` or `IVault.transform`). Its HARVEST swap (296-301) and the AUTO_COLLECT rebalance swap (291-295 via `_calculateAndSwap`) are hook-originated: v4's `Hooks` library suppresses `beforeSwap`/`afterSwap` when `msg.sender == hook`, and even if it did not, `_afterSwap` returns at RevertHookCallbacks.sol:101-103 for `caller == address(this)`. So the pool can be pushed across another position's armed exit tick and no action runs; the cursor lags until the next external swap. Within the walk this is intended (the walk continues after each action and re-checks), but there is no walk here.

**Root cause.** The "hook-originated swap needs no walk because the surrounding walk will continue" invariant does not hold for the standalone `autoCollect` entry.

**Fix assessment (area question (a)).** Two candidates:
(1) Run the bounded walk after the standalone AutoCollect. For the non-vault path this fits the existing bookkeeping: `unlockCallback(AUTO_COLLECT)` (RevertHookExecution.sol:216-242) is inside an unlock, so after `_executeAutoCollect` it can call the same walk body as `_afterSwap` (refactor RevertHookCallbacks.sol:105-236 into `_walkTriggers(PoolKey)`); the walk reads cursor vs live tick, infers direction, honours the oracle window and the per-swap cap, and writes the cursor — exactly as it does for an external swap. The problem is the VAULT path: `autoCollect` for a vault-owned position runs inside `IVault.transform`, and a walk there would dispatch other vault positions' actions through `_transformViaVault` → vault reentrancy guard → deterministic `HookActionFailed` with consumed triggers (finding 14's mutex problem, and 2147's nesting). You would have to run the walk AFTER `transform` returns, in a fresh `poolManager.unlock(WALK)` — a new `UnlockAction`, more core bytes, and a nested-walk reentrancy surface (2147).
(2) Constrain the AutoCollect swap so it cannot cross the nearest armed trigger: compute, in the swap direction, the first armed tick strictly past the cursor (`TickLinkedList.searchFirstAfter`, src/hook/lib/TickLinkedList.sol:38, on the matching list) and pass `TickMath.getSqrtPriceAtTick(thatTick ± 1)` as an additional price limit to `executeSwap` (min/max with the per-position protection limit). The swap partial-fills (`HookSwapPartial`), the leftover goes to the owner, the cursor never lags past an armed node, and it composes with the vault path and with the oracle check. This is simpler and I recommend it. It also bounds 1376's manipulation surface. Caveat: the limit must be computed from the live tick, not the cursor, when the cursor is stale (`_requireTriggerCursorFresh` semantics) — if the pool is outside the window / cursor stale, refuse autoCollect entirely (ties into 1376).
Interface: `RevertHookSwapActions.executeSwap` gains an optional `sqrtPriceLimitOverride` parameter (sidecar, no storage).

**Size/placement.** Option (2): `RevertHookPositionActions` (~120-200 B — too much for 399 B together with 740/787/1376/2201; see area summary on moving `executeAutoCollect` out) + `RevertHookSwapActions` (small). Option (1): core hook (`RevertHookCallbacks`/`Execution`, ~100-200 B of the 516 B) and risky with 14/2147.

**Overlaps.** 740, 787, 1376, 2201, 3410 (all AutoCollect entry), 14, 2147, 22, 783, 2151, 4099.

**Tests.** `RevertHookTest`: position A HARVEST_TOKEN_1 with large fees, position B AUTO_EXIT one bucket below; `autoCollect(A)`; assert price stops at B's tick (partial swap) and B exits on the next external swap at the expected tick, cursor consistent. No fork.

---

## V4LE-740 — AutoCollect rearms a deactivated position (dup #21)

**Status on f6d0fb4.** Confirmed. `executeAutoCollect` gate (RevertHookPositionActions.sol:279-282) checks `collectMode != NONE && !isNone(modeFlags)` and never `_isActivated` (RevertHookTriggers.sol:310-312). After a full removal, `_afterRemoveLiquidity` deactivates and removes triggers (RevertHookCallbacks.sol:328-334). A later `autoCollect` with AUTO_COLLECT mode compounds via `_increaseLiquidity`; `_afterAddLiquidity` delegates to `migrationActions.afterAddLiquidity` (292-299), whose activation branch exempts hook-origin adds from the V4LE-70 cursor-fresh/already-satisfied checks because `IMsgSender(positionManager).msgSender() == address(this)` (RevertHookMigrationActions.sol:180-202), then `_addPositionTriggers` + `_activatePosition` (203-204). A crossed exit is thus re-armed behind the cursor and lies dormant until a full recross. Note the fee-first `INCREASE(0)` prelude on every removal also goes through this callback (zero liquidity, so the value gate deactivates again — fine).

**Root cause.** "Hook-origin add" is used as a proxy for "in-walk restore add", but the standalone `autoCollect` is also hook-origin.

**Fix assessment.** Both halves of the reporter's fix: (1) gate `executeAutoCollect` with `|| !_isActivated(tokenId)` (and `_isActivated` requires `lastActivated > 0`, which with 238's fix stays the activation marker); (2) narrow the exemption at MigrationActions.sol:180 to an explicit transient "in-walk" context instead of `msgSender()`. Define `_HOOK_WALK_SLOT` (tstore) set by `_afterSwap` for the duration of the walk and by `_executeImmediateActionUnlocked`/`_executeImmediateAutoLeverageUnlocked`; `afterAddLiquidity` exempts only when it is set. Then the standalone autoCollect's compounding add is treated like an external add: `_requireTriggerCursorFresh` + `TriggerAlreadySatisfied` — which for an inactive position with a satisfied trigger reverts the add → `HookActionFailed` for autoCollect (acceptable: the position needs owner attention). This transient flag is the foundational fix for 740, 1708 and the detection half of 259/783. Storage: transient only.

**Size/placement.** `RevertHookPositionActions` gate (small, ~30 B); `RevertHookMigrationActions` (small); `RevertHookCallbacks`/`Immediate` tstore/tclear (small, ~40-60 B in core, within 516 B); the flag's constant lives in `RevertHookAccess` next to `_HOOK_TRANSFORM_TOKEN_SLOT`.

**Overlaps.** 259, 787, 1376, 2201, 1708, 3663 (failed action leaves position activated — the inverse bookkeeping gap), 1424 (restore strips triggers), 307.

**Tests.** `RevertHookTest`: fully remove liquidity on an AUTO_EXIT+AUTO_COLLECT position, push price past the exit, call `autoCollect` → assert no-op/soft fail and no trigger nodes inserted; then owner re-adds liquidity → `TriggerAlreadySatisfied`. No fork.

---

## V4LE-787 — AUTO_COLLECT mode flag does not gate `autoCollect` (Low)

**Status on f6d0fb4.** Confirmed. The gate at RevertHookPositionActions.sol:279-282 uses `PositionModeFlags.isNone(config.modeFlags)`, not `hasAutoCollect`; `_validateModeFlags` (RevertHookAutoLendActions.sol:84-94) does not require `hasAutoCollect(modeFlags) == (autoCollectMode != NONE)`. So a config with only AUTO_EXIT set but `autoCollectMode = AUTO_COLLECT` is serviced by permissionless callers (and pays the 1% reward), and a config with the AUTO_COLLECT flag but mode NONE is a no-op.

**Root cause.** Two representations of "auto-collect enabled" that are never reconciled.

**Fix assessment.** Sound: validate the equivalence in `_validateModeFlags` and gate `executeAutoCollect` on `hasAutoCollect(modeFlags) && autoCollectMode != NONE && _isActivated(tokenId)` (shared gate with 740/1376/2201). Existing configs that violate the equivalence become un-serviceable until re-set; acceptable. Interface: none.

**Size/placement.** `RevertHookAutoLendActions` (validation, small) and `RevertHookPositionActions` (gate, small ~20 B).

**Overlaps.** 740, 1376, 2201 (one consolidated gate), 63.

**Tests.** test/hook/HookFeeController.t.sol-style unit in `RevertHookTest`: `setPositionConfig` with mismatched flag/mode reverts `InvalidConfig`; `autoCollect` on AUTO_EXIT-only position is a no-op. No fork.

---

## V4LE-1376 — zero-swap AutoCollect skips the oracle check (Medium, dup #21)

**Status on f6d0fb4.** Confirmed. In AUTO_COLLECT mode `_calculateAndSwap` (RevertHookActionBase.sol:172-192) builds a plan from the UNCHECKED spot (`_buildSwapPlan` 194-214) and only calls `_executeSwap` when `swapPlan.amountIn > 0`; `_validateSwapPoolPrice` runs inside `_executeSwapResolved` (251). With a manipulated spot that happens to make the plan zero-swap (or fees already in ratio for the manipulated range position), the compounding `_increaseLiquidity` adds at the manipulated price with no oracle check. HARVEST modes always swap, so they are checked. The handoff's claim "the permissionless autoCollect path ... is price-checked immediately before its swap" (audit-handoff.md:418) is only true when a swap happens.

**Root cause.** The oracle check is attached to the swap, not to the entry point.

**Fix assessment.** Sound: call `_validateSwapPoolPrice(poolKey)` (268-281) unconditionally at the top of `executeAutoCollect` for every mode, before the fee collection, and keep the route-pool check inside `_executeSwapResolved`. Better: use the same exact window as the walk (`_requireInsideOracleWindow`, RevertHookImmediate.sol:68-73, `oracleTick ± _maxTicksFromOracle`) rather than `_validateSwapPoolPrice`'s separate tolerance, so autoCollect is bounded like every other dispatch and the cursor-stale rule applies (259). Revert vs soft-fail: revert (`OutsideOracleWindow`) — nothing was consumed, and the caller is permissionless. Interface: none.

**Size/placement.** `RevertHookPositionActions` (small, ~40-60 B; `_validateSwapPoolPrice` is already linked). If using `_requireInsideOracleWindow`, it is in the core (`RevertHookImmediate`) and not visible to the sidecar; replicate via `_tryOracleTickBounds`-style code in ActionBase (~150 B) or expose through a view the sidecar `staticcall`s (the sidecar already reads `v4Oracle`), so prefer `_validateSwapPoolPrice` with the hook's `_maxTicksFromOracle` converted to a price ratio.

**Overlaps.** 259, 740, 787, 2201, 3410, 3896 (route pool out of window), 2224 (donation inflates action swap).

**Tests.** `RevertHookTest`: manipulate spot beyond the window with a plan that yields zero swap; `autoCollect` reverts; in-window case compounds. No fork.

---

## V4LE-2201 — `setPositionConfig` accepts positions in pools of other hooks (dup #787)

**Status on f6d0fb4.** Confirmed. `setPositionConfig` (RevertHookConfig.sol:68-81) and `_setPositionConfig` (95-117) validate ownership, value and mode; `validatePositionConfig`/`_validateModeFlags` (RevertHookAutoLendActions.sol:58-94) never check `poolKey.hooks == address(this)`. A hookless/foreign-hook position can be configured with AUTO_COLLECT and serviced by `autoCollect` (the modifyLiquidities on a foreign pool goes through fine), with no protocol LP fee because `_takeProtocolFees` only runs in THIS hook's callbacks (RevertHookCallbacks.sol:281, 320). Triggers would also be inserted into the foreign pool id's lists, where no swap ever walks them (dormant), and `_requireTriggerCursorFresh` would read the foreign pool's slot0 — harmless but wrong.

**Root cause.** Config validation never pins the position to a pool this hook serves.

**Fix assessment.** Sound: in `validatePositionConfig` (sidecar) `if (!isNone(modeFlags) && address(poolKey.hooks) != address(this)) revert InvalidConfig();` — in a delegatecall `address(this)` is the hook, correct. Also apply in `migrateVaultPosition`'s replacement check (already requires same pool, RevertHookMigrationActions.sol:276-278, 311-313) — covered. No need to also gate `executeAutoCollect` once config cannot be set; but a defensive `poolKey.hooks == this` there costs ~20 B and protects legacy configs. Interface: none.

**Size/placement.** `RevertHookAutoLendActions` (small, ~40 B).

**Overlaps.** 787, 740, 1376, 259.

**Tests.** `RevertHookTest`: mint on a hookless pool, `setPositionConfig` with AUTO_COLLECT → `InvalidConfig`. No fork.

---

## V4LE-1708 — tagged remint add skips activation (dup #238)

**Status on f6d0fb4.** Confirmed. `afterAddLiquidity` (RevertHookMigrationActions.sol:154-207) takes the tag branch at 160-164: `_migrateMintedPosition(...); return;`. `_migrateMintedPosition` (227-251) returns silently when the old token is vault-owned (229-232), and `_migratePositionState` returns at 306-308 on MODE_NONE. In all these "not migrated" cases the function has already returned before the activation branch (169-206): no value gate, no `_activatePosition`, no triggers. Consequences: (a) any add that names a vault-held token as "old" bypasses activation and the min-value gate for its own position; (b) the position then earns LP fees with `lastActivated == 0`, so `_accrueProtocolFee` sees `accumulatedActiveTime == 0` and charges nothing (238's mechanism); (c) `autoCollect` still serves it (740's missing `_isActivated` gate).

**Root cause.** The tag branch is an early return rather than a "try migrate, then fall through to normal activation".

**Fix assessment.** Sound: `_migrateMintedPosition` returns `bool migrated`; when false, continue into the activation branch exactly as an untagged add (value gate, cursor-fresh, already-satisfied check, activate). When true, the migrated path already arms (341-346) and activates through `_copyPositionConfig` (`lastActivated` set if 0, RevertHookActionBase.sol:135-147). Combined with 45's "revert on a tag that cannot be honoured", the vault-owned-old-token case should REVERT rather than fall through (the handoff already promises that at audit-handoff.md:417); the fall-through is for the benign "old token has nothing to migrate" case only if the team wants to keep accepting it. With 238's fix, activation also starts the fee clock on the correct fee-growth checkpoint. Interface/storage: none.

**Size/placement.** `RevertHookMigrationActions` (small, ~60-100 B; ample headroom).

**Overlaps.** 238, 352, 740, 45, 2347.

**Tests.** `RevertHookAuditFixesTest`: tagged add naming a vault-held token → reverts (or activates and is fee-charged after N days); tagged add naming a MODE_NONE token → treated as plain add. No fork.

---

## V4LE-238 — protocol fee diluted by waiting after deactivation (Medium)

**Status on f6d0fb4.** Confirmed. `_deactivatePosition` (RevertHookTriggers.sol:301-307) only folds elapsed time into `accumulatedActiveTime`; nothing crystallizes the fee owed on the fees that grew while active. `_accrueProtocolFee` (RevertHookAutoLendActions.sol:212-246) computes `fee = fees * accumulatedActiveTime * lpFeeBps / (10000 * feeTime)` with `feeTime = now - lastCollect`, so an owner who deactivates (`setPositionConfig` MODE_NONE → `_syncActivation` → `_deactivatePosition`, RevertHookConfig.sol:119-134) and waits 30 inactive days pays 1/31 of the fee on fees entirely earned while active; `autoCollect` is a no-op on MODE_NONE so nobody can force a settle in between. `quoteProtocolFees` (HookFeeController.sol:65-81) mirrors the same formula. Nothing mitigates.

**Root cause.** The active-time weighting applies to fee GROWTH that is measured only at settlement, so time and growth are not sampled at the same boundaries.

**Fix assessment (area question (b)).** Resetting `lastCollect` on activation alone is insufficient (the reporter is right): it fixes the inactive-after case only if the fee is also measured at that instant. Coherent change: checkpoint fee growth at every activation boundary.
- On `_deactivatePosition` (and on any transition where the clock stops): compute the fee due on the fees accrued so far using the current (active-weighted) formula and record it as a carried obligation in `_pendingProtocolFees[tokenId]` (`PendingProtocolFee`, already exists and is already settled by every later liquidity operation via `takeProtocolFees` 157-209 and `ProtocolFeesUnsettled`). This needs the uncollected fee amounts at deactivation: `_afterRemoveLiquidity` has them (its callback carries `feesAccrued`), `setPositionConfig` MODE_NONE does not — so either deactivation from config reads the position's uncollected fees via the oracle's/PositionManager's fee math (expensive) or, simpler, `setPositionConfig` MODE_NONE performs a fee-only `INCREASE(0)` collection first (the hook already has `_decreaseLiquidity(..., feesOnly=true)` machinery; it settles the protocol cut immediately). Recommended: settle on deactivation via the fee-only collect, no carried amount needed.
- On `_activatePosition`: set `lastCollect = now` and `accumulatedActiveTime = 0` (fresh interval) — valid only because the previous interval was settled at deactivation.
- Keep `accumulatedActiveTime` for in-interval activity (a position can be deactivated by the min-value rule and re-activated within one interval); with settlement at every deactivation, `accumulatedActiveTime` becomes always equal to `now - lastActivated` and the field can be retired later (keep for layout).
Then (ii) zero-duration windows (352): a settle in the same second as the previous one must not release fees untaxed. With growth checkpointed, the rule becomes: if `feeTime == 0`, charge `lpFeeBps` on the whole amount when the position is active (`lastActivated > 0`), i.e. treat "same-timestamp while active" as fully active; if inactive and `feeTime == 0`, the fees must have been collected at the deactivation checkpoint, so remaining fees are post-deactivation and untaxed is correct. (iii) 1708: the tagged add that does not migrate falls through to `_activatePosition` so the clock starts.
`HookFeeController.quoteProtocolFees` must mirror: `elapsed == 0 && active → full rate`, and read `lastActivated` to know active state (it already receives the state fields; add `lastActivated` to the view inputs if not passed). Storage additions: none required with the settle-on-deactivation design (uses existing `PendingProtocolFee` only as fallback); if the team prefers carry-forward instead of a collect at `setPositionConfig`, no new slots either (`PendingProtocolFee` exists).

**Size/placement.** `RevertHookAutoLendActions` (`_accrueProtocolFee`, medium ~150-250 B; 2.2 KB headroom), `RevertHookTriggers` activation helpers (small, but inherited by the core hook: ~40-60 B of the 516 B), `RevertHookConfig._syncActivation` fee-only collect call (core, ~60-100 B) — the core total (~100-160 B) fits but should be budgeted with 740/783. `HookFeeController` (standalone, ample).

**Overlaps.** 352, 1708, 3663 (failed action leaves position activated — same clock), 581 (AutoLend owner zeroes yield fee), 3769 (fee gross-up rounding), 94.

**Tests.** test/hook/HookFeeController.t.sol and `RevertHookTest`: active 1 day, deactivate, wait 30 days, collect → fee equals the full active-period cut; `quoteProtocolFees` matches the taken amount to the wei; min-value deactivation + re-activation inside one interval. No fork.

---

## V4LE-352 — zero-duration fee window releases fees untaxed (dup #238)

**Status on f6d0fb4.** Confirmed. `_accrueProtocolFee` sets `state.lastCollect = currentTime` and zeroes `accumulatedActiveTime` BEFORE the early return `if (feeTime == 0 || accumulatedActiveTime == 0) return (0, 0)` (RevertHookAutoLendActions.sol:227-229 per the finding; the writes precede it). A second settlement in the same timestamp (e.g. the same-pool consolidation inside `autoCollect`, or any two liquidity ops in one block) therefore charges nothing on the fees collected by the second op. `quoteProtocolFees` mirrors (`elapsed != 0 && active != 0`, HookFeeController.sol:76). Reordering the writes does not help, as the reporter notes: the second window is genuinely zero-length under the current formula.

**Root cause.** Fee rate is derived from a time ratio whose denominator can be zero; the degenerate case is resolved as "free".

**Fix assessment.** With 238's checkpointing, resolve `feeTime == 0` as: active → full `lpFeeBps`; inactive → 0 (fees must be post-checkpoint). Without 238 the alternative "carry the obligation forward by not advancing `lastCollect` when feeTime == 0" would make the fees of the second op count in the next interval's ratio — only approximately right. Rejecting (revert) is not acceptable: the second op may be the vault's liquidation or a withdrawal. Mirror in `quoteProtocolFees` identically. Interface: `quoteProtocolFees` needs `lastActivated` if it does not already receive it (check signature when implementing). Storage: none.

**Size/placement.** `RevertHookAutoLendActions` (small, ~30-50 B) + `HookFeeController` (small).

**Overlaps.** 238, 1708, 3769.

**Tests.** `RevertHookTest`: two fee-paying ops in one block (autoCollect same-pool consolidation); assert the second is taxed at the full rate while active and `quoteProtocolFees` agrees. No fork.

---

## V4LE-783 — hook-owned same-pool swap skips the auction/lease checkpoint (dup #86)

**Status on f6d0fb4.** Confirmed. `_beforeSwap` (RevertHookCallbacks.sol:54-71) calls `hookAuctionController.beforeSwap` only on `DYNAMIC_FEE_FLAG` pools (67-69), and v4's `Hooks` library does not invoke `beforeSwap` at all when `msg.sender == hook`, which is the case for every hook-managed swap (delegatecall into SwapActions, `poolManager.swap` from the hook). `_beforeAddLiquidity`/`_beforeRemoveLiquidity` (240-269) call `_notifyAuctionLiquidityChange` (86-93) → `beforeLiquidityChange` (HookAuctionController.sol:247-266; lease 256-274), which drips the vested amount to in-range liquidity at the CURRENT tick. So an AUTO_LEVERAGE or AUTO_COLLECT whose same-pool swap moves the tick and then adds liquidity has the drip (vested over the elapsed time at the pre-swap state) donated at the post-swap tick: value that belonged to the LPs in range before the swap goes to those in range after it; an immediate AUTO_LEVERAGE at config time (RevertHookImmediate.sol:35-66) is the attacker-steerable instance. Both controllers memoize per `(pool, timestamp)` via tstore (217-240, 255-264) so a redundant call is cheap.

**Root cause.** The controller's checkpoint is wired to v4's `beforeSwap`, which the hook's own swaps bypass.

**Fix assessment.** Sound and cheap: checkpoint before the hook's own same-pool swap. Place it in `RevertHookSwapActions.executeSwap` (the single choke point for all hook swaps, RevertHookSwapActions.sol:123-204): `if (hookAuctionController != address(0) && swapPool.fee has DYNAMIC_FEE_FLAG) hookAuctionController.beforeLiquidityChange(swapPool);` before `poolManager.swap`. Using `beforeLiquidityChange` (not `beforeSwap`) is right: it syncs + drips without computing a fee override, and the memo makes the later `_beforeAddLiquidity` call a no-op. SwapActions has no storage but can hold an immutable controller address (constructor arg; it already takes `IHookRouteController`-style immutables in ActionBase, check SwapActions' constructor). For external routes hooked by RevertHook: `executeSwap` already resolves `swapPool`; dynamic-fee routes are rejected by the route controller (audit-handoff.md:298-300), so only the same-pool case can be dynamic — still, keying on the pool's fee flag rather than `isSamePool` covers both. Interaction: the drip `sync`/`settle`s inside the hook's unlock (AUDIT-ACCEPTED-CONTROLLER-DRIP-SYNC); the hook's own settlement in `_settleSwapDeltas` uses `sync` immediately before `settle` per currency, so an interposed drip does not break it, but add a test. `onlyHook` on the controller: in a delegatecall `msg.sender` seen by the controller is the hook — passes.

**Size/placement.** `RevertHookSwapActions` (small, ~80-120 B + one immutable; ample headroom). No core change.

**Overlaps.** 1121 (liquidation before auction drip — same checkpoint gap on the vault's removal path), 2224 (donation inflates action swap), 94, 10, 1942.

**Tests.** Extend test/hook/HookAuctionController.t.sol (`HookAuctionControllerTest is BaseTest`, line 149) and the lease twin: vested drip pending, hook AUTO_LEVERAGE moves the tick out of LP-A's range into LP-B's and adds; assert the drip went to LP-A. No fork.

---

## Area summary

**Common root causes.**
1. Whole-balance / whole-delta accounting against the shared, permissionless PositionManager (236, 194; same lens as 228 elsewhere).
2. The permissionless `autoCollect` entry runs OUTSIDE the walk with a gate that checks neither activation, nor the flag/mode equivalence, nor the hook identity of the pool, nor the oracle window unless a swap happens (259, 740, 787, 1376, 2201; 3410 is adjacent).
3. "Hook-origin" is detected by three different proxies (`msgSender()==hook` in MigrationActions:180, `caller==this` in Callbacks:101, and v4's own `msg.sender==hook` suppression) and each is read as "we are inside a walk that will continue and re-check", which is false for standalone autoCollect, config-time immediate actions and tagged adds (740, 259, 783, 1708).
4. The fee clock measures time at activation boundaries but fee growth only at settlement (238, 352, 1708).
5. The hook's debt-bearing exit does not mirror the standalone AutoExit's repay sequencing and uses a whole-leg conversion helper (295, 1479, 829).
6. The auto-lend withdraw path trusts `ownerOf` and redeems all-or-nothing (2999, 3, 45).

**Recommended order (foundational first).**
1. **Transient "in-walk" context flag** (`_HOOK_WALK_SLOT` in RevertHookAccess; set in `_afterSwap` walk and immediate dispatch). Unlocks 740 (exemption narrowing), 1708 (fall-through activation), and gives 259/783 a clean definition. Core cost ~40-60 B.
2. **PositionManager hygiene in SwapActions**: 236 delta guard and 783 controller checkpoint, both in `RevertHookSwapActions` (no core/PositionActions bytes). 194 baseline fix in ActionBase (~50 B per sidecar).
3. **Consolidated autoCollect hardening** (one gate at the top of `executeAutoCollect`): `hasAutoCollect && mode != NONE && _isActivated && poolKey.hooks == this`, then the oracle window check unconditionally (1376), then the swap price-limited at the nearest armed trigger (259); validation-side: flag/mode equivalence and `hooks == this` in `validatePositionConfig` (787, 2201). Decision: constrain the swap (recommended) rather than run a walk after a standalone autoCollect — the walk option collides with the vault transform mutex (14) and nested-walk reentrancy (2147), and would need a new `UnlockAction` in a core hook with 516 B.
4. **Fee clock** (238/352/1708): settle-on-deactivation + fresh interval on activation + zero-window-while-active = full rate; mirror in `quoteProtocolFees`.
5. **Debt-bearing exits** (295/1479/829): exact-output shortfall swap in SwapActions; reorder repay around the consolidation swap; `minLoanSize` clamp in `_repayDebtToVault`.
6. **Auto-lend withdraw** (2999/3/45): recorded lend owner (one appended mapping) + skip when custody differs; `maxRedeem`-bounded partial redeem with residual state that follows a remint; standalone residual follows the replacement and the hook reverts a tag it cannot honour.

**Size plan.** PositionActions (399 B) cannot absorb 259+740+787+1376+2201 gates (~250-350 B) AND the exit reorder (~200-350 B) AND the ActionBase additions (194, 295 helper, 829). Recommended relocation: move `executeAutoCollect` + `_payCollectRewards` out of `RevertHookPositionActions` into `RevertHookAutoLendActions` (2.2 KB headroom; it already hosts the fee logic and config validation) and repoint `_executeAutoCollect` in `RevertHookExecution` to `_tryDelegatecall(address(autoLendActions), …)` — core size neutral. That frees ~1.5-2 KB in PositionActions for the exit reorder. Alternatively move `_autoExitWithDebtRepayment` into `RevertHookAutoLeverageActions` (5.6 KB headroom). Core hook budget (516 B): walk flag (~50 B) + 2999 gate (~40 B) + fee-clock activation hooks (~100-160 B) ≈ 200-250 B — fits, but nothing else should land in the core.

**Answers to the specific questions.**
(a) See order item 3: refuse/limit, not walk. The bounded walk "fits" the cursor bookkeeping for the non-vault unlock path but not for the vault transform path, so a price limit at the nearest armed trigger is both simpler and complete.
(b) See 238: checkpoint by settling the protocol cut at deactivation (fee-only `INCREASE(0)` collect from `setPositionConfig` MODE_NONE; the removal callback already has the amounts), reset `lastCollect` on activation, and treat `feeTime == 0 && active` as full rate; `quoteProtocolFees` mirrors both rules and needs `lastActivated`. No new storage required; `PendingProtocolFee` is the fallback carry if the team prefers not to collect in `setPositionConfig`.
(c) See 1479 for the sequence; size impact ~200-350 B in PositionActions plus ~150-250 B of ActionBase helper — exceeds the 399 B headroom, hence the relocation above.
(d) 236's delta guard and 194's balance baseline are complete for the hook if BOTH `TAKE_PAIR` and `SETTLE_PAIR` builders get the delta guard and both `_increaseLiquidity`/`_mintPosition` get the baseline; they do not cover V4Utils/standalone paths (228, and V4Utils' own `TAKE_PAIR`/`SWEEP` usage), which run in their own unlocks and need the same two patterns applied there by the 228 owner — same formula, not saturation.

**Decisions for the protocol team.**
- Whether a tagged remint that cannot be honoured reverts the mint (handoff already promises this) or falls through to plain activation (1708/45).
- Whether auto-lend outputs follow the recorded depositor or the current `ownerOf` (2999) — the former needs one appended mapping and changes semantics for lent positions that are transferred.
- Whether `setPositionConfig` MODE_NONE may perform a fee-only collection (gas, and it touches the PositionManager inside config), or carry the obligation in `PendingProtocolFee` instead (238).
- Accept the relocation of `executeAutoCollect` into the AutoLend sidecar (or the exit path into the AutoLeverage sidecar) as the size strategy, versus a new sidecar costing core bytes.
- Whether an exact-output hook swap that partial-fills should fall back to whole-leg (295) or fail the action.

---

# Area: calculator (LiquidityCalculator planner family and its callers)

Worktree `/Users/kalinbas/Code/v4lend/.claude/worktrees/cantina-audit-findings-plan-81aee7` at f6d0fb4. All paths below are relative to it; `LC` = `src/shared/math/LiquidityCalculator.sol`.

Production dispatch (verified, `src/hook/RevertHookSwapActions.sol:80-114`): same-pool + `swapFeeBps == 0` (no deploy script sets one) -> 5-arg analytic `calculateSamePool` (LC:601-750, `_traverseTicks` LC:857-945, solvers LC:952-1121); same-pool + fee > 0 -> 6-arg `calculateSamePool` (LC:568-599) -> `_solveInputOnQuote` (LC:406-445) over `_quoteThroughTicksState` (LC:358-388); configured route (Base ETH/USDC, WETH/USDC) -> 7-arg `calculateSimple` (LC:234-286) -> the same bisection. The 9-arg pure `calculateSimple` (LC:210-232, `_planConstantLiquidity`/`_solveRouteInputInRange`/`_routeOutput`) has no `src/` caller: tests only. Callers of the plan: `RevertHookActionBase._calculateAndSwap` (:172-190) / `_buildSwapPlan` (:194-211), reached from `autoRange` (`RevertHookPositionActions.sol:194` and the restore branch :208), `autoCollect` (:293) and leverage-up (`RevertHookAutoLeverageActions.sol:123`).

Sizes (cannot build here; from the record): RevertHookPositionActions is ~24,177 B (finding 5957 measured +64 B -> 24,241), i.e. ~400 B of headroom; team notes put the core RevertHook at ~71 B after PR #45. `LiquidityCalculator` and `RevertHookSwapActions` are standalone and have room.

---

## V4LE-470 — zero-input traversal underflow next to an initialised tick (5-arg)

**Status on f6d0fb4.** Confirmed. `_shouldSwap0to1` (LC:1260-1273) forces the direction from the price alone when the price is outside the new range, so with the price at/above `sqrtUpper` and `amount0 == 0` the planner selects 0->1 and still runs `_traverseTicks` (LC:651). The step passes `-int256(params.state.amount0Target) == 0` to `SwapMath.computeSwapStep` (LC:905-911); v4 treats `0` as exact-output 0 (`exactIn = amountRemaining < 0`), and when the output needed to reach the next tick floors to 0 (price one Q96 unit below an initialised tick) the step "reaches" the tick with `amountIn = 1` (rounded up) and `feeAmount = 1`. LC:913 (`amount0Target = params.state.amount0Target - amount0Target`) is inside `unchecked` and wraps to 2^256-2; the solver then reverts `Math_Overflow` (LC:977-983 guard). Mirror for 1->0 at LC:891-900. The V4LE-85 shortcuts (LC:990, LC:1095) only catch the price exactly on the bound; V4LE-89 (LC:671) only `lastLiquidity == 0`. The fee-bearing path is immune (`remaining > 0` loop guard, LC:365).

**Root cause.** The planner never checks that the swappable side is non-zero before simulating; the traversal's exact-output-zero step is a v4 rounding artefact that a planner must not feed into unchecked arithmetic.

**Fix.** Library only. (1) In 5-arg `calculateSamePool`, right after the direction is chosen (LC:641): `if ((swapDir0to1 ? amount0Target : amount1Target) == 0) return (0, 0, swapDir0to1, sqrtPrice);` — the correct plan is "no swap" (the holding is already the token the range needs). (2) In `_traverseTicks`, break at the top of the loop when the input-side remaining is 0 (it can also hit 0 mid-walk when a step consumes the holding exactly), and replace the two unchecked subtractions with `if (consumed > remaining) break;` (plan what was committed). (1) subsumes the planner half of 5957. No interactions with cursor/oracle/fee deferral.

**Size.** LC +~60 B. No hook bytes.

**Overlaps.** 5957 (same guard closes its planner side), 1181/1424/3769/6299 (same "dust/bound" family), 307/3663 (sink).

**Tests.** `test/shared/math/LiquidityCalculator.t.sol`: `testV4LE470_ZeroInputSideNextToInitialisedTickPlansNoSwap` (initialise a tick, swap with `sqrtPriceLimitX96 = getSqrtPriceAtTick(t) + 1`, call with one-sided holdings both directions) plus the property fuzz in (c). Hook-level: the parameterised bound-pin test in (c). No fork.

---

## V4LE-1181 — `calculateSimple` plans no swap just inside a bound (routed pools)

**Status.** Confirmed. `_solveInputOnQuote` starts at `low = 0`, stops when `high - low <= tolerance = (high >> 40) + 1` (LC:417-420) and returns `low` (LC:444). One Q96 unit inside the lower bound with all-token0 holdings, every probed `mid >= tolerance` buys >= 1 unit of token1, and `_checkSwapDirectionInRange` (LC:1210-1225) gives `L1 = out * Q96 / (sqrtP - sqrtLower)` enormous, so every candidate reads as token1-surplus, `high` keeps shrinking, `low` stays 0. `calculateSimple` returns at LC:279. The remint computes `min(L0, L1 = 0) = 0` (`_calculateLiquidityForRange` :285-300, `_mintPosition` :367) and `autoRange` takes the restore branch (:206-231). Affects routed Base pairs at `swapFeeBps == 0` and every same-pool pair once a fee is set (6-arg path, LC:596).

**Root cause.** The bisection's termination tolerance is holding-relative; next to a bound the balance root is smaller than the tolerance, and "return the surplus-side bound" degenerates to "return nothing" even though a positive-liquidity mint exists.

**Fix.** Library only. After the loop, if `low == 0` and `high` was lowered by a balance flip (not by truncation), continue bisecting with tolerance 1 and return `high` (the smallest input that flips the balance, i.e. the smallest input that buys one unit of the deficient token). At most ~40 extra quotes, only in this geometry. Equivalent to the reporter's "smallest input that buys one unit" but reuses the existing loop and the existing `unspent`/`truncated` handling (a candidate stopped by the price bound keeps the current "most the pool can absorb" semantics). Apply the same tail to `_solveRouteInputInRange` (LC:527-555) or delete that dead overload. The leftover is then 1 unit of output, within the documented "dust" promise (LC:519-521).

**Size.** LC +~100 B. No hook bytes.

**Overlaps.** 1424 (identical root cause, same fix), 3769 (sibling in the 5-arg path), 6543 (part 2: the restore branch), 307/3663.

**Tests.** `testV4LE1181_BisectionNextToBoundPlansMinimalSwap` on the 6-arg and 7-arg paths with the price parked 1, 1e6, 1e12 Q96 units inside each bound; assert `inputAmount > 0`, executed swap yields `getLiquidityForAmounts > 0`, leftover <= 1 unit. Hook test in (c). The fork PoC is not needed locally.

---

## V4LE-1424 — boundary pin makes `_solveInputOnQuote` return 0; restore strips triggers (part 1: planner)

**Status.** Confirmed; same code path as 1181 (LC:406-445, LC:277, LC:596). The report's part 2 — `autoRange` restore branch re-adding liquidity (which re-arms via `afterAddLiquidity`, `RevertHookMigrationActions.sol:202-204`) then explicitly `_removePositionTriggers` + `_deactivatePosition` (:225-226), leaving `modeFlags` set with `lastActivated = 0` so a later external add reverts `TriggerAlreadySatisfied` (:188-201) — is covered under 6543 below and by the 307/3663 area. The differential control the reporter gives (5-arg analytic plans the same state correctly) is accurate: the analytic solver has no holding-relative bracket.

**Root cause.** As 1181.

**Fix.** As 1181 (one fix closes both). For part 2 the recommended change is 6543's revert (below), which removes lines :206-231 entirely, so the explicit wipe and the deactivate/`TriggerAlreadySatisfied` inconsistency disappear with it; what remains is the dispatcher-level failure state, to be handled once in `_handleAutoRange` by the 307/3663 fix.

**Size.** None beyond 1181 / 6543.

**Overlaps.** 1181 (dup root cause), 6543, 307, 3663, 2047 (remint resets base tick: unaffected).

**Tests.** As 1181; additionally assert after a pinned trigger that the AUTO_EXIT node count is unchanged and `lastActivated != 0` (regression for the explicit wipe).

---

## V4LE-3769 — fee gross-up rounds down (5-arg analytic path)

**Status.** Confirmed. The four gross-up sites `.mulDiv(MAX_FEE_PIPS, MAX_FEE_PIPS - state.feeRate)` at LC:697, LC:710, LC:730, LC:743 floor; v4's `computeSwapStep` exact-input branch floors `gross * (1 - f)` again (`SwapMath.sol:64-65`), so the delivered net is one unit short of the root's requirement. Only matters next to a bound where the planned input is 1-2 wei; then the price does not move, the range still needs token0, the holding has none, liquidity = 0 and the restore branch runs.

**Root cause.** Planner-side fee arithmetic rounds in the opposite direction from the pool for the gross-up (the net-of-fee conversions at LC:688, LC:721 round the same way as v4 and are fine).

**Fix.** Library only: `mulDivRoundingUp` at the four sites, as recommended. Side effect: the plan can exceed the held amount by 1 wei when the root sits at the full holding, so the postcondition clamp `inputAmount = min(inputAmount, held)` (spec item 1) must follow it. Over-delivery by one net unit is an overshoot of one unit of the deficient token, swept back as dust.

**Size.** LC ~0 B (same library call). No hook bytes.

**Overlaps.** 1181/1424 (same symptom, other path), 5957 (clamp interaction), 470.

**Tests.** `testV4LE3769_GrossUpRoundsUp`: park 1 Q96 unit under the upper bound on a 0.3% pool with a token1-only holding, plan, execute the planned input, assert the realized price >= planned price and `getLiquidityForAmounts > 0`; sweep fee tiers {100, 500, 3000, 10000}. The reporter's 216-case sweep is a good shape for the fuzz property P3 in (c).

---

## V4LE-5957 — dust plan from the unheld token at an exact bound; hook executes it

**Status.** Confirmed. Price exactly on `sqrtLower`, all-token0 holding, fee-bearing pool: `_shouldSwap0to1` returns false (1->0) at LC:1267; `c` (LC:1086-1089) is nonzero because the fee band shifts the coefficients, so the V4LE-85 `c == 0` shortcut (LC:1095) does not fire; the root lands one rounding above the current price and LC:708-711 plans a dust input of token1, which the hook does not hold. `_calculateAndSwap` (:172-190) executes any `amountIn > 0` without comparing it to `amount0/amount1`; `executeSwap` wraps only `poolManager.swap` in `try` (:192-203), the settlement `_settleCurrencyDelta` (:259-275) transfers from a zero balance and reverts, and the whole action fails after `_handleAutoRange` removed every trigger (`RevertHookExecution.sol:139`). Mainnet/Arbitrum/Unichain deploys use this path for every hook swap.

**Root cause.** Two: the planner can emit an input in a token the holding lacks (no "input <= held" postcondition), and the hook trusts the plan blindly.

**Fix.** (1) Library: the 470 guard (input side zero -> no swap) removes the dust at the source for the one-sided case, and a final clamp `inputAmount = min(inputAmount, held)` in all three overloads makes `inputAmount <= held` a documented postcondition (also needed after 3769's rounding-up). (2) Defence in depth in the hook: put the clamp in `RevertHookSwapActions.planExternalRoute` (sidecar with room) rather than in `_calculateAndSwap` as the reporter suggests, so no bytes land in PositionActions/AutoLeverageActions. Note 2224 (donations enlarge `_sweepableBalance`): "held" here is what `_decreaseLiquidity` returned, which already includes donations; the clamp bounds the plan to the balance, it does not fix 2224.

**Size.** LC +~40 B; SwapActions +~30 B; PositionActions 0 B (vs +64 B for the reporter's placement).

**Overlaps.** 470 (planner guard), 3769, 1181/1424, 2224, 307/3663.

**Tests.** `testV4LE5957_ExactBoundOneSidedPlansNoSwap` (fee-bearing pool, price == bound via exact-limit swap, both sides); property P1 in (c). Hook: pinned-trigger test with `sqrtPriceLimitX96 = getSqrtPriceAtTick(T)` exactly. The fork PoC reproduces locally; no fork needed.

---

## V4LE-6299 — dust (L == 1) liquidity passes the V4LE-89 guard, tail reverts `SafeCastOverflow`

**Status.** Confirmed. LC:671 guards `lastLiquidity == 0` only. The 1->0 below-range tail (LC:683-690) calls `getNextSqrtPriceFromAmount1RoundingDown(sqrtPriceLast, L, net1, true)`, which computes `sqrtP + net1 * Q96 / L` and `toUint160()`s it (`SqrtPriceMath.sol:94-100`); at `L = 1` any `net1 >= ~2^64` overflows the cast. `_routeOutput` already clamps the same expression (LC:509-512); the 0->1 tail (LC:717-723) uses the bounded `getNextSqrtPriceFromAmount0RoundingUp`. The judge accepted the reporter's liquid-band demonstration: the walk crosses the real band and stops in the attacker's 1-wei position placed between the band top and the new range, so a dust LP can plant the state in a liquid pool.

**Root cause.** The tail asks "where does the whole holding carry the price" with an unbounded next-price computation; only "does it reach the range bound" is needed.

**Fix.** Library only. Replace the next-price computation with the comparison `net1 >= SqrtPriceMath.getAmount1Delta(sqrtPriceLast, sqrtLower, L, true)` -> take the "swap to lower bound" branch (LC:695-703), else "consume all token1" (LC:692-693). Mirror in the 0->1 tail for symmetry. This removes the cast entirely and keeps the V4LE-89 philosophy (deterministic plan against whatever liquidity is there; with L = 1 the plan moves dust liquidity to the clamped root and the mint proceeds one-sided). Also widen the LC:671 comment to say the tail is now cast-free for any L > 0.

**Size.** LC ~0 to +30 B. No hook bytes.

**Overlaps.** 470 (same tail region), 3270/6521 (dust ticks as a lever), 307/3663.

**Tests.** `testV4LE6299_DustLiquidityBelowRangePlans`: band `[-60, 120]` of 1.5e22, 1-wei position `[120, 6000]`, token1 holding of 100e18, new range `[180, 300]`; assert the call returns and the executed plan mints. Fuzz P2 with `L in {1, 2, 2^20}` on the segment where the walk stops.

---

## V4LE-6441 — planner ignores the per-position price limit (Quote_Truncated before the limit)

**Status.** Confirmed. `_buildSwapPlan` (:194-211) passes no limit to `planExternalRoute`; the limit (`_swapProtectionConfigs[tokenId].sqrtPriceMultiplier0/1`) is only applied in `executeSwap` (:175-183), after the plan. `_quoteThroughTicksState` reverts through `Quote_Truncated` (LC:443) when the balance root lies past 64 steps (LC:367), even if the real swap would stop at the limit far earlier. Judged medium after escalation (attacker can initialise 64 dust ticks; spacing-1 pools are the top mainnet v4 pools).

**Root cause.** The plan and the execution use different stopping rules.

**Fix.** Thread a `sqrtPriceStop` into the planner family: `_quoteThroughTicksState(route, amountIn, sqrtPriceStop)` clamps each step's target to the stop and ends with `remaining` left (price-bound semantics, not `truncated`); `_traverseTicks` clamps `sqrtPriceNext` the same way and the analytic root is clamped to the stop. The bisection then converges on the input the pool can absorb up to the limit, which is exactly the partial swap `executeSwap` would run (so `HookSwapPartial` disappears for planned swaps). Interface changes: new parameter (or overload) on `calculateSamePool` x2 and `calculateSimple`; `planExternalRoute` gains `tokenId` (or the limit) and computes the limit with the same formula as `executeSwap` (factor into one SwapActions helper). The same mechanism gives 875's "stop at the target range" for same-pool plans (stop = min/max(limit, range bound in the swap direction)) and bounds the walk length (6521/875).

**Size.** LC medium (+200-300 B). SwapActions +~150 B. PositionActions / AutoLeverageActions small (+~20-40 B each for passing `tokenId` through `_buildSwapPlan`) — budget this against the bytes 6543's revert frees.

**Overlaps.** 875, 6521, 3270 (all step-cap), 6543 (byte budget).

**Tests.** `testV4LE6441_PlanStopsAtPriceLimit`: route with 70 initialised ticks, limit at ~10 ticks; assert no revert, `inputAmount` equals the input the pool takes to the limit, and executing with the limit emits no `HookSwapPartial`. Hook: extend `RevertHookAuditFixes` base with `setSwapProtectionConfig` + dense ticks. No fork.

---

## V4LE-6521 — zero-fee traversal uncapped (planner cap aspect)

**Status.** Confirmed. `_traverseTicks` (LC:857-945) loops until the step falls short or the direction flips (LC:918-924); `MAX_BITMAP_WORDS_PER_SEARCH` (LC:145, used LC:780) bounds one search, not the walk. Each crossed tick costs a `getTickLiquidity` extsload plus the step maths; 500 ticks ~3.6M gas, 5,000 ~28.5M. Several triggered positions in one `_afterSwap` can exceed a block/tx cap and revert the swapper's transaction (which also restores the triggers, so the block persists).

**Root cause.** Two walkers with two gas policies; the analytic one was written before the cap existed.

**Fix.** Library: one per-plan **storage-read budget** shared by both walkers (bitmap words + tick slots, e.g. 256 cold reads ~ 0.6M gas) instead of a step count, decremented in `_locateNextTick`/`_discoverNextTick`/`_traverseTicks`; exhausting it ends the walk like the price bound (`remaining` left), and the plan is sized to what was quoted (spec item 6). Keep `MAX_ROUTE_QUOTE_CROSSINGS` as the ladder size. Hook-side gas floors per action (875's 4th point, `_tryDelegatecall`/`_transformViaVault` with a `gasleft()` floor and requeue) belong to the execution area (392/250/3810), not here.

**Size.** LC medium (+100-200 B). No hook bytes.

**Overlaps.** 875 (same cap, bisection path), 3270 (what happens at the cap), 245/401 (other per-swap gas sinks), 392.

**Tests.** Gas property P4 in (c): assert planner gas < G_MAX for N in {64, 500, 2000} initialised ticks on both paths. Hook: seven AUTO_RANGE positions in a 500-tick pool, swap with a 16.7M gas cap succeeds.

---

## V4LE-875 — bisection quote walks the bitmap to the domain bound (planner aspects)

**Status.** Confirmed. In `_quoteThroughTicksState`, once `liquidity == 0`, `computeSwapStep` consumes nothing, `remaining` stays, and the loop continues up to 64 steps (LC:365-383); each `_discoverNextTick` may read 100 empty words (LC:780) and returns an uninitialised far-edge tick (`liquidityNet = 0`), so one plan can read ~3,466 cold words at spacing 1 (~16.5M gas measured). The ladder cache (LC:300-315) makes this once per plan, which is why the bisection's "worst start point" does not multiply it. The quote never consults the target range (`positionSqrtPrice == 0` same-pool case) so it walks past the point where more input cannot help.

**Root cause.** A zero-liquidity segment with nothing initialised ahead is treated as a crossable step rather than the end of the pool.

**Fix.** Library: (1) add `bool initialized` to `TickStep` (memory only) and in `_quoteThroughTicksState` break when `liquidity == 0 && !next.initialized` (keeps V4LE-124: a zero-liquidity gap followed by an initialised tick is still crossed); (2) the read budget from 6521; (3) the `sqrtPriceStop` from 6441 set to the range bound in the swap direction for same-pool plans. Correct the LC:198-206 worst-case comment.

**Size.** LC small-medium. No hook bytes (the per-action gas floor is the execution area's).

**Overlaps.** 6521, 3270, 6441, 392/250/3810 (gas floors).

**Tests.** `testV4LE875_ExhaustedLiquidityEndsTheQuote`: 8,000e18 one-sided holding vs 1,000e18 depth in `[-50, 50]`, spacing 1; assert plan gas < 1M and the plan equals the input that drains the band. Gas property P4.

---

## V4LE-3270 — dust ticks exhaust the 64-step cap; re-arming re-fails

**Status.** Confirmed. Every initialised tick costs a step (LC:367) regardless of `liquidityNet` (dust pairs sharing a boundary give net 0); `_solveInputOnQuote` reverts `Quote_Truncated` (LC:443) when the bracket closes on a truncated quote; `_buildSwapPlan` has no try (:194-211) so the action fails; `setPositionConfig` re-executes immediately (`RevertHookImmediate.sol:117-132` consumes the trigger again) and fails the same way while the dust remains. Needs a nonzero AUTO_RANGE fee or a route (6-arg/7-arg path) and a rebalance crossing >= 64 spacings.

**Root cause.** The step cap is a gas proxy that the attacker controls, and at the cap the planner fails instead of degrading.

**Fix.** Policy decision for the team (see summary): at the cap return the best fully-quotable plan (`low`, whose quote was not truncated) instead of `revert Quote_Truncated()`. The executed swap is then exactly what the quote priced; the surplus side stays in surplus; the mint takes `min(L0, L1)` and the remainder is swept to the owner (direct) or the borrower (vault; the closing health check may still reject a large leftover, the same property any `HookSwapPartial` has). This reverses the V4LE-114 stance ("revert rather than report success with an unbalanced range"), which 3270 shows is the worse outcome once the cap is attacker-controlled. With the read budget (6521) counting reads rather than ticks, zero-net dust still costs reads but a budget of ~256 is far beyond 64 dust spacings. The reporter's "fall back to the analytic 5-arg and apply the fee afterwards" is viable but duplicates planners; prefer the partial plan.

**Size.** LC -~20 B. No hook bytes.

**Overlaps.** 875, 6521, 6441, 307/3663 (re-arm), 392.

**Tests.** `testV4LE3270_DustTicksDegradeToPartialPlan`: 200 dust positions one per spacing across the band; assert no revert, plan executes, remint mints > 0; and the hook-level re-arm via `setPositionConfig` remints. Property P2/P4.

---

## V4LE-6543 — failed remint swaps back, charging fees twice

**Status.** Confirmed. `autoRange` (:161-240): decrease (:185), forward `_calculateAndSwap` (:193-194), `_mintPosition` (:199-204) returns 0 both when `_calculateLiquidityForRange` is 0 (:367, the 1181/1424/3769/5957 cases) and when the PositionManager mint reverts (`TickLiquidityOverflow`, a foreign position already at the tick, etc.; `_modifyLiquiditiesWithPair` is a `try`). The restore branch (:206-231) runs a second `_calculateAndSwap` for the old range (:208-216), `_increaseLiquidity` (:222), sweeps leftovers to the beneficiary (:223), then `_removePositionTriggers` + `_deactivatePosition` (:225-226) or `_disablePosition` (:228) and returns normally. Pool fee, hook output fee and impact are paid on both legs; only `restored > 0` is checked. The judge accepted the flash-funded destination-tick saturation (0.54% loss on a $6.6k position) as medium.

**Root cause.** A failure is handled as a success with a compensating trade instead of being reverted.

**Fix.** `revert RemintFailed()` (new error in the sidecar) when `newTokenId == 0`, deleting :206-231. Both entry paths undo the first swap atomically — see (b). Pair with the 307/3663 dispatcher fix so the failure state (triggers gone, still activated, config intact) is handled in one place.

**Size.** PositionActions **-300 to -500 B** (removes a planner call, an `_increaseLiquidity`, a sweep and two trigger calls); frees the budget 6441 needs.

**Overlaps.** 1424 part 2, 1181 (restore branch), 307, 3663, 2047.

**Tests.** `test/hook/RevertHookAuditFixes.t.sol` base: fill the destination tick to `maxLiquidityPerTick` with a flash-funded blocker, cross the trigger, then assert the position's liquidity and the hook's token balances are unchanged, `HookActionFailed` is emitted, and the pool's fee growth moved by at most one swap's worth (no double fee). Same test via a vault-held position (`vault.transform` path). No fork.

---

## V4LE-443 — standalone `AutoRange` sizes the mint at the pre-swap price

**Status.** Confirmed. `src/automators/AutoRange.sol:145` caches `state.sqrtPriceX96`; the operator swap at :181-197 updates `state.amount0/1` but not the price; `_mintNewPosition(..., state.sqrtPriceX96)` at :201-213 and `_calculateLiquidity(sqrtPriceX96, ...)` at :299 size the mint at the stale price. Every other post-swap mint reads `slot0` (`RevertHookActionBase.sol:285-300`, `Swapper.sol:194-204` overload used by AutoCollect/AutoLeverage). Under-mint equals the swap's impact against the new range's half-width; at ~50/50 sizing the stale liquidity needs more token0 than held and the permit2 pull reverts; with honest `amountAddMin` the result is a hard `InsufficientAmountAdded`. Duplicate 4040 adds the vault consequence: the leftover goes to the borrower's EOA (:250 `_sendRemainingBalances(owner)`), so `_requireLoanIsHealthy` can revert on a healthy loan.

**Root cause.** One cached read reused across the swap.

**Fix.** As recommended: `_calculateLiquidity(tickLower, tickUpper, poolKey, amount0, amount1)` at :299, drop the `sqrtPriceX96` parameter of `_mintNewPosition`; keep the :145 read for `isReady`/`plan` (pre-swap tick is the correct trigger condition). Not hook code; no size concern. Consider also re-evaluating `isSameRange`/plan on the pre-swap tick only (unchanged).

**Size.** `AutoRange` only, ~0 B.

**Overlaps.** 228 (Swapper subtractions, same automator family), 4040 (dup).

**Tests.** `test/automators/AutoRange.t.sol`: the reporter's table as a fuzz over rebalance fraction (10-50%); assert `mintedLiquidity == getLiquidityForAmounts(livePrice, ...)` within 1 unit and leftover <= dust; a vault-held case asserting the transform passes the health check. No fork.

---

# Area summary

**Common root causes.** (1) The planner has no stated postconditions: nothing guarantees `inputAmount <= held`, `inputAmount > 0 -> liquidity > 0 when a positive mint exists`, or bounded gas; each finding is one unstated postcondition violated at a bound, by dust liquidity, or by dust ticks. (2) Three walkers/solvers with three different stopping and rounding rules (analytic traversal: no cap, floors the gross-up; bisection: 64-step cap, reverts at the cap; constant-liquidity pure path: dead). (3) The hook executes the plan blindly, and `autoRange` turns a failed remint into a compensating trade. (4) All of it drains into the accepted "trigger consumed on failure" sink, which the 307/3663 area must now fix at the dispatcher.

## (a) Hardening spec for the planner family

Postconditions every overload must satisfy (library, fuzz-tested):

1. **Input bound (5957, 3769).** `inputAmount <= (zeroForOne ? amount0 : amount1)`; final clamp in all three overloads. Defence in depth: the same clamp in `planExternalRoute` (SwapActions sidecar). Library + SwapActions; **no PositionActions bytes**.
2. **Zero-input / dust-liquidity (470, 6299, 89).** Input side `== 0` -> `(0, 0, dir, price)` before any simulation; `_traverseTicks` breaks when remaining hits 0 and never subtracts more than remaining; the below/above-range tails decide "reaches the bound" by amount comparison, no `uint160` cast. Library only.
3. **Rounding direction (3769).** Gross-up rounds up at LC:697/710/730/743 (pool floors the net); net-of-fee conversions keep rounding down; the item-1 clamp absorbs the +1. Library only.
4. **Near-bound minimum swap (1181/1424).** Bisection never returns a zero-output plan when a positive one exists: when `low == 0` and `high` was lowered by a balance flip, bisect to width 1 and return `high`. Library only.
5. **Price-limit-aware quoting (6441) and range-aware quoting (875).** All walkers take `sqrtPriceStop` = per-position limit, intersected with the range bound in the swap direction for same-pool plans; reaching it is a price-bound end (`remaining` left, not truncated). Library (medium) + SwapActions helper + `tokenId` through `_buildSwapPlan` (**small PositionActions/AutoLeverageActions bytes**).
6. **Traversal cap on both paths (6521/875) and behaviour at the cap (3270).** One per-plan storage-read budget shared by `_locateNextTick`/`_discoverNextTick`/`_traverseTicks`; zero liquidity with nothing initialised ahead ends the quote; exhausting the budget ends the quote. At the cap return the largest fully-quotable input (`low`) instead of `Quote_Truncated` — partial rebalance, leftover swept. Library only. **Policy decision** (reverses V4LE-114).
7. **Hook-side failure semantics (6543).** `autoRange` reverts when the replacement cannot be minted; no compensating swap, no explicit trigger wipe. PositionActions **shrinks**.

Pure library (no hook bytes): 1 (library half), 2, 3, 4, 6. Hook-side: 1 (SwapActions clamp), 5 (SwapActions + small sidecar plumbing), 7 (PositionActions, negative).

## (b) 6543: does a revert undo the first swap on both paths?

Yes on both. Direct owner: `_handleAutoRange` -> `_executePositionAction` -> `_tryDelegatecall(positionActions, autoRange)` (`RevertHookExecution.sol:254-264`, `RevertHookBase.sol:108-110`): a revert inside the delegatecall rolls back everything the frame did — the `DECREASE_LIQUIDITY` through the PositionManager, the hook's `poolManager.swap` and its settlement (the hook's own `_afterSwap` is skipped for `caller == address(this)`), permit2 approvals, and the PoolManager's transient deltas (tstore is frame-reverted). The old NFT keeps its liquidity. Vault: `_transformViaVault` -> `try IVault(vault).transform(tokenId, hook, autoRange-calldata)` (:271-277) -> `V4Vault.transform` (:669-705) does `transformer.call(data)` -> `RevertHookExecution.autoRange` (:194-196) -> delegatecall passthrough into the sidecar; the passthrough bubbles the revert, `transform` reverts `TransformFailed`, the whole transform frame (including `transformedTokenId` and the approval) rolls back, and the hook's `catch` returns false. Nothing outside the try that the restore branch depended on: `_removePositionTriggersWithConfig` (:139) is before the try by design; `_setHookTransformToken` is reset after.

What is lost: (i) the compounding of just-collected fees into the old position (they simply stay claimable); (ii) the explicit `_deactivatePosition` (:226) — the position then stays activated with no triggers, i.e. the same state every other failed action leaves (3663), so the fix must land with the 307/3663 dispatcher change rather than be re-implemented inside `autoRange`; (iii) `_disablePosition` for the unrestorable case (:228) — with a revert the config survives, which is correct; (iv) the in-action `HookActionFailed` (:230) — `_emitActionFailed` (:147) still emits it. Net: the double-fee leg is gone, the `TriggerAlreadySatisfied` lockout from 1424 is gone, and ~300-500 B of the tightest sidecar is freed. One behavioural note: for the liquidity-0 cases (1181/1424/3769/5957) the first swap either did not happen or was dust, so the revert costs nothing; for a real mint failure (6543) the forward swap is undone, which is the point.

## (c) Property/fuzz tests for the family

Harness today: `test/shared/math/LiquidityCalculator.t.sol` deploys a real PoolManager/PositionManager (hookmate artifacts), has `_addLiquidity`, `_executeSwap`, `_executeSwapAndAddLiquidity` and a `LiquidityCalculatorHelper` wrapper, and ~100 named example tests (`testV4LE95_`, `testV4LE114_`, ...) — no fuzz or invariant tests. Add `test/shared/math/LiquidityCalculatorProperties.t.sol` on the same fixture with a `PoolStateFuzzer` (fee tier in {100, 500, 3000, 10000}, spacing in {1, 10, 60, 200}, price from random ticks plus bound pins at offsets {0, 1, 1e6, 1e13} Q96 units, liquidity ladder with random depth, zero gaps, L = 1 dust segments, zero-net dust pairs, N initialised ticks up to 2,000) and a `PlannerHarness` that calls all three overloads under `try` and classifies reverts. Properties, each run on all three paths:

- **P1 executable**: `inputAmount <= held`, `inputAmount == 0 <=> outputAmount == 0` (5957, 470).
- **P2 total**: no revert on any valid state; only `Invalid_*` on invalid input (470, 6299, 3270, 875).
- **P3 realizes**: execute the plan in the pool with the same stop price; realized price reaches the planned price in the swap direction (3769); `getLiquidityForAmounts(livePrice, ...) > 0` whenever some input mints > 0 (1181/1424/3769/5957); surplus-side leftover <= max(1 unit, held >> 30).
- **P4 bounded gas**: planner gas < G_MAX (set ~2.5M) for any tick density and any empty-bitmap stretch to the domain bound (6521, 875, 3270).
- **P5 limit-consistent**: with a stop price, executing the plan with that limit consumes exactly `inputAmount` (no partial) (6441).
- **P6 differential**: 5-arg vs 6-arg (fee 0) vs 7-arg on the same pool mint within a small relative band (catches path-specific regressions, 1424's control).
- **P7 monotone**: more surplus-side holdings never reduce `inputAmount` (bisection sanity).

Hook level: one parameterised test on the `RevertHookAuditFixes`/`RevertHookSamePoolOutputFee` base (`setDefaultSwapFeeBps` toggles the path; `HookRouteController.setRoute` for the routed path) that pins the crossing swap at offset in {0, 1, 1e13, one tick} from the new range bound for one-sided and symmetric configs with a co-armed AUTO_EXIT, and asserts: remint happened, lower+upper trigger counts after >= before, AUTO_EXIT node present, no `HookActionFailed`. Plus the 6543 double-fee test (direct and vault) and a 16.7M-gas seven-position dense-pool swap. Fork tests are not needed; the fork PoCs (1181, 5957) reproduce on the local fixture.

## Recommended order

1. Postconditions + guards (spec 1-4): one library PR, pure math, unblocks everything else and closes 470, 5957, 1181, 1424 (part 1), 3769.
2. 6299 tail rewrite (same PR or next).
3. 6543 revert in `autoRange` (frees sidecar bytes) together with the 307/3663 dispatcher fix from the execution area.
4. Walk bounds: read budget, exhaustion stop, no-revert-at-cap (6521, 875, 3270).
5. Price/range stop plumbing (6441) — the only item that touches PositionActions/AutoLeverageActions ABI with SwapActions; land after 3 so the bytes fit.
6. 443 in the standalone automator any time (independent).

## Decisions for the protocol team

- **Cap behaviour (3270 vs V4LE-114):** partial plan (recommended) or keep the revert. Partial means a position can be reminted with less liquidity and the rest swept to the owner/borrower; revert means an attacker with 64 dust positions can switch a position's automation off for as long as they like.
- **Price limit as a planning input (6441):** accept the ABI change on `planExternalRoute`/calculator overloads, and whether the same stop should also cap same-pool plans at the range bound (875) — recommended yes.
- **Gas budget value** for spec item 6 (reads per plan) given `_MAX_EXECUTIONS_PER_SWAP = 32` and the Base 16.7M tx cap: ~256 cold reads (~0.6M) per plan keeps 32 actions near 20M worst case; the execution area's per-action gas floor is still needed.
- **One-sided AUTO_RANGE configs** (`lowerDelta == 0` / `upperDelta == tickSpacing`): keep allowing them (the fixes make them safe) or reject at `_validateRangeConfig` as a belt-and-braces measure (would add bytes to the validation sidecar, not the hook).

---

# Area: oracle-vault (V4Oracle, V4Vault, InterestRateModel, IVault, hook beforeInitialize, controller drips)

Commit analysed: origin/main f6d0fb4 (worktree, read-only). Line numbers below are from the files as read.
Sizes (docs/audit-followup-fixes.md:103-104, measured on an earlier main; reporter 132 measured V4Vault at
23,498 B on f6d0fb4): RevertHook 24,441 B, V4Vault ~23,35-23,50 KB (**~1.0-1.2 KB headroom**),
V4Oracle 16,255 B (8 KB headroom). V4Vault has one delegatecall sidecar, `V4VaultPositionActions`
(immutable, no storage), which can absorb vault logic if the vault runs out of room.

---

## Oracle findings

### V4LE-4 [high] 100%-LP-fee pool freezes price, blocks liquidation

1. **Status on f6d0fb4**: confirmed. `V4Vault._checkHookAllowed` (V4Vault.sol:1739-1744) checks only
   `poolKey.hooks`; it is the only admission check on `create` and on every remint
   (`_handleErc721Received` 563/579). RevertHook declares `beforeInitialize: false`
   (RevertHookCallbacks.sol:28); `_afterInitialize` (45-50) only seeds cursors; the fee override in
   `_beforeSwap` (54-71) applies only when `key.fee == DYNAMIC_FEE_FLAG` (67). `V4Oracle._loadPositionState`
   compares pool price vs derived price on every valuation (931-935), so a frozen pool reverts
   `PriceDifferenceExceeded` for `loanInfo`, `borrow`, `liquidate` (V4Vault.sol:940-944). Only mitigation:
   owner `setMaxPoolPriceDifference(type(uint16).max)` (V4Oracle.sol:570-573, skip at 862-864) — global,
   reactive. V4Utils `CHANGE_RANGE` lets a borrower pick `fee/tickSpacing/hook` for the replacement
   (V4Utils.sol:85-88,105), so the remint path reaches the same hole.
2. **Root cause**: collateral admission is keyed on the hook only; the pool fee, which decides whether
   the pool price can ever be arbitraged back inside `maxPoolPriceDifference`, is unconstrained.
3. **Fix**: reject at vault admission, not in the hook. Enabling `beforeInitialize` changes the hook's
   permission bits, i.e. its CREATE2-mined address (`_hookFlags`, DeployBaseHookUpgrade.s.sol:261-268):
   a new hook deployment plus migration, and it would only cover RevertHook pools, not `address(0)`
   pools if ever allowlisted. In `_checkHookAllowed` (rename `_checkPoolAdmitted`): `if (key.fee !=
   LPFeeLibrary.DYNAMIC_FEE_FLAG && key.fee > MAX_COLLATERAL_LP_FEE) revert HookNotAllowed()`. Bound:
   the arbitrage no-trade band of a pool is ~±fee, so any static fee above `maxPoolPriceDifference`
   (200 bps = 20,000 ppm) can sit outside the oracle band honestly; recommend a constant
   `MAX_COLLATERAL_LP_FEE = 10_000` (1%, the largest canonical tier) or a governance value that must be
   ≤ the oracle band. Dynamic-fee pools: the fee is set only through `RevertHookConfig.updateDynamicLPFee`
   (RevertHookConfig.sol:32-37, controller-only) and `HookAuctionController.configurePool` bounds
   `normalLpFee` only by `MAX_LP_FEE` (100%, HookAuctionController.sol:417; same at 504). Tighten both
   controller setters to the same bound (controller bytes, not hook). Do NOT put the check in
   `_loadPositionState`: that would make existing positions in such pools un-valuable = lockout.
4. **Size**: V4Vault +~60-80 B (one comparison + constant); controllers +~30 B each. No storage change
   if constant.
5. **Overlaps**: 2201 (setPositionConfig accepts foreign-hook pools: same "pool identity not validated"
   class on the hook side); 783/352 (zero/exotic fee windows). Subsumes nothing.
6. **Tests**: `test/vault/V4VaultHook.t.sol` — `create` of a 1,000,000-fee RevertHook pool position reverts;
   V4Utils `CHANGE_RANGE` into such a pool reverts `TransformFailed`; a 10,000-fee pool is admitted;
   dynamic-fee pool admitted. Reporter's PoC (frozen price, `PriceDifferenceExceeded`) as the negative
   control. No fork needed.

### V4LE-509 / 511 / 512 / 1146 [medium x4] Q96 integer flooring of prices (one problem, four faces)

1. **Status on f6d0fb4** (all four confirmed, same pipeline):
   - 509: `_loadPositionState` floors the cross price `derivedPoolPriceX96 = mulDiv(p0, Q96, p1)` (931),
     floors the pool price `floor(S^2/Q96)` (934, `_priceX96FromSqrtPriceX96` 959-961), compares the two
     integers (935), then `_sqrtPriceX96FromPriceX96` (966-968) feeds `_getAmounts` (979-994) while
     `_netValues` (274-277) values with the unfloored `price0X96/price1X96`. Composition and valuation
     use different exchange rates.
   - 1146: `_sqrtPriceX96FromPriceX96` = `Math.sqrt(p) * 2^48`: integer sqrt BEFORE the 2^48 scale, so
     for p = 3 it returns the sqrt of 1 (this is the earlier audit's "C-1").
   - 512: `_getTWAPPriceX96` (785-799) floors `S^2/Q96` (819) and only then inverts
     `mulDiv(Q96, Q96, priceX96)` (797) when the token is v3 token1 ("H-5"); same for the
     `twapSeconds == 0` branch (802-805).
   - 511: `_getChainlinkPriceX96` floors to Q96 (737), `_normalizeChainlinkPrice` divides by
     `10^(tokenDecimals - referenceDecimals)` (778-779) producing the low integers; the two-source check
     `_requireMaxDifference` (658-660, 861-874) compares already-quantized integers; a third-token quote
     goes through `_quoteTokenPrice` (408-412) and becomes the denominator in `_netValues` ("C-4").
   Earlier-round items C-1/C-2/C-4/H-5 referenced by the reporters: none is fixed on f6d0fb4; the code
   for all four is exactly as described (the only related work is V4LE-104/135/139 which moved
   individual products to 512-bit `mulDiv` without changing the representation).
   Partial mitigation: `_requireBoundedSupply` (178-182) caps raw amounts below 2^127, which bounds the
   absolute loss for the low-price regime (reviewer 0xAlipede's tables are correct: with 6/18-decimal
   tokens the regime needs raw prices below ~1e-16 USDC or above ~1e28 USDC, or a v3 reference tick
   near -665k). The judge kept Medium on the "ratio, not absolute value" argument.
2. **Root cause**: prices are reduced to a 96-fractional-bit fixed-point integer at every stage. In the
   TickMath domain the price spans 2^-128..2^128; a Q96 integer is 0 for every tick below ~-665,454 and
   has < 1 bit of precision over the lower third of the domain. The sqrt representation that v4 itself
   uses (`sqrtPriceX96` in [2^32, 2^160]) carries 192 effective fractional bits in price terms and covers
   the whole domain with ≥ 2^-32 relative precision.
3. **Fix — ONE representation change, "sqrt-space pipeline"** (answers question (a)):
   every source price becomes a `sqrtPriceX96` (uint256 until clamped) as early as possible; all
   comparisons, ratios and inversions happen in sqrt space; amounts are valued with two successive
   `mulDiv`s so the only flooring left is in output units.
   - `_getChainlinkPriceX96` + `_normalizeChainlinkPrice` → `_sqrtPriceFromRatio(num, den)` with
     `num = answer_t · 10^fd_ref · 10^max(0, rd-td)`, `den = answer_ref · 10^fd_t · 10^max(0, td-rd)`
     (the reference identity stays `Q96` sqrt). Computation: `sqrt(mulDiv(num, 2^192, den))` when
     `num·2^192/den < 2^256` (ratio < 2^64, every realistic pair), else staged
     `sqrt(mulDiv(num, 2^128, den)) << 32`, else `sqrt(mulDiv(num, 2^64, den)) << 64` (ratio > 2^128 is
     beyond `MAX_SQRT_PRICE` and clamps anyway). Relative error ≤ 2^-33 everywhere. Domain guard:
     feed answers < 2^128 and decimal gaps ≤ 36 (document; current feeds are far inside).
   - `_getReferencePoolPriceX96` returns `TickMath.getSqrtPriceAtTick(tick)` / `slot0` sqrt directly;
     `_getTWAPPriceX96` token1 branch inverts in sqrt space: `mulDiv(Q96, Q96, sqrtP)` — exact to 1 ulp,
     no low intermediate (fixes 512).
   - `_requireMaxDifference(a, b, bps)` compares sqrt values with half the tolerance: `|a-b|·10000 ≤
     b·bps/2` (looser than the linear check by bps^2/4·10^-4, i.e. 0.0001 bps at 200 bps; document) —
     or exact via `mulDiv(diff, a+b, b)` vs `mulDiv(b, bps, 10000)` if preferred. Fixes the "(1,1)"
     comparison in 509/511.
   - `_loadPositionState`: `derivedSqrt = mulDiv(sqrt0, Q96, sqrt1)` (1 ulp), compare directly against
     `slot0.sqrtPriceX96`, clamp to TickMath bounds as today (944-951). Delete
     `_priceX96FromSqrtPriceX96` and `_sqrtPriceX96FromPriceX96` (fixes 509 + 1146 together; the
     clamp comment at 937-943 stays valid).
   - `_netValues`, `getLiquidityForValue` (`charge`, `principalValue` 306-309), `_quoteTokenPrice`:
     value of `amount` of token i in quote q = `mulDiv(mulDiv(amount, s_i, s_q), s_i, s_q)` (Ceil for
     charges). Error ≤ 2 raw units of the quote per leg (absolute, in output units — the right place).
     Fixes 511 (no floored denominator).
   - `getPoolSqrtPriceX96` becomes `mulDiv(sqrt0, Q96, sqrt1)` (also improves the hook's oracle tick,
     `RevertHookImmediate._tryOracleTickBounds` 84-100, and the automators' swap floors).
   - Interface: `PositionState.price0X96/price1X96` → `sqrtPrice0X96/sqrtPrice1X96`; `getValue` returns
     and `getLiquidityForValue` returns `(sqrt0, sqrt1, sqrtQuote)` instead of Q96 prices; the only
     consumer of those returns is `V4Vault._sendPositionValue` (1361-1362, the V4LE-104 cap), which
     becomes two `mulDiv`s per leg. Hook/automator consumers use only `value` and
     `getPoolSqrtPriceX96` (unchanged signature) — grep: RevertHookBase.sol:93, RevertHookCallbacks.sol:77,
     RevertHookMigrationActions.sol:171/341, RevertHookAutoLeverageActions.sol:170, AutoLeverage.sol:318/389,
     Automator.sol:176.
   - Overflow domain: sqrt values ≤ 2^160 so `s_i · Q96 < 2^256`; `mulDiv(amount, s_i, s_q)` with
     `amount < 2^127` (settlement bound) reverts only if the quotient exceeds 2^256, i.e. a quote
     token 2^129× cheaper than the leg — not representable today either (`_netValues` comment 258-261).
   Alternatives: rational num/den carried to the end (two uint256 per price; cross-products need
   512-bit compare — more code, same result); "sqrt after scaling" alone (`sqrt(p·Q96)`) only fixes 1146.
   Reject a token at `setTokenConfig` if its sqrt price lies outside [MIN,MAX]_SQRT_PRICE (cheap sanity).
4. **Size**: V4Oracle only, net roughly neutral to +300 B (8 KB headroom). V4Vault −/+ ~20 B in
   `_sendPositionValue`. Interface change in `IV4Oracle` (getValue/getLiquidityForValue returns).
5. **Overlaps**: 509/511/512/1146 are one fix. Related consumers of `getPoolSqrtPriceX96`: 3896, 1376,
   6441/875 (planner) benefit from the better oracle tick but do not depend on it. V4LE-104/135/139
   regressions (`V4VaultLiquidationCap.t.sol`, `V4OracleChainlinkNormalization.t.sol`,
   `V4OracleExtremeTickValue.t.sol`, `V4OracleSqrtBoundary.t.sol`) must keep passing.
6. **Tests**: new `test/oracle/V4OraclePricePrecision.t.sol` on `test/oracle/support`: (i) 509 PoC shape
   — cross price 1.98 → oracle composition equals live composition, `maxPoolPriceDifference = 0` rejects
   a 1-bp deviation; (ii) 1146 — p = 3 case, value equals withdrawable amounts; (iii) 512 — both v3
   orderings, forward price in (1,2), TWAP and zero-window, `Mode.TWAP`; (iv) 511 — third-token quote in
   (1,2), `CHAINLINK_TWAP_VERIFY` at 200 bps; (v) fuzz: random tick in the full TickMath range for both
   tokens, assert `|getValue − exact(amounts·price)| ≤ 2 units` and `getPoolSqrtPriceX96` within 1 ulp
   of `sqrt0·Q96/sqrt1`; (vi) existing boundary tests above. No fork needed.

### V4LE-1454 [medium] per-token fee floors erase cross-currency legacy hook debt

1. **Status**: confirmed. `_netCurrency` (241-247) floors each leg at zero independently; `_netValues`
   (272-277) and `_netAmounts` (249-256, used by `getPositionBreakdown`) apply it per currency;
   `getLiquidityForValue` instead adds the full quote-denominated charge (306-310) and floors on the
   live payout (302-303). Admission (`getValue`) and liquidation sizing disagree. Reachable only with a
   carried `pendingProtocolFees` obligation: the CURRENT hook writes `pending` only when the remainder
   is zero (`takeProtocolFees`, RevertHookAutoLendActions.sol:187 reverts `ProtocolFeesUnsettled`
   first), so on the current hook `owed_i ≤ fees_i` always and the floor never bites; the state exists
   only for retained legacy-hook (pre-V4LE-72) positions priced through the legacy quoter
   (DeployBaseHookUpgrade.s.sol:227-228, 277-297) or pending migrated on remint (RevertHookTriggers.sol:276-285).
2. **Root cause**: a fixed cross-currency liability is netted per currency and saturated, so the part
   exceeding one leg vanishes instead of reducing the other leg.
3. **Fix**: aggregate the obligation in quote value in `_netValues`:
   `value = max(0, Σ(amount_i + fees_i)·p_i − Σ owed_i·p_i)`; `feeValue` keeps the per-currency netting
   (it is a fees-first quantity). Share the same computation with `getLiquidityForValue` (its `charge`
   already is the aggregate; derive `value` from it so the two paths cannot disagree). Keep the live
   per-currency funding floors (321-322). `getPositionBreakdown`: return gross amounts plus
   `owed0/owed1` (view-only interface change; no src consumer) rather than per-leg floored amounts.
   Interaction with 2985 below: the aggregate charge is the valuation half, the `HookChargeUnfundable`
   rework is the liquidation half.
4. **Size**: V4Oracle +~100 B; `IV4Oracle.getPositionBreakdown` signature change.
5. **Overlaps**: 2985 (same code, same legacy cohort); earlier V4LE-11/113/139. Does not touch 509-group
   except that `_netValues` is rewritten once for both (do them in the same PR).
6. **Tests**: extend `test/oracle/V4OracleFeeObligation.t.sol` with a mock quoter returning
   `owed0 > amount0 + fees0`: `getValue` must equal `value1 − (owed0 − amount0 − fees0)·p0/p1`, and
   `getLiquidityForValue(target = value)` must return full liquidity. No fork.

### V4LE-2985 [medium] full-fee funding guard blocks liquidation of legacy-hook collateral

1. **Status**: confirmed. `getLiquidityForValue` reverts `HookChargeUnfundable` when `live_i < c_i`
   (302-303) before any sizing, including the "all liquidity" return (305). The current hook can never
   produce `c_i > 0` (see 1454), so this guard is dead weight for the current hook and a lockout for the
   legacy deferring collector, whose `takeProtocolFees` capped the take at the principal released and
   carried the rest. `borrow` on a retained old-hook loan still works (`_checkHookAllowed` runs only on
   create/remint, V4Vault.sol:563/579), so the vault keeps admitting debt it may not be able to liquidate.
2. **Root cause**: the oracle encodes one collector semantics (strict, revert-on-unfunded) for every
   quoter, while the legacy quoter represents a deferring collector.
3. **Fix (answers (f))**: rework the guard rather than add `legacyFeeDeferral`. Replace the revert with
   "unfundable charge ⇒ return `state.liquidity` (total liquidation)": for a deferring hook the unlock
   succeeds and defers; for a strict hook the unlock reverts exactly as the early revert did (no
   regression, same lockout, and that state is unreachable on the current hook). Keep the partial-removal
   funding floors (321-322) for `live_i ≥ c_i`. Combine with 1454's aggregate value so the
   unfundable remainder is already deducted from `value`. A per-hook flag is only needed if the team
   wants to keep the early revert for strict hooks; it would be an oracle mapping set next to
   `setHookFeeQuoter` (~80 B) — I would not add it. The judge's "admin action ⇒ low likelihood" does not
   change the fix: the upgrade script creates this cohort on purpose.
4. **Size**: V4Oracle −~30 B (delete revert) or +~80 B with flag.
5. **Overlaps**: 1454 (same function); Codex/PR #45 note at 298-301 to be rewritten.
6. **Tests**: `V4OracleFeeObligation.t.sol`: quoter with `owed1 > 0`, `live1 == 0` → `getLiquidityForValue`
   returns full liquidity and no revert; vault-level: `test/vault/V4VaultLiquidationCap.t.sol` base with a
   deferring mock hook — liquidation completes and the deferred remainder stays pending. The reporter's
   legacy-source PoC is a useful one-off local run, not a CI test.

### V4LE-95 [medium] remints bypass post-sequencer recovery

1. **Status**: confirmed. `validateRiskChange` (141-144) calls `validateBorrow` only when the stale
   risk score strictly increases; `transform` (V4Vault.sol:697, 738-740) measures `riskBefore` on the old
   token and the final score on the replacement, both at stale prices; `validateBorrow` (146-154) is the
   only path that runs `_requireRecoveredToken` (184-195). V4Utils `CHANGE_RANGE` swaps via a
   caller-supplied route and refunds leftovers to `instructions.recipient`. Triage rejected it as
   improbable; the judge kept Medium.
2. **Root cause**: "risk not increased at stale prices" is used as a proxy for "no new risk", but a
   remint can change the collateral's asset composition at equal stale value.
3. **Fix**: gate on structure, not on the score: during recovery a debt-bearing transform that
   REPLACES the token must satisfy `validateBorrow`. Without a remint the composition of a fixed range
   cannot flip (the v4 pool is within the band of the stale sources, so re-adding to the same range yields
   the same one-sidedness), and any extraction lowers value → score up → existing guard. Implement as
   `validateRiskChange(tokenId, quote, debtShares, previousRisk, bool reminted)` with the vault passing
   `tokenId != newTokenId`; oracle: `if (debtShares != 0 && (reminted || score > previousRisk))
   validateBorrow(...)`. Alternative (reporter): unconditional `validateBorrow` when `debtShares != 0`,
   which blocks deleveraging/AUTO_EXIT during the window — V4LE-37 deliberately kept those live.
   Interaction: the hook's AUTO_RANGE on a debt-bearing vault position during the recovery window now
   fails in `transform` and consumes its trigger (`_handleAutoRange`, RevertHookExecution.sol:129-149);
   the hook-side root-cause fix for that sink (hook area, 307/3663) should make
   `_tryOracleTickBounds` defer while `validateBorrow` would fail, or `transform` should surface a
   distinguishable error so the hook re-arms.
4. **Size**: V4Oracle +~30 B, V4Vault +~15 B, `IV4Oracle.validateRiskChange` signature change (append
   a bool; no storage).
5. **Overlaps**: 2047/551/1708/6543 (hook remint state), 132 (vault remint path), 3896 (route pool
   window during recovery).
6. **Tests**: extend `test/oracle/V4OracleRecovery.t.sol` (sequencer fixture) with a vault `transform`
   through a mock transformer that remints at equal mock value: must revert `SourceNotRecovered`; a
   same-token repay-transform must pass. Reporter's fork PoC is optional (archive RPC).

---

## Vault findings

### V4LE-15 [high] cross-token liquidation reentrancy via native payout

1. **Status**: confirmed. Lock is per token (908-915, `_checkNotLiquidating` 1436-1440). Order in
   `liquidate`: reserve handling (950-954) → `liquidatingTokenId` (956) → debt removal (963-968) →
   `_sendPositionValue` (971): removal to the vault (1343-1345), then `_payLiquidationProceeds(currency0)`
   before `currency1` (1373-1374); the liquidator share is a raw native push `currency.transfer`
   (1387, v4 `CurrencyLibrary` = `call` with all gas); owner remainders are WETH-wrapped (1391-1394).
   During the currency0 callback the currency1 proceeds (`received1`) sit in the vault's balance, so a
   nested `liquidate(Y)` reads them as reserves in `_getBalanceAndReserves` (1319-1328) and
   `_handleReserveLiquidation` (1495-1528) skips the write-down. Answer to (c): this `currency.transfer`
   is the vault's only raw native push (grep of V4Vault/V4VaultPositionActions/LiquidationEscrow);
   `receive()` (1767) takes PoolManager's native settlement. The existing test
   `test_Liquidate_ReentrancyOnNativeRecipientFailsWhilePositionManagerIsLocked` (V4Vault.t.sol:1087)
   re-enters on the SAME token only.
2. **Root cause**: in-flight removal proceeds are indistinguishable from reserves in the balance-derived
   accounting, and an untrusted callback runs while they are in flight.
3. **Fix (subset)**: (i) global liquidation lock `if (liquidatingTokenId != 0) revert Reentrancy()` at 913
   — closes the demonstrated path, costs nothing; (ii) pay the liquidator's native share LAST (after the
   ERC20 leg and both remainders) so the callback observes fully settled state; this also removes the
   residual "nested withdraw/borrow sees in-flight cash" window (those are per-token guarded too). With
   (i)+(ii) no transient accounting is needed. (iii) WETH payout of the liquidator share is a policy
   option (consistent with owner remainders; the shipped `FlashloanLiquidator` has no `receive()`, so it
   cannot take a native share anyway), but it changes liquidator UX; not required. Excluding in-flight
   proceeds from `_getBalanceAndReserves` via transient storage is the heavy alternative — not needed.
4. **Size**: V4Vault −10 B (lock) + ~40 B (reorder). No storage change.
5. **Overlaps**: 2147/538/3410/2808 (native payout callbacks on the hook side, same class); 1214 (reserve
   write-down arithmetic). Global lock also hardens 1121's pre-liquidation drip call.
6. **Tests**: `test/vault/support/V4VaultLocalBase.sol`: reporter's two-loan setup (X native/asset
   standard branch, Y reserve branch) with a recipient that nests `liquidate(Y)`: must revert
   `Reentrancy`; control sequential run writes `lastLendExchangeRateX96 < Q96`. Add an invariant to
   `test/vault/invariants`: after any liquidation `lent ≤ balance + debt`.

### V4LE-94 [medium] interest erased by temporary donation

1. **Status**: confirmed. `_calculateGlobalInterest` (1552-1576) samples `balance` from
   `_getBalanceAndReserves` (1565 → `balanceOfSelf` 1324) and applies the rate to the whole elapsed
   interval; `_repay` checkpoints (1248) BEFORE the zero-shares no-op return (1275-1277) — the comment
   about "pure no-op" is true for the quota only. Any state-changing call (a 1-wei `deposit`) persists the
   checkpoint equally; `_updateGlobalInterest` is once per timestamp (1540), so a same-block `borrow`
   re-uses the manipulated rates.
2. **Root cause**: utilization is derived from the live ERC20 balance, which is attacker-writable, instead
   of from the vault's own accounting.
3. **Fix (answers (b), with 270)**: derive cash from accounted lender-side state, never from balance:
   `lent = totalSupply·oldLendRate/Q96; cash = lent > debt ? lent − debt : 0;` then
   `getRatesPerSecondX64(cash, debt)`. Identity today is `balance + debt = lent + reserves`, so this
   equals the current sample minus reserves and minus unsolicited surplus; donations and in-flight
   proceeds (15) no longer move the rate; a written-down vault (`lent < debt`) reads 100% utilization.
   No tracked-cash checkpoint storage is required because every state change already checkpoints first.
   Side effect: reserves no longer dilute utilization (rates slightly higher at equal balance) — policy
   acceptable, arguably correct. Interaction with the bootstrap floor and `_settledLentAssets`: none
   (interest uses `lent`, not settled supply). Keep `_repay`'s early return but it is no longer a
   distinct vector.
4. **Size**: V4Vault −~20 B (drops one `_getBalanceAndReserves` call).
5. **Overlaps**: 2224 (donation inflates action swap, hook side, same donation class); 270 (same
   checkpoint model); 15 (balance-derived reserves).
6. **Tests**: `test/vault/V4VaultAuditFixes.t.sol`: transfer assets directly, call `repay(0-debt id)`,
   assert exchange-rate deltas equal the no-transfer run; same-block borrow-back leaves debt at the honest
   value. No fork.

### V4LE-270 [medium] lender withdrawal leaves borrowing quota based on departed supply

1. **Status**: confirmed. `dailyDebtIncreaseLimitLeft` is sized once per UTC day
   (`_resetDailyDebtIncreaseLimit` 1652-1659, `_calculateDailyLimit` 1661-1669 on `_settledLentAssets`
   1634-1639); `_withdraw` (1209-1245) only nets `dailyLendNetInflow` (1241-1242) and restores the lend
   allowance (1239); the debt quota is untouched. The concentration cap already follows supply at once
   (1623), the daily quota does not. Triage rated Low; listed Medium.
2. **Root cause**: the daily debt quota is a snapshot, while its base (settled supply) can shrink within
   the day.
3. **Fix**: on every settled-supply reduction, cap the remaining quota at what a fresh day would grant —
   the pattern already used after a socialized liquidation for the lend allowance (1520-1526): in
   `_withdraw`, after the burn, `allowance = _calculateDailyLimit(newLendRate, dailyDebtIncreaseLimitMin,
   MAX_DAILY_DEBT_INCREASE_X32); if (dailyDebtIncreaseLimitLeft > allowance) dailyDebtIncreaseLimitLeft =
   allowance;`. The bootstrap floor (`dailyDebtIncreaseLimitMin`) is preserved inside
   `_calculateDailyLimit`. This ignores debt already issued today (total issuance can reach old-used +
   new allowance), which is acceptable; the exact variant (store `dailyDebtIssued`, recompute
   `allowance − issued`) needs a new storage slot and ~120 B. Only cap when the withdrawal actually
   touched settled supply (`assets > inflow`) to avoid shrinking the quota on same-day round trips.
4. **Size**: V4Vault +~40-60 B. No storage (cap variant).
5. **Overlaps**: 94 (checkpoint model), 132 (settled-supply cap drift), V4LE-122/127 (Scan #2 ledger).
6. **Tests**: `test/vault/V4VaultTemporaryDepositCap.t.sol` — reporter's deposit/borrow/withdraw/borrow
   sequence: second borrow reverts `DailyDebtIncreaseLimit`; a same-day deposit-withdraw round trip does
   not shrink the quota. No fork.

### V4LE-132 [medium] remint re-runs per-token debt cap on unchanged debt

1. **Status**: confirmed. `_handleErc721Received` replacement branch (568-588): `_cleanupLoan(old)` (584,
   1431-1434) subtracts, then `_updateAndCheckCollateral(new, …, 0, debtShares)` (587) takes the increase
   branch (1603-1610) and runs `_checkTokenDebtLimit` (1615-1626) on the token's whole debt against
   `_settledLentAssets`, which a withdrawal lowers at once. Reached by V4Utils `CHANGE_RANGE`,
   `AutoRange.executeWithVault` and the hook's AUTO_RANGE (which has already removed the triggers,
   RevertHookExecution.sol:139 → `HookActionFailed`, triggers lost). Triage rated Low; listed Medium.
2. **Root cause**: a debt move is coded as a fresh admission.
3. **Fix**: reporter's change is right: snapshot the old position's two tokens before `_cleanupLoan`, then
   add the shares to the new tokens and run `_checkTokenDebtLimit` only for a token the old position did
   not hold (new exposure). Implementation: a `_moveCollateral(oldTokenId, newTokenId, shares, rate,
   lentAssets)` helper so `_updateAndCheckCollateral` stays as is. Reporter measured +154 B. Cheaper
   variant (~+60 B): skip the cap entirely on remint (a pair change is rare and still bounded by the
   global/debt-budget checks at the next borrow) — but a transform into a different pair should be
   checked, so prefer the token-diff version. Document in the V4LE-77 policy that remints are not
   admissions.
4. **Size**: V4Vault +~150 B. No storage change.
5. **Overlaps**: 95 (same remint branch — do together), 2347 (unlimited remints per tx, hook), 2047/551/1708
   (hook remint state), trigger-consume sink (307/3663).
6. **Tests**: reporter's six-case PoC shape on `BaseTest` + `MockV4Oracle` (`test/vault/V4VaultHook.t.sol`):
   after a lender withdrawal pushes a capped token above its cap, a same-pool `CHANGE_RANGE` succeeds,
   a remint into a new pair is still capped, the hook AUTO_RANGE remints with triggers re-armed. Keep
   `V4VaultTemporaryDepositCap.t.sol` and `V4VaultAbsoluteDebtLimit.t.sol` green. No fork.

### V4LE-1214 [medium] exchange-rate minimum resolution

1. **Status**: confirmed. `_handleReserveLiquidation` nonterminal branch (1513-1516):
   `(totalLent − missing) · rate / totalLent` floors; with `rate == 1` and `missing == 1` it writes 0 while
   `totalLent − 1` survives. `_deposit` refuses a zero rate (1172-1174) but accepts any positive rate, so
   recapitalization at a degraded rate inflates `totalSupply` (1183) without restoring resolution.
   `maxRedeem` (415-429), `totalAssets` (344-347) and `_getBalanceAndReserves` (1327) then reclassify the
   surviving balance as reserves withdrawable by the owner (1024-1041).
2. **Root cause**: lender losses are represented only by repeated multiplication of a fixed-width index
   whose resolution is consumed by every recapitalization at a lower rate.
3. **Fix (answers (d))**: the smallest robust change is a deposit floor = "controlled migration mode":
   `MIN_LEND_EXCHANGE_RATE_X96 = Q96 >> 32` (lenders lost > 99.99999998%); `_deposit` reverts below it
   (withdraw, repay, liquidate stay live, so the vault winds down and is redeployed). Proof it suffices:
   with deposits only while `rate ≥ F`, shares minted ≤ cumulative deposits `A · Q96 / F`; the floor
   result is zero only if `survivor < A / F` raw units — with `F = 2^64` that is < 1 raw unit for any
   vault with lifetime deposits below 1.8e19 raw (1.8e13 USDC; for 18-decimal assets it is dust at
   5e-14 of a token). Separate lender-liability accounting or a rebase would touch every conversion in
   the vault (≫ 1 KB) — not realistic. Do not clamp the rate to 1 (reporter's caveat is right).
4. **Size**: V4Vault +~30 B, one constant, no storage.
5. **Overlaps**: 15 (write-down accounting), 94 (rate checkpoint). Supersedes nothing.
6. **Tests**: `test/vault/V4VaultLiquidationMath.t.sol`: drive the rate below the floor with two
   socialized losses, assert `deposit` reverts, `withdraw` works; invariant in `test/vault/invariants`:
   nonterminal branch never writes 0 while `totalLent − missing ≥ 1`.

### V4LE-2949 [medium] zero-debt transform runs getValue

1. **Status**: confirmed. `transform` ends with `_requireLoanIsHealthy(newTokenId, debt)` unconditionally
   (738-739 → `_checkLoanIsHealthy` 1671-1687 → `oracle.getValue(tokenId, asset)`), which for a pair not
   containing the vault asset loads the asset's own sources via `_quoteTokenPrice` (V4Oracle.sol:408-412)
   and can revert on staleness/deviation the hook's gate (`_tryOracleTickBounds`, pool currencies only)
   never saw. `decreaseLiquidityAndCollect` (859-860) has the same unconditional call. `getRiskScore`
   (136) and `validateRiskChange` (141-144) already short-circuit at zero debt.
2. **Root cause**: a trivially-true check (`value ≥ 0`) still executes a revert-capable valuation.
3. **Fix**: `if (debt != 0) _requireLoanIsHealthy(newTokenId, debt);` at 739 and at 860. The reporter's
   alternative (value in the pool's own currency at zero debt to keep the pool-deviation check) keeps a
   check that protects nothing at zero debt: the hook's swaps are bounded by its own oracle window, and
   `_checkHookAllowed` + `_migrateHookState` still run. Note `transform`'s own doc (664-668) already
   states the zero-debt check is trivially satisfied.
4. **Size**: V4Vault −~10 B.
5. **Overlaps**: trigger-consume sink (307/3663/392); 1925 (duplicate group).
6. **Tests**: `test/vault/V4VaultHook.t.sol`: zero-debt loan on a non-asset pair with a stale vault-asset
   feed — hook AUTO_EXIT via `transform` succeeds; same with debt reverts. No fork.

### V4LE-1121 [medium] liquidation before the auction drip

1. **Status**: confirmed. `liquidate` evaluates health at 940-944; the removal (1343-1345) runs the fee-first
   INCREASE(0) whose `beforeAddLiquidity` → `_notifyAuctionLiquidityChange` (RevertHookCallbacks.sol:86-93,
   240-252, 260-269) → `HookAuctionController.beforeLiquidityChange` (247-266) → `_dripAvailable` donates
   the vested proceeds; the DECREASE then collects them; `_sendPositionValue` caps the liquidator and hands
   the drip to the owner (1347-1369; `test/vault/V4VaultLiquidationDrip.t.sol`). `drip(PoolKey)` is public
   on both controllers (HookAuctionController.sol:328-331, HookLeaseController.sol:456-459, same signature,
   `nonReentrant`, own `unlock`); the hook holds the controller as `internal immutable`
   (RevertHookBase.sol:32) — no getter.
2. **Root cause**: eligibility is decided on a stale fee snapshot that the liquidation's own callback
   will refresh.
3. **Fix**: drip before the health check. Wiring without hook bytes: vault storage
   `mapping(address hook => address dripper)` (owner-set, append-only), and in `liquidate` for
   `key.fee == DYNAMIC_FEE_FLAG`: `try IDripper(dripper).drip(key) {} catch {}` ahead of 940. The
   controller's unlock does not re-enter the vault; place it after the global liquidation lock (15).
   Alternative: a `auctionController()` getter in `RevertHookViews` (core hook, +~45 B of the hook's
   ~70-135 B headroom — avoid). Also make `loanInfo` document that liquidatability is evaluated
   post-drip. Lease controller: same `drip` interface, same mapping.
4. **Size**: V4Vault +~150-200 B (mapping, setter, event, call). If the vault runs out of room, move
   `_payLiquidationProceeds`/`_tryTransfer` into `V4VaultPositionActions` (delegatecall sidecar, −~300 B).
5. **Overlaps**: 69 (duplicate group), 10/1942 (lease pacing), 783 (hook-owned swap skips auction
   checkpoint), 15 (ordering inside `liquidate`).
6. **Tests**: `test/vault/V4VaultLiquidationDrip.t.sol` base with a real `HookAuctionController` epoch:
   loan unhealthy by less than the borrower's vested share → `liquidate` reverts `NotLiquidatable`
   without a prior `drip`. No fork.

---

## Area summary

**Common root causes**
1. Representation: the oracle collapses every price to a Q96 integer at each stage (509/511/512/1146) and
   nets a cross-currency liability per currency (1454/2985). Both are "wrong intermediate
   representation" bugs.
2. Vault accounting keyed on the live balance instead of its own ledger (94, 15, and the reserve
   write-down in 1214).
3. Admission checks that run on non-admission events, or not at all: remint re-checks the token cap
   (132), remint skips recovery (95), zero-debt transform runs a valuation (2949), pool fee never
   checked (4), quota not re-based on supply drop (270).
4. Ordering inside `liquidate`: health check before the drip (1121), native callback before the ERC20
   leg (15).

**Recommended order (foundational first)**
1. Oracle sqrt-space pipeline (509/511/512/1146) — rewrites `_netValues`, so fold 1454's aggregate charge
   and 2985's guard rework into the same PR; interface change to `IV4Oracle` lands once.
2. Vault accounting: 94 (accounted cash), 15 (global lock + payout order), 1214 (deposit floor), 270
   (quota cap) — all small, no storage except none; one PR.
3. Vault admission/remint: 4 (fee bound), 132 (remint is not admission), 95 (remint during recovery →
   `validateRiskChange(reminted)`), 2949 (zero-debt skip) — one PR, touches `_handleErc721Received`,
   `transform`, `_checkHookAllowed`.
4. 1121 (drip registry) last: it is the only vault item needing new storage and the largest byte cost;
   re-measure V4Vault after 1-3 and move liquidation payout helpers into `V4VaultPositionActions` if
   needed.

**Decisions for the protocol team**
- Fee bound for collateral pools (4): constant 1% vs governance parameter; must be ≤ the oracle band.
  Also bound `normalLpFee` in the auction/lease controllers.
- Source-comparison tolerance in sqrt space (509-group): accept the ~bps^2/4 looseness or pay for the
  exact cross-product check.
- Utilization without reserves in the denominator (94): rates rise slightly at equal balance.
- Legacy deferring hooks (2985): accept "unfundable charge ⇒ total liquidation" for all hooks (my
  recommendation) vs a per-hook strictness flag.
- Lender-rate floor (1214): `Q96 >> 32` makes a vault deposit-closed after a > 99.99999998% loss —
  confirm the wind-down policy.
- Recovery gating of remints (95): accept that hook AUTO_RANGE on debt-bearing loans fails during the
  post-restart window; the trigger-consume fix on the hook side must treat this as "defer", not "consume".
- Liquidator native share as WETH (15 option iii): UX change; not required by the fix.

---

# Area: automators-controllers (f6d0fb4)

Scope: `src/automators/*`, `V4Utils`, `LeverageTransformer`, `Swapper`, `AutoLeverageLib`, `FlashloanLiquidator` (callback side), `HookAuctionController`, `HookLeaseController`, `HookOwnedControllerBase`, `AuctionArbExecutor`. All line numbers are from the worktree at f6d0fb4.

None of the contracts in this area are delegatecall sidecars or near EIP-170, except where a fix must touch the hook (noted per finding). `V4Vault` already offloads `decreaseLiquidity` to a `V4VaultPositionActions` sidecar (V4Vault.sol:78, :1418), so any vault-side bytes must be measured before merging.

---

## V4LE-62 - AutoExit compares `vault.asset()` literally; WETH-vault over native pool reverts `InvalidConfig`

**Status on f6d0fb4.** Confirmed. `AutoExit.execute` sets `state.lendToken = Currency.wrap(vault.asset())` (AutoExit.sol:179) and at :183-187 reverts `InvalidConfig` when the asset is neither pool currency and `debt > 0`. `_repayVaultDebt` (:314-317) returns early on the same literal test, and :334-337 `forceApprove`s `Currency.unwrap(state.lendToken)` and calls `vault.repay`, which pulls the ERC20 asset. The hook already has the alias: `RevertHookActionBase._lendCurrency` (:526-535) maps `weth` + native `currency0` to the native side, and `RevertHookViews.validateVaultPosition` (:18-28) admits exactly that shape into the vault. `AutoLeverage` (:164 `isThirdToken`) also compares literally but survives because `_routerSwap` handles the direct WETH<->ETH conversion through `NativeAssetLib` (Swapper.sol:86-89); it just forces an operator-supplied "swap" for a 1:1 wrap. Nothing in `configToken` (:353-385) warns at configuration time.

**Root cause.** The V4LE-49 fix ("treat WETH as the native alias") was applied under `src/hook/**` only; the standalone automators never got a shared lend-currency resolver.

**Fix.** Add `Automator._resolveLendCurrency(IVault, PoolKey) returns (Currency lendLeg, address repayAsset, bool inPool)` mirroring `_lendCurrency`; in `AutoExit` use `lendLeg` for all leg arithmetic (`_settleVaultDebt`, `_repayVaultDebt`, the `repayAfterSwap` test at :220-221) and, before `vault.repay`, `weth.deposit{value: repayAmount}()` when `lendLeg.isAddressZero()` (NativeAssetLib.wrapIfNative, :54-65). Leftover native then flows to the owner via the existing `_sendRemainingBalances`. Apply the same resolver in `AutoLeverage` so the native leg counts as the lend leg without a wrap "swap" (`_leverageDown` :340, `_leverageUp` :245/:253; borrowed WETH must be unwrapped like the hook does at RevertHookAutoLeverageActions.sol:118-120). Side effects: none on oracle/cursor; the vault's `repay` path is unchanged.

**Size/placement.** `Automator` + `AutoExit` (+`AutoLeverage`), standalone, ~200-300 B total. No hook bytes.

**Overlaps.** None in the list share the root cause; related to the hook's V4LE-49 fix (already in).

**Tests.** `test/automators/AutoExit.t.sol` (AutomatorTestBase, mainnet fork - the suite is already a fork suite): WETH-asset vault over the ETH pool, debt > 0, lower and upper trigger, with and without the repay route; assert debt repaid and native leftovers to the owner. Port the reporter's three PoC cases. Fork test needed (the base is fork-only).

---

## V4LE-228 - four non-saturating added-amount subtractions after the unconditional native SWEEP

**Status on f6d0fb4.** Confirmed. `Swapper._buildActionsForIncreasingLiquidity` (:156-160) appends `SWEEP(address(0), this)` whenever either currency is native, regardless of attached value. The hook's own encoder does it conditionally (`RevertHookSwapActions.modifyLiquiditiesWithPair` :58-61, `if (nativeValue > 0)`). Non-saturating sites: `V4Utils._swapAndMint` :797-798, `V4Utils._swapAndIncrease` :889-890, `AutoLeverage._leverageUp` :281-282, `AutoRange._mintNewPosition` :320-321, and additionally `AutoCollect` :240-241 (`compounded0 = amount0 - leftover0`), which the reporter missed. Saturating siblings: `LeverageTransformer` :174-175 and :702-703. `AutoLend` builds the same actions (:535, :558) but computes no added amount, so it is only affected by the SWEEP absorbing foreign ETH (benign: it is swept to the owner).

**Root cause.** The family rule from `docs/audit-handoff.md` ("the subtraction saturates") was implemented in `LeverageTransformer` only; the shared encoder sweeps the PositionManager's whole native balance, so a pre-call balance can rise across the add.

**Fix.** Both halves: (1) saturate at the five sites (`a > b ? a - b : 0`, the exact `LeverageTransformer` form); (2) make the SWEEP conditional in `Swapper` by passing the native value into `_buildActionsForIncreasingLiquidity` (all nine callers already compute it via `_getNativeAmount` / `balanceIfNative`). (2) alone is insufficient because an operation that does attach value still sweeps the foreign wei. `amountAddMin` checks keep working: a griefer parking more than the add consumes just hands that ETH to the victim.

**Size/placement.** `Swapper` (shared by all automators, `V4Utils`, `LeverageTransformer`, `FlashloanLiquidator`), `V4Utils`, `AutoLeverage`, `AutoRange`, `AutoCollect`; small (<100 B per contract). No hook bytes.

**Overlaps.** 194 (foreign ETH in PositionManager SWEEP underflow on the hook side) is the same vector against the hook's own accounting; fix them with one shared policy. 2224 (donation inflates action swap) shares the whole-balance model.

**Tests.** `test/vault/transformers/V4UtilsSimple.t.sol` (local, no RPC): the reporter's `PmEthParker` + one-sided position probe for increase and mint; `AutoLeverage.t.sol` / `AutoRange.t.sol` / `AutoCollect.t.sol` (fork bases) one case each with 1 wei parked. No new fork suite needed for the V4Utils case.

---

## V4LE-581 - AutoLend owner zeroes `maxRewardX64` while lent, force-exits fee-free

**Status on f6d0fb4.** Confirmed. `forceExit` reads `positionConfigs[tokenId].maxRewardX64` at exit (AutoLend.sol:392-397); `configToken` (:573-610) checks ownership, zones and share-token pools but not `lendStates[tokenId].shares`. `withdraw` caps `params.rewardX64 <= config.maxRewardX64` (:274-277) against the same mutable field, so the owner can also force the operator's residual withdraw to 0 (or deactivate and use `forceExit`, :261-263). `LendState` (:56-61) carries `lentToken, shares, amount, vault` but no rate.

**Root cause.** The yield-fee rate is read from owner-mutable config at exit instead of being fixed when the lend cycle starts.

**Fix.** Reporter's recommendation is right: add `uint64 rewardX64` to `LendState`, set from `config.maxRewardX64` in `deposit` (:229-231), charge it in `forceExit` and use it as the cap in `withdraw` (`params.rewardX64 <= state.rewardX64`). Keep `configToken` callable while lent (widening withdraw zones mid-lend is legitimate); a changed `maxRewardX64` applies to the next deposit only. Do not take the "block configToken while lent" alternative. Note `_principalFor` and the `fullyRedeemed` residual branch (:339-348) keep `rewardX64` on the residual state automatically because only `shares`/`amount` are rewritten.

**Size/placement.** `AutoLend` only, one storage field in a non-upgradeable standalone struct, <100 B.

**Overlaps.** 45 (same contract, residual lend state) - land both in one `AutoLend` change set. 3 (hook AutoLend partial maxRedeem) is the hook twin of the residual logic, not of this fee issue.

**Tests.** `test/automators/AutoLend.t.sol` next to `test_ForceExitChargesProtocolFeeOnYield`: deposit at 10%, owner sets 0 (and separately sets 50%), `forceExit` charges 10%; `withdraw` with `rewardX64` above the recorded rate reverts `ExceedsMaxReward`. Local (BaseTest + MockERC4626Vault), no fork.

---

## V4LE-842 - standalone AutoRange remint strands a separately armed AutoExit on a vault loan

**Status on f6d0fb4.** Confirmed. `AutoRange.executeWithVault` (:96-101) enters `vault.transform`; `_finalizeRangeChange` (:235-247) sends the new NFT to the vault (replacement via `onERC721Received` -> `_handleErc721Received` :567-587) and copies only AutoRange's own `positionConfigs`. `V4Vault.transform` carries the approval of `msg.sender` only (:711-713) and runs `_migrateHookState` (:717, :1726-1737), which is limited to the pool hook (`IRemintMigrationHook.migrateVaultPosition`). `transformApprovals` is a per-(owner, tokenId, target) `mapping` (:209) and cannot be enumerated, so nothing can carry a second automator's approval, and `AutoExit.configToken` (:353-385) is owner-only, so neither the operator nor AutoRange can re-arm it. The judge grouped #6178 here too (AutoLend `deposit` drains a non-vault NFT, AutoExit reverts `NoLiquidity`); that case has no remint and no vault, so no remint mechanism fixes it.

**Root cause.** Automation state is keyed by tokenId in each standalone automator and in the vault's approval map, and only the executing transformer and the pool hook are told about a replacement.

**Fix / answer to (a).** There is no general mechanism today. Two viable designs: (1) *Generalise the hook path*: V4Vault keeps an enumerable `approvedTargets[owner][tokenId]` (push on `approveTransform(true)`, swap-remove on false, cap ~8); on remint it copies every approval to `newTokenId` and calls `IRemintListener(target).migrateVaultPosition(old, new)` on each allowlisted target other than the executing transformer, with the same binding the hook uses (`vault.transformedTokenId() == new && transformOriginTokenId() == old`, RevertHookMigrationActions.sol:110-140). `Automator` gets the `onlyVault` entry with a virtual `_migrateConfig(old,new)` per automator. A listener revert fails the transform, same policy as the hook. (2) *Refuse*: with the enumerable list the vault can instead revert when any other approved target exists; that blocks every AutoRange remint for users who also armed AutoExit, which is the common pairing, so (1) is preferable. Without the list neither option is possible, so "accept + document like `AUDIT-ACCEPTED-NONVAULT-REMINT-AUTOMATION-LOSS`" is the only zero-cost alternative. #6178's non-vault case needs a separate policy: either AutoLend `deposit` refuses an NFT with an active AutoExit config (cross-contract read) or it is documented.

**Size/placement.** V4Vault (medium, ~300-400 B - the vault is near its limit, measure), `Automator` + each automator (small). No hook bytes; the hook keeps its existing entry.

**Overlaps.** 551 (remint loses per-token approval), 45, 2047, 1708, 2347 all sit on the remint path; design (1) is the natural place to fix 551 as well.

**Tests.** `test/automators/AutoRange.t.sol` `test_ExecuteWithVault` variant with AutoExit configured+approved on the same loan; assert AutoExit config and approval exist on `newTokenId` and `executeWithVault(newId)` succeeds. Local BaseTest version of the reporter's PoC is enough; no fork.

---

## V4LE-6031 - AutoLeverage deleverage band ignores swap cost (standalone side)

**Status on f6d0fb4.** Confirmed, and the earlier "band needs no change" conclusion was wrong. `_leverageDown` sizes the removal with `AutoLeverageLib.repayAmountToTarget` (AutoLeverage.sol:300-302, lib :111-130), which solves `(D-R)/(C-R*C/F) = t` assuming the removed value `R` reaches the vault one-for-one; the only cost-aware term is `_quoteConservativeLendValue` on collected fees (:305-307). `_execute` then requires `landsWithinTolerance` (:210-212, lib :85-99): `ratioAfter <= t + threshold`.

**Re-derived math (answer to b).** With `f = C/F`, non-lend share `w` of the removal and conversion cost `s`: repaid = `R(1-sw)`, so `ratioAfter = t + s*w*R/C'`. Near liquidation (`D ~ C`): `R = C(1-t)/(1-tf)` and `C' = C(1-f)/(1-tf)`, hence `R/C' = (1-t)/(1-f)`. For `t = 0.7, f = 0.9` that is 3x; a 1% pool fee plus impact (`s ~ 1.2%`, `w ~ 1` once the position is mostly the non-lend token) overshoots by ~360 bps against a 100-200 bps band. For `f = 0.775`, `R/C' = 1.33`, ~160 bps. So an honest, full-swap deleverage structurally fails exactly when the loan is near liquidation; retries are deterministic (removal is sized on-chain), and `vault.transform` rolls everything back (`TransformFailed`). The reporter's PoC numbers (9673 / 9868 bps starting ratios) match.

**Fix.** Prefer sizing over loosening the postcondition: in bounded mode (`maxSwapSlippageBps < 10000`) gross up the planned repayment by the owner's own cost bound, `repayAmount = repayAmount * 1e4 / (1e4 - maxSwapSlippageBps)` (ignore `w`; `w <= 1` only over-removes, and landing below target is explicitly allowed, lib :82-83). Since the oracle floor in `_routerSwapWithSlippageCheck` already forces realised cost `<= maxSwapSlippageBps`, the honest landing is then `<= t` and the band keeps rejecting partial swaps/diverted output (the two existing negative tests still fail for the same reason). In 10000 mode nothing bounds `s`, so use a documented constant (e.g. 300 bps) for the gross-up, or the reporter's debt-space tolerance `(D - D') >= planned*(1 - 300 bps)`; this is a team decision (10000 mode is "operator-trusted" per Automator.sol:160-163). Over-removal that exceeds the position caps at full liquidity and lands at zero debt, already valid (V4LE-149). The hook's `_decreaseLeverage` (RevertHookAutoLeverageActions.sol:163-183) has the identical cost-free sizing; it passes `improvesTowardTarget` (:70-77) so it never reverts, but it lands above target and then re-centres `autoLeverageBaseTick` (:84-86), leaving the loan over-levered until the next 10-spacing move (judge's #3363). Hook side should gross up by the known on-chain costs (pool LP fee + `hookFeeController.swapFeeBps(poolId, AUTO_LEVERAGE)`), ~60-100 B in the auto-leverage sidecar (the hierarchy doc notes it has little room; moving `AutoLeverageLib` to an external linked library is the lever if needed).

**Size/placement.** `AutoLeverage` (standalone, small) + optionally `AutoLeverageLib`; hook sidecar as above.

**Overlaps.** 829 (deleverage sub-minimum residual debt) and 2047 touch the same function; 3769 (fee gross-up rounds down) is the analogous sizing error on the fee side.

**Tests.** `test/automators/AutoLeverage.t.sol` (fork base): a near-liquidation deleverage on the 1% tier at 100 bps band must pass and land `<= target + band`; keep `test_RevertWhenLeverageDownDivertsPartOfSwapOutput` / `...SwapsOnlyPartOfRemovedTokens` green. A hook twin in `RevertHookDeleverageCarriedFees.t.sol` (local) asserting the hook lands within fee-rounding of target.

---

## V4LE-45 - tagged partial AutoLend withdrawals drop AUTO_EXIT on the second remint (standalone side)

**Status on f6d0fb4.** Confirmed. `withdraw` redeems `_redeemableShares` (:246-250) and keeps the residual lend state and config on the old token (:339-358); each withdraw may forward a tag naming `params.tokenId` (`_checkRemintClaim` :230, Automator.sol:195-206) into `_mintOneSidedPosition` (:328-338). The hook's `_migratePositionState` moves (not copies) the config and leaves the old token `MODE_NONE`; the second tagged mint hits the `isNone -> return` at RevertHookMigrationActions.sol:306-307 and succeeds silently. The standalone AutoLend config is copied to every replacement (:353), so the operator's follow-up withdraw works, which is why nothing surfaces.

**Root cause.** One-to-many partial redemption is fed into a one-to-one, move-semantics migration, and the standalone side cannot tell whether the claim was honoured.

**Fix (standalone half).** Record `reentryTokenId[oldTokenId]` after a tagged partial remint. On later partial withdraws, run `AutoLendLib.planOneSidedReentry` against the recorded replacement's ticks first and, when it says `addToExisting`, increase that replacement (same hookData, no tag needed: the hook config already lives there). Only when the range no longer fits mint a new NFT, and then forward the claim naming the *recorded replacement* (the token carrying the config), which requires `_checkRemintClaim` to accept `reentryTokenId[tokenId]` as well as `tokenId`, and requires the hook half (other agent) to support copy-from-live-source instead of move-from-drained (`_migrateMintedPosition` currently requires the old token drained, :227-251). Minimum standalone-only change if the hook stays as is: never forward a tag on a non-final partial remint that mints a second replacement (revert with a clear error so the operator chooses an untagged, visibly unprotected mint rather than a silently unprotected one). Policy decision for the team.

**Size/placement.** `AutoLend` + `Automator` (small, one mapping). Hook half: migration sidecar.

**Overlaps.** 3 (hook AutoLend partial maxRedeem - same residual model), 1708, 2347 (remint plumbing), 581 (same contract).

**Tests.** `test/automators/AutoLend.t.sol` with `LimitedRedeemERC4626Vault` (already in `test/automators/utils`) and the RevertHook stack from `test/hook/RevertHook.t.sol` as the reporter did: two capped tagged withdraws, both tranches carry `MODE_AUTO_EXIT`. Local, no fork.

---

## V4LE-3197 - FlashloanLiquidator callback unauthenticated (helper side)

**Status on f6d0fb4.** Confirmed. `uniswapV3FlashCallback` (FlashloanLiquidator.sol:96-150) has no origin or data binding (the accepted-risk note at :97-100 covers stray balances only), decodes caller-supplied `FlashCallbackData`, calls `data.vault.liquidate` (any address), pays `liquidationCost + fee0 + fee1` of `data.asset` to `msg.sender` (:124) and sweeps the whole `swap*.tokenIn` and `asset` balances to `data.liquidator` (:128-148). During an honest callback the helper holds the entire liquidation payout while `_routerSwap(data.swap0/1)` (:120-121) runs third-party code; the hook's mid-walk native leftover send and the PositionManager subscriber are the re-entry vehicles (other agent). `liquidate()` (:64-94) only enforces the V4LE-97 owner check; V4Vault's `liquidatingTokenId` guard does not help because the forged frame names a no-op vault.

**Root cause.** The helper is stateless by design, so nothing ties a callback frame to the `flash` it issued.

**Fix.** Bind the callback with transient storage: in `liquidate`, `tstore(POOL_SLOT, flashLoanPool)` and `tstore(DATA_SLOT, keccak256(data))`; in the callback, require `msg.sender == tload(POOL_SLOT) && keccak256(callbackData) == tload(DATA_SLOT)`, then clear both slots *before* `vault.liquidate` so a nested frame (same or forged data) fails. Make `liquidate` `nonReentrant` as well (nested honest liquidations are not a use case). Remove the accepted-risk note. The project already uses this pattern (`V4Vault._TRANSFORM_ORIGIN_SLOT`, V4Vault.sol:204-206). Stray-balance recovery stays possible through any later honest callback. Side effects: none on vault accounting.

**Size/placement.** `FlashloanLiquidator` only, ~150 B. No hook bytes (the hook-side vehicle fix is separate).

**Overlaps.** 15, 2147, 538, 3410 (native payout / mid-walk re-entry vehicles) - those close the door the attacker enters through; this closes the room. 2808 (payout callback leaves PoolManager credit).

**Tests.** Extend `test/vault/FlashloanLiquidatorSelfLiquidation.t.sol` (`V4VaultLocalBase`, local): a mock v3 pool that performs the real callback; (1) direct `uniswapV3FlashCallback` call reverts, (2) a malicious router in `swapData0` re-entering with forged data reverts and the honest flow still pays the liquidator, (3) a callback from a different pool address reverts. Port the reporter's local `F1FlashLiquidatorTheft.t.sol` case A. Fork variant optional.

---

## V4LE-10 - lease exit at a raised price sets the bucket pace

**Status on f6d0fb4.** Confirmed. `_addPending` (HookLeaseController.sol:1028-1044) computes `pace = _rentPerSecond(config, state.price) * dripHorizonSeconds` and ratchets `pendingReleasePerHorizon` upward; it only resets when the bucket drains (:1112-1115) or is swept (:717). `_settleMinimumRent` (:989-994) parks `minimumRentRemaining`, fixed at install from the *entry* price (:357-364), but with the *current* price; `setPrice` (:400-433) raises the price with an immediately refundable deposit and `exitLease` (:435-454) runs right after. Release is `min(pace, pending) * elapsed / horizon` (:1097-1104), so once `pace >= pending` the bucket drains at `pending*elapsed/horizon`, breaking the rent-rate bound that `testPendingSliceIsBoundedByRentRateNotByAggregate` (test :911-966) pins.

**Root cause.** The pace is derived from a mutable price, not from the rate the parked amount accrued at.

**Fix.** The reporter's cap is correct and sufficient on its own: `pace = min(pace, pendingReleasePerHorizon + amount)`. For honest buckets it is a no-op (the release already uses `min(pace, pending)`, and the sum of contributions is `pending`), while a contribution can never raise the pace by more than itself. Combine with 1942 below.

---

## V4LE-1942 - lessee parks every throttle window's rent

**Status on f6d0fb4.** Confirmed. `_settleAccrualForLeaseAction` (:1005-1019) delivers directly only when unthrottled; inside a window it `_addPending`s the accrued slice. Swaps/liquidity touches inside a window do not accrue at all (`_accrueAndDrip` :1072-1075 returns before `_accrue`), so their rent is delivered fresh at the next unthrottled touch, but a 1-wei `fundRent` (:372-388) at `lastDripTime + minDripSeconds - 1` advances `lastAccrualTime` and parks `minDripSeconds-1` seconds of rent every window; the bucket converges to ~`(m-1)/m` of a horizon of rent and is paid to later LPs. `testLeaseActionDeliversAccruedRentBeforeLPRemoval` (test :1030-1056) covers only the unthrottled branch.

**Root cause.** The "at most minDripSeconds of rent" bound is per action, and lease actions are the one touch type that both accrues and can be repeated inside a window.

**Combined change for 10 + 1942 (answer to c).**
1. Add `uint128 throttledRent` to `PoolLeaseState` (no delegatecall layout constraint; new deployment).
2. Throttled branch of `_settleAccrualForLeaseAction`: `state.throttledRent += _accrue(...)` instead of `_addPending`.
3. `_accrueAndDrip`: `fresh = state.throttledRent` (zeroed) `+ _accrue(...)` (the executor check still gates only the new accrual, so a post-exit remainder is delivered).
4. Termination paths (`exitLease`, `_evictInsolvent`, `buyout`) run `_settleMinimumRent` while `state.price` is still set: fold `throttledRent` into that `_addPending` so a post-exit remainder is never parked later with `price == 0` (which would give pace 0 and a bucket that cannot drain).
5. `_addPending`: cap the pace raise by the contribution (`pace <= pendingReleasePerHorizon + amount`).
6. `configurePool` clean-state check (:567) and `sweepPendingDonation` (:689-720) include `throttledRent`; expose it in `getPoolLeaseState`.

Existing tests that pin current behaviour and must stay green: `testPendingSliceIsBoundedByRentRateNotByAggregate` (pace stays exactly `rps*horizon` under the cap), `testActionParkedBucketGetsItsOwnClock` (exit after a 3-horizon gap is unthrottled, still parks via `_accrueAndDrip`), `testTinyBucketDrainsUnitByUnitNotAtOnce`, `testLeaseActionDeliversAccruedRentBeforeLPRemoval`, `testDepartingLPCollectsAccruedRent`, `testProtocolFeeSurvivesFragmentedAccruals` (per-second `fundRent` slices: fee split happens in `_chargeRent`, unchanged), `testSameTransactionLeaseChargesMinimumRent`, `testFuzzLeaseExitCreditsElapsedRentTowardMinimum`, `testImmediateEvictionCannotRefundMinimumRent`, `testConfigureRequiresCleanState`, `testSweepRequiresWindDownAndVacancy`, `testSetPriceRaiseAndLower`, `testFundRentExtendsPaidThrough`.

**Size/placement.** `HookLeaseController` only, medium (~250 B). `HookAuctionController` is not affected by either (its pace is `totalDrip` of a materialised epoch, :823-836, not price-derived, and it has no lease actions).

**Overlaps.** 238 (protocol fee dilution by waiting after deactivation) and 352 (zero-duration fee window) are lease-controller siblings; 783 relies on the same "every topology change is a touch" invariant.

**Tests.** New in `test/hook/HookLeaseController.t.sol`: the reporter's `testPaceRatchetViaExit` (10) and `test_perWindowParkingStarvesLPsAndPaysTheLessee` (1942) as regressions; plus "post-exit throttled remainder reaches LPs / drains". Local, no fork.

---

## V4LE-1137 - `bidNext` silently moves a stale bid into a later epoch

**Status on f6d0fb4.** Confirmed. `bidNext` (HookAuctionController.sol:276-324) calls `_syncPool` (:756-795), which promotes `next` and `delete`s it on a one-epoch rollover (:772-778), then reads the now-empty `state.next`, validates `amount >= openingBidReserve` and stores the caller's pre-boundary amount as the bid for `activeEpoch + 2`; `BidPlaced` reports the later epoch (:323). `minNextBid` is rollover-aware (:695-704) but a quote taken before the boundary is still valid calldata. No bidder-side cancel exists; funds leave the slot only by outbid, `setBiddingEnabled(false)` refund, or materialisation.

**Root cause.** The bid carries no epoch identity, so the target is whatever `_syncPool` produces at inclusion time.

**Fix.** Reporter's design: `bidNext(key, executor, uint64 expectedEpoch, amount)`; after `_syncPool`, `if (expectedEpoch != state.activeEpoch + 1) revert StaleEpoch(expected, actual)`; add `nextBidQuote(poolId) returns (uint64 targetEpoch, uint256 minBid)` (rollover-aware like `minNextBid`). Keep `minNextBid` for compatibility. The lease controller has no epoch concept, so nothing to mirror there.

**Callers to update (answer to d).** No `script/` or `docs/` caller; `AuctionArbExecutor.sol` never bids (it is the executor, not the bidder). Tests: `test/hook/HookAuctionController.t.sol` `_bid` helper :278 and direct calls at :473, :666, :1007, :1376, :1449, :1542, :1612, :1673, :1675 (10 sites); `test/hook/SwapGasProfile.t.sol:189`; `test/hook/invariants/HookAuctionControllerInvariants.t.sol:137` (handler; also uses `minNextBid` at :129 - switch to `nextBidQuote`); `test/automators/AuctionArbExecutor.t.sol:121`. Off-chain bidder tooling (none in repo) must pass the epoch.

**Size/placement.** `HookAuctionController` (~120 B) and its ABI; no hook bytes.

**Overlaps.** None sharing the root cause; interacts with 238/352 only through epoch timing.

**Tests.** Port the reporter's `testBidNextCrossEpochSilentlyTargetsLaterEpoch` inverted (expect `StaleEpoch`), plus a same-epoch happy path and an invariant-handler update. Local.

---

## V4LE-783 - hook-owned swap skips the auction checkpoint (controller side)

**Status on f6d0fb4.** Confirmed from the controller's viewpoint. Both controllers expose exactly two hook-facing entries, `beforeSwap(key, sender)` and `beforeLiquidityChange(key)` (IHookAuctionController.sol:14,19), both `onlyHook`, both syncing and dripping with a per-tx/timestamp memo (HookAuctionController.sol:204-270; HookLeaseController.sol:212-280). The hook calls them from `_beforeSwap` (RevertHookCallbacks.sol:67-68) and `_notifyAuctionLiquidityChange` (:84-92), i.e. only from v4 callbacks, and v4 suppresses callbacks when `msg.sender == hook` - which is every same-pool action swap (`RevertHookSwapActions.executeSwap` :185 via `_executeSwapResolved`, RevertHookActionBase.sol:238-260, pool chosen by `_resolveSwapPool` :111-126).

**What each drip assumes.** Auction: `_dripActiveEpoch` vests by time and donates to whoever is in range at the touch (:954-1000), and `_dripPending` likewise (:894-952); correctness rests on the in-range set being unchanged since the last touch. Lease: stated explicitly at :1048-1053 ("every liquidity change is itself a touch, so the set was constant over the accrual window"). Neither assumes anything about the *swap* beyond "we are called before it". So the controller invariant is "checkpoint before any price or topology change", not "before every v4 swap callback".

**Is a `beforeManagedSwap` entry needed?** No. `beforeLiquidityChange(key)` is already "checkpoint now, no fee override", memo-idempotent, and `onlyHook` is satisfied by a delegatecalled sidecar (msg.sender is the hook). Adding an alias to the interface is a naming nicety that costs bytes in both controllers and in the hook; recommend reusing `beforeLiquidityChange` and documenting it in NatSpec as the generic checkpoint. The hook-side call (other agent) belongs in `RevertHookSwapActions.executeSwap` right before `poolManager.swap`, guarded by `swapPool.hooks == address(this) && swapPool.fee == DYNAMIC_FEE_FLAG` (also covers an external route through another RevertHook pool, whose callbacks are suppressed too). The sidecar inherits only to `RevertHookState` and has no `hookAuctionController` immutable, so pass the controller address into the sidecar's constructor (zero core-hook bytes; ~80-120 B in the sidecar). The memo then makes the later `beforeAddLiquidity` drip a no-op at the same timestamp.

**Overlaps.** 1121 (same controller entry question), 3896, 22 (swap inside locked PositionManager), 2224.

**Tests.** The reporter's three tests on `HookAuctionControllerTest` (local) pass today as "attack succeeds"; invert them. Add a lease-controller twin.

---

## V4LE-1121 - liquidation before the auction drip (controller side)

**Status on f6d0fb4.** Confirmed. `V4Vault.liquidate` checks health once (:940-944, `_checkLoanIsHealthy` :1671-1687 via `oracle.getValue`), computes the quote, cleans the loan (:969) and only then removes liquidity (`_sendPositionValue` :1339-1345), whose `beforeRemoveLiquidity` -> `beforeLiquidityChange` donates the vested proceeds to the collateral position. V4LE-63 already keeps that drip with the owner rather than the liquidator (:1347-1374, `V4VaultLiquidationDrip.t.sol`), but the penalty is still charged. Calling `drip()` first makes the same call revert `NotLiquidatable`.

**Can `liquidate` trigger the drip first, and through what?** Yes: both controllers expose a permissionless `drip(PoolKey) returns (uint256)` (auction :328-331, lease :456-460) that runs `poolManager.unlock` and the same `_syncPool + _dripAvailable` as the hook entries; the hook-only entries are not usable by the vault. The vault needs the controller address: either make the hook's `hookAuctionController` immutable public (RevertHookBase.sol:32; ~30-40 B of core hook bytes, which is tight) or, cheaper for the hook, a vault-side owner registry `auctionControllerOf[hook]` set alongside `setHookAllowList`. Recommended vault change: before `_checkLoanIsHealthy`, if the position's pool is dynamic-fee and a controller is registered, `try controller.drip(key) {} catch {}` - best-effort because `drip` reverts when the vault is called inside an existing v4 unlock (`AlreadyUnlocked`) and liquidation liveness is an accepted priority (`AUDIT-ACCEPTED-ORACLE-LIQUIDATION-LIVENESS`). The later callback drip is memo-suppressed, so no double payout; the V4LE-63 cap stays as is.

**Size/placement.** V4Vault (~150 B; measure, the vault has a sidecar for a reason) + either hook getter or vault registry. Controllers unchanged.

**Overlaps.** 783 (same checkpoint semantics), 94 (interest erased by temporary donation - a drip before the health check is itself a donation-in-tx; make sure 94's fix does not treat the controller's donation as hostile), 2985.

**Tests.** `test/hook/HookAuctionController.t.sol` `testVaultCollateralInAuctionedPoolEndToEnd` (:1240) extended: loan marginally unhealthy, vested proceeds restore health, `liquidate` reverts `NotLiquidatable`; a `vm.mockCallRevert` on `drip` must still let an unhealthy loan liquidate. Local.

---

## Area summary

**Common root causes.**
1. *Per-token automation state does not follow the position* (842, 45, 551, 2047): standalone configs and vault approvals are keyed by tokenId and only the executing transformer and the pool hook learn about a remint; the hook migration is move-semantics and silently no-ops on an already-migrated source.
2. *Plans ignore execution cost* (6031, hook #3363, 3769): removal/borrow sizing assumes lossless conversion, and the standalone postcondition then rejects the honest result.
3. *"Everything is a touch" assumed but not enforced* (783, 1121): the controllers' drip model is sound only if every price/topology change checkpoints first; hook-owned swaps and the vault's pre-removal health check break that.
4. *Mutable inputs feeding bucket/fee accounting* (10, 1942, 581): a price or rate that the counterparty can change is used to pace or charge value that accrued under a different one.
5. *Incomplete propagation of earlier fixes* (62 vs V4LE-49, 228 vs LeverageTransformer saturation, 3197 vs V4LE-97): hook-side and vault-side fixes not mirrored into `src/automators` / helpers.

**Recommended order (foundational first).**
1. 10 + 1942 as one `HookLeaseController` change (self-contained, no interface impact).
2. 1137 (`bidNext` ABI change) - do it before any bidder tooling is written; update the 13 test call sites.
3. 783 + 1121 together: agree that `beforeLiquidityChange` is the generic checkpoint, wire the sidecar call (hook agent) and the vault pre-liquidation drip (vault agent), one shared test harness.
4. 3197 transient-storage binding (independent, small).
5. 62 + 228 + 581 (standalone, independent, small; share the `Automator` resolver and `Swapper` encoder change).
6. 6031 (sizing gross-up; align with the hook agent on the hook twin).
7. 842 + 45 last: both need the remint-propagation design decided below and touch `V4Vault`/`Automator`/hook migration together.

**Decisions needed from the protocol team.**
- Remint propagation (842/45/551): add an enumerable approved-target list to `V4Vault` and a generic `migrateVaultPosition` listener on `Automator` (recommended), or document "second automator is stranded" as accepted. For AutoLend partials: copy-semantics in the hook for a live source vs. the standalone "increase the earlier replacement / refuse a second tagged mint" fallback.
- 6031 in `maxSwapSlippageBps == 10000` mode: which assumed cost (constant 300 bps?) sizes the removal / bounds the postcondition, given that mode has no on-chain floor by design.
- 1121: hook getter (`hookAuctionController()` public, core bytes) vs. vault-side registry of controllers per hook (no hook bytes, duplicated config).
- 783: reuse `beforeLiquidityChange` (recommended) or add a `beforeManagedSwap` alias to `IHookAuctionController` for clarity.
- 228: keep the unconditional SWEEP with saturation only, or also make the SWEEP conditional (recommended both).
