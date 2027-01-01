import XCTest
@testable import QuotaBar

/// Covers the launch-time account guard on the snapshot cache (v9): when an account-aware card's
/// CURRENT account identity is known, a cached entry only paints if the account that produced it
/// (`producedByIdentityKey` stamp) matches. After an account swap at the same home the card id still
/// matches, so without the stamp check the previous account's limits/plan would show under the new
/// account until the first successful refresh. A card whose current identity is unresolved keeps its
/// cache (behavior identical to before the guard), and non-account providers are untouched.
@MainActor
final class WidgetDataStoreAccountCacheTests: XCTestCase {
    private func makeUserDefaults(_ name: String) -> UserDefaults {
        let suiteName = "WidgetDataStoreAccountCacheTests.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    private func provider(_ id: String) -> Provider {
        Provider(id: id, displayName: id.capitalized, icon: .providerMark("codex"))
    }

    private func snapshot(_ id: String, used: Double) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: id,
            displayName: id.capitalized,
            lines: [.progress(label: "Session", used: used, limit: 100, format: .percent)],
            refreshedAt: Date()
        )
    }

    private func makeStore(
        providers: [Provider],
        cache: ProviderSnapshotCache,
        defaults: UserDefaults,
        identityKeys: [String: String]
    ) -> WidgetDataStore {
        WidgetDataStore(
            registry: WidgetRegistry(providers: providers, descriptors: []),
            providers: [],
            cache: cache,
            defaults: defaults,
            providerIdentityKeys: identityKeys
        )
    }

    /// A mismatched stamp drops ONLY that entry: the swapped card starts blank until its refresh,
    /// while the other family's card with a matching stamp keeps painting.
    func testMismatchedStampDropsOnlyThatEntry() {
        let defaults = makeUserDefaults("mismatch")
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { Date() })
        cache.store(snapshot("claude", used: 40), producedByIdentityKey: "acct-OLD")
        cache.store(snapshot("codex", used: 50), producedByIdentityKey: "acct-B")

        let store = makeStore(
            providers: [provider("claude"), provider("codex")],
            cache: cache,
            defaults: defaults,
            identityKeys: ["claude": "acct-NEW", "codex": "acct-B"]
        )
        XCTAssertNil(store.snapshots["claude"], "swapped account's cached snapshot must not paint")
        XCTAssertNotNil(store.snapshots["codex"], "unswapped card must keep its cache")
    }

    func testCursorMeterRefreshRecoversHistoryOnlyForVerifiedMatchingAccount() async {
        let day = TestLocalInstant.date(2026, 11, 28, 12)
        for verifiedAccount in ["cursor-account-A", "cursor-account-B"] {
            let defaults = makeUserDefaults(verifiedAccount)
            let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", now: { day })
            let history = ProviderUsageHistory(series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-11-28", totalTokens: 500, costUSD: 1)
            ]))
            var previous = snapshot("cursor", used: 40)
            previous.refreshedAt = day
            previous.usageHistory = history
            cache.store(previous, producedByIdentityKey: "cursor-account-A")
            var meters = snapshot("cursor", used: 60)
            meters.refreshedAt = day
            let provider = VerifiedCursorProvider(snapshot: meters, identity: verifiedAccount)
            let store = WidgetDataStore(
                registry: WidgetRegistry(providers: [provider.provider], descriptors: []),
                providers: [provider],
                cache: cache,
                defaults: defaults,
                now: { day },
                providerIdentityKeys: ["cursor": CursorAuthStore.unresolvedCacheIdentityPrefix + "launch"]
            )

            XCTAssertNil(store.localSnapshots["cursor"])
            let outcome = await ProviderRefreshContext.$scope.withValue(.panelMeters) {
                await store.refresh(providerID: "cursor")
            }
            XCTAssertEqual(outcome, .refreshed)
            XCTAssertEqual(store.snapshots["cursor"]?.line(label: "Session"), meters.line(label: "Session"))
            XCTAssertEqual(store.localSnapshots["cursor"]?.usageHistory, verifiedAccount == "cursor-account-A" ? history : nil)
            XCTAssertEqual(cache.producedByIdentityKey(providerID: "cursor"), verifiedAccount)
        }
    }

    /// The export covers 30 days, so an older day only survives if a missed sign-in read or a switch
    /// to another account keeps it, including across a relaunch.
    func testGrokBuildHistoryReturnsOnlyForTheAccountThatRecordedIt() async {
        let now = TestLocalInstant.date(2026, 11, 28, 12)
        let accountA = "cursor-account-A"
        for interruption in ["cursor-account-B", CursorAuthStore.unresolvedCacheIdentityPrefix + "probe"] {
            let defaults = makeUserDefaults("grok-history-\(interruption)")
            func makeCache() -> ProviderSnapshotCache {
                ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", now: { now })
            }
            var recorded = snapshot("cursor", used: 40)
            recorded.usageHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-09-01", totalTokens: 500, costUSD: nil)
            ]))
            makeCache().store(recorded, producedByIdentityKey: accountA)

            let isMissedRead = interruption != "cursor-account-B"
            let runtime = VerifiedCursorProvider(snapshot: snapshot("cursor", used: 50), identity: interruption)
            if isMissedRead {
                runtime.snapshot = .error(provider: runtime.provider, message: "Sign-in unavailable")
            }
            func makeStore(launchIdentity: String) -> WidgetDataStore {
                WidgetDataStore(
                    registry: WidgetRegistry(providers: [runtime.provider], descriptors: []),
                    providers: [runtime], cache: makeCache(), defaults: defaults, now: { now },
                    providerIdentityKeys: ["cursor": launchIdentity]
                )
            }
            let store = makeStore(launchIdentity: accountA)
            XCTAssertEqual(store.snapshots["cursor"]?.usageHistory, recorded.usageHistory)
            _ = await store.refresh(providerID: "cursor", force: true)
            XCTAssertNil(store.localSnapshots["cursor"]?.usageHistory, "A's usage must not be stored under B")
            XCTAssertEqual(tokens(store), 500, "the one Grok Build card still counts A")
            XCTAssertTrue(store.includedRetainedHistory.isEmpty, "A must not get a second row")

            runtime.identity = accountA
            runtime.snapshot = snapshot("cursor", used: 60)
            let reopened = makeStore(launchIdentity: interruption)
            XCTAssertEqual(tokens(reopened), 500)
            await ProviderRefreshContext.$scope.withValue(.panelMeters) {
                _ = await reopened.refresh(providerID: "cursor", force: true)
            }
            XCTAssertEqual(reopened.snapshots["cursor"]?.usageHistory, recorded.usageHistory)
            XCTAssertTrue(reopened.retainedHistory.isEmpty, "A's tokens must not count twice")
            XCTAssertEqual(
                reopened.snapshots["cursor"]?.line(label: "Session"), runtime.snapshot.line(label: "Session")
            )
            XCTAssertEqual(makeCache().producedByIdentityKey(providerID: "cursor"), accountA)
        }
    }

    private func tokens(_ store: WidgetDataStore) -> Int? {
        store.snapshots["cursor"]?.usageHistory?.series.daily.reduce(0) { $0 + $1.totalTokens }
    }

    func testGrokBuildStaysOneRowAcrossAccountSwitches() async throws {
        let now = TestLocalInstant.date(2026, 11, 28, 12)
        func usage(_ tokens: Int) -> ProviderUsageHistory {
            ProviderUsageHistory(series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-11-28", totalTokens: tokens, costUSD: nil)
            ]))
        }
        for withheldAtLaunch in [false, true] {
            let defaults = makeUserDefaults("grok-switch-total-\(withheldAtLaunch)")
            let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", now: { now })
            var recorded = snapshot("cursor", used: 40)
            recorded.usageHistory = usage(500)
            cache.store(recorded, producedByIdentityKey: "cursor-account-A")
            var other = snapshot("cursor", used: 1)
            other.usageHistory = usage(7)
            let runtime = VerifiedCursorProvider(snapshot: other, identity: "cursor-account-B")
            let registry = WidgetRegistry(providers: [runtime.provider], descriptors: CursorProvider().widgetDescriptors)
            runtime.snapshot = UsageHistorySnapshotRenderer.render(
                local: other, history: usage(7),
                descriptor: try XCTUnwrap(registry.historyDescriptorsByProvider["cursor"]), now: now, combined: false
            )
            let store = WidgetDataStore(
                registry: registry, providers: [runtime], cache: cache, defaults: defaults, now: { now },
                providerIdentityKeys: ["cursor": withheldAtLaunch
                    ? CursorAuthStore.unresolvedCacheIdentityPrefix + "launch" : "cursor-account-A"]
            )
            XCTAssertEqual(tokens(store), 500)
            _ = await store.refresh(providerID: "cursor", force: true)
            XCTAssertEqual(tokens(store), 507)
            XCTAssertEqual(store.snapshots["cursor"]?.line(label: "Session"), other.line(label: "Session"),
                           "limits belong to the signed-in account")
            let total = try XCTUnwrap(store.totalSpendByPeriod[.today])
            XCTAssertEqual(total.totalTokens, 507)
            XCTAssertEqual(total.slices.map(\.provider.id), ["cursor"])
            XCTAssertEqual(cache.loadSnapshots(providerIDs: ["cursor"])["cursor"]?.usageHistory, other.usageHistory,
                           "saved usage stays separate per account")

            func history(_ arguments: String...) throws -> [ProviderCustomizationCLI.Response.HistoryState] {
                let response = try ProviderCustomizationCLI.apply(.parse(["history"] + arguments), to: .testing(
                    registry: registry, layout: LayoutStore(registry: registry, defaults: defaults),
                    enablement: ProviderEnablementStore(defaults: defaults), dataStore: store, defaults: defaults
                ))
                return try XCTUnwrap(response.retainedHistory)
            }
            XCTAssertEqual(try history().map(\.name), ["Grok Build"])
            XCTAssertEqual(try history("grok build", "exclude").map(\.included), [false])
            XCTAssertEqual(tokens(store), 7)
            XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 7)
            XCTAssertEqual(try history("cursor", "include").map(\.included), [true])
            XCTAssertEqual(tokens(store), 507)
            XCTAssertThrowsError(try history("claude", "exclude"))

            // The local ledger sees both accounts and one additional SDK run. Neither
            // account's own usage nor the active plan is replaced by the displayed total.
            runtime.snapshot.localFallbackHistory = usage(550)
            _ = await store.refresh(providerID: "cursor", force: true)
            XCTAssertEqual(tokens(store), 550)
            XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 550)
            XCTAssertEqual(store.localSnapshots["cursor"]?.usageHistory, usage(7))
            XCTAssertFalse(store.grokBuildFallback.isNeeded, "a healthy export must not trigger a retry loop")
            XCTAssertEqual(try history("cursor", "exclude").map(\.included), [false])
            XCTAssertEqual(tokens(store), 7, "the ledger cannot reintroduce an excluded account")
            XCTAssertEqual(try history("cursor", "include").map(\.included), [true])
            XCTAssertEqual(tokens(store), 550)
        }
    }

    func testLocalGrokBuildUsageFillsGapsWithoutJoiningAccountHistory() async throws {
        let now = TestLocalInstant.date(2026, 11, 28, 12)
        func usage(_ days: [(String, Int)]) -> ProviderUsageHistory {
            ProviderUsageHistory(series: DailyUsageSeries(daily: days.map {
                DailyUsageEntry(date: $0.0, totalTokens: $0.1, costUSD: nil)
            }))
        }
        let defaults = makeUserDefaults("grok-local")
        func makeCache() -> ProviderSnapshotCache {
            ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", now: { now })
        }
        var recorded = snapshot("cursor", used: 40)
        recorded.usageHistory = usage([("2026-11-26", 500), ("2026-11-27", 100)])
        makeCache().store(recorded, producedByIdentityKey: "cursor-account-A")

        let runtime = VerifiedCursorProvider(snapshot: recorded, identity: "cursor-account-A")
        runtime.snapshot = .error(provider: runtime.provider, message: "Sign-in unavailable", category: .credentialAccess)
        runtime.snapshot.localFallbackHistory = usage([("2026-11-26", 200), ("2026-11-27", 300), ("2026-11-28", 50)])
        let registry = WidgetRegistry(providers: [runtime.provider], descriptors: CursorProvider().widgetDescriptors)
        func makeStore() -> WidgetDataStore {
            WidgetDataStore(
                registry: registry, providers: [runtime], cache: makeCache(), defaults: defaults, now: { now },
                providerIdentityKeys: ["cursor": "cursor-account-A"]
            )
        }
        let store = makeStore()
        _ = await store.refresh(providerID: "cursor", force: true)
        XCTAssertEqual(tokens(store), 850)
        XCTAssertEqual(store.localSnapshots["cursor"]?.usageHistory, recorded.usageHistory)
        XCTAssertTrue(store.grokBuildFallback.isNeeded)
        XCTAssertEqual(tokens(makeStore()), 850, "local usage survives a relaunch")

        runtime.snapshot.localFallbackHistory = usage([("2026-11-26", 200), ("2026-11-27", 300), ("2026-11-28", 60)])
        await ProviderRefreshContext.$scope.withValue(.panelAccounting) {
            _ = await store.refresh(providerID: "cursor", bypassSnapshotCache: true)
            XCTAssertEqual(tokens(store), 850)
            store.allowGrokBuildFallbackRefresh()
            _ = await store.refresh(providerID: "cursor", bypassSnapshotCache: true)
            XCTAssertEqual(tokens(store), 860, "new local usage skips the sign-in backoff")
        }

        runtime.snapshot = recorded
        _ = await store.refresh(providerID: "cursor", force: true)
        XCTAssertEqual(tokens(store), 860, "a completed export only covers the selected account")
        XCTAssertFalse(store.grokBuildFallback.isNeeded)
        XCTAssertEqual(tokens(makeStore()), 860)

        // A shorter local export retains earlier days, even after the active login recovers.
        runtime.snapshot.localFallbackHistory = usage([("2026-11-28", 80)])
        _ = await store.refresh(providerID: "cursor", force: true)
        XCTAssertEqual(tokens(store), 880)
        XCTAssertEqual(tokens(makeStore()), 880)
        XCTAssertEqual(store.localSnapshots["cursor"]?.usageHistory, recorded.usageHistory)
        XCTAssertFalse(store.grokBuildFallback.isNeeded)
    }

    func testGrokBuildSupplementPreservesReportedCostCoverageAndUsesTheFullerDay() throws {
        let now = TestLocalInstant.date(2026, 11, 28, 12)
        let day = "2026-11-28"
        let account = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: day, totalTokens: 100, costUSD: 1.5,
                            reportedCost: ReportedUsageCost(dollars: 0.4, coveredTokens: 90))
        ]))
        let supplemental = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: day, totalTokens: 150, costUSD: 2)
        ]))
        let ledger = GrokBuildLocalHistory(usage: supplemental, refreshedAt: now)
        let filled = try XCTUnwrap(ledger.filling([account], now: now).series.daily.first)
        XCTAssertEqual(filled.totalTokens, 150)
        XCTAssertEqual(filled.costUSD, 2)
        XCTAssertEqual(filled.reportedCost, ReportedUsageCost(dollars: 0.4, coveredTokens: 90))
        XCTAssertEqual(ledger.filling([account, account], now: now).series.daily.first?.totalTokens, 200)
    }

    func testLocalGrokBuildFallbackClearsStaleHistoryOutdatedHint() async {
        let now = TestLocalInstant.date(2026, 12, 29, 16)
        let fiveDaysAgo = now.addingTimeInterval(-5 * 24 * 3600)
        func usage(_ days: [(String, Int)]) -> ProviderUsageHistory {
            ProviderUsageHistory(series: DailyUsageSeries(daily: days.map {
                DailyUsageEntry(date: $0.0, totalTokens: $0.1, costUSD: nil)
            }))
        }
        let defaults = makeUserDefaults("grok-local-staleness")
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", now: { now })
        var stale = snapshot("cursor", used: 2)
        stale.refreshedAt = now
        stale.quotaRefreshedAt = now
        stale.historyRefreshedAt = fiveDaysAgo
        stale.usageHistory = usage([("2026-12-24", 100)])
        cache.store(stale, producedByIdentityKey: "cursor-account-A")

        let runtime = VerifiedCursorProvider(snapshot: stale, identity: "cursor-account-A")
        let registry = WidgetRegistry(providers: [runtime.provider], descriptors: CursorProvider().widgetDescriptors)
        let store = WidgetDataStore(
            registry: registry, providers: [runtime], cache: cache, defaults: defaults, now: { now },
            providerIdentityKeys: ["cursor": "cursor-account-A"]
        )
        XCTAssertNotNil(store.stalenessHint(for: "cursor"), "five-day-old carried history should be flagged outdated")

        // Export unavailable with fresh local fallback fills today and clears the stale history badge.
        var fallback = snapshot("cursor", used: 2)
        fallback.refreshedAt = now
        fallback.quotaRefreshedAt = now
        fallback.historyWarning = "Export unavailable"
        fallback.localFallbackHistory = usage([("2026-12-29", 500)])
        runtime.snapshot = fallback
        _ = await store.refresh(providerID: "cursor", force: true)
        XCTAssertTrue(store.grokBuildFallback.isNeeded)
        XCTAssertTrue(store.grokBuildFallback.exportUnavailable)
        XCTAssertNil(store.stalenessHint(for: "cursor"), "fresh local fallback should clear the outdated badge")
    }

    func testOnlyABlockedGrokBuildSignInOffersTheKeychainRequest() async {
        let runtime = VerifiedCursorProvider(snapshot: snapshot("cursor", used: 1), identity: "cursor-account-A")
        let defaults = makeUserDefaults("grok-keychain-request")
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [runtime.provider], descriptors: []), providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots"), defaults: defaults
        )
        for (error, expected) in [
            (CursorAuthError.credentialPermissionRequired, true), (.credentialsUnreadable, false)
        ] {
            runtime.snapshot = .error(
                provider: runtime.provider, message: error.localizedDescription, category: .credentialAccess
            )
            _ = await store.refresh(providerID: "cursor", force: true)
            XCTAssertEqual(store.grokBuildNeedsKeychainAccess, expected)
        }
    }

    /// OpenCode's Go caps belong to its credential inventory, while its local spend history belongs
    /// to this machine. Rotating the only Go key must clear the account quota but keep local history.
    func testOpenCodeCredentialMismatchClearsQuotaAndRetainsHistory() {
        let defaults = makeUserDefaults("opencode-mismatch")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { now })
        var previous = snapshot("opencode", used: 70)
        previous.plan = "Go"
        previous.usageHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2026-10-14", totalTokens: 500, costUSD: 5)
        ]))
        cache.store(previous, producedByIdentityKey: "opencode-key-K1")

        let changedAccount = makeStore(
            providers: [provider("opencode")],
            cache: cache,
            defaults: defaults,
            identityKeys: ["opencode": "opencode-key-K2"]
        )
        let reloaded = changedAccount.snapshots["opencode"]
        XCTAssertNotNil(reloaded, "OpenCode history remains available while the replacement key refreshes")
        XCTAssertNil(reloaded?.plan)
        XCTAssertNil(reloaded?.line(label: "Session"))
        XCTAssertEqual(reloaded?.usageHistory?.series.daily.first?.totalTokens, 500)

        let unknownInventory = makeStore(
            providers: [provider("opencode")],
            cache: cache,
            defaults: defaults,
            identityKeys: ["opencode": OpenCodeGoAccountInventory.incompleteCacheIdentityKey]
        )
        XCTAssertNil(unknownInventory.snapshots["opencode"]?.plan)
        XCTAssertNil(unknownInventory.snapshots["opencode"]?.line(label: "Session"))
        XCTAssertEqual(unknownInventory.snapshots["opencode"]?.usageHistory?.series.daily.first?.totalTokens, 500)

        let sameAccount = makeStore(
            providers: [provider("opencode")],
            cache: cache,
            defaults: defaults,
            identityKeys: ["opencode": "opencode-key-K1"]
        )
        XCTAssertEqual(sameAccount.snapshots["opencode"]?.plan, "Go")
        XCTAssertNotNil(sameAccount.snapshots["opencode"]?.line(label: "Session"))
    }

    #if !QUOTABAR_GOOGLE_PRIVATE_ACCESS
    func testPublicAntigravityDiscardsLegacyQuotaAtLaunchAndKeepsHistory() {
        let defaults = makeUserDefaults("public-antigravity-legacy")
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600)
        var previous = snapshot("antigravity", used: 70)
        previous.plan = "Previously Saved Plan"
        previous.usageHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: DailyUsageAccumulator.dayKey(from: Date()), totalTokens: 500, costUSD: 5)
        ]))
        cache.store(previous)
        let runtime = RustAntigravityProvider()
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [runtime.provider], descriptors: runtime.widgetDescriptors),
            providers: [runtime],
            cache: cache,
            defaults: defaults
        )

        let reloaded = store.snapshots["antigravity"]
        XCTAssertNil(reloaded?.plan)
        XCTAssertNil(reloaded?.line(label: "Session"))
        XCTAssertEqual(reloaded?.usageHistory?.series.daily.first?.totalTokens, 500)
    }

    func testPublicAntigravityShowsLimitsReadThroughAgy() {
        let defaults = makeUserDefaults("public-antigravity-limits")
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600)
        var saved = snapshot("antigravity", used: 70)
        saved.accountQuotas = [ProviderAccountQuota(id: 1, name: "Main", plan: nil, meters: saved.lines, notice: nil)]
        cache.store(saved)
        let runtime = RustAntigravityProvider()
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [runtime.provider], descriptors: runtime.widgetDescriptors),
            providers: [runtime],
            cache: cache,
            defaults: defaults
        )

        XCTAssertNotNil(store.snapshots["antigravity"]?.line(label: "Session"))
        XCTAssertEqual(store.snapshots["antigravity"]?.accountQuotas?.first?.name, "Main")
    }
    #endif

    func testAntigravityCredentialMismatchClearsQuotaAndRetainsMachineHistory() {
        let defaults = makeUserDefaults("antigravity-mismatch")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { now })
        var previous = snapshot("antigravity", used: 70)
        previous.plan = "Old Plan"
        previous.warning = "Old quota warning"
        previous.historyWarning = "Machine history is partial"
        previous.usageHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2026-10-14", totalTokens: 500, costUSD: 5)
        ]))
        cache.store(previous, producedByIdentityKey: "antigravity-account-old")

        let store = makeStore(
            providers: [provider("antigravity")],
            cache: cache,
            defaults: defaults,
            identityKeys: ["antigravity": "antigravity-account-new"]
        )

        let reloaded = store.snapshots["antigravity"]
        XCTAssertNotNil(reloaded)
        XCTAssertNil(reloaded?.plan)
        XCTAssertNil(reloaded?.line(label: "Session"))
        XCTAssertNil(reloaded?.warning)
        XCTAssertEqual(reloaded?.historyWarning, "Machine history is partial")
        XCTAssertEqual(reloaded?.usageHistory?.series.daily.first?.totalTokens, 500)
        XCTAssertEqual(store.warningMessage(for: "antigravity"), "Machine history is partial")
    }

    func testExternalRefreshInvalidatesAntigravityLocalHistoryFreshness() {
        let defaults = makeUserDefaults("antigravity-history-trigger")
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let provider = provider("antigravity")
        let historyDescriptors = WidgetDescriptor.spendTiles(provider: provider).map {
            $0.exportingHistory(scope: .machineLocal, estimatedCost: true, sourceNote: "local")
        }
        let descriptors = [WidgetDescriptor.percent(id: "antigravity.session", provider: provider, title: "Session")]
            + historyDescriptors
        let registry = WidgetRegistry(providers: [provider], descriptors: descriptors)
        let runtime = SequenceProviderRuntime(provider: provider, descriptors: descriptors, snapshots: [snapshot("antigravity", used: 40)])
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { now })
        var fresh = snapshot("antigravity", used: 40)
        fresh.refreshedAt = now
        fresh.quotaRefreshedAt = now
        fresh.usageHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: []))
        fresh.historyRefreshedAt = now
        cache.store(fresh, now: now)
        let store = WidgetDataStore(
            registry: registry,
            providers: [runtime],
            cache: cache,
            defaults: defaults,
            now: { now }
        )

        XCTAssertNotNil(cache.snapshot(providerID: provider.id))
        store.invalidateLocalAccountingFreshness()
        XCTAssertNil(cache.snapshot(providerID: provider.id), "external refresh must force Antigravity's local DB fold")
    }

    func testOpenCodeLabelReassignmentCannotReuseAnotherAccountCaps() {
        let defaults = makeUserDefaults("opencode-label-reassignment")
        let firstKey = OpenCodeGoAccountIdentity(
            credentialID: "credential-a",
            descriptorKey: "source-a",
            displayName: "Work"
        )
        let secondKey = OpenCodeGoAccountIdentity(
            credentialID: "credential-b",
            descriptorKey: "source-b",
            displayName: "Personal"
        )
        let originalInventory = OpenCodeGoAccountInventory(
            accountIdentities: [firstKey, secondKey],
            isComplete: true
        )
        let reassignedInventory = OpenCodeGoAccountInventory(
            accountIdentities: [
                OpenCodeGoAccountIdentity(
                    credentialID: "credential-a",
                    descriptorKey: "source-a",
                    displayName: "Personal"
                ),
                OpenCodeGoAccountIdentity(
                    credentialID: "credential-b",
                    descriptorKey: "source-b",
                    displayName: "Work"
                )
            ],
            isComplete: true
        )
        XCTAssertEqual(originalInventory.credentialIDs, reassignedInventory.credentialIDs)
        XCTAssertNotEqual(originalInventory.cacheIdentityKey, reassignedInventory.cacheIdentityKey)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { now })
        var previous = snapshot("opencode", used: 35)
        previous.plan = "Go"
        previous.lines = [
            .progress(label: "Session (Work)", used: 35, limit: 100, format: .percent),
            .progress(label: "Session (Personal)", used: 65, limit: 100, format: .percent)
        ]
        previous.usageHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2026-10-14", totalTokens: 500, costUSD: 5)
        ]))
        cache.store(previous, producedByIdentityKey: originalInventory.cacheIdentityKey)

        let store = makeStore(
            providers: [provider("opencode")],
            cache: cache,
            defaults: defaults,
            identityKeys: ["opencode": reassignedInventory.cacheIdentityKey]
        )

        XCTAssertNil(store.snapshots["opencode"]?.plan)
        XCTAssertNil(store.snapshots["opencode"]?.line(label: "Session (Work)"))
        XCTAssertNil(store.snapshots["opencode"]?.line(label: "Session (Personal)"))
        XCTAssertEqual(store.snapshots["opencode"]?.usageHistory?.series.daily.first?.totalTokens, 500)
    }

    /// An unstamped entry on an account-aware card whose current identity IS known was written while
    /// the identity was unresolved — unattributable, so conservatively dropped.
    func testNilStampWithKnownIdentityIsDropped() {
        let defaults = makeUserDefaults("nil-stamp")
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { Date() })
        cache.store(snapshot("codex", used: 40))

        let store = makeStore(
            providers: [provider("codex")],
            cache: cache,
            defaults: defaults,
            identityKeys: ["codex": "acct-A"]
        )
        XCTAssertNil(store.snapshots["codex"])
    }

    /// A card whose CURRENT identity is unresolved (logged out, keyring-mode Codex) can't verify a
    /// stamp either way — it keeps its cache, exactly as before the guard existed. Dropping here
    /// would blank the card at every launch for users whose identity never resolves.
    func testUnresolvedCurrentIdentityKeepsEntry() {
        let defaults = makeUserDefaults("no-identity")
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { Date() })
        cache.store(snapshot("claude", used: 40), producedByIdentityKey: "acct-A")
        cache.store(snapshot("codex", used: 50))

        let store = makeStore(
            providers: [provider("claude"), provider("codex")],
            cache: cache,
            defaults: defaults,
            identityKeys: [:]
        )
        XCTAssertNotNil(store.snapshots["claude"])
        XCTAssertNotNil(store.snapshots["codex"])
    }

    /// Non-account providers are untouched by the guard: their entries load with or without a stamp
    /// (they never carry one in production, but even a stray stamp must not gate them).
    func testNonAccountProviderLoadsRegardlessOfStamp() {
        let defaults = makeUserDefaults("non-account")
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { Date() })
        cache.store(snapshot("cursor", used: 40))
        cache.store(snapshot("grok", used: 50), producedByIdentityKey: "stray-stamp")

        let store = makeStore(
            providers: [provider("cursor"), provider("grok")],
            cache: cache,
            defaults: defaults,
            identityKeys: [:]
        )
        XCTAssertNotNil(store.snapshots["cursor"])
        XCTAssertNotNil(store.snapshots["grok"])
    }

    /// A TTL-fresh entry with a mismatched stamp must not short-circuit `refresh` as a cache hit —
    /// under persisted freshness (the one-shot CLI) that would copy the previous account's snapshot
    /// back in. A matching stamp keeps the normal cache-hit path.
    func testRefreshNeverCacheHitsAMismatchedStampEntry() async {
        let defaults = makeUserDefaults("refresh-gate")
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { Date() })
        cache.store(snapshot("claude", used: 40), producedByIdentityKey: "acct-OLD")

        let swapped = makeStore(
            providers: [provider("claude")],
            cache: cache,
            defaults: defaults,
            identityKeys: ["claude": "acct-NEW"]
        )
        // No provider runtime is registered, so passing the cache gate surfaces as `.skipped` (a
        // fetch attempt), while honoring the stale entry would surface as `.cacheHit`.
        let gated = await swapped.refresh(providerID: "claude")
        XCTAssertEqual(gated, .skipped, "a mismatched stamp must fall through to a real fetch")

        let sameAccount = makeStore(
            providers: [provider("claude")],
            cache: cache,
            defaults: defaults,
            identityKeys: ["claude": "acct-OLD"]
        )
        let honored = await sameAccount.refresh(providerID: "claude")
        XCTAssertEqual(honored, .cacheHit)
    }

    /// A refresh writes the card's launch-resolved identity as the stamp, and a nil identity CLEARS
    /// any prior stamp — leaving the old account's stamp would falsely bless the new snapshot.
    func testStoreStampsAndClearsProducerIdentity() {
        let defaults = makeUserDefaults("stamp-write")
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { Date() })

        cache.store(snapshot("claude", used: 40), producedByIdentityKey: "acct-A")
        XCTAssertEqual(cache.producedByIdentityKey(providerID: "claude"), "acct-A")

        cache.store(snapshot("claude", used: 41))
        XCTAssertNil(cache.producedByIdentityKey(providerID: "claude"))
    }
}

@MainActor
private final class VerifiedCursorProvider: ProviderRuntime {
    let provider = Provider(id: "cursor", displayName: "Cursor", icon: .providerMark("cursor"))
    let widgetDescriptors: [WidgetDescriptor] = []
    var snapshot: ProviderSnapshot
    var identity: String

    init(snapshot: ProviderSnapshot, identity: String) {
        self.snapshot = snapshot
        self.identity = identity
    }

    func hasLocalCredentials() async -> Bool { false }

    func refresh() async -> ProviderSnapshot {
        ProviderRefreshContext.cacheIdentityResult?.set(identity)
        return snapshot
    }
}
