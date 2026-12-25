import XCTest
@testable import QuotaBar

final class SavedProviderUsageVisibilityTests: XCTestCase {
    @MainActor
    func testHideAndRestoreSavedUsageWithoutRemovingSnapshots() throws {
        let suite = "SavedProviderUsageVisibilityTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = TestLocalInstant.date(2026, 11, 25, 12)
        let day = DailyUsageAccumulator.dayKey(from: now)
        let cache = ProviderSnapshotCache(userDefaults: defaults, now: { now })
        let providers = ["devin", "zai"].map {
            Provider(id: $0, displayName: $0.capitalized, icon: .providerMark($0))
        }
        let retired = Provider(id: "retired-provider", displayName: "Retired Provider", icon: .providerMark("devin"))
        for (provider, tokens) in zip(providers + [retired], [10, 20, 30]) {
            cache.store(ProviderSnapshot(
                providerID: provider.id, displayName: provider.displayName, lines: [], refreshedAt: now,
                usageHistory: .init(series: .init(daily: [
                    .init(date: day, totalTokens: tokens, costUSD: 1, costIsComplete: true)
                ]))
            ), now: now)
        }
        let registry = WidgetRegistry(
            providers: providers, descriptors: providers.flatMap { WidgetDescriptor.spendTiles(provider: $0) }
        )
        var enabled: Set<String> = []
        var showDisabled = true
        func makeStore() -> WidgetDataStore {
            let store = WidgetDataStore(
                registry: registry, providers: [], cache: cache, defaults: defaults,
                isProviderEnabled: { enabled.contains($0) }, showsDisabledProviderUsage: { showDisabled },
                now: { now }
            )
            store.usageVisibilityDidChange()
            return store
        }
        let store = makeStore()
        let saved = cache.loadSnapshots(providerIDs: providers.map(\.id) + [retired.id])
        XCTAssertEqual(saved.count, 3)
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 60)
        XCTAssertEqual(store.removedProviderHistory.map(\.id), [retired.id])

        let revision = store.historyPresentationRevision
        store.setTurnedOffUsageIncluded(false, for: "devin")
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 50)
        XCTAssertGreaterThan(store.historyPresentationRevision, revision)
        XCTAssertEqual(store.snapshots["devin"]?.usageHistory, saved["devin"]?.usageHistory)
        XCTAssertEqual(cache.loadSnapshots(providerIDs: Array(saved.keys)), saved)
        XCTAssertEqual(makeStore().totalSpendByPeriod[.today]?.totalTokens, 50)

        // Existing removed history can be excluded and remains available in the Customize list.
        store.setRetainedHistoryIncluded(false, for: retired.id)
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 20)
        XCTAssertEqual(store.removedProviderHistory.map(\.id), [retired.id])
        XCTAssertTrue(store.includedRetainedHistory.isEmpty)
        XCTAssertEqual(cache.loadSnapshots(providerIDs: Array(saved.keys)), saved)
        store.setRetainedHistoryIncluded(true, for: retired.id)
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 50)

        // The global preference still gates all turned-off providers; individual choices persist.
        showDisabled = false
        store.usageVisibilityDidChange()
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 30)
        showDisabled = true
        store.usageVisibilityDidChange()
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 50)

        // Enabling a provider overrides its former dormant preference, not its cache.
        enabled.insert("devin")
        store.providerEnablementDidChange(changedProviderIDs: ["devin"])
        XCTAssertTrue(ProviderUsageVisibility.includesProvider(
            "devin", showsDisabledProviderUsage: showDisabled,
            excludedSavedUsageIDs: store.excludedRetainedHistoryIDs, isProviderEnabled: enabled.contains
        ))
        store.setTurnedOffUsageIncluded(true, for: "devin")
        XCTAssertTrue(store.excludedRetainedHistoryIDs.contains("devin"),
                      "a stale turned-off control cannot change an enabled provider")
        enabled.remove("devin")
        store.providerEnablementDidChange(changedProviderIDs: ["devin"])
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 50)
        store.setTurnedOffUsageIncluded(true, for: "devin")
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 60)
        XCTAssertEqual(makeStore().totalSpendByPeriod[.today]?.totalTokens, 60)
        XCTAssertEqual(cache.loadSnapshots(providerIDs: Array(saved.keys)), saved)
    }
}
