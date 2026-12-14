# Final Cantina Medium launch scope

**46 in scope and 24 left open** across 70 confirmed Medium findings. The 46 include six addressed in the draft stack, two reported paths covered by the High fixes, and 38 additional outcomes included for review in the consolidated launch PR.

Baseline: audited commit `f6d0fb4` with the changes from PRs #95, #96 and #97 consolidated in [launch PR #98](https://github.com/revert-finance/v4lend/pull/98). Launch uses one-shot execution, explicit rearming, preservation of unfired stops, and fee shutdown after the last trigger is consumed. A crossing with insufficient gas for its first action reverts. If an earlier action ran, the walk preserves the remaining triggers for the next funded crossing.

## Left open (24)

The launch owner must verify each stated exclusion or precision bound. If it cannot be enforced, the finding becomes a release blocker for the affected feature.

| Finding | Reason and residual exposure |
|---|---|
| [V4LE-3](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/3) | Hook AutoLend users may have to wait for sufficient vault liquidity to redeem the full position. Launch accepts that withdrawal delay. |
| [V4LE-14](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/14) | A busy vault transform can consume another loan’s fired trigger. One-shot execution accepts a missed action and explicit owner rearming. |
| [V4LE-45](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/45) | Exclude tagged partial standalone AutoLend remints that depend on AutoExit following multiple replacement NFTs. Verify the exclusion before launch. |
| [V4LE-94](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/94) | Accept the lender interest shortfall that temporary vault donations can cause under balance-based utilization. |
| [V4LE-95](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/95) | The selected launch has no sequencer-recovery window. Reassess before deploying to a chain with that requirement. |
| [V4LE-132](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/132) | Keep the conservative per-token debt cap even when it can block an unchanged-debt remint. The owner may need to rearm. |
| [V4LE-270](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/270) | Treat the daily borrowing quota as a daily throttle. Accept that a withdrawal can leave the remaining quota based on earlier supply. |
| [V4LE-295](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/295) | Accept additional trading cost when a debt exit sells more of the opposite leg than repayment requires. |
| [V4LE-509](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/509) | Use an enforced collateral and feed allowlist. Demonstrate adequate cross-price precision across stress prices for every admitted pair. |
| [V4LE-511](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/511) | Restrict third-token quote paths and verify the minimum intermediate denominator for each approved path. |
| [V4LE-512](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/512) | Approve inverse TWAP routes only after bounding rounding error across their supported price range. |
| [V4LE-794](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/794) | A mid-swap removal can fail on temporarily unsettled reserves. Accept a missed one-shot action and owner rearming. |
| [V4LE-829](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/829) | Keep the minimum loan size. A borrower may have to repay manually when partial deleverage would leave a smaller residual debt. |
| [V4LE-961](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/961) | Accept lower triggers firing up to one tick spacing early. Disclose bucket-level timing. |
| [V4LE-1121](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/1121) | Liquidation eligibility excludes undistributed auction and lease proceeds to avoid making the health check depend on a controller call. A borrower near the threshold can be liquidated before distribution would have restored health. |
| [V4LE-1146](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/1146) | Verify that each approved feed and token-decimal combination retains enough square-root precision under stress. |
| [V4LE-1181](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/1181) | Accept an occasional missed boundary remint and explicit rearming. The selected rollback and protection fixes limit the effect without adding planner work. |
| [V4LE-1424](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/1424) | Defer the same boundary planner change as 1181. Atomic rollback (6543) and preservation of unfired stops (307) remain required and must be verified together. |
| [V4LE-1454](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/1454) | Exclude legacy-hook collateral with outstanding cross-currency hook fees. Verify the restriction before admitting collateral. |
| [V4LE-1479](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/1479) | Accept that some debt exits can fail when repayment would require proceeds from the later consolidation swap. The borrower may need to repay manually. |
| [V4LE-2985](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/2985) | Exclude retained legacy-hook collateral whose unfundable fee claims can block liquidation. Reassess before admitting such positions. |
| [V4LE-3896](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/3896) | Keep the route oracle check. Accept that a temporary price deviation can consume the fired stop and require owner rearming. |
| [V4LE-6031](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/6031) | Accept manual deleverage when swap costs prevent execution near liquidation. The borrower retains liquidation exposure. |
| [V4LE-6531](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/6531) | Accept one-shot failure during a temporary vault cash shortage. The borrower must rearm after liquidity returns. |

## Addressed in the draft stack (6)

| Finding | Launch scope |
|---|---|
| [V4LE-10](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/10) | #96 bounds how much a new payment can accelerate release of previously parked rent. It addresses a different problem from 1942. |
| [V4LE-63](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/63) | #97 rejects AutoLend and AutoRange together before either can overwrite the other's triggers. |
| [V4LE-443](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/443) | #96 sizes the standalone replacement mint using the price after its own swap. |
| [V4LE-470](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/470) | #96 avoids zero-input traversal and guards the remaining-input subtraction. |
| [V4LE-3769](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/3769) | #96 rounds fee-inclusive input upward and caps it at the available amount. |
| [V4LE-5957](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/5957) | #96 caps selected swap input at the balance actually held for that currency. |

## Reported callback path covered by the High fixes (2)

| Finding | Launch scope |
|---|---|
| [V4LE-2147](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/2147) | #95 pays native hook proceeds in WETH, removing the reported payout callback into the trigger walk. Broader callback safety still depends on supported tokens, routes and hooks. |
| [V4LE-3410](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/3410) | #95 pays collection rewards in WETH in native pools. The reported native reward callback therefore cannot reprice the reinvestment through that payout. |

## Additional outcomes required for launch (38)

| Finding | Launch scope |
|---|---|
| [V4LE-22](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/22) | Check the PositionManager lock before consuming a crossed trigger and preserve the pending tick until the manager is available. |
| [V4LE-62](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/62) | Support repayment of WETH-denominated vault debt from a native pool through standalone AutoExit. |
| [V4LE-194](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/194) | Unrelated ETH at the shared PositionManager can break hook native liquidity additions. For native-pool support, account for the actual spend and excess refund. Clamping subtraction can misreport a successful add. |
| [V4LE-228](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/228) | Account for actual native spend and excess refunds in every affected standalone add-liquidity path. |
| [V4LE-238](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/238) | Preserve the protocol cut on fees earned while active when the position deactivates. Waiting to collect must not dilute that obligation. |
| [V4LE-245](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/245) | An oversized trigger list can make a bad-debt position too expensive to liquidate. Require a gas bound on the liquidation path before accepting this collateral. |
| [V4LE-259](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/259) | A hook-owned collection swap can cross a different position's stop without processing it. Reliable stops need a tested policy for internal crossings that avoids nested dispatch. |
| [V4LE-307](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/307) | One failed action can remove a separate stop that never fired. Preserve unrelated protection before offering combined stops and range management. |
| [V4LE-352](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/352) | Charge the applicable fee on eligible earnings settled again at the same timestamp. Review with 238 and keep fee quotes consistent with settlement. |
| [V4LE-392](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/392) | Required before launch. Revert an underfunded swap before consuming a trigger. Preserve one-shot execution for adequately funded attempts. Verify that the underfunded swap leaves the trigger armed and that the worst-case supported batch can cross within the chain transaction gas limit. |
| [V4LE-401](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/401) | Unbounded per-tick membership and removal can make crossing swaps exceed the transaction limit. Require bounded work on permissionless pools. |
| [V4LE-551](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/551) | Direct hook AutoRange and AutoLend require operator approval. Revoking it prevents the next range move or new lending deposit. A withdrawal that would require a replacement NFT pays the owner instead. Restore operator approval and explicitly rearm to resume. A per-NFT approval can still authorize AutoExit on the original position. |
| [V4LE-581](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/581) | Preserve the fee terms applicable to an outstanding standalone AutoLend cycle through withdrawal and force exit, including partial redemption. |
| [V4LE-740](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/740) | Require active status before permissionless collection. Verify that collection cannot rearm a crossed stop on an inactive position. |
| [V4LE-783](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/783) | Checkpoint vested proceeds before internal swaps change the set of in-range LPs. |
| [V4LE-787](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/787) | Require the AUTO_COLLECT flag before permissionless collection and keeper payment. Test removing just that flag while another mode stays enabled. |
| [V4LE-842](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/842) | Preserve an approved standalone AutoExit across same-pool vault remints. A cross-pool remint retires the configuration and revokes the tracked automator’s approval. The owner must explicitly approve it again. |
| [V4LE-875](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/875) | The bisection quote can traverse enough empty bitmap words to block a crossing swap. Bound total reads and measure worst-case batches before permissionless launch. |
| [V4LE-1137](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/1137) | Bind each bid to its intended epoch and reject stale bids at inclusion. |
| [V4LE-1214](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/1214) | Reject fresh deposits when prior losses have reduced the lender exchange rate below reliable precision. Test the threshold and continued redemption. The guard limits recapitalization and does not restore impaired claims. |
| [V4LE-1376](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/1376) | Check the position pool's oracle window before reinvesting fees even when no swap is planned. This closes the unchecked price path. Verify oracle outages leave balances intact. |
| [V4LE-1708](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/1708) | Ensure a tagged addition that performs no migration cannot bypass ordinary activation and fee accounting. Preserve the legitimate vault migration path. |
| [V4LE-1942](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/1942) | Allocate accrued lease rent to the intended LPs across throttle windows and departures. |
| [V4LE-2047](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/2047) | Preserve the leverage checkpoint across range remints on combined configurations. |
| [V4LE-2151](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/2151) | Verify stop priority across supported internal and nested swaps. #95 removes the reported native callback route; close any remaining path. |
| [V4LE-2201](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/2201) | Validate that the configured NFT's pool uses this hook. This confines permissionless collection to pools served by the hook. Cover enabling and clearing configs. |
| [V4LE-2224](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/2224) | Size removal swaps and debt repayment from proceeds attributable to this action, excluding donated balances. |
| [V4LE-2432](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/2432) | Popped entries accumulate until a tick drains. Final cleanup can exceed the swap gas limit even when the live batch is small. Bound cleanup separately from lookup and removal. |
| [V4LE-2949](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/2949) | Skip final collateral valuation when final debt is zero. Preserve custody checks and positive-debt validation. |
| [V4LE-2999](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/2999) | Hook AutoLend records the depositor. If the NFT changes hands, the withdrawal trigger is consumed without redeeming shares. Only the depositor can force exit the outstanding claim using the original token ID. |
| [V4LE-3197](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/3197) | Bind the flash callback to the active liquidation and its proceeds before enabling the bundled helper. |
| [V4LE-3270](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/3270) | A dust-filled route can repeatedly exhaust the planner cap, so rearming the same position cannot restore service. Address persistent failure before promising AutoRange on unrestricted pools. |
| [V4LE-3663](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/3663) | A position can keep paying for automation after its last trigger is consumed. Reconcile activation with remaining triggers alongside 307 before charging for continuing protection. |
| [V4LE-4099](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/4099) | The reported stale-batch path relies on mid-batch reconfiguration. #95 blocks several callback paths. Verify remaining allowed routes cannot rearm mid-batch before closing it. Otherwise validate the live trigger before dispatch. |
| [V4LE-6299](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/6299) | Handle dust liquidity without overflowing planner casts on supported pools. |
| [V4LE-6441](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/6441) | Respect the per-position price limit during planning so traversal beyond the executable range cannot invalidate a feasible action. |
| [V4LE-6521](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/6521) | Bound total initialized-tick traversal on the zero-fee planning path and verify worst-case batch gas. |
| [V4LE-6543](https://cantina.xyz/code/e275368c-547d-4d91-a418-053ad31082a8/findings/6543) | Roll back the failed range action atomically. Verify unfired stop preservation separately with 307. |

Recorded choices: 1A, 2A, 3B, 4A, 5B, 6B, 7A, 8A; one-shot execution for 9–10; 11ABC, 12A, 13A, 14D, 15D, 16C, 17A, 18BC and 19B.
