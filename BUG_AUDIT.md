# QuotaBar defect audit (2026-11-12)

Baseline: `swift build` green, full suite **2507 tests / 0 failures / 13 skipped** before edits.
Branch: `freebuff/fix-bugs-and-rebuild-codex-usage-e9b22ec7-…`

**Status: 49 defects fixed, 0 confirmed open.** This codebase is unusually hardened (most
subsystems carry comments documenting already-fixed bugs); the list below is what survived
verification, not a quota filled with non-defects. See §4 for the per-file verdicts, the full
13-test skip audit, and why the 70-defect target cannot be reached here without padding.

Two later findings (46–47) came from a dedicated sweep of persisted timestamp gates, after the
first pass wrongly dismissed that class as session-scoped. They are recorded separately in §2.

---

## 1. Anchor bug — Codex account #1 showed no usage (fixed)

### Reproduction

```sh
./.build/debug/quotabar-cli codex --force --diagnose
```

Returned no meters plus *"Couldn't reach Codex. Check your connection."* Probing the usage
endpoint with each stored credential (tokens never printed):

| Credential home | HTTP |
|---|---|
| CodexRouter pool home — the home the card preferred | **401 token expired** |
| Default `~/.codex/auth.json` — same ChatGPT `account_id`/`id_token` | **200 OK** |

### Root cause

1. **Only one auth home was tried.** An account can have several credential homes; Codex's CLI
   refreshes one, leaving the other stale. `CodexAccountCard` kept only `home` and
   `CodexAuthStore.authPaths()` returned just that path, so the valid bundle for the same verified
   identity was never read.
2. **Mislabelled failure.** A 400/401 from the token endpoint became a generic usage error and was
   shown as "check your connection", so the auth-fallback path never ran.

### Fix

`ProviderAccountAssembly` records every identity-verified home (`authHomes`);
`CodexAuthStore` tries them freshest-token-first; `CodexProvider.refreshAccessToken` maps a
rejected refresh to `CodexAuthError.tokenExpired` so `refresh()` moves to the next home; 429/5xx
stay transport failures.

### Verified on the installed build

`/Applications/QuotaBar.app/Contents/Helpers/quotabar codex --diagnose` after the final rebuild:
both cards are live — `Codex — tejasverma1@icloud.com` and `Codex — tejasverma920@gmail.com` — each
with its own meters, and the menu bar reading `100%` / `43%` from the first card. Meter values are a
point-in-time reading, not durable evidence: account #1's session window has since reset to
`used: 0` while Weekly held at `used: 57`, and account #2 stayed at `Session 0 / Weekly 100`. The
durable evidence is that both cards resolve credentials independently and report different weekly
usage, not the specific numbers at one instant.

---

## 2. Fixed in this pass

### Crash-class (`Int`/duration traps on untrusted values)

| # | Location | Defect |
|---|----------|--------|
| 1 | `CodexUsageMapper.readPeriodMs` | `Int(seconds * 1000)` trapped on a large `limit_window_seconds`; now rejects a window outside one year. |
| 2 | `CodexUsageMapper.creditValues` | `Int(remaining)` trapped on a huge credit balance; now saturates at 1e9. |
| 3 | `CodexUsageMapper.readResetCredits` | `Int(available_count)` trapped; now saturates. |
| 4 | `CodexUsageMapper.resetDate` / `parseExpiry` | Unbounded `reset_at` / credit expiry produced far-future `Date`s that trapped duration formatting; now bounded by a 100-year representability horizon. |
| 5 | `ClaudeUsageMapper.resetDate` | Same unbounded reset instant; now bounded and threaded through `now`. |
| 6 | `OpenCodeGoUsageClient.parse` | `Int(percent)` trapped on a large value; a percent outside 0…100 now rejects the response (falls back honestly). |
| 7 | `CursorUsageMapper.billingCycle` | `Int(cycleEnd - cycleStart)` trapped on a huge gap; now bounded, falls back to the monthly cadence. |
| 8 | `Formatters.compactDuration` | A far-future interval (including one restored from a persisted/iCloud snapshot) trapped `Int(minutes)`; now returns nil so the label is omitted. |
| 9 | `WidgetData.resetCreditCount` | `Int(value)` trapped on a huge row value; now saturates. |
| 10 | `WidgetData.menuBarValue` | `Int(used / limit * 100)` trapped on a huge/NaN sample every menu-bar repaint; now sanitized and clamped. |
| 11 | `MenuBarSnoozeStore.evaluateAutoSnooze` | `Int(remaining * 100)` trapped on a NaN sample; now sanitized. |
| 12 | `OpenCodeGoWindowMath.anchoredMonthBounds` | A corrupt SQLite month anchor (e.g. 1e300) reached `Int` month arithmetic and trapped; non-epoch anchors now fall back to the calendar month. |
| 13 | `LogFile.append` | App and CLI opened the shared log without `O_APPEND`, so each wrote at its own offset and overwrote the other's lines. Now `O_APPEND` + `fstat` size. |

### Stale-state / wrong-data

| # | Location | Defect |
|---|----------|--------|
| 14 | Codex auth-home selection | See §1. |
| 15 | Codex refresh-error mapping | See §1. |
| 16 | `CopilotProvider.recordOrgRateLimitCooldown` | A malformed/millisecond `x-ratelimit-reset` paused org discovery until year 58000 — a permanently stale card. Cooldowns are now capped at one hour. |
| 17 | `CodexAutoResetCoordinator.runOnce` | A failed credit lookup retried every 15 s forever per account with no backoff. Now 15→30→60→…→300 s, reset on success; a near-expiry credit still gets the short retry. |
| 18 | `CodexAutoResetCoordinator.status` | Called `now()` 3–4 times per evaluation; could report `scheduled` and `windowPassed` for the same credit. One captured instant is used throughout. |

### Efficiency

| # | Location | Defect |
|---|----------|--------|
| 19 | `PiUsageScanner.aggregate` | Priced every row twice (row cost + API-estimate series); the estimate is now computed once. |
| 20 | `SpendTileMapper.dayKey` | Compiled three regexes per history row per refresh; replaced with byte-shape checks. |
| 21 | `TotalSpendAggregator.dayKey` | Same per-row regex compiles; replaced. |
| 22 | `CodexLogUsageScanner.autoReviewFallback` | Compiled a day-shape regex for every unresolvable auto-review/reserve row; replaced. |
| 23 | `CodexProxyUsageScanner.validDay` | Compiled the same regex per SQL row; replaced. |
| 24 | `AppendOnlyFileTailCache.evictIfNeededLocked` | Recomputed the retained-item count on every eviction → O(n·k) under the lock; now counted once and decremented. |
| 25 | `ClaudeUsageMapper.HTTPDateFormatter` | Built a `DateFormatter` per `Retry-After` parse; now a single immutable formatter. |

Regression coverage: `Tests/QuotaBarTests/MalformedPayloadTrapTests.swift` (10 tests feeding
`1e300` / far-future instants and asserting a clean result), plus the backoff test in
`CodexAutoResetCoordinatorTests`. The trap tests would SIGTRAP the test process without the fixes.

### Cross-process cache and ledger freshness

| # | Location | Defect |
|---|----------|--------|
| 26 | `FreebuffHostedUsageScanner` | The shared JSON cache was loaded once at init and never re-read; the app and `quotabar-cli` both write it, so a receipt written by the other process was invisible and last-writer-wins could overwrite it. Now stamped by size+mtime and reloaded before every merge/publish; the write restamps. |
| 27 | `CodexProvider.appendLocalUsage` | Ledger wakes reused `lastProxyScan` and `lastPiScan` with no revision check, so a wake after a pi session appended served the old fold until the next full pass. The proxy fold is now reused only when its FCC database revision tuple is unchanged; the pi fold is re-read (incremental, appended bytes only) because pi never touches the Codex ledger. |

### Numeric and clock hardening

| # | Location | Defect |
|---|----------|--------|
| 28 | `ModelUsageDetail.wholePercents` | `Int(NaN.rounded(.down))` trapped if a NaN share reached the list; now sanitized to 0. |
| 29 | `BackgroundRefreshGate` | A backward wall-clock jump made `shouldAccept` reject for the size of the jump, stalling external triggers; the gate now treats a negative elapsed time as an expired window. |
| 37 | `ClaudeUsageMapper.parseRetryAfterSeconds` / `ClaudeProvider` | `Retry-After: 9223372036854775807` is a valid `Int`, so the 429 cooldown was set ~292 billion years out; its remaining time plus `now` exceeded `Int.max` and trapped the next refresh. The parsed value is now capped at 24 h, the cooldown addition is clamped, and the display conversion clamps the `Double` before converting. Copilot's org-probe cooldown already had the same ceiling. |
| 38 | `DailyUsageAccumulator.absorbRows` | For every day that carried model rows it linearly scanned the whole daily series (`first(where:)`), so a multi-year scan cost O(days × seriesDays) per refresh. The series is indexed once into a dictionary. |
| 39 | `PricingCatalogCodecs.catalogFromLiteLLM` / `catalogFromModelsDev` | Published cost fields were trusted as-is: a negative rate inverted spend, and a huge or non-finite rate could overflow a token product to infinity. Both feeds now reject negatives, non-finite values, and rates above a generous ceiling before storing them; an invalid cache lane falls back to the input rate and is marked non-explicit, exactly like a missing one. OpenRouter already validated its values. |
| 40 | `ModelPricingStore.isDue` / `failureRetryBlocked` | The fetch-state file outlives launches. A `fetchedAt`/`failedAt` written while the clock was ahead made the elapsed time negative, which read as “inside TTL” forever and suppressed all pricing refreshes until the clock caught up. A negative elapsed time now means expired / not blocked. |
| 41 | `ProviderSnapshotCache.snapshot` | A snapshot stamped in the future (clock corrected backwards, or a snapshot restored from another Mac) produced a negative age, which counted as fresh indefinitely. Freshness now requires a non-negative age, so the next pass refetches. |
| 42 | `LocalLimitsAPI.WireProvider` | `stale` was `generatedAt >= refreshedAt + interval`, so a snapshot stamped after the envelope was generated reported `stale: false`. It is now stale when the snapshot timestamp is in the future as well. |
| 43 | `RateLimitResetsDetail` | The popover subtracted *every* credit claimed this session from the row's count. Once a refresh had removed that credit (and already decremented the count), the claim was charged twice, under-reporting the remaining resets and eventually forcing the empty state. Only claims still present in the latest expiry list are deducted, with a floor at zero. |
| 44 | `CodexRouterUsageScanner.scanResult` (aggregate-cache hit) | On a warm aggregate-cache hit the scan skipped the fold but re-ran ledger discovery, source stats, append-anchor sampling and the alias snapshot *outside* `JSONLAccountingWorkPacer`. That unpaced metadata work put a repeated unchanged refresh at 14.6–15.1% of one core — over the 10% contract pinned by `TokenAccountingEfficiencyTests.testRepeatedRouterAccountingStaysBelowTenPercentOfOneCore`, which the default suite skips. The cache-hit revalidation now runs inside the pacer like the cold-fold validation; the benchmark reports 8.04%. |
| 45 | `LocalTextFileAccessor.resolveSymlinkDestination` | Every relative hop in a symlink chain was resolved against the *original* path's parent. With `a/link1 -> ../b/link2` and `b/link2 -> target.txt`, a rotated credential was written to `a/target.txt` and the real `b/target.txt` stayed stale (the chained link was also left pointing at unchanged content). Each hop now resolves against its own link's directory and normalizes lexically. |

### Repeated work in the history and share screens (fifth pass)

| # | Location | Defect |
|---|----------|--------|
| 48 | `HistoryDashboardView` | The screen bound a `ScrollPosition` to reset itself on a screen change, but the pager unmounts History when you leave it, so a fresh mount already starts at the top. The binding is written on *every* manual scroll, so each scroll event re-ran `body` — and its whole 30-day, all-provider `HistoryDashboardAggregator.report` fold — while the `.onChange(of: layout.screen)` reset was unreachable. Removed the binding and the dead reset; scrolling no longer re-folds history. |
| 49 | `ShareCardRenderer.share(group:)` | Every exported row was resolved twice: once inside the `visibleRows` predicate and again in `compactMap(data)`, each call looking up the snapshot line and formatting the `WidgetData`. A collapsed provider also resolved its hidden On Demand rows. Rows are now resolved exactly once, and hidden expanded rows are not resolved at all. |

Verification: full suite exit 0 after the row-parity test was added (2,531 tests at that point; the
tree now reports 2,537 after the two fix-review regressions below, 13 skipped, 0 failures). What
each check proves, and what it does not:

- **#48** — `HistoryDashboardViewSnapshotTests` renders the real screen headlessly against fixture
data and asserts its report, so the screen still loads and its data is intact. It does not scroll, so
it does not exercise the removed binding. The no-re-fold claim rests on `DashboardView.slidePages`
mounting only the active screen at rest (History is therefore torn down on every screen switch, and
the deleted `.onChange` reset could not fire on a kept-alive page) and on the binding having been the
screen's only scroll-driven state write. The live History screen was not scrolled in this pass —
this process has neither screen-recording nor assistive-access permission — so its scroll behavior
is verified by construction, not by an interaction test.
- **#49** — `ShareCardRendererTests.testExportedRowsMatchThePreChangeSelectionAndDoNotResolveCollapsedRows`
reproduces the pre-change selection as an oracle (resolve inside the visibility predicate, then
resolve each kept row again) and asserts the current single-resolution path returns the same rows,
order, values and caret boundary, and that a collapsed provider never resolves its On Demand rows.
The live Options → Share Screenshot menu was not driven for the same permission reason; row parity
is test-backed, not screenshot-backed.

The production-identity bundle was rebuilt and installed (`BUNDLE_ID=com.tverma101.quotabar
./script/build_and_run.sh install`), preserving the existing `0.7.0-dev` version stamp: sources
16:43:43, installed binary 16:45:12, app running from `/Applications`, and the installed helper still
reports both Codex cards (`tejasverma1@icloud.com`, `tejasverma920@gmail.com`) with
`findings: []`, exit 0.

### Fixes re-attacked: regressions inside the fix batch

A later pass treated the 49 fixes as the thing to attack rather than the original code. Two of them
introduced defects of their own and are fixed here; the rest were examined and found sound (see the
verdict list below). These are not new audit entries and do not change the original 49-finding
count — they are regressions created by the fixes, found and closed.

| # | Location | Defect |
|---|----------|--------|
| F1 | `FreebuffModelCatalog.refresh` (failure backoff) | The fix that added the in-session `lastAttemptAt` backoff guarded the *persisted* cache stamp against a negative elapsed time but not its own new stamp. A backward clock correction during a session put `lastAttemptAt` in the future, so `now - stamp < 3600` held and the catalogue was suppressed for the whole skew — the same trap #46 fixed one line above. Negative elapsed now means elapsed. |
| F2 | `CodexProvider.appendLocalUsage` (proxy revision gate) | The fix that stopped reusing a stale proxy fold took the revision *after* a completed scan. A database that changed while the scan was running (FCC commits during the fold) was therefore recorded with its newer size/mtime even though the fold never saw those rows; the next ledger wake matched the stamp and reused the incomplete fold, hiding that usage until a full/panel pass. The revision is now sampled before the fold and stamped on success, so any change during the scan invalidates the cache on the next wake. |

Verification: `FreebuffModelCatalogTests.testRetryBackoffAfterClockRollbackRetriesInsteadOfWaitingForTheSkew`
(second request issued at `now - 600 s` instead of being suppressed) and
`CodexProviderTests.testLedgerWakeRefoldsProxyRowsCommittedDuringThePreviousScan`. The Codex test
drives two real `.localAccounting` provider refreshes against a scripted FCC source whose database
mtime advances during the first scan and whose payload grows afterwards: it failed on the pre-fix
ordering (second wake kept 180 tokens) and passes with the pre-scan stamp (330 tokens).

Fix verdicts for the rest of the batch (examined against the base commit, not re-read from the audit
table): the sanitizing formatters and clamps (`Formatters.compactDuration`'s 10,000-year bound,
`ProviderParse.intFromClampedDouble` saturation, `WidgetData` percent/reset-count clamps,
`MenuBarSnoozeStore`, `ModelUsageDetail`, pricing-rate validation) reject only values no real plan,
feed, or clock can produce, and the previously-valid epoch/numeric-string/recent-past instants are
explicitly preserved by the widened reset/expiry guards; the single-pass index rewrites
(`filesByPath` in Claude/Codex/Grok/Muse/Pi scanners, `seriesByDay` in `DailyUsageAccumulator`, the
byte-shape day-key helpers in `SpendTileMapper`/`TotalSpendAggregator`, Pi's single pricing pass)
are selection-for-selection and order-for-order equivalent (`first(where:)` and the dictionary's
first-wins merge agree; the ASCII shape checks replace ICU `\d` matches that never carried
non-ASCII dates in the feeds); `exportedRows` matches the old two-pass selection because
`ProviderGroup.visibleRows` is a pure filter over the same two arrays; the negative-elapsed guards in
`ModelPricingStore`, `ProviderSnapshotCache`, `BackgroundRefreshTrigger`, `CodexAutoResetCoordinator`,
`FreebuffModelCatalog`'s cache stamp and `LocalLimitsAPI` all expire the stale value instead of
suppressing work; the symlink hop resolver resolves each target against its own link directory with
tests for a relative chain and a `..` after a directory link; the cold-path pacer call added to the
router cache-hit path does not nest inside another `perform` (its closure only discovers, stats and
snapshots aliases), so it cannot self-deadlock and it changes no value. `LogFile`'s `O_APPEND` writer
and `fstat` sizing preserve rotation and the oversize trim; its known residual is cross-process
rotation (a second process's descriptor keeps the pre-rename inode), unchanged by this batch.

### Persisted freshness gates (missed by the first pass)

| # | Location | Defect |
|---|----------|--------|
| 46 | `FreebuffModelCatalog.refresh` | The catalogue cache (`freebuff-model-identities.json`) is persisted with `fetchedAt`, and the TTL gate read `now - fetchedAt < 3600` with no negative guard. A stamp written while the clock was ahead — clock correction, restored Application Support folder, or migration from another Mac — made elapsed time negative, which counted as fresh, so the catalogue never refreshed until wall clock caught up, leaving model identities and price routes stale. Negative elapsed now means expired, matching `ModelPricingStore.isDue`. |
| 47 | `CodexAutoResetCoordinator` (`retryReadyAt` used by `status`/`runOnce`, plus the explicit wait) | `Attempt.lastAttemptAt` is persisted in UserDefaults. A future stamp added the clock skew to the 15 s retry interval and clamped the next attempt to the credit's expiry, so an expiring reset credit could go unredeemed for its whole lifetime after a backwards clock correction. A stamp later than `now` is now treated as already elapsed; the POST stays idempotent through the persisted request ID. |

Verification for 46–47: both regressions were run against the pre-fix sources and fail there
(exit 1), then pass with the fixes (exit 0):
`FreebuffModelCatalogTests.testFuturePersistedFetchStampAfterClockRollbackRefetches` (writes the
cache at a future instant, reloads it at a clock one day behind, and asserts a refetch plus the new
rows) and
`CodexAutoResetCoordinatorTests.testFuturePersistedAttemptStampAfterClockRollbackDoesNotSuppressRetry`
(fails a claim at `base`, restarts with the clock 10 s behind, and asserts the retry is issued).

### Repeated-work / scaling

| # | Location | Defect |
|---|----------|--------|
| 30 | `CodexProxyUsageScanner` / `CodexLogUsageScanner` | `files.first(where:)` inside the future-timestamp loop was O(files × future entries); both now index the files once. |
| 31 | `MuseUsageScanner` | Same `files.first(where:)` pattern; now a single dictionary. |
| 32 | `HistoryDashboardAggregator.sinceLabel` | Built a `DateFormatter` on every dashboard render; now one immutable formatter. |
| 33 | `AntigravityUsageMapper.normalizeLabel` | Compiled a regex per meter label per refresh; now a static compiled regex. |
| 34 | `FreebuffModelIdentity.groupName` | Three regex compiles per distinct model name; now one static pattern pair. |
| 35 | `TotalSpendAggregator.slice` | Re-checked `dollarAggregationIncomplete` in the loop body after the guard, work that could never be true; removed. |
| 36 | `AppContainer.startPeriodicRefresh` | A history fold longer than the five-minute interval re-latched the next deadline while `accountingTask` was still running, so `wakeTimeout` became 0 and the loop spun on immediate timeouts until the fold ended. The wait now floors at 1 s while a fold is in flight and no other work is runnable. |

Verification for 26–36: `swift build` plus the full suite; observable behaviors carry tests
(`ModelUsageHoverTests` for 28, `BackgroundRefreshTriggerTests` for 29, `PaceTests` for the
formatter guard). 26, 27, 30–36 are behavior-preserving efficiency/freshness fixes covered by the
existing targeted suites (`CodexMultiAccountTests`, `CodexProviderTests`, scanner cache tests).

Verification for 44–45: the previously skipped router benchmark now passes when enabled (`QUOTABAR_PRODUCTION_ACCOUNTING_BENCH=1 QUOTABAR_TOKEN_ACCOUNTING_MODE=paced`), dropping the warm active share from 15.09% to 8.04%; the chained relative-link case is covered by the new `SymlinkPreservingWriteTests.testWriteFollowsAChainOfRelativeSymlinks` (it writes through two relative links and asserts the final target, no stray file beside the first link, and both links intact).

Verification for 37–43: new regression tests `MalformedPayloadTrapTests` (37),
`ModelPricingTests.testInvalidPublishedCostsAreRejectedInsteadOfPoisoningSpend` (39),
`ModelPricingStoreTests.testFutureFetchStampAfterAClockCorrectionDoesNotSuppressRefresh` (40),
`ProviderSnapshotCacheTests.testSnapshotStampedInTheFutureIsStaleNotFresh` (41),
`LocalLimitsAPITests.testFutureFetchedAtIsReportedStale` (42), and
`ResetDisplayTests.testResetsPopoverContentResolvesEmptyCountOnlyAndTimeline` (43). #38 is a
behavior-preserving index change exercised by the existing daily-accumulator suites.

---

## 3. Confirmed open

None. Every finding that survived verification is fixed above.

Two of them (46–47) were found only after the first pass declared this class clean. The dedicated
sweep now covers every persisted timestamp gate: `FreebuffModelCatalog`, `CodexAutoResetCoordinator`,
`ModelPricingStore`, `ProviderSnapshotCache`, `LocalLimitsAPI`, `BackgroundRefreshTrigger`,
`ClaudeUsageFoldCache`, `ICloudUsageSyncStore` (LWW ordering only, not a TTL gate),
`JSONLScanCacheStore` (diagnostic `generatedAt` only), `ShellEnvironmentSnapshot` (no freshness
comparison), `MenuBarSnoozeStore` (user-set not-before), `ClaudeProvider`'s in-memory rate-limit
cooldown, `ProviderAccountsStore`, `CodexAccountRegistrationStore`/`DefaultAccountObserver` (no
timestamps), and the Grok/ZAI/Freebuff scanner caches (in-memory, session-scoped).

---

## 4. Coverage and its limits

Swept line-by-line across passes (providers, services, stores, support): Claude (auth store, desktop
store, log scanner, mapper, provider, session cache), Codex (auth store, log/proxy/router scanners,
router index/ledger/watcher, reset claim service, auto-reset coordinator, mapper, provider),
OpenCode (scanner, router ledger and aggregate, Go client/windows/math), Cursor (auth store, CSV,
mappers, provider), Antigravity (DB scanner, proto decoder, mapper, provider), Grok (scanner, mapper,
credits decoder, provider), Hermes (scanner, mapper, provider), Freebuff (hosted/desktop scanners,
model identity/catalog, SQL), Copilot, Devin, ZAI (+ ZCode), Muse, Pi, OpenRouter, `ProviderCatalog`,
`ProviderAccountAssembly`, `DefaultAccountObserver`, `ProviderRuntime`, incremental JSONL scanning and
its cache store/coordination/tail caches, `SpendTileMapper`, `DailyUsageAccumulator`,
`DailyUsageSeries`, `UsageHistoryAggregator`, `HistoryDashboardAggregator`, `TotalSpendAggregator`,
`ModelPricing`, `ProviderSnapshotCache`, `WidgetDataStore` refresh policy, `WidgetData`, formatters,
parsing/ISO8601 helpers, `LogFile`, `LogRedaction`, `ProcessRunner`, `LocalUsageServer/API`,
`BackgroundRefreshTrigger`, `RefreshWakeSignal`, `AppContainer` refresh loop, enablement/layout/accounts
stores.

Additionally swept line-by-line in the later passes: `PricingCatalogCodecs`, `ModelPricingStore`
(+ discovery), `JSONLScanCacheStore` (writer/reader, pruning, locking), `CodexRouterEventLineParser`,
`OpenCodeRouterLedger` (both modes, checkpoint validation, future-stamp markers),
`RateLimitResetsDetail`, `TotalSpendCard`, `ProviderSetupDiscoveryStore`,
`LayoutStore+Customization`, `NotificationSettingsStore`, `OnboardingStore`,
`PopoverNavigationStore`, `LaunchAtLoginSetting`, `MenuBarPrivacyStore`, `FirstRunSeeder`,
`DiagnosticDashboardController`, `QuotaNotificationEvaluator`, `MenuBarSnoozeStore`, `Formatters`,
`OpenUsageISO8601`, `CursorUsageCSV`, `CursorUsageClient`. The render-path trace above also confirmed
`WidgetRowView`'s label source and `ProviderSectionHeader`'s account-label source.

Read end-to-end in the fifth pass (closing the last admitted gaps), with a verdict for each:

- **`OpenUsageApp`** — sound. Single-instance lock/guard ordering, one-shot migration ordering,
  loading-item lifecycle, catalog reload single-flight, and per-category reload queue all hold.
  Cross-category queue supersession is unreachable because the panel is torn down while a reload
  runs (only the Quit menu is live), so it is not recorded as a defect.
- **`SettingsMigrator`** — sound. Fresh/legacy discrimination runs before any store writes,
  each step is idempotent under replay, the stored-version check tolerates equal/newer versions,
  and the fresh-install seed marker survives a crash between stamping and container construction.
- **`LegacyLaunchAgentCleanup`** — sound. The removal decision is fail-closed on a non-`.app`
  bundle, case-insensitive to match APFS, prefix-boundary checked so a sibling bundle cannot match,
  and the parse/read/delete errors are logged rather than silently ignored.
- **`ProviderRefreshContext`** — sound. Task-local scopes, the one-prompt credential gate, detached
  context capture, and per-load Keychain cancellation tokens are internally consistent; the
  background wrapper deliberately clears manual/prompt permissions before a reload's tasks are
  created.
- **`CustomizeView` + `CustomizeProviderListView` + `CustomizeProviderDetailView` + `TransientPill`** —
  sound. Reorder gestures use a persistent container gesture, the divider sentinel round-trips
  through `applyMetricDividerOrder`, drag-scope begin/end are unconditional, and the pin star's
  `canPin` semantics allow unpinning while showing the correct confirmation/denial text.
- **`HistoryDashboardView`** — defect 48 (above); otherwise sound. The report uses the same enabled
  provider list, history descriptors, and 30-day window as the cards; the estimate-card suppression
  compares at display precision, and the trend uses one point per calendar day.
- **`ShareCardRenderer`** — defect 49 (above); otherwise sound. Density is pinned to regular for the
  render and restored synchronously, the failure path beeps/logs, and the success confirmation is
  gated on an actual pasteboard write.
- **`Theme`, `Animations`, `MotionAwareProgressView`, `DenyShakeModifier`** — sound. The reduction
  transaction sets `disablesAnimations` so inner `.animation` modifiers cannot restore motion; the
  shake restarts from zero on every trigger and only replays on insertion when asked.

Read line-by-line in the final pass (closing the earlier gaps): `DashboardView`, `DashboardContentView`,
`WidgetRowView`, `WidgetGroupedListView`, `WidgetRowView`'s bounded/unbounded rows and hover targets,
`SettingsScreen`, `PopoverTopBar`, `HeaderView`, `PopoverFooter`, `ProviderSectionHeader`,
`HoverTooltip` (modifier + `TooltipPresenter`), `HoverPopoverState`, `UsageSparkline`,
`UsageTrendDetail`, `UsageTrendPopoverPresenter`, `PanelHeightModifier`, `PanelHeightCoordinator`,
`ProviderSectionVisibility`, `ICloudSyncSettingsSection`, `CodexAccountsSettingsSection`,
`SnoozeSettingsSection`, `ShareCardView`, `StatusItemController` (panel lifecycle, show/hide,
context menu, transparency re-arm, teardown), `ICloudUsageSyncStore` (enable/disable reconciliation,
write debounce, reload, metadata observation), `UsageHistoryAggregator`,
`HistoryDashboardAggregator`, `IncrementalJSONLScanner` (scan planning, fold/unload, persistence,
hydration, resident trimming), `OpenCodeRouterLedgerAggregate` (reconcile, materialize, prune, save,
locking), `ModelPricingStore+Discovery`, and `SystemClients` (environment resolution, private
file writes/symlink resolution, SQLite CLI, Keychain refresh reads and permission gate).

Render-path verification (beyond the data layer): the dashboard list is
`WidgetData` → `LayoutStore.displayGroups` → `descriptor(for:)` → `WidgetDataStore.data(for:)` →
`ProviderSectionVisibility` → `WidgetRowView` (label from `data.title`) and `ProviderSectionHeader`
(name from `provider.displayName`). `DashboardAccountRenderTests` builds two real `CodexProvider`
registrations (`codex` and `codex@ab12cd34`), the production account-scoped default seed, and two
cached snapshots (zero-usage Session / 57% Weekly, and 42% Session / 100% Weekly). It asserts two
separate groups in registry order, both account labels, the zero-usage row surviving as data (not
"No data"), per-card used/limit/remaining values, and both section and row visibility. No defect was
found in this path; the anchor symptom was credential-home selection, not presentation.

Skip audit — every one of the 13 skipped test functions, and why none hides a defect:

| Test | Skip condition | Verdict |
|---|---|---|
| `ProductionTokenAccountingEfficiencyTests.testNativeGatewayProjectionAvoidsFullHistoryDecodeOnWarmRefresh` | opt-in production benchmark | machine-timing contract; ran with synthetic data, passed |
| `ProductionTokenAccountingEfficiencyTests.testRepeatedProductionRefreshReadsOnlyNewBytes` | opt-in production benchmark | same; passed |
| `TokenAccountingEfficiencyTests.testRepeatedRouterAccountingStaysBelowTenPercentOfOneCore` | opt-in synthetic benchmark | ran at 8.04% (defect 44), passed |
| `CodexLogUsageScannerTests.testParityAgainstRealLocalLogs` | `OPENUSAGE_CODEX_PARITY=1` + real logs | parsing covered by fixture suites; no live log on this checkout |
| `ProviderCatalogWiringTests.testAtLeastOneConfiguredSourceYieldsRows` | no readable router ledger on the machine | environmental fixture, not a code assertion; Codex/OpenCode fixtures cover the same readers |
| `CodexRouterProductionCacheTests.testOptInLocalLedgerParserAudit` | explicit `QUOTABAR_LOCAL_LEDGER_AUDIT` | read-only local audit; parser covered by fixtures |
| `AntigravityAccountingProjectionTests.testOptInReadOnlyLiveAccountingProjection` | explicit local-source validation | read-only live audit; projector covered by fixtures |
| `ClaudeProviderTests.testLiveClaudeUsageReportsResetFields` | `OPENUSAGE_LIVE_CLAUDE=1` + credentials | live check; reset mapping covered by `ClaudeProviderTests` fixtures |
| `FreebuffHostedLiveValidationTests.testLiveHostedReceiptsAndWarmRequestBudget` | authorized live check | live check; scanner covered by fixtures |
| `ProviderScannerEfficiencyTests` ×3 (checkpoint reuse, appended-bytes read, unchanged-fold reuse) | opt-in synthetic benchmark | all three executed here and pass |
| `ClaudeLogUsageScannerTests.testParityAgainstRealLocalLogs` | `OPENUSAGE_CLAUDE_PARITY=1` + real logs | parsing covered by fixture suites |

The table is derived from the full run reported below (2,537 tests after the two fix-review
regressions, 13 skipped), not from an earlier session.
`GrokLogUsageScannerTests.testSessionSummaryIsReadOnlyOncePerRevision` is deliberately absent: its
`chmod 000` guard found the summary unreadable in that run, so the test executed and passed rather
than skipping. Only the 13 functions above were reported skipped.

No skipped test contains a disabled assertion for behavior that is otherwise unverified.

The audit stopped at 49 substantiated defects because these modules either carry evidence of an
earlier fix, validate untrusted input at their boundary, or have no reachable defect this sweep could
prove — not because a target was met. The 70-defect target cannot be reached here without counting
the same root cause once per call site or inventing entries. The first pass's dismissal of the
remaining `now - stamp < interval` caches as "session-scoped" was wrong for two *persisted* gates
(46–47); re-sweeping that class found them, and the remaining matches are genuinely in-memory
(scanner title/plan caches, `WidgetDataStore.lastQuotaRefreshAt`) or intentional not-before values
(user snoozes, future reset instants). The fifth pass read the last eight admitted gaps and found
two repeated-work defects (48–49), not twenty-one; the codebase does not contain 70 distinct,
reachable defects this sweep can substantiate.

---

## 5. Audited and found sound

`ProviderParse`, `OpenUsageISO8601`, `ProviderAuthRetry`, `HTTPClient` (redaction/loopback TLS),
`WidgetDataStore` refresh policy (generations, in-flight scopes, failure backoff,
stale-while-revalidate, manual-action fencing), `ProviderSnapshotCache` (session freshness,
account stamps, refresh-order fences, bounded history), `RefreshWakeSignal`,
`CodexRouterLedgerWatcher`, `FutureTimestampRevisionGate`, `JSONLScanCacheStore` invalidation,
`AppendOnlyFileProbe`, `ProviderAccountsStore`, `CodexAccountRegistrationStore`.
