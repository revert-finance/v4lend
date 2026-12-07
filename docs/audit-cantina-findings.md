# Cantina finding dispositions

The workstream assignments and intended changes come from the [remediation plan](audit-cantina-plan.md). Commit identifiers below use local Git abbreviations. Test names refer to functions introduced in this integration checkout since the audit base. A test name records coverage, not a test run.

| Finding | Severity | Scope in integration | Change | Finding commits | Regression tests |
|---|---|---|---|---|---|
| V4LE-4 | H | E, F | Collateral admission rejects static LP fee > bound; controllers bound `normalLpFee` | `9293bf3`, `b7055ae` | `testV4LE4_NormalFeeBound`<br>`testV4LE4_RejectsStaticFeeAboveCollateralCeiling` |
| V4LE-15 | H | F | Global liquidation lock; native liquidator share paid last | `db51778` | `testV4LE15_GlobalLockCoversIndependentLoanDuringNativePayout` |
| V4LE-236 | H | Pending D | Refuse a hook batch while the PositionManager carries a foreign delta | Pending | No dedicated named regression in this checkout |
| V4LE-250 | H | Pending A2 | WETH payouts (S1) + gas budget (S3) | Pending | No dedicated named regression in this checkout |
| V4LE-538 | H | Pending A2 | S1 + transient action guard + exact-redeem payout + re-read second leg | Pending | No dedicated named regression in this checkout |
| V4LE-2347 | H | Pending A2 | One arming per position per block via `lastArmedBlock` gate | Pending | No dedicated named regression in this checkout |
| V4LE-2808 | H | Pending A2 | S1 (no callback can leave a PoolManager credit) | Pending | No dedicated named regression in this checkout |
| V4LE-3810 | H | Pending A2 | Refuse subscribed NFTs at config and at dispatch; gas budget | Pending | No dedicated named regression in this checkout |
| V4LE-3 | M | Pending D | `maxRedeem`-bounded partial redeem, residual follows the remint | Pending | No dedicated named regression in this checkout |
| V4LE-10 | M | H | `_addPending` pace raise capped at the contribution | `02b1bdd` | `testV4LE10_NewBucketPaceBoundedByContribution` |
| V4LE-14 | M | Pending A1 | DEFER when `vault.transformedTokenId() != 0` | Pending | No dedicated named regression in this checkout |
| V4LE-22 | M | Pending A1 | Skip the walk while the PositionManager is locked | Pending | No dedicated named regression in this checkout |
| V4LE-45 | M | G / Pending D | Hook reverts an unhonourable tag; standalone residual follows the replacement | `c659cec` | `testV4LE45_PartialRemintPreservesSourceClaim` |
| V4LE-62 | M | G | Shared WETH-alias lend-currency resolver in `Automator` | `a9530bf` | `testV4LE62_WethLoanRepaysFromNativeExitProceeds` |
| V4LE-63 | M | Pending A3 | Reject `AUTO_LEND\|AUTO_RANGE` | Pending | No dedicated named regression in this checkout |
| V4LE-94 | M | F | Utilization from `lent − debt`, never from `balanceOf` | `078b0ea` | `testV4LE94_RateModelUsesAccountedCash` |
| V4LE-95 | M | E and F (shared implementation) | `validateRiskChange(reminted)` ⇒ `validateBorrow` on debt-bearing remint | `fb38fbe` | `testV4LE95_RemintRequiresRecoveredSourcesAtUnchangedRisk` |
| V4LE-132 | M | F | Remint checks the token cap only for newly held tokens | `53a25ac` | `testV4LE132_ReplacementChecksNewCurrencies`<br>`testV4LE132_SamePairRemintKeepsExistingExposure` |
| V4LE-194 | M | Pending D | Count PositionManager ETH in the before-balance when sending value | Pending | No dedicated named regression in this checkout |
| V4LE-228 | M | G | Saturate five added-amount subtractions; conditional SWEEP | `4de649d` | `testV4LE228_NativeCompoundHandlesAnExistingManagerBalance` |
| V4LE-238 | M | Pending D | Settle the fee on deactivation, fresh interval on activation | Pending | No dedicated named regression in this checkout |
| V4LE-245 | M | B | `prev` pointers, O(1) unlink | `5eb6137` | `testV4LE245_ExternalArmingAtCapAllowsOnlyExistingTicks`<br>`testV4LE245_LiquidationUnlinksLoanBehind500Nodes`<br>`testV4LE245_TailUnlinkGasIndependentOfDepth` |
| V4LE-259 | M | Pending D | AutoCollect swap price-limited at the nearest armed peer trigger | Pending | No dedicated named regression in this checkout |
| V4LE-270 | M | F | Cap the daily debt quota when settled supply drops | `77240ee` | `testV4LE270_WithdrawalCapsRemainingDailyDebtQuota` |
| V4LE-295 | M | Pending D | Exact-output swap for the debt shortfall | Pending | No dedicated named regression in this checkout |
| V4LE-307 | M | Pending A1 | Consume only the fired node | Pending | No dedicated named regression in this checkout |
| V4LE-352 | M | Pending D | Zero-length window while active charges the full rate | Pending | No dedicated named regression in this checkout |
| V4LE-392 | M | Pending A2 | Fixed per-action gas budget; DEFER/revert when unfunded | Pending | No dedicated named regression in this checkout |
| V4LE-401 | M | B | O(1) membership index, swap-remove | `f65bd74` | `testV4LE401_MembershipCostIndependentOfTickOccupancy` |
| V4LE-443 | M | C | Size the AutoRange mint at the post-swap price | `a2ed691`, `9066343` | `testV4LE443_RemintUsesPostSwapPoolPrice` |
| V4LE-470 | M | C | Zero input side ⇒ no swap; no unchecked underflow in traversal | `a2b0448` | `testV4LE470_ZeroInputBeforeTraversal` |
| V4LE-509 | M | E | Sqrt-space cross price (S5) | `8e42445` | `testV4LE509_FuzzValuesAtFinalQuotePrecision` |
| V4LE-511 | M | E | Sqrt-space third-token quote (S5) | `5c9136c` | `testV4LE511_SubQ96RawFeedPriceRetainsPrecision` |
| V4LE-512 | M | E | Invert TWAP in sqrt space (S5) | `612fa41` | `testV4LE512_InvertedTwapAndSpotPreserveLowPricePrecision` |
| V4LE-551 | M | Pending A3 | Durable approval required for reminting modes; unarmed replacement otherwise | Pending | No dedicated named regression in this checkout |
| V4LE-581 | M | G | Yield fee rate recorded at deposit | `a9f4284` | `testV4LE581_ForceExitChargesDepositTimeYieldFee` |
| V4LE-740 | M | Pending D | AutoCollect requires `_isActivated`; walk-only V4LE-70 exemption | Pending | No dedicated named regression in this checkout |
| V4LE-783 | M | Pending D | Controller checkpoint before every hook-owned dynamic-pool swap | Pending | No dedicated named regression in this checkout |
| V4LE-787 | M | Pending D | Gate on the AUTO_COLLECT bit; flag/mode equivalence validated | Pending | No dedicated named regression in this checkout |
| V4LE-794 | M | Pending A1 | Classify v4-core transfer failure as DEFERRED | Pending | No dedicated named regression in this checkout |
| V4LE-829 | M | Pending D | `minLoanSize` clamp in `_repayDebtToVault` | Pending | No dedicated named regression in this checkout |
| V4LE-842 | M | G | Remint propagation for standalone automators (decision §5) | `4c2e2bb` | `testV4LE842_ArmedDirectExitBlocksLending`<br>`testV4LE842_ExecuteWithVaultPreservesIndependentExit` |
| V4LE-875 | M | C / Pending A2 | Quote stops at range/exhausted liquidity; read budget; gas budget | `281be8a` | `testV4LE875_EmptySegmentStopsAtTheRange` |
| V4LE-961 | M | Pending A3 | Lower range / relative-exit nodes shifted one spacing down | Pending | No dedicated named regression in this checkout |
| V4LE-1121 | M | F | `drip` before the liquidation health check (vault dripper registry) | `e0abe35` | `testV4LE1121_VestedFeesCanRestoreHealthBeforeLiquidation` |
| V4LE-1137 | M | H | `bidNext(expectedEpoch)` + `nextBidQuote` | `b54a4fe` | `testV4LE1137_QuoteBindsBidToExpectedEpoch` |
| V4LE-1146 | M | E | Sqrt after scaling (S5) | `13529fc` | `testV4LE1146_ScaleBeforeTakingSquareRoot` |
| V4LE-1181 | M | C | Bisection returns the smallest input that buys one unit next to a bound | `b87767e` | `testV4LE1181_RoutedPlanBuysTheMissingSide` |
| V4LE-1214 | M | F | Deposit floor on the lend exchange rate (wind-down mode) | `1af69d9` | `testV4LE1214_DepositsCloseBelowResolutionFloor` |
| V4LE-1376 | M | Pending D | Unconditional oracle-window check at AutoCollect entry | Pending | No dedicated named regression in this checkout |
| V4LE-1424 | M | C / Pending A1 | Same as 1181; restore branch no longer strips triggers | `44763ab` | `testV4LE1424_OverloadsAgreeAndSurplusRaisesInput`<br>`testV4LE1424_SamePoolFeePlanBuysOutputNearRangeBoundary` |
| V4LE-1454 | M | E | Aggregate quote-denominated fee obligation | `9fe2879` | `testV4LE1454_LegShortfallOffsetsOtherPrincipal` |
| V4LE-1479 | M | Pending D | Repay again after the consolidation swap | Pending | No dedicated named regression in this checkout |
| V4LE-1708 | M | Pending D | Non-migrating tagged add activates (or reverts) | Pending | No dedicated named regression in this checkout |
| V4LE-1942 | M | H | Throttled lease-action rent stays in the direct stream | `28afde9` | `testV4LE1942_ThrottledRentDeliveredOnNextTouch` |
| V4LE-2047 | M | Pending A3 | Carry `autoLeverageBaseTick` across remint; leverage after range when due | Pending | No dedicated named regression in this checkout |
| V4LE-2147 | M | Pending A2 | Transient walk guard; S1 | Pending | No dedicated named regression in this checkout |
| V4LE-2151 | M | Pending A3 | Satisfied exit wins at dispatch | Pending | No dedicated named regression in this checkout |
| V4LE-2201 | M | Pending D | `poolKey.hooks == this` required at config | Pending | No dedicated named regression in this checkout |
| V4LE-2224 | M | Pending A1 | Actions size swaps from their own proceeds (`_decreaseLiquidity` delta) | Pending | No dedicated named regression in this checkout |
| V4LE-2432 | M | B | Pop from the end; no deferred drain | `f88b1f6` | `testV4LE2432_RearmingKeepsOnlyDistinctLiveIds` |
| V4LE-2949 | M | F | Zero-debt transform skips the valuation | `db444ce` | `testV4LE2949_ZeroDebtTransformNeedsNoValuation` |
| V4LE-2985 | M | E | Unfundable charge ⇒ total liquidation, no revert | `5acce20` | `testV4LE2985_UnfundableLiveChargeSizesFullLiquidity` |
| V4LE-2999 | M | Pending D | Recorded lend owner; skip when `ownerOf` differs | Pending | No dedicated named regression in this checkout |
| V4LE-3197 | M | F / Pending A2 | Transient-bound flash callback; S1 on the hook side | `3fc60ce` | `testV4LE3197_CallbackRequiresPendingFlash` |
| V4LE-3270 | M | C | Largest fully-quotable plan at the cap instead of `Quote_Truncated` | `3d78c88` | `testV4LE3270_RouteTruncationReturnsAnExecutablePrefix`<br>`testV4LE3270_SamePoolTruncationReturnsAnExecutablePrefix` |
| V4LE-3410 | M | Pending A2 | Reward paid after the liquidity add; WETH | Pending | No dedicated named regression in this checkout |
| V4LE-3663 | M | Pending A1 | Deactivate only when no node remains (activation invariant) | Pending | No dedicated named regression in this checkout |
| V4LE-3769 | M | C | Gross-up rounds up | `1687da5` | `testV4LE3769_GrossInputReachesThePlannedPrice` |
| V4LE-3896 | M | Pending A1 | Route pool outside the window ⇒ DEFER (sidecar pre-flight) | Pending | No dedicated named regression in this checkout |
| V4LE-4099 | M | Pending A2 | Dispatch gate verifies the live trigger equals the popped tick | Pending | No dedicated named regression in this checkout |
| V4LE-5957 | M | C | Plan clamped to the held amount; zero-side guard | `120dbdc` | `testV4LE5957_PlansRespectHeldAmountsAtBothBounds` |
| V4LE-6031 | M | G | Deleverage repayment grossed up by the cost bound (+ hook twin) | `4efa057` | `testV4LE6031_NearLiquidationDeleverageWithOnePercentRoute`<br>`testV4LE6031_NearLiquidationRemovalCoversConversionCosts` |
| V4LE-6299 | M | C | Cast-free range tails | `983759f` | `testV4LE6299_DustSegmentPlansWithinHoldings` |
| V4LE-6441 | M | C | Planner takes the position's price limit as its stop | `da6ed51`, `905e82f` | `testV4LE6441_SamePoolAndRouteObserveExecutionStop` |
| V4LE-6521 | M | C / Pending A2 | Per-plan read budget on the zero-fee walker; gas budget | `d91e88c` | `testV4LE6521_AnalyticPlannerHasAFixedReadBudget` |
| V4LE-6531 | M | Pending A1 | Vault cash/limit shortfall ⇒ DEFER (sidecar pre-flight) | Pending | No dedicated named regression in this checkout |
| V4LE-6543 | M | C | `autoRange` reverts instead of swapping back | `34a0919` | `testV4LE6543_DirectRemintFailureRollsBack`<br>`testV4LE6543_VaultRemintFailureRollsBack` |

## Verification

WS-E oracle fork tests passed (19), as did its controller and net-collateral suites (233). WS-F targeted local tests passed (28), plus the native liquidation and remint fork regressions (2). These figures cover the individual workstream branches.

| Contract | Runtime on the WS-E/F branches (bytes) |
|---|---:|
| RevertHook | 24,060 |
| RevertHookPositionActions | 24,177 |
| RevertHookAutoLendActions | 22,142 |
| RevertHookAutoLeverageActions | 18,675 |
| RevertHookMigrationActions | 13,484 |
| RevertHookSwapActions | 6,559 |

The combined hook runtime and seven sidecars require a fresh size measurement after hook integration. The final CI glob, archive fork suites, invariants and action gas profiles also require a combined-branch run. External re-review and Cantina publication are pending.
