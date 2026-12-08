# Cantina finding dispositions

The workstream assignments and intended changes come from the [remediation plan](audit-cantina-plan.md). Commit identifiers below use local Git abbreviations. Test names refer to functions introduced in this integration checkout since the audit base. The verification section lists completed test runs.

| Finding | Severity | Scope in integration | Change | Finding commits | Regression tests |
|---|---|---|---|---|---|
| V4LE-4 | H | E, F | Collateral admission rejects static LP fee > bound; controllers bound `normalLpFee` | `9293bf3`, `b7055ae` | `testV4LE4_NormalFeeBound`<br>`testV4LE4_RejectsStaticFeeAboveCollateralCeiling` |
| V4LE-15 | H | F | Global liquidation lock; native liquidator share paid last | `db51778` | `testV4LE15_GlobalLockCoversIndependentLoanDuringNativePayout` |
| V4LE-236 | H | D | Refuse a hook batch while the PositionManager carries a foreign delta | `1cea7b5` | `testV4LE236_RequiresFlatPositionManagerBeforeCollect` |
| V4LE-250 | H | A2 | WETH payouts (S1) + gas budget (S3) | `81eea28` | `testV4LE250_WithdrawPaysNativeProtocolFeesInWeth` |
| V4LE-538 | H | A2 | S1 + transient action guard + exact-redeem payout + re-read second leg | `b36de11`, `b2c61fc` | `testV4LE538_PermissionlessEntriesRejectActiveAction` |
| V4LE-2347 | H | A2 | One arming per position per block via `lastArmedBlock` gate | `950bb40`, `9b53a6a`, `6b47ca2`, `6d9fa5f`, `08fa9ec`, `7cb0624` | `testV4LE2347_NewlyArmedExitWaitsForNextBlock` |
| V4LE-2808 | H | A2 | S1 (no callback can leave a PoolManager credit) | `49787cb` | `testV4LE2808_NativePayoutLeavesManagerSettled` |
| V4LE-3810 | H | A2 | Refuse subscribed NFTs at config and at dispatch; gas budget | `d81b1dd`, `142f8a0` | `testV4LE3810_SubscribedPositionCannotArm` |
| V4LE-3 | M | D | `maxRedeem`-bounded partial redeem, residual follows the remint | `89cd621` | `testV4LE3_ForceExitReturnsNonredeemableShares` |
| V4LE-10 | M | H | `_addPending` pace raise capped at the contribution | `02b1bdd` | `testV4LE10_NewBucketPaceBoundedByContribution` |
| V4LE-14 | M | A1 | DEFER when `vault.transformedTokenId() != 0` | `86c70f2` | `testV4LE14_BusyVaultDefersUntilNextSwap` |
| V4LE-22 | M | A1 | Skip the walk while the PositionManager is locked | `dfe1312`, `022f673` | `testV4LE22_PositionManagerUnlockResumesWalk` |
| V4LE-45 | M | D, G | Hook refuses a tag it cannot honour. Standalone partial remints with outstanding claims revert, preserving the source claim | `9e48ad4`, `c659cec`, `8f02cdf` | `testV4LE45_PartialRemintPreservesSourceClaim`<br>`testV4LE45_TaggedConfigMovesOnlyOnce` |
| V4LE-62 | M | G | Shared WETH-alias lend-currency resolver in `Automator` | `a0960c0`, `a9530bf` | `testV4LE62_WethLoanRepaysFromNativeExitProceeds` |
| V4LE-63 | M | A3 | Reject `AUTO_LEND\|AUTO_RANGE` | `28c3812` | `testV4LE63_RejectAutoRangeWithAutoLend` |
| V4LE-94 | M | F | Utilization from `lent − debt`, never from `balanceOf` | `078b0ea` | `testV4LE94_RateModelUsesAccountedCash` |
| V4LE-95 | M | E and F (shared implementation) | `validateRiskChange(reminted)` ⇒ `validateBorrow` on debt-bearing remint | `47f28f3`, `fb38fbe` | `testV4LE95_RemintRequiresRecoveredSourcesAtUnchangedRisk`<br>`testV4LE95_VaultRecoveryWaitKeepsTrigger` |
| V4LE-132 | M | F | Remint checks the token cap only for newly held tokens | `53a25ac` | `testV4LE132_ReplacementChecksNewCurrencies`<br>`testV4LE132_SamePairRemintKeepsExistingExposure` |
| V4LE-194 | M | D | Count PositionManager ETH in the before-balance when sending value | `f159703` | `testV4LE194_NativeReinvestmentAccountsForPositionManagerRefund` |
| V4LE-228 | M | G | Saturate five added-amount subtractions; conditional SWEEP | `4de649d` | `testV4LE228_NativeCompoundHandlesAnExistingManagerBalance` |
| V4LE-238 | M | D | Settle the fee on deactivation, fresh interval on activation | `92b3152`, `eadd7c4`, `8e8a373`, `febfb25`, `846ad56`, `d77ecd0` | `testV4LE238_DisablingSettlesActiveFeeBeforeIdlePeriod`<br>`testV4LE238_ForceExitPreservesActiveAndLegacyFeesThroughIdleTime`<br>`testV4LE238_LastDispatchedNodePreservesUncollectedFees`<br>`testV4LE238_LegacyHookQuoterUsesOriginalClock` |
| V4LE-245 | M | B | `prev` pointers, O(1) unlink | `5eb6137` | `testV4LE245_ExternalArmingAtCapAllowsOnlyExistingTicks`<br>`testV4LE245_LiquidationUnlinksLoanBehind500Nodes`<br>`testV4LE245_TailUnlinkGasIndependentOfDepth` |
| V4LE-259 | M | D | AutoCollect swap price-limited at the nearest armed peer trigger | `9a18994` | `testV4LE259_HarvestPreservesAdjacentTriggerBucket` |
| V4LE-270 | M | F | Cap the daily debt quota when settled supply drops | `77240ee` | `testV4LE270_WithdrawalCapsRemainingDailyDebtQuota` |
| V4LE-295 | M | D | Exact-output swap for the debt shortfall | `e8ede69` | `testV4LE295_OnlySwapsTheRepaymentShortfall` |
| V4LE-307 | M | A1 | Consume only the fired node | `baf3f87` | `testV4LE307_FailedExitPreservesOppositeNode` |
| V4LE-352 | M | D | Zero-length window while active charges the full rate | `22f0f8a`, `6f61c40` | `testV4LE352_SameBlockActiveFeeQuote` |
| V4LE-392 | M | A2 | Fixed per-action gas budget; DEFER/revert when unfunded | `8a6d040`, `21e9e6e` | `testV4LE392_UnderfundedCrossingPreservesExit` |
| V4LE-401 | M | B | O(1) membership index, swap-remove | `f65bd74` | `testV4LE401_MembershipCostIndependentOfTickOccupancy` |
| V4LE-443 | M | C | Size the AutoRange mint at the post-swap price | `a2ed691`, `9066343` | `testV4LE443_RemintUsesPostSwapPoolPrice` |
| V4LE-470 | M | C | Zero input side ⇒ no swap; no unchecked underflow in traversal | `a2b0448` | `testV4LE470_ZeroInputBeforeTraversal` |
| V4LE-509 | M | E | Sqrt-space cross price (S5) | `8e42445` | `testV4LE509_FuzzValuesAtFinalQuotePrecision` |
| V4LE-511 | M | E | Sqrt-space third-token quote (S5) | `5c9136c` | `testV4LE511_SubQ96RawFeedPriceRetainsPrecision` |
| V4LE-512 | M | E | Invert TWAP in sqrt space (S5) | `612fa41` | `testV4LE512_InvertedTwapAndSpotPreserveLowPricePrecision` |
| V4LE-551 | M | A3 | Durable approval required for reminting modes; unarmed replacement otherwise | `a2f0141`, `027bdcb`, `54f7d7e` | `testV4LE551_DirectLendingRequiresDurableOperatorApproval`<br>`testV4LE551_RevokedOperatorApprovalLeavesReplacementDisarmed` |
| V4LE-581 | M | G | Yield fee rate recorded at deposit | `a9f4284` | `testV4LE581_ForceExitChargesDepositTimeYieldFee` |
| V4LE-740 | M | D | AutoCollect requires `_isActivated`; walk-only V4LE-70 exemption | `aa77827`, `97a8065` | `testV4LE740_InactiveCollectRemainsInactive` |
| V4LE-783 | M | D | Controller checkpoint before every hook-owned dynamic-pool swap | `608909f`, `d0c2f02` | `testV4LE783_CheckpointIdempotentAtSameTimestamp`<br>`testV4LE783_HarvestCheckpointsDynamicPoolBeforeItsSwap` |
| V4LE-787 | M | D | Gate on the AUTO_COLLECT bit; flag/mode equivalence validated | `578697f` | `testV4LE787_ConfigRequiresMatchingCollectFlagAndMode` |
| V4LE-794 | M | A1 | Classify v4-core transfer failure as DEFERRED | `5b59cad` | `testV4LE794_UnsettledTransferDefersAndRetries` |
| V4LE-829 | M | D | `minLoanSize` clamp in `_repayDebtToVault` | `61e216d`, `b9940ad`, `a292f67` | `testV4LE829_FullRepaymentClearsMinimumSizedLoan`<br>`testV4LE829_PartialRepaymentPreservesMinimum` |
| V4LE-842 | M | G | Remint propagation for standalone automators (decision §5) | `4c2e2bb` | `testV4LE842_ArmedDirectExitBlocksLending`<br>`testV4LE842_ExecuteWithVaultPreservesIndependentExit` |
| V4LE-875 | M | C, A2 | Quote stops at range/exhausted liquidity; read budget; gas budget | `d0ad61e`, `21afb0f`, `281be8a` | `testV4LE875_AutoRangeRunsWithinActionBudget`<br>`testV4LE875_EmptySegmentStopsAtTheRange` |
| V4LE-961 | M | A3 | Lower range / relative-exit nodes shifted one spacing down | `70c8e9b`, `d873ff6`, `b874de5`, `e57a77e` | `testV4LE961_AutoRangeTriggersOneBucketBelowLowerLimit`<br>`testV4LE961_ZeroLowerDeltaArmsAfterRangeBoundary` |
| V4LE-1121 | M | F | `drip` before the liquidation health check (vault dripper registry) | `e0abe35` | `testV4LE1121_VestedFeesCanRestoreHealthBeforeLiquidation` |
| V4LE-1137 | M | H | `bidNext(expectedEpoch)` + `nextBidQuote` | `b54a4fe` | `testV4LE1137_QuoteBindsBidToExpectedEpoch` |
| V4LE-1146 | M | E | Sqrt after scaling (S5) | `13529fc` | `testV4LE1146_ScaleBeforeTakingSquareRoot` |
| V4LE-1181 | M | C | Bisection returns the smallest input that buys one unit next to a bound | `b87767e` | `testV4LE1181_RoutedPlanBuysTheMissingSide` |
| V4LE-1214 | M | F | Deposit floor on the lend exchange rate (wind-down mode) | `1af69d9` | `testV4LE1214_DepositsCloseBelowResolutionFloor` |
| V4LE-1376 | M | D | Unconditional oracle-window check at AutoCollect entry | `8215ece` | `testV4LE1376_HarvestRequiresFairPositionPrice` |
| V4LE-1424 | M | C, A1 | Same as 1181; restore branch no longer strips triggers | `44763ab`, `a33a780` | `testV4LE1424_FailedRemintKeepsCoarmedExit`<br>`testV4LE1424_OverloadsAgreeAndSurplusRaisesInput`<br>`testV4LE1424_SamePoolFeePlanBuysOutputNearRangeBoundary` |
| V4LE-1454 | M | E | Aggregate quote-denominated fee obligation | `9fe2879` | `testV4LE1454_LegShortfallOffsetsOtherPrincipal` |
| V4LE-1479 | M | D | Repay again after the consolidation swap | `12d3236` | `testV4LE1479_ConsolidationSettlesVaultDebt` |
| V4LE-1708 | M | D | Non-migrating tagged add activates (or reverts) | `9641ad3` | `testV4LE1708_RejectsAmbiguousVaultTag` |
| V4LE-1942 | M | H | Throttled lease-action rent stays in the direct stream | `28afde9` | `testV4LE1942_ThrottledRentDeliveredOnNextTouch` |
| V4LE-2047 | M | A3 | Carry `autoLeverageBaseTick` across remint; leverage after range when due | `39437fb`, `eaa5f59` | `testV4LE2047_RangeRemintRunsDueLeverageOnReplacement` |
| V4LE-2147 | M | A2 | Transient walk guard; S1 | `8fc050b` | `testV4LE2147_NestedWalkLeavesCursorInPlace` |
| V4LE-2151 | M | A3 | Satisfied exit wins at dispatch | `218c50e` | `testV4LE2151_PastDueExitWinsOnRangeCrossing` |
| V4LE-2201 | M | D | `poolKey.hooks == this` required at config | `b7e6287` | `testV4LE2201_RefusesAutomationOnForeignPool` |
| V4LE-2224 | M | A1 | Actions size swaps from their own proceeds (`_decreaseLiquidity` delta) | `65dc1fc` | `testV4LE2224_DonationIsSweptInOriginalCurrency` |
| V4LE-2432 | M | B | Pop from the end; no deferred drain | `f88b1f6` | `testV4LE2432_RearmingKeepsOnlyDistinctLiveIds` |
| V4LE-2949 | M | F | Zero-debt transform skips the valuation | `db444ce`, `087918b` | `testV4LE2949_VaultClosingPriceCheckKeepsTrigger`<br>`testV4LE2949_ZeroDebtTransformNeedsNoValuation` |
| V4LE-2985 | M | E | Unfundable charge ⇒ total liquidation, no revert | `5acce20` | `testV4LE2985_UnfundableLiveChargeSizesFullLiquidity` |
| V4LE-2999 | M | D | The recorded depositor retains the ERC-4626 claim. Automated withdrawal defers during a custody change | `542dfe3`, `3daa726` | `testV4LE2999_DepositorRetainsClaimAfterNftTransfer` |
| V4LE-3197 | M | F, A2 | Transient-bound flash callback; S1 on the hook side | `3fc60ce`, `ca14dac` | `testV4LE3197_CallbackRequiresPendingFlash`<br>`testV4LE3197_ForceExitPaysExactlyRedeemedWeth` |
| V4LE-3270 | M | C | Largest fully-quotable plan at the cap instead of `Quote_Truncated` | `3d78c88` | `testV4LE3270_RouteTruncationReturnsAnExecutablePrefix`<br>`testV4LE3270_SamePoolTruncationReturnsAnExecutablePrefix` |
| V4LE-3410 | M | A2 | Reward paid after the liquidity add; WETH | `5af12b0` | `testV4LE3410_AutoCollectPaysWethRewards` |
| V4LE-3663 | M | A1 | Deactivate only when no node remains (activation invariant) | `142be93` | `testV4LE3663_FinalFailedExitStopsFeeClock` |
| V4LE-3769 | M | C | Gross-up rounds up | `1687da5` | `testV4LE3769_GrossInputReachesThePlannedPrice` |
| V4LE-3896 | M | A1 | Route pool outside the window ⇒ DEFER (sidecar pre-flight) | `be2b4ab` | `testV4LE3896_RouteOutsideWindowDefersExit` |
| V4LE-4099 | M | A2 | Dispatch gate verifies the live trigger equals the popped tick | `2de9f3b` | `testV4LE4099_StaleTickDoesNotDispatch` |
| V4LE-5957 | M | C | Plan clamped to the held amount; zero-side guard | `120dbdc` | `testV4LE5957_PlansRespectHeldAmountsAtBothBounds` |
| V4LE-6031 | M | G | Deleverage repayment grossed up by the cost bound (+ hook twin) | `4efa057` | `testV4LE6031_NearLiquidationDeleverageWithOnePercentRoute`<br>`testV4LE6031_NearLiquidationRemovalCoversConversionCosts` |
| V4LE-6299 | M | C | Cast-free range tails | `983759f` | `testV4LE6299_DustSegmentPlansWithinHoldings` |
| V4LE-6441 | M | C | Planner takes the position's price limit as its stop | `da6ed51`, `905e82f` | `testV4LE6441_SamePoolAndRouteObserveExecutionStop` |
| V4LE-6521 | M | C, A2 | Per-plan read budget on the zero-fee walker; gas budget | `312115e`, `d91e88c` | `testV4LE6521_AnalyticPlannerHasAFixedReadBudget`<br>`testV4LE6521_ExitRunsWithinActionBudget` |
| V4LE-6531 | M | A1 | Vault cash/limit shortfall ⇒ DEFER (sidecar pre-flight) | `e0c9ace` | `testV4LE6531_VaultLimitDefersExit` |
| V4LE-6543 | M | C | `autoRange` reverts instead of swapping back | `34a0919`, `2200945` | `testV4LE6543_DirectRemintFailureRollsBack`<br>`testV4LE6543_VaultRemintFailureRollsBack` |

## Verification

At production revision `92b3152`, all 87 contracts reported by the production size build fit the runtime and initcode limits. All seven hook sidecars matched the hook’s 17 mutable fields, including nested types, slots and offsets.

| Contract | Runtime bytes | Headroom to 24,576 bytes | Initcode bytes |
|---|---:|---:|---:|
| `RevertHook` | 23,552 | 1,024 | 25,370 |
| `RevertHookAutoLendActions` | 24,326 | 250 | 25,294 |
| `RevertHookAutoLeverageActions` | 18,575 | 6,001 | 19,456 |
| `RevertHookCollectActions` | 15,276 | 9,300 | 16,198 |
| `RevertHookDispatchActions` | 9,338 | 15,238 | 9,900 |
| `RevertHookMigrationActions` | 13,969 | 10,607 | 14,743 |
| `RevertHookPositionActions` | 20,393 | 4,183 | 37,547 |
| `RevertHookSwapActions` | 12,065 | 12,511 | 12,449 |
| `V4Vault` | 24,398 | 178 | 32,979 |
| `V4VaultPositionActions` | 4,975 | 19,601 | 5,293 |
| `V4Oracle` | 17,830 | 6,746 | 18,725 |
| `FlashloanLiquidator` | 7,150 | 17,426 | 7,652 |

The unfiltered `forge build --sizes` succeeded at `3253e71` and confirmed the table above. At the same revision, the README’s non-fork CI command passed 2,446 tests across 58 suites, including invariants. There were zero failures and zero skips.

BlastAPI fork verification passed all 441 tests. The oracle suite passed 19 of 19 at production revision `92b3152`. The other 14 suites passed 422 of 422 at `3253e71`, which incorporates the same production contracts.

## Gas measurements

The automation rows below measure the complete fixture call, including router or configuration work around dispatch. The dispatcher forwards at most 3,000,000 gas per action.

| Fixture call | Gas |
|---|---:|
| AutoCollect | 442,320 |
| AutoExit swap | 484,811 |
| AutoLend deposit swap | 860,841 |
| AutoLend force exit | 93,863 |
| Largest AutoLend withdrawal swap in the fixture | 646,566 |
| AutoRange swap | 1,160,006 |
| Largest deleverage swap in the fixture | 866,687 |
| Leverage-up configuration | 1,261,897 |

## Review and hardening (2026-12-08)

The 155-commit integration above was reviewed a second time, one reviewer per workstream area, against the
auditors' texts, the plan (§2, §5, §7) and the audited code. Every root cause was found closed; no finding was
rated inadequate. 27 findings were rated partial: in most cases the regression test also passed on the audited
code, in five cases the fix left a follow-on gap. The hardening commits below close every one of them; each
regression test added here was run against the audited code and fails there for the auditors' reason (the
commit bodies say why).

### Behaviour changes

| Area | Change | Commits |
|---|---|---|
| Dispatcher | `_catchUpLeverage` never reverts a completed range action: on a short second budget or an unreadable loan it sets `autoLeverageNeedsAttention` and returns EXECUTED | `160c4ca` |
| Walk | A foreign PositionManager delta (V4LE-236) now stops the walk before a node is popped, like a locked PositionManager; nothing is consumed | `fe9be99` |
| Dispatcher | A vault action whose health check fails on an unchanged loan after an environmental deferral stays DEFERRED (`CollateralFail` classified as environmental in the dispatcher) | `259477f` |
| Triggers | `_requireTriggerCursorFresh` refuses a registration only when both cursors lag on the same side of the live bucket, so a DEFERRED stop no longer blocks `setPositionConfig`, add-activation and vault remints pool-wide; V4LE-70 stays closed because already-satisfied placements are refused by `_checkTriggerConditions` | `dd085de` |
| Dispatcher | The vault-mutex pre-check (V4LE-14) does not spend the N=4 deferral budget; only attempted actions count. A leverage node consumed by the budget is flagged needs-attention | `203b23f` |
| Walk | A newly armed id (V4LE-2347 gate) is requeued alone; the rest of the tick runs in the same swap | `34207ba` |
| Dispatcher | One `HookActionFailed(id, mode, upper, tick)` per consumed dispatch (the sidecars' 2-arg form remains for `autoCollect` outside dispatch); the stale-node gate runs the activation tail | `2c7290a`, `d3c5ee5` |
| Config / collect | `setPositionConfig(MODE_NONE)` always succeeds: when the disable collect cannot run (approval revoked, vault transform refused, pending fee above uncollected, foreign delta) the fee is crystallised via `checkpointDeactivation` | `1928a07` |
| Collect swap | `_collectLimit` reads the live armed nodes, not the walk cursor; a harvest swap the limit blocks emits `HookSwapFailed(SwapBlockedByArmedTrigger)` instead of silently doing nothing | `70ccdd9` |
| AutoLend | A partial automatic redeem into the existing range reports DEFERRED (node kept, retried within the budget, then disarmed; `autoLendForceExit` recovers); `AutoLendForceExit` reports the redeemed shares | `7617071`, `73a29b3` |
| Vault | `liquidate` drips through a best-effort low-level call (a code-less or reverting dripper cannot block liquidation); the auction controller is registered as dripper in the deploy scripts; `_handleReserveLiquidation` caps the remaining daily debt quota; `MAX_COLLATERAL_LP_FEE` and `MIN_LEND_EXCHANGE_RATE_X96` are internal constants | `f24bd0e`, `52ab649`, `6316993`, `91a364e` |
| Oracle | A Chainlink decimal gap above 36 is rejected at `setTokenConfig` instead of at read time | `8041a42` |
| Automators | `migrateVaultPosition` retires the config (`ConfigRetired`) on a pool mismatch instead of failing the transform, and emits `ConfigMigrated` otherwise | `657fe4a`, `79366eb` |

Plan deviation recorded: `PositionState.lastArmedBlock` is `uint48`, not the `uint32` of plan §7 rule 2; slot 3
still packs (20 + 3 + 1 + 6 = 30 bytes) and all sidecar layouts stay identical.

### Regression tests added

| Finding | Tests |
|---|---|
| V4LE-3 | `testV4LE3_PartialAutomaticRedeemRetriesResidual`, `testV4LE3_ResidualDisarmsAfterDeferralBudgetThenForceExitRecovers`, `testV4LE3_ForceExitEventReportsRedeemedShares` |
| V4LE-10 | `testV4LE10_ExitAtRaisedPriceDoesNotRedistributeParkedRent` |
| V4LE-14 | `testV4LE14_MutexDeferralsNeverSpendTheDeferralBudget`, `testV4LE14_ArmingStaysAvailableWhileAVaultActionIsDeferred` |
| V4LE-15 | `testV4LE15_GlobalLockKeepsEveryLenderClaimBacked` (+ control) |
| V4LE-228 | `testV4LE228_NativeRangeChangeWithValueSweepsParkedEtherToOwner`, `..WithoutValueIgnoresParkedWei`, `testV4LE228_NativeLeverageUpSweepsParkedEtherToOwner`, `testV4LE228_NativeCompoundSweepsParkedEtherToOwner` |
| V4LE-236 | `testV4LE236_ForeignPositionManagerDeltaLeavesTheTriggerArmed` |
| V4LE-250 | `testV4LE250_GasBurningOwnersCannotBlockTheCrossingSwap` |
| V4LE-259 | `testV4LE259_HarvestStopsAtArmedPeerBucket`, `testV4LE259_HarvestAtPeerEdgeIsBlockedAndReported` |
| V4LE-270 | `testV4LE270_ReserveWriteDownCapsRemainingDailyDebtQuota` |
| V4LE-392 | `testV4LE392_RequeueAtTheFloorKeepsTheSecondExitArmed`, `testV4LE392_VaultStopLossIsNeverVoidedAcrossGasLimits` |
| V4LE-470 | `testV4LE470_ZeroSwapSideNextToInitialisedTickPlansNothing`, `testV4LE470_DustSwapSideNextToInitialisedTickStaysWithinHolding` |
| V4LE-509 / 511 / 512 | `testV4LE509_NarrowRangeAtLowCrossPriceValuesLiveComposition`, `testV4LE509_ZeroToleranceRejectsOneBpPoolOffset`, `testV4LE509_FuzzFullDomainQuoteMatchesExactRational`, `testV4LE511_SubQ96RawFeedPricePositionValue`, `testV4LE511_ThirdTokenQuoteBetweenOneAndTwoQ96Units`, `testV4LE511_DecimalGapBeyondDomainIsRejectedAtConfiguration`, `testV4LE512_NarrowRangeAtLowTwapCrossPriceBothOrderingsAndWindows` |
| V4LE-551 | `testV4LE551_DirectRangeRequiresDurableOperatorApproval` |
| V4LE-740 | `testV4LE740_InactiveCollectDoesNotRearmCrossedExit`, `testV4LE740_InWalkRestoreAddKeepsExemption` |
| V4LE-783 | `testV4LE783_LeaseDripPaysIncumbentBeforeHookOwnedSwap` |
| V4LE-829 | `testV4LE829_DeleverageLandsOnMinimumLoanSize` |
| V4LE-842 | `testV4LE842_RemintIntoAnotherPoolRetiresTheConfig`, `testV4LE842_RemintInTheSamePoolEmitsConfigMigrated` |
| V4LE-961 | `testV4LE961_LowerRangeTriggerFiresStrictlyBelowLimit_{Positive,Negative}Ticks`, `testV4LE961_RelativeExitFiresStrictlyBelowOffset_{Positive,Negative}Ticks`, `..NonZeroLimit`, `..NonZeroOffset`, `testV4LE961_ConfigInLowestInRangeBucketArmsInsteadOfReminting` |
| V4LE-1121 | `testV4LE1121_CodelessDripperDoesNotBlockLiquidation`, `testV4LE1121_RevertingDripperDoesNotBlockLiquidation`, `testV4LE1121_RegisteredControllerDripsBeforeTheHealthCheck` (+ controls) |
| V4LE-1424 | `testV4LE1424_CrossingPinned{OnTheNewBound,OneUnitInsideTheNewBound..,1e13InsideTheNewBound,OneTickInsideTheNewBound}..KeepsExit` |
| V4LE-1479 | `testV4LE1479_PriceLimitedExitRepaysFromConsolidation` |
| V4LE-2047 | `testV4LE2047_HookRemintCarriesLeverageBaseTick`, `testV4LE2047_VaultDrivenRemintRecentersLeverageBaseTick`, `testV4LE2047_ShortCatchUpBudgetFlagsTheReplacementInsteadOfRevertingTheSwap`, `testV4LE2047_CatchUpRunsWhenASecondBudgetIsAvailable` |
| V4LE-2347 | `testV4LE2347_RemintThenRecrossInOneBlockRemintsOnce`, `testV4LE2347_NewlyArmedIdIsRequeuedAloneAndTheRestOfTheTickRuns` |
| V4LE-2808 | `testV4LE2808_CreditTrapOwnerCannotPinThePool` |
| V4LE-2985 | `testV4LE2985_UnfundableDeferredChargeLiquidatesWholePositionWithoutRevert` |
| V4LE-2999 | `testV4LE2999_CustodyChangeDefersAndDepositorRecovers` |
| V4LE-3197 | `testV4LE3197_DirectForgedCallbackIsRefused`, `testV4LE3197_CallbackFromAnotherPoolIsRefused`, `testV4LE3197_ForgedCallbackNestedInHonestFlashIsRefused` |
| V4LE-3810 | `testV4LE3810_SubscribedPositionsAreDisabledBeforeAnyPositionManagerCall` |
| V4LE-6441 | `testV4LE6441_RoutedAutoRangeHonoursSwapProtectionStop` |
| V4LE-6531 | `testV4LE6531_FourConsecutiveLimitDeferralsConsumeTheNode`, `testV4LE6531_SuccessfulExecutionResetsTheDeferralCounter` |
| dispatcher invariants | `testVaultHealthCheckRevertAfterADeferredActionKeepsTheTrigger`, `testConsumedDispatchEmitsASingleFailureEvent`, `testStaleNodeConsumptionDeactivatesAnUnarmedPosition`, `testTriggerRegistrationStillRefusedWhileBothCursorsLagOnOneSide`, `testDisableSucceedsWithoutHookApproval`, `testDisableSucceedsWhenCarriedFeeExceedsUncollected` |

The AUTO_RANGE tests for V4LE-875, 1424, 2151 and 961 now use `setApprovalForAll` (plan §7 rule 4), and the
875 test asserts that the replacement is configured and armed.

### Verification of the hardened tree

Measured on the merged tree (`fix/cantina-competition-2026-12`) after `forge clean`:

- Non-fork CI command: 72 suites, 3,085 tests passed, 0 failed, 0 skipped.
- Fork suites (BlastAPI archive RPC): 15 suites, 445 tests passed, 0 failed, 0 skipped.
- Every production contract is under the 24,576-byte runtime limit; the seven hook sidecars and `RevertHook`
  report identical storage layouts (17 fields, same slots, offsets and types).

| Contract | Runtime bytes | Headroom to 24,576 bytes |
|---|---:|---:|
| `RevertHook` | 24,171 | 405 |
| `RevertHookAutoLendActions` | 24,344 | 232 |
| `RevertHookAutoLeverageActions` | 18,575 | 6,001 |
| `RevertHookCollectActions` | 15,562 | 9,014 |
| `RevertHookDispatchActions` | 9,398 | 15,178 |
| `RevertHookMigrationActions` | 13,989 | 10,587 |
| `RevertHookPositionActions` | 20,393 | 4,183 |
| `RevertHookSwapActions` | 11,280 | 13,296 |
| `V4Vault` | 24,146 | 430 |
| `V4VaultPositionActions` | 4,975 | 19,601 |
| `V4Oracle` | 17,530 | 7,046 |
| `FlashloanLiquidator` | 7,150 | 17,426 |

`RevertHook` grew by 619 bytes over the integration tree (V4LE-236 delta check, per-id requeue, the narrowed
cursor guard and the fee argument passed to `settleOnDisable`); `V4Vault` shrank by 252 bytes (internal
constants, low-level drip call). The gas snapshots in `snapshots/` were regenerated from one complete run:

| Fixture call | Integration tree | Hardened tree |
|---|---:|---:|
| AutoCollect | 442,320 | 442,275 |
| AutoExit swap | 484,811 | 487,861 |
| AutoLend deposit swap | 860,841 | 863,863 |
| AutoLend force exit | 93,863 | 93,877 |
| Largest AutoLend withdrawal swap in the fixture | 646,566 | 649,554 |
| AutoRange swap | 1,160,006 | 1,166,152 |
| Largest deleverage swap in the fixture | 866,687 | 869,713 |
| Leverage-up configuration | 1,261,897 | 1,262,014 |

The ~3,000 gas added to every dispatched action is the PositionManager delta check of V4LE-236 (two
`exttload` reads per popped tick); swaps that pop no trigger are unchanged within a few gas. The complete suite
(non-fork and fork together) passed 3,530 tests across 87 suites in the same run.

## PR #94 follow-up verification

| Finding | Change | Regression |
|---|---|---|
| V4LE-1121 | The Base upgrade preserves the legacy dripper when retiring the old hook. A loan whose vested proceeds restore health remains protected. | `testV4LE1121_HookRotationPreservesLegacyLoanCheckpoint` |
| V4LE-1121 | Before broadcast, the upgrade reads the dripper registry and rejects vaults that expose only the older liquidation escrow API. | `testV4LE1121_UpgradeRejectsEscrowOnlyVaultBeforeBroadcast` |
| V4LE-238 | If either payout fails during a direct owner's disable, the hook rolls back the entire collect and carries the accrued fee to the next liquidity operation. | `testV4LE238_DisableCheckpointsOnceWhenOwnerPayoutFails` |

The production size check at `e5f1c13` measured 16,615 runtime bytes for
`RevertHookCollectActions` (7,961 bytes free). All other hook-family runtimes match the table above.
The largest is `RevertHookAutoLendActions` at 24,344 bytes (232 bytes free).

Foundry 1.5.0 passed all 3,533 tests in 87 suites, including the three regressions above.
The fork suites used cached mainnet state and a local Anvil fork at block 23,248,232, verified
against the upstream block hash. The full run refreshed the swap gas profile.
