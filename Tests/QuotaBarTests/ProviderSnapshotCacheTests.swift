import XCTest
@testable import QuotaBar

/// Guards the in-memory write-through mirror: reads must reflect writes, a second store must not drop
/// the first, and the mirror must stay a cache over real persistence (a fresh instance reads from disk).
final class ProviderSnapshotCacheTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "providerSnapshotCache.test.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    private func snapshot(_ id: String, used: Double, now: Date) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: id,
            displayName: id.capitalized,
            lines: [.progress(label: "Session", used: used, limit: 100, format: .percent)],
            refreshedAt: now
        )
    }

    func testStoreAccumulatesAcrossProvidersAndReadsReflectWrites() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })

        cache.store(snapshot("alpha", used: 10, now: now))
        cache.store(snapshot("beta", used: 20, now: now))

        // The second store must not drop the first, and reads come back from the mirror unchanged.
        XCTAssertEqual(cache.loadSnapshots(providerIDs: ["alpha", "beta"]).count, 2)
        XCTAssertEqual(cache.snapshot(providerID: "alpha")?.lines.first,
                       .progress(label: "Session", used: 10, limit: 100, format: .percent))
        XCTAssertEqual(cache.snapshot(providerID: "beta")?.lines.first,
                       .progress(label: "Session", used: 20, limit: 100, format: .percent))
    }

    /// Regression: one provider's undecodable entry (post-upgrade schema drift in a single
    /// `MetricLine`, a hand-edited defaults domain) must not discard every other provider's
    /// cached snapshot with it. The whole-payload decode fails, so the cache salvages the
    /// entries that still decode and drops only the corrupt one; the next save rewrites the
    /// blob healed. (Before the fix, both providers vanished.)
    func testOneCorruptEntryDoesNotDiscardOtherProvidersSnapshots() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        cache.store(snapshot("alpha", used: 10, now: now))
        cache.store(snapshot("beta", used: 20, now: now))

        // Corrupt only alpha's entry: `lines` becomes a string instead of an array.
        let blob = try XCTUnwrap(defaults.data(forKey: "k"))
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: blob) as? [String: Any]
        )
        let snapshots = try XCTUnwrap(object["snapshots"] as? [String: Any])
        var corrupt = try XCTUnwrap(snapshots["alpha"] as? [String: Any])
        corrupt["lines"] = "bogus"
        object["snapshots"] = snapshots.merging(["alpha": corrupt]) { _, new in new }
        defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: "k")

        // A fresh instance (relaunch) salvages beta and drops only alpha.
        let relaunched = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let loaded = relaunched.loadSnapshots(providerIDs: ["alpha", "beta"])
        XCTAssertNil(loaded["alpha"])
        XCTAssertEqual(loaded["beta"]?.lines.first,
                       .progress(label: "Session", used: 20, limit: 100, format: .percent))

        // Saving alpha again heals the blob: both providers now persist and read back.
        relaunched.store(snapshot("alpha", used: 11, now: now))
        let healed = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        XCTAssertEqual(Set(healed.loadSnapshots(providerIDs: ["alpha", "beta"]).keys), ["alpha", "beta"])
    }

    /// One metric this version cannot read must not take the provider's recorded history with it.
    func testAnUnreadableMetricKeepsTheRestOfTheSnapshot() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        var recorded = snapshot("alpha", used: 10, now: now)
        recorded.usageHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2026-09-01", totalTokens: 500, costUSD: nil)
        ]))
        ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", now: { now }).store(recorded)

        let blob = try XCTUnwrap(defaults.data(forKey: "k"))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: blob) as? [String: Any])
        var snapshots = try XCTUnwrap(object["snapshots"] as? [String: Any])
        var alpha = try XCTUnwrap(snapshots["alpha"] as? [String: Any])
        alpha["lines"] = try XCTUnwrap(alpha["lines"] as? [Any]) + [["type": "from-a-newer-version"], "bogus"]
        snapshots["alpha"] = alpha
        object["snapshots"] = snapshots
        defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: "k")

        let relaunched = ProviderSnapshotCache(
            userDefaults: defaults, storageKey: "k", ttl: 9_999, allowsPersistedFreshness: true, now: { now }
        )
        let loaded = try XCTUnwrap(relaunched.loadSnapshots(providerIDs: ["alpha"])["alpha"])
        XCTAssertEqual(loaded.usageHistory, recorded.usageHistory)
        XCTAssertEqual(loaded.lines, recorded.lines)
        XCTAssertNil(relaunched.snapshot(providerID: "alpha"), "limits must be fetched again")
    }

    /// #697 core guarantee: a snapshot persisted by a *previous* session and reloaded on launch must not
    /// satisfy the refresh gate, even when its `refreshedAt` is still well within TTL — otherwise the app
    /// would wait out the previous session's remaining interval before refetching. It must still *display*
    /// (instant paint), so `loadSnapshots` returns it.
    func testRelaunchLoadedSnapshotIsStaleEvenWithinTTL() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        // Session 1 writes a snapshot 1s ago — comfortably inside the 9_999s TTL.
        ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
            .store(snapshot("alpha", used: 42, now: now.addingTimeInterval(-1)))

        // Session 2 (fresh instance = relaunch) reloads it from disk.
        let relaunched = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        XCTAssertEqual(
            relaunched.loadSnapshots(providerIDs: ["alpha"])["alpha"]?.lines.first,
            .progress(label: "Session", used: 42, limit: 100, format: .percent)
        )
        XCTAssertNil(relaunched.snapshot(providerID: "alpha"))
    }

    /// A snapshot written this session still expires once it ages past TTL, so the periodic loop resumes
    /// refetching on the normal cadence (the session-write flag widens freshness on launch, it doesn't
    /// pin a snapshot fresh forever).
    func testSnapshotWrittenThisSessionExpiresAfterTTL() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var now = Date()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 100, now: { now })

        cache.store(snapshot("alpha", used: 42, now: now))
        now = now.addingTimeInterval(101)
        XCTAssertNil(cache.snapshot(providerID: "alpha"))
    }

    /// A snapshot stamped in the future (clock corrected backwards, or restored from another Mac)
    /// must not satisfy the freshness gate until the wall clock catches up.
    func testSnapshotStampedInTheFutureIsStaleNotFresh() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let future = now.addingTimeInterval(3_600)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 100, now: { now })

        cache.store(snapshot("alpha", used: 42, now: future), now: future)
        XCTAssertNil(cache.snapshot(providerID: "alpha"), "a future stamp must trigger a refresh, not suppress it")
    }

    func testFullRefreshFreshnessIncludesHistoryStampButMeterOnlyFreshnessDoesNot() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let oldHistory = now.addingTimeInterval(-14_400)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        var value = ProviderSnapshot(
            providerID: "antigravity",
            displayName: "Antigravity",
            lines: [.progress(label: "Session", used: 20, limit: 100, format: .percent)],
            refreshedAt: now,
            usageHistory: ProviderUsageHistory(series: DailyUsageSeries(daily: []))
        )
        value.quotaRefreshedAt = now
        value.historyRefreshedAt = oldHistory
        cache.store(value, now: now)

        XCTAssertNil(cache.snapshot(providerID: "antigravity"), "a full refresh must redo stale local accounting")
        XCTAssertNotNil(
            cache.snapshot(providerID: "antigravity", freshnessInterval: 60),
            "a meter-only refresh only depends on the fresh quota domain"
        )
    }

    func testInvalidateSessionFreshnessForcesCacheMiss() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        var cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        cache.store(snapshot("codex", used: 10, now: now))
        cache.store(snapshot("cursor", used: 20, now: now))
        XCTAssertNotNil(cache.snapshot(providerID: "codex"))
        XCTAssertNotNil(cache.snapshot(providerID: "cursor"))

        cache.invalidateSessionFreshness(providerIDs: ["codex"])
        XCTAssertNil(cache.snapshot(providerID: "codex"), "codex must miss after ledger-style invalidate")
        XCTAssertNotNil(cache.snapshot(providerID: "cursor"), "non-codex stays fresh")
        // Persisted blob still available for launch paint / SWR.
        XCTAssertEqual(cache.loadSnapshots(providerIDs: ["codex"])["codex"]?.lines.isEmpty, false)
    }

    func testFullIncompleteQuotaRefreshRetainsOmittedMetersAndIndependentHistoryStamp() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let old = now.addingTimeInterval(-3 * 60 * 60)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let history = ProviderUsageHistory(series: DailyUsageSeries(daily: []), unknownModelsByDay: [:])
        var previous = ProviderSnapshot(
            providerID: "antigravity",
            displayName: "Antigravity",
            plan: "Pro",
            lines: [
                .progress(label: "Session", used: 50, limit: 100, format: .percent),
                .progress(label: "Weekly", used: 70, limit: 100, format: .percent)
            ],
            refreshedAt: old,
            usageHistory: history
        )
        previous.quotaRefreshedAt = old
        previous.historyRefreshedAt = old
        cache.store(previous, now: old)

        let incomplete = ProviderSnapshot(
            providerID: "antigravity",
            displayName: "Antigravity",
            lines: [.progress(label: "Session", used: 20, limit: 100, format: .percent)],
            refreshedAt: now,
            warning: "Some quota limits are missing.",
            replacesPriorQuotaProgress: false
        )
        let result = cache.store(incomplete, refreshOrder: 1, scope: .full, now: now)
        guard case .stored(let storedValue) = result,
              let stored = storedValue
        else {
            return XCTFail("The full refresh should be stored")
        }

        XCTAssertEqual(stored.lines.compactMap { line -> String? in
            guard case .progress = line else { return nil }
            return line.label
        }, ["Session", "Weekly"])
        XCTAssertEqual(stored.line(label: "Weekly"), previous.line(label: "Weekly"))
        XCTAssertEqual(stored.quotaRefreshedAt?.timeIntervalSince(old) ?? .infinity, 0, accuracy: 0.01)
        XCTAssertEqual(stored.refreshedAt, now)
        XCTAssertEqual(stored.historyRefreshedAt?.timeIntervalSince(old) ?? .infinity, 0, accuracy: 0.01)
        XCTAssertEqual(stored.usageHistory, history)
    }

    func testFoldOnlyFreshnessIgnoresRecoveredMeterStamp() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 300, now: { now })
        let history = ProviderUsageHistory(series: DailyUsageSeries(daily: []), unknownModelsByDay: [:])
        var snapshot = ProviderSnapshot(
            providerID: "codex",
            displayName: "Codex",
            lines: [],
            refreshedAt: now,
            usageHistory: history
        )
        snapshot.quotaRefreshedAt = now.addingTimeInterval(-3_000)
        snapshot.historyRefreshedAt = now
        cache.store(snapshot, now: now)

        XCTAssertNil(cache.snapshot(providerID: "codex"),
                     "whole-snapshot freshness still includes the recovered meter stamp")
        XCTAssertNotNil(cache.snapshot(providerID: "codex", includeMeterFreshness: false),
                        "a fold-only pass must not refold forever just because recovered meters are old")
    }

    func testPanelMeterCacheMergeKeepsCarriedHistoryMarkedForPanelRefold() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let old = now.addingTimeInterval(-30)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let provider = Provider(id: "antigravity", displayName: "Antigravity", icon: .providerMark("antigravity"))
        let historyDescriptor = UsageHistoryDescriptor(
            scope: .machineLocal,
            estimatedCost: true,
            sourceNote: "local"
        )
        let history = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2030-03-17", totalTokens: 42, costUSD: 0.02)
        ]))
        var previous = ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            lines: [.progress(label: "Session", used: 20, limit: 100, format: .percent)],
            refreshedAt: old,
            usageHistory: history,
            historyWarning: "Older history rows are unavailable."
        )
        previous.historyRefreshedAt = old
        cache.store(previous, now: old)

        let meters = ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            lines: [.progress(label: "Session", used: 35, limit: 100, format: .percent)],
            refreshedAt: now
        )
        let result = cache.store(
            meters,
            refreshOrder: 1,
            scope: .panelMeters,
            historyDescriptor: historyDescriptor,
            now: now
        )

        guard case .stored(let storedValue) = result, let stored = storedValue else {
            return XCTFail("The meter refresh should be stored")
        }
        XCTAssertEqual(stored.usageHistory, history)
        XCTAssertEqual(stored.historyWarning, "Older history rows are unavailable.")
        XCTAssertEqual(stored.historyRefreshedAt, old)
        XCTAssertEqual(stored.refreshedAt, now)
        XCTAssertEqual(stored.carriesPriorHistory, true,
                       "The following panel-accounting phase must bypass the fresh quota cache")
    }

    func testPanelAccountingWarningPersistsWithoutRefreshingEitherDataDomain() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let old = now.addingTimeInterval(-600)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let provider = Provider(id: "antigravity", displayName: "Antigravity", icon: .providerMark("antigravity"))
        let descriptor = UsageHistoryDescriptor(
            scope: .machineLocal,
            estimatedCost: true,
            sourceNote: "local"
        )
        let history = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2030-03-17", totalTokens: 42, costUSD: 0.02)
        ]))
        var previous = ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            lines: [.progress(label: "Session", used: 20, limit: 100, format: .percent)],
            refreshedAt: old,
            usageHistory: history
        )
        previous.historyRefreshedAt = old
        previous.quotaRefreshedAt = old
        cache.store(previous, now: old)

        let warning = "Some Antigravity conversation stores could not be read."
        let fold = ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            lines: [],
            refreshedAt: now,
            historyWarning: warning
        )
        let writeOrder = try XCTUnwrap(cache.beginRefreshOrder(providerID: provider.id))
        let result = cache.store(
            fold,
            refreshOrder: writeOrder,
            scope: .panelAccounting,
            historyDescriptor: descriptor,
            now: now
        )

        guard case .stored(let storedValue) = result, let stored = storedValue else {
            return XCTFail("The fold warning should update without asserting fresh history")
        }
        XCTAssertEqual(stored.historyWarning, warning)
        XCTAssertEqual(stored.usageHistory, history)
        XCTAssertEqual(stored.historyRefreshedAt, old)
        XCTAssertEqual(stored.quotaRefreshedAt, old)
        XCTAssertEqual(stored.refreshedAt, old)
    }

    func testAntigravityAccountSwitchUsesNewQuotaAndKeepsMachineLocalHistory() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let provider = Provider(id: "antigravity", displayName: "Antigravity", icon: .providerMark("antigravity"))
        let descriptor = UsageHistoryDescriptor(
            scope: .machineLocal,
            estimatedCost: true,
            sourceNote: "local"
        )
        let history = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2030-03-17", totalTokens: 42, costUSD: 0.02)
        ]))
        var previous = ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            plan: "Old Plan",
            lines: [.progress(label: "Session", used: 80, limit: 100, format: .percent)],
            refreshedAt: now.addingTimeInterval(-60),
            usageHistory: history,
            warning: "Old account warning",
            historyWarning: "Machine history is partial"
        )
        previous.historyRefreshedAt = now.addingTimeInterval(-120)
        cache.store(previous, producedByIdentityKey: "antigravity-account-old")

        let incoming = ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            plan: "New Plan",
            lines: [.progress(label: "Session", used: 25, limit: 100, format: .percent)],
            refreshedAt: now
        )
        let writeOrder = try XCTUnwrap(cache.beginRefreshOrder(providerID: provider.id))
        let result = cache.store(
            incoming,
            producedByIdentityKey: "antigravity-account-new",
            refreshOrder: writeOrder,
            scope: .panelMeters,
            historyDescriptor: descriptor,
            now: now
        )

        guard case .stored(let storedValue) = result, let stored = storedValue else {
            return XCTFail("The new account quota should store")
        }
        XCTAssertEqual(stored.plan, "New Plan")
        XCTAssertEqual(stored.line(label: "Session"), incoming.line(label: "Session"))
        XCTAssertEqual(stored.usageHistory, history)
        XCTAssertEqual(stored.historyWarning, "Machine history is partial")
        XCTAssertEqual(stored.carriesPriorHistory, true)
        XCTAssertEqual(cache.producedByIdentityKey(providerID: provider.id), "antigravity-account-new")
    }

    // MARK: - Incomplete (warning-bearing) folds must not shrink retained history (#650)

    private func historySnapshot(
        _ id: String,
        refreshedAt: Date,
        history: ProviderUsageHistory,
        historyWarning: String? = nil
    ) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: id,
            displayName: id.capitalized,
            lines: [.progress(label: "Session", used: 10, limit: 100, format: .percent)],
            refreshedAt: refreshedAt,
            usageHistory: history,
            historyWarning: historyWarning
        )
    }

    private func day(_ offset: Int, from now: Date) -> String {
        DailyUsageAccumulator.dayKey(
            from: Calendar.current.date(byAdding: .day, value: offset, to: now)!
        )
    }

    /// A hosted-history outage folds local rows only: the incoming history is shortened and
    /// carries the incompleteness warning. The retained complete history must keep its higher
    /// days (fenced with their model/pricing provenance), while days the fold actually covers
    /// at equal tokens still take the fresh pricing.
    func testWarningBearingShortenedFoldRetainsPriorHigherDays() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let descriptor = UsageHistoryDescriptor(scope: .accountWide, estimatedCost: true, sourceNote: "local")
        let today = day(0, from: now)
        let yesterday = day(-1, from: now)
        let older = day(-2, from: now)

        let previousHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: today, totalTokens: 1000, costUSD: 1.0),
                DailyUsageEntry(date: yesterday, totalTokens: 500, costUSD: 0.5),
                DailyUsageEntry(date: older, totalTokens: 300, costUSD: 0.3)
            ]),
            modelUsage: ModelUsageSeries(daily: [
                DailyModelUsageEntry(date: today, models: [.init(model: "m", totalTokens: 1000, costUSD: 1.0)]),
                DailyModelUsageEntry(date: yesterday, models: [.init(model: "m", totalTokens: 500, costUSD: 0.5)]),
                DailyModelUsageEntry(date: older, models: [.init(model: "m", totalTokens: 300, costUSD: 0.3)])
            ]),
            unknownModelsByDay: [today: ["mystery"]],
            apiEstimateByDay: [today: 2.0]
        )
        cache.store(
            historySnapshot("freebuff", refreshedAt: now, history: previousHistory),
            producedByIdentityKey: "acct-a"
        )

        let incomingHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: today, totalTokens: 400, costUSD: 0.4),
                DailyUsageEntry(date: yesterday, totalTokens: 500, costUSD: 0.9)
            ]),
            modelUsage: ModelUsageSeries(daily: [
                DailyModelUsageEntry(date: today, models: [.init(model: "m", totalTokens: 400, costUSD: 0.4)]),
                DailyModelUsageEntry(date: yesterday, models: [.init(model: "m", totalTokens: 500, costUSD: 0.9)])
            ]),
            unknownModelsByDay: [:],
            apiEstimateByDay: [today: 9.0]
        )
        let warning = "Freebuff's hosted token history couldn't be refreshed. Totals may be incomplete."
        let incoming = historySnapshot(
            "freebuff", refreshedAt: now.addingTimeInterval(60),
            history: incomingHistory, historyWarning: warning
        )
        let order = try XCTUnwrap(cache.beginRefreshOrder(providerID: "freebuff"))
        let result = cache.store(
            incoming,
            producedByIdentityKey: "acct-a",
            refreshOrder: order,
            scope: .full,
            historyDescriptor: descriptor,
            now: now.addingTimeInterval(60)
        )

        guard case .stored(let storedValue) = result, let stored = storedValue else {
            return XCTFail("The warning-bearing fold should store")
        }
        let byDay = Dictionary(uniqueKeysWithValues: (stored.usageHistory?.series.daily ?? []).map { ($0.date, $0) })
        XCTAssertEqual(byDay[today]?.totalTokens, 1000, "the shortened day keeps the retained measured tokens")
        XCTAssertEqual(byDay[today]?.costUSD, 1.0)
        XCTAssertEqual(byDay[older]?.totalTokens, 300, "a day missing from the incomplete fold is retained")
        XCTAssertEqual(byDay[yesterday]?.totalTokens, 500)
        XCTAssertEqual(byDay[yesterday]?.costUSD, 0.9, "equal tokens still take the fresh pricing")
        let modelsByDay = Dictionary(
            uniqueKeysWithValues: (stored.usageHistory?.modelUsage?.daily ?? []).map { ($0.date, $0.models) }
        )
        XCTAssertEqual(modelsByDay[today]?.first?.totalTokens, 1000, "model rows fence with the retained day")
        XCTAssertEqual(modelsByDay[yesterday]?.first?.costUSD, 0.9)
        XCTAssertEqual(modelsByDay[older]?.first?.totalTokens, 300)
        XCTAssertEqual(stored.usageHistory?.apiEstimateByDay?[today], 2.0, "api estimates fence with the retained day")
        XCTAssertEqual(stored.usageHistory?.unknownModelsByDay[today], ["mystery"])
        XCTAssertEqual(stored.historyWarning, warning)
        XCTAssertEqual(stored.carriesPriorHistory, true, "the merged history partly carries the retained days")
    }

    /// The empty-fold form of the same event: an incomplete scan that found nothing readable
    /// must not clear retained history. The warning is the provenance that distinguishes it
    /// from a complete scan that legitimately found no usage.
    func testWarningBearingEmptyFoldRetainsPriorHistory() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let descriptor = UsageHistoryDescriptor(scope: .accountWide, estimatedCost: true, sourceNote: "local")
        let today = day(0, from: now)
        let previousHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [DailyUsageEntry(date: today, totalTokens: 700, costUSD: 0.7)])
        )
        cache.store(
            historySnapshot("freebuff", refreshedAt: now, history: previousHistory),
            producedByIdentityKey: "acct-a"
        )

        let incoming = historySnapshot(
            "freebuff", refreshedAt: now.addingTimeInterval(60),
            history: ProviderUsageHistory(series: DailyUsageSeries(daily: [])),
            historyWarning: "Freebuff's hosted token history couldn't be refreshed. Totals may be incomplete."
        )
        let result = cache.store(
            incoming,
            producedByIdentityKey: "acct-a",
            refreshOrder: cache.beginRefreshOrder(providerID: "freebuff"),
            scope: .full,
            historyDescriptor: descriptor,
            now: now.addingTimeInterval(60)
        )

        guard case .stored(let storedValue) = result, let stored = storedValue else {
            return XCTFail("The warning-bearing empty fold should store")
        }
        XCTAssertEqual(stored.usageHistory?.series.daily.map(\.totalTokens), [700])
        XCTAssertEqual(stored.usageHistory?.series.daily.first?.date, today)
        XCTAssertNotNil(stored.historyWarning)
    }

    /// A source can finish a clean scan after its old chats or logs were deleted. Recorded days stay,
    /// and the scan still counts as fresh so it is not repeated.
    func testWarningFreeShortenedFoldKeepsRecordedDays() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let descriptor = UsageHistoryDescriptor(scope: .accountWide, estimatedCost: true, sourceNote: "local")
        let today = day(0, from: now)
        let yesterday = day(-1, from: now)
        let previousHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: today, totalTokens: 1000, costUSD: 1.0),
                DailyUsageEntry(date: yesterday, totalTokens: 500, costUSD: 0.5)
            ])
        )
        cache.store(
            historySnapshot("freebuff", refreshedAt: now, history: previousHistory),
            producedByIdentityKey: "acct-a"
        )

        let incomingHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [DailyUsageEntry(date: today, totalTokens: 400, costUSD: 0.4)])
        )
        let result = cache.store(
            historySnapshot("freebuff", refreshedAt: now.addingTimeInterval(60), history: incomingHistory),
            producedByIdentityKey: "acct-a",
            refreshOrder: cache.beginRefreshOrder(providerID: "freebuff"),
            scope: .full,
            historyDescriptor: descriptor,
            now: now.addingTimeInterval(60)
        )

        guard case .stored(let storedValue) = result, let stored = storedValue else {
            return XCTFail("The complete fold should store")
        }
        XCTAssertEqual(stored.usageHistory?.series.daily.map(\.totalTokens), [1000, 500],
                       "a shorter scan cannot shrink recorded days")
        XCTAssertNil(stored.carriesPriorHistory)
    }

    /// With nothing retained there is nothing to fence: a first warning-bearing fold still
    /// publishes its measured lower bound instead of being dropped.
    func testWarningBearingFoldWithNoPriorHistoryIsAccepted() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let descriptor = UsageHistoryDescriptor(scope: .accountWide, estimatedCost: true, sourceNote: "local")
        let today = day(0, from: now)
        let incomingHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [DailyUsageEntry(date: today, totalTokens: 400, costUSD: 0.4)])
        )
        let result = cache.store(
            historySnapshot(
                "freebuff", refreshedAt: now, history: incomingHistory,
                historyWarning: "Freebuff's hosted token history couldn't be refreshed. Totals may be incomplete."
            ),
            producedByIdentityKey: "acct-a",
            scope: .full,
            historyDescriptor: descriptor,
            now: now
        )

        guard case .stored(let storedValue) = result, let stored = storedValue else {
            return XCTFail("The first fold should store")
        }
        XCTAssertEqual(stored.usageHistory?.series.daily.map(\.totalTokens), [400])
    }

    /// Retained days belong to the producing account. A different account's warning-bearing
    /// fold stores verbatim (the existing identity-mismatch path) instead of inheriting the
    /// previous account's higher days.
    func testWarningBearingFoldFromAnotherAccountDoesNotRetainPriorDays() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let descriptor = UsageHistoryDescriptor(scope: .accountWide, estimatedCost: true, sourceNote: "local")
        let today = day(0, from: now)
        let previousHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [DailyUsageEntry(date: today, totalTokens: 1000, costUSD: 1.0)])
        )
        cache.store(
            historySnapshot("freebuff", refreshedAt: now, history: previousHistory),
            producedByIdentityKey: "acct-old"
        )

        let incomingHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [DailyUsageEntry(date: today, totalTokens: 400, costUSD: 0.4)])
        )
        let order = try XCTUnwrap(cache.beginRefreshOrder(providerID: "freebuff"))
        let result = cache.store(
            historySnapshot(
                "freebuff", refreshedAt: now.addingTimeInterval(60), history: incomingHistory,
                historyWarning: "Freebuff's hosted token history couldn't be refreshed. Totals may be incomplete."
            ),
            producedByIdentityKey: "acct-new",
            refreshOrder: order,
            scope: .full,
            historyDescriptor: descriptor,
            now: now.addingTimeInterval(60)
        )

        guard case .stored(let storedValue) = result, let stored = storedValue else {
            return XCTFail("The new account fold should store")
        }
        XCTAssertEqual(stored.usageHistory?.series.daily.map(\.totalTokens), [400],
                       "retained days must never cross account identity")
        XCTAssertEqual(cache.producedByIdentityKey(providerID: "freebuff"), "acct-new")
    }

    /// Equal tokens do not mean equal detail: a warning-bearing local-only fold can report the same
    /// token total while losing known cost, completeness, and model rows. The retained day must keep
    /// that detail instead of being replaced by the less complete equal-token fold.
    func testWarningBearingFoldAtEqualTokensKeepsRetainedCostAndModelDetail() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let descriptor = UsageHistoryDescriptor(scope: .accountWide, estimatedCost: true, sourceNote: "local")
        let today = day(0, from: now)
        let previousHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: today, totalTokens: 1000, costUSD: 2.5, costIsComplete: true)
            ]),
            modelUsage: ModelUsageSeries(daily: [
                DailyModelUsageEntry(date: today, models: [.init(model: "m", totalTokens: 1000, costUSD: 2.5)])
            ]),
            unknownModelsByDay: [today: ["mystery"]],
            apiEstimateByDay: [today: 3.0]
        )
        cache.store(
            historySnapshot("freebuff", refreshedAt: now, history: previousHistory),
            producedByIdentityKey: "acct-a"
        )

        let incompleteHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: today, totalTokens: 1000, costUSD: nil, costIsComplete: false)
            ]),
            modelUsage: nil,
            unknownModelsByDay: [:],
            apiEstimateByDay: nil
        )
        let warning = "Freebuff's hosted token history couldn't be refreshed. Totals may be incomplete."
        let order = try XCTUnwrap(cache.beginRefreshOrder(providerID: "freebuff"))
        let result = cache.store(
            historySnapshot(
                "freebuff", refreshedAt: now.addingTimeInterval(60),
                history: incompleteHistory, historyWarning: warning
            ),
            producedByIdentityKey: "acct-a",
            refreshOrder: order,
            scope: .full,
            historyDescriptor: descriptor,
            now: now.addingTimeInterval(60)
        )

        guard case .stored(let storedValue) = result, let stored = storedValue else {
            return XCTFail("The warning-bearing fold should store")
        }
        let dayEntry = stored.usageHistory?.series.daily.first { $0.date == today }
        XCTAssertEqual(dayEntry?.totalTokens, 1000)
        XCTAssertEqual(dayEntry?.costUSD, 2.5, "equal tokens must not drop the known cost")
        XCTAssertEqual(dayEntry?.costIsComplete, true, "equal tokens must not drop cost completeness")
        XCTAssertEqual(stored.usageHistory?.modelUsage?.daily.first?.models.first?.costUSD, 2.5)
        XCTAssertEqual(stored.usageHistory?.unknownModelsByDay[today], ["mystery"])
        XCTAssertEqual(stored.usageHistory?.apiEstimateByDay?[today], 3.0)
        XCTAssertEqual(stored.carriesPriorHistory, true)
    }

    /// An equal-token fold can keep complete cost while dropping model rows, unknown models, API
    /// estimates, and provenance. Those details must be fenced even when the daily entry itself is
    /// kept fresh.
    func testWarningBearingEqualTokenFoldKeepsModelAndProvenanceDetail() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let descriptor = UsageHistoryDescriptor(scope: .accountWide, estimatedCost: true, sourceNote: "local")
        let today = day(0, from: now)
        let previousHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: today, totalTokens: 1000, costUSD: 2.5, costIsComplete: true)
            ]),
            modelUsage: ModelUsageSeries(daily: [
                DailyModelUsageEntry(date: today, models: [.init(model: "m", totalTokens: 1000, costUSD: 2.5)])
            ]),
            unknownModelsByDay: [today: ["mystery"]],
            apiEstimateByDay: [today: 3.0],
            apiEstimateIncompleteDays: [today],
            partialDays: [today],
            estimatedCostDays: [today]
        )
        cache.store(
            historySnapshot("freebuff", refreshedAt: now, history: previousHistory),
            producedByIdentityKey: "acct-a"
        )

        let sparseHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: today, totalTokens: 1000, costUSD: 2.5, costIsComplete: true)
            ])
        )
        let warning = "Freebuff's hosted token history couldn't be refreshed. Totals may be incomplete."
        let order = try XCTUnwrap(cache.beginRefreshOrder(providerID: "freebuff"))
        let result = cache.store(
            historySnapshot(
                "freebuff", refreshedAt: now.addingTimeInterval(60),
                history: sparseHistory, historyWarning: warning
            ),
            producedByIdentityKey: "acct-a",
            refreshOrder: order,
            scope: .full,
            historyDescriptor: descriptor,
            now: now.addingTimeInterval(60)
        )

        guard case .stored(let storedValue) = result, let stored = storedValue else {
            return XCTFail("The warning-bearing fold should store")
        }
        XCTAssertEqual(stored.usageHistory?.series.daily.first?.costUSD, 2.5,
                       "the fresh daily entry is kept at equal tokens")
        XCTAssertEqual(stored.usageHistory?.modelUsage?.daily.first?.models.first?.costUSD, 2.5,
                       "missing model rows are carried from the prior history")
        XCTAssertEqual(stored.usageHistory?.unknownModelsByDay[today], ["mystery"])
        XCTAssertEqual(stored.usageHistory?.apiEstimateByDay?[today], 3.0)
        XCTAssertEqual(stored.usageHistory?.apiEstimateIncompleteDays, [today])
        XCTAssertEqual(stored.usageHistory?.partialDays, [today])
        XCTAssertEqual(stored.usageHistory?.estimatedCostDays, [today])
        XCTAssertEqual(stored.carriesPriorHistory, true)
    }
}
