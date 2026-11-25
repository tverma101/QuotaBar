import XCTest
@testable import QuotaBar

/// Regression coverage for #582: a refresh that keeps failing leaves the last good snapshot on screen
/// (stale-while-revalidate by design), but nothing told the user how old that data was — the fossilized
/// plan/limits looked current. The store now exposes a per-provider hint once the displayed snapshot ages
/// past its freshness window: a short "Outdated" label the dashboard header renders, plus a tooltip
/// ("Last updated 3h ago") that carries the precise age.
@MainActor
final class StalenessLabelTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testFreshSnapshotsAndFutureClockSkewHaveNoStalenessLabel() {
        for offset in [0, -RefreshSetting.interval, -(WidgetDataStore.stalenessThreshold - 1), 3_600] {
            let store = makeStore()
            store.snapshots["devin"] = snapshot(refreshedAt: now.addingTimeInterval(offset))
            XCTAssertNil(store.stalenessHint(for: "devin"), "offset: \(offset)")
        }
    }

    func testStaleSnapshotSurfacesOutdatedHint() {
        let store = makeStore()
        store.snapshots["devin"] = snapshot(refreshedAt: now.addingTimeInterval(-3 * 60 * 60))
        XCTAssertEqual(store.stalenessHint(for: "devin"),
                       StalenessHint(label: "Outdated", tooltip: "Last updated 3h ago"))
    }

    func testSnapshotExactlyAtThresholdIsStale() {
        // Pins the `>=` boundary: exactly `stalenessThreshold` old must already count as stale.
        let store = makeStore()
        store.snapshots["devin"] = snapshot(refreshedAt: now.addingTimeInterval(-WidgetDataStore.stalenessThreshold))
        XCTAssertNotNil(store.stalenessHint(for: "devin"))
    }

    func testVeryStaleSnapshotFormatsTooltipInDays() {
        let store = makeStore()
        store.snapshots["devin"] = snapshot(refreshedAt: now.addingTimeInterval(-3 * 24 * 60 * 60))
        XCTAssertEqual(store.stalenessHint(for: "devin")?.tooltip, "Last updated 3d 0h ago")
    }

    func testMissingSnapshotHasNoStalenessLabel() {
        let store = makeStore()
        XCTAssertNil(store.stalenessHint(for: "devin"))
    }

    func testFreshQuotaDoesNotHideStaleUsageHistory() {
        let store = makeStore()
        let history = ProviderUsageHistory(series: DailyUsageSeries(daily: []))
        var value = ProviderSnapshot(
            providerID: "devin",
            displayName: "Devin",
            lines: [.progress(label: "Weekly quota", used: 40, limit: 100, format: .percent)],
            refreshedAt: now,
            usageHistory: history
        )
        value.historyRefreshedAt = now.addingTimeInterval(-3 * 60 * 60)
        value.quotaRefreshedAt = now
        store.snapshots["devin"] = value

        XCTAssertEqual(store.stalenessHint(for: "devin")?.tooltip, "Last updated 3h ago")
    }

    func testFreshHistoryDoesNotHideStaleQuota() {
        let store = makeStore()
        var value = ProviderSnapshot(
            providerID: "devin",
            displayName: "Devin",
            lines: [.progress(label: "Weekly quota", used: 40, limit: 100, format: .percent)],
            refreshedAt: now,
            usageHistory: ProviderUsageHistory(series: DailyUsageSeries(daily: []))
        )
        value.quotaRefreshedAt = now.addingTimeInterval(-3 * 60 * 60)
        store.snapshots["devin"] = value

        XCTAssertEqual(store.stalenessHint(for: "devin")?.tooltip, "Last updated 3h ago")
    }

    func testHistoryWithinTheIdleRefreshIntervalDoesNotLookOutdated() {
        let store = makeStore()
        let historyStamp = now.addingTimeInterval(-RefreshSetting.backgroundHistoryInterval)
        var value = ProviderSnapshot(
            providerID: "devin",
            displayName: "Devin",
            lines: [.progress(label: "Weekly quota", used: 40, limit: 100, format: .percent)],
            refreshedAt: historyStamp,
            usageHistory: ProviderUsageHistory(series: DailyUsageSeries(daily: []))
        )
        value.historyRefreshedAt = historyStamp
        value.quotaRefreshedAt = now
        store.snapshots["devin"] = value
        XCTAssertNil(store.stalenessHint(for: "devin"))

        value.quotaRefreshedAt = now.addingTimeInterval(-WidgetDataStore.stalenessThreshold)
        store.snapshots["devin"] = value
        XCTAssertEqual(store.stalenessHint(for: "devin")?.tooltip, "Last updated 10m ago")
    }

    /// The exact #582 scenario, end to end: a cached snapshot is on screen, the live refresh keeps
    /// failing, so the fossil persists — and is now labelled with its age instead of silently passing
    /// for current data.
    func testFailingRefreshKeepsFossilButLabelsItStale() async {
        let provider = Provider(id: "devin", displayName: "Devin", icon: .providerMark("devin"))
        let descriptor = WidgetDescriptor(
            id: "devin.weekly", providerID: provider.id, metricLabel: "Weekly quota",
            sample: WidgetData(title: "Weekly", icon: provider.icon, kind: .percent, used: 0, limit: 100)
        )
        let runtime = CountingProviderRuntime(
            provider: provider,
            descriptors: [descriptor],
            snapshot: .error(provider: provider, message: "Not logged in")
        )
        let store = makeStore(provider: provider, descriptor: descriptor, runtime: runtime)
        // Old cached snapshot already on screen (the "Team 5x" fossil), three hours stale.
        store.snapshots["devin"] = ProviderSnapshot(
            providerID: "devin", displayName: "Devin", plan: "Team 5x",
            lines: [.progress(label: "Weekly quota", used: 40, limit: 100, format: .percent)],
            refreshedAt: now.addingTimeInterval(-3 * 60 * 60)
        )

        await store.refreshAll()

        XCTAssertEqual(runtime.refreshCount, 1)
        XCTAssertEqual(store.plan(for: "devin"), "Team 5x", "stale-while-revalidate keeps the last good snapshot")
        XCTAssertNotNil(store.errorMessage(for: "devin"), "the failed refresh still raises the warning")
        XCTAssertEqual(store.stalenessHint(for: "devin"),
                       StalenessHint(label: "Outdated", tooltip: "Last updated 3h ago"),
                       "the fossil is now visibly labelled as old")
    }

    // MARK: - Helpers

    private func snapshot(refreshedAt: Date) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: "devin", displayName: "Devin", plan: "Team 5x",
            lines: [.progress(label: "Weekly quota", used: 40, limit: 100, format: .percent)],
            refreshedAt: refreshedAt
        )
    }

    private func makeStore() -> WidgetDataStore {
        let provider = Provider(id: "devin", displayName: "Devin", icon: .providerMark("devin"))
        let descriptor = WidgetDescriptor(
            id: "devin.weekly", providerID: provider.id, metricLabel: "Weekly quota",
            sample: WidgetData(title: "Weekly", icon: provider.icon, kind: .percent, used: 0, limit: 100)
        )
        let runtime = TestProviderRuntime(provider: provider, descriptors: [descriptor],
                                          snapshot: snapshot(refreshedAt: now))
        return makeStore(provider: provider, descriptor: descriptor, runtime: runtime)
    }

    private func makeStore(
        provider: Provider,
        descriptor: WidgetDescriptor,
        runtime: some ProviderRuntime
    ) -> WidgetDataStore {
        let suiteName = "OpenUsageTests.Staleness.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return WidgetDataStore(
            registry: WidgetRegistry(providers: [provider], descriptors: [descriptor]),
            providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { self.now }),
            defaults: defaults,
            now: { self.now }
        )
    }
}

extension StalenessLabelTests {
    /// The staleness badge must never fire on a provider that is refreshing exactly as designed.
    ///
    /// A background all-provider check runs on the first regular tick after its deadline.
    func testQuotaStalenessThresholdCoversTheSlowestBackgroundCadence() {
        XCTAssertGreaterThan(
            WidgetDataStore.stalenessThreshold,
            RefreshSetting.backgroundAllMeterInterval + TimeInterval(RefreshSetting.onBatteryBackgroundMinutes * 60)
        )
    }
}
