import XCTest
@testable import QuotaBar

@MainActor
final class WidgetDataStoreTimeSensitiveRenderTests: XCTestCase {
    func testPeriodicPresentationAndExplicitPeerHistoryKeepLocalAccountingSeparate() throws {
        let suite = "WidgetDataStoreTimeSensitiveRenderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let start = TestLocalInstant.date(2026, 7, 13, 12)
        var now = start
        let day = DailyUsageAccumulator.dayKey(from: start)
        func history(_ tokens: Int) -> ProviderUsageHistory {
            ProviderUsageHistory(series: .init(daily: [
                .init(date: day, totalTokens: tokens, costUSD: Double(tokens) / 10)
            ]))
        }
        let provider = Provider(id: "zai", displayName: "Z.ai", icon: .providerMark("zai"))
        let trend = WidgetDescriptor.usageTrend(provider: provider)
            .exportingHistory(scope: .machineLocal, estimatedCost: false, sourceNote: "local accounting")
        let registry = WidgetRegistry(
            providers: [provider],
            descriptors: WidgetDescriptor.spendTiles(provider: provider) + [trend]
        )
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        let quota: MetricLine = .progress(label: "Session", used: 18, limit: 100, format: .percent)
        let promotion: MetricLine = .progress(
            label: "Weekend Build", used: 0, limit: 1, format: .percent,
            resetsAt: start.addingTimeInterval(60), detail: "Expires soon"
        )
        // Cache a realistic provider snapshot: enabled providers contribute their rendered spend
        // rows (not the normalized history alone) to the default Today total.
        let local = ProviderSnapshot(
            providerID: provider.id, displayName: provider.displayName,
            lines: [quota, promotion], refreshedAt: start, usageHistory: history(20)
        )
        let localRendered = UsageHistorySnapshotRenderer.render(
            local: local, history: history(20), descriptor: try XCTUnwrap(trend.historyResource),
            now: start, combined: false
        )
        XCTAssertNotNil(localRendered.line(label: "Today"))
        cache.store(localRendered, now: start)
        let store = WidgetDataStore(
            registry: registry, providers: [], cache: cache, defaults: defaults, now: { now }
        )

        store.startPeriodicRenderRefresh()
        XCTAssertEqual(store.snapshots[provider.id]?.usageHistory?.series.daily.first?.totalTokens, 20)
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 20)
        XCTAssertEqual(store.snapshots[provider.id]?.line(label: promotion.label), promotion)

        now = start.addingTimeInterval(120)
        store.refreshTimeSensitiveRendering()
        XCTAssertNil(store.snapshots[provider.id]?.line(label: promotion.label))
        XCTAssertEqual(store.snapshots[provider.id]?.line(label: quota.label), quota)
        XCTAssertEqual(store.localSnapshots[provider.id]?.line(label: promotion.label), promotion)

        func peer(_ id: String, _ tokens: Int, _ date: Date) -> UsageHistoryDocument {
            UsageHistoryDocument(deviceID: id, deviceName: "Peer", updatedAt: date,
                                 providers: [provider.id: history(tokens)])
        }
        store.setPeerHistoryDocuments([
            peer("peer", 10, start.addingTimeInterval(-30)),
            peer("peer", 30, start),
            peer("this-mac", 99, start)
        ], ownDeviceID: "this-mac")
        XCTAssertEqual(store.snapshots[provider.id]?.usageHistory?.series.daily.first?.totalTokens, 50)
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 50)
        XCTAssertEqual(store.localHistoryDocument(deviceID: "this-mac", deviceName: "This Mac", updatedAt: now)
            .providers[provider.id]?.series.daily.first?.totalTokens, 20)

        now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: start))
        store.refreshTimeSensitiveRendering()
        XCTAssertEqual(store.totalSpendByPeriod[.today]?.totalTokens, 0)
        XCTAssertNotNil(store.snapshots[provider.id]?.line(label: "Yesterday"))
        XCTAssertEqual(store.snapshots[provider.id]?.line(label: quota.label), quota)
        XCTAssertNil(store.snapshots[provider.id]?.line(label: promotion.label))

        store.clearPeerHistoryDocuments()
        XCTAssertEqual(store.snapshots[provider.id]?.usageHistory?.series.daily.first?.totalTokens, 20)
        XCTAssertEqual(store.localSnapshots[provider.id]?.usageHistory?.series.daily.first?.totalTokens, 20)
    }
}
