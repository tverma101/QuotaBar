import XCTest
@testable import QuotaBar

final class RetainedProviderHistoryTests: XCTestCase {
    @MainActor
    func testUnavailableSourcesKeepVerifiedHistoryAndHonorCLITotals() throws {
        let suite = "RetainedProviderHistoryTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_797_189_000)
        let day = DailyUsageAccumulator.dayKey(from: now)
        let cache = ProviderSnapshotCache(userDefaults: defaults, now: { now })
        func seed(_ id: String, identity: String? = nil, tokens: Int) {
            cache.store(ProviderSnapshot(
                providerID: id, displayName: id,
                lines: [.progress(label: "Weekly", used: 50, limit: 100, format: .percent)],
                refreshedAt: now, usageHistory: .init(series: .init(daily: [
                    .init(date: day, totalTokens: tokens, costUSD: 1)
                ]))
            ), producedByIdentityKey: identity, now: now)
        }
        seed("codex", identity: "former-account", tokens: 300)
        seed("codex@wrong", identity: "different-account", tokens: 1000)
        seed("codex@alias", identity: "live-account", tokens: 2000)
        seed("codex@unknown", identity: "unregistered-account", tokens: 4000)
        seed("retired-provider", tokens: 40)
        seed("codex@active", identity: "live-account", tokens: 5)
        let records = [
            ProviderAccountRecord(id: "codex", family: "codex", identityKey: "former-account", sources: []),
            ProviderAccountRecord(id: "codex@wrong", family: "codex", identityKey: "known-account", sources: []),
            ProviderAccountRecord(id: "codex@alias", family: "codex", identityKey: "live-account", sources: [])
        ]
        let live = Provider(id: "codex@active", displayName: "Codex", icon: .providerMark("codex"))
        let registry = WidgetRegistry(providers: [live], descriptors: [])
        let layout = LayoutStore(registry: registry, defaults: defaults)
        let enablement = ProviderEnablementStore(defaults: defaults)
        func makeStore() -> WidgetDataStore {
            WidgetDataStore(registry: registry, providers: [], cache: cache, defaults: defaults,
                            now: { now }, providerIdentityKeys: [live.id: "live-account"],
                            savedAccountRecords: records)
        }
        let store = makeStore()
        func run(_ args: [String]) throws -> ProviderCustomizationCLI.Response {
            try ProviderCustomizationCLI.applyForCLI(ProviderCustomizationCLI.Request.parse(args),
                registry: registry, layout: layout, enablement: enablement, dataStore: store)
        }

        XCTAssertEqual(store.includedRetainedHistory.map(\.id), ["codex", "retired-provider"])
        XCTAssertEqual(Set(store.snapshots.keys), [live.id])
        XCTAssertTrue(store.enabledHistoryScanProviderIDs.isEmpty)
        let list = try XCTUnwrap(run(["history"]).retainedHistory)
        XCTAssertEqual(list.map(\.totalTokens), [300, 40])
        XCTAssertEqual(list.map(\.included), [true, true])

        XCTAssertEqual(try run(["history", "codex", "exclude"]).retainedHistory?.first?.included, false)
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 40)
        XCTAssertEqual(makeStore().includedRetainedHistory.map(\.id), ["retired-provider"])
        XCTAssertEqual(try run(["history", "codex", "include"]).retainedHistory?.first?.included, true)
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 340)
        XCTAssertThrowsError(try run(["history", live.id, "exclude"]))

        XCTAssertEqual(try run(["menu-bar", "all", "hide"]).menuBarUsageShown, false)
        XCTAssertEqual(try run(["menu-bar", "all", "show"]).menuBarUsageShown, true)
        XCTAssertEqual(try run(["menu-bar", "codex-family", "hide"]).allCodexAccountsHidden, true)
        XCTAssertEqual(try run(["menu-bar", "codex-family", "show"]).allCodexAccountsHidden, false)
    }
}
