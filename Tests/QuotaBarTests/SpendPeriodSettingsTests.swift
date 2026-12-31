import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

@MainActor
final class SpendPeriodSettingsTests: XCTestCase {
    func testRendersAllSpendPeriodControlsHeadlessly() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "QuotaBarTests.SpendPeriods.UI.\(UUID())"))
        let store = WidgetDataStore(
            registry: .init(providers: [], descriptors: []), providers: [], defaults: defaults
        )
        store.spendPeriods.last = .init(preset: .custom, customDays: 45)
        let layout = LayoutStore(registry: .init(providers: [], descriptors: []), defaults: defaults)
        let view = UsageSettingsSection()
            .defaultAppStorage(defaults)
            .environment(store)
            .environment(layout)
            .environment(\.colorScheme, .dark)
            .frame(width: 320)
            .padding(14)
            .background(PanelStyleSetting.fallback.trayColor)
        let host = NSHostingView(rootView: view)
        host.setFrameSize(host.fittingSize)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(host.bounds.height, 130)
        if let directory = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
            try image.write(
                to: URL(fileURLWithPath: directory).appendingPathComponent("spend-periods.png"),
                options: .atomic
            )
        }
    }

    func testDashboardAndTotalSpendUseTheSameWindowAndPreserveTheMetricID() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "QuotaBarTests.SpendPeriods.\(UUID())"))
        let now = TestLocalInstant.date(2026, 11, 25, 12)
        let provider = Provider(id: "devin", displayName: "Devin", icon: .providerMark("devin"))
        let descriptors = WidgetDescriptor.spendTiles(provider: provider)
        let registry = WidgetRegistry(providers: [provider], descriptors: descriptors)
        let store = WidgetDataStore(registry: registry, providers: [], defaults: defaults, now: { now })
        let history = ProviderUsageHistory(series: .init(daily: [
            .init(date: "2026-11-25", totalTokens: 10, costUSD: 1),
            .init(date: "2026-11-24", totalTokens: 20, costUSD: 2),
            .init(date: "2026-11-19", totalTokens: 30, costUSD: 3),
            .init(date: "2026-11-18", totalTokens: 40, costUSD: 4)
        ]))
        var lines: [MetricLine] = []
        SpendTileMapper.appendTokenUsage(history.series, to: &lines, now: now)
        store.snapshots = [provider.id: ProviderSnapshot(
            providerID: provider.id, displayName: provider.displayName, lines: lines, usageHistory: history
        )]
        let middle = try XCTUnwrap(registry.descriptor(id: "devin.yesterday"))
        let first = try XCTUnwrap(registry.descriptor(id: "devin.today"))
        let last = try XCTUnwrap(registry.descriptor(id: "devin.last30"))

        XCTAssertEqual(store.data(for: middle).title, "7 Days")
        XCTAssertEqual(tokenCount(store.data(for: middle)), 60)
        let total = TotalSpendAggregator.total(
            for: .yesterday, providers: [provider], snapshots: store.snapshots, now: now,
            selection: store.spendPeriods.middle
        )
        XCTAssertEqual(total.slices.first?.tokenCount, 60)
        XCTAssertEqual(total.slices.first?.amountUSD, 6)
        // The exported title describes the exact window used by the displayed total, not its slot.
        let weeklyShare = TotalSpendShareCardView(
            total: total, metric: .cost, appearance: .dark, selection: store.spendPeriods.middle
        )
        XCTAssertEqual(weeklyShare.subtitle, "7 Days")
        XCTAssertEqual(weeklyShare.title, "API Cost")

        store.spendPeriods.middle.preset = .yesterday
        XCTAssertEqual(store.data(for: middle).title, "Yesterday")
        XCTAssertEqual(tokenCount(store.data(for: middle)), 20)
        store.spendPeriods.first = .init(preset: .custom, customDays: 2)
        store.spendPeriods.last = .init(preset: .custom, customDays: 8)
        XCTAssertEqual(store.data(for: first).title, "2 Days")
        XCTAssertEqual(tokenCount(store.data(for: first)), 30)
        XCTAssertEqual(tokenCount(store.data(for: last)), 100)
        let customTotal = TotalSpendAggregator.total(
            for: .today, providers: [provider], snapshots: store.snapshots, now: now,
            selection: store.spendPeriods.first
        )
        XCTAssertEqual(customTotal.totalTokens, 30)
        let customShare = TotalSpendShareCardView(
            total: customTotal, metric: .tokens, appearance: .dark, selection: store.spendPeriods.first
        )
        XCTAssertEqual(customShare.subtitle, "2 Days")
        XCTAssertEqual(customShare.title, "Tokens")
        // Subsequent preference changes must not change the already-built share card.
        var changedSelection = store.spendPeriods.first
        changedSelection.preset = .month
        XCTAssertEqual(customShare.subtitle, "2 Days")
        let monthTotal = TotalSpendAggregator.total(
            for: .today, providers: [provider], snapshots: store.snapshots, now: now,
            selection: changedSelection
        )
        XCTAssertEqual(monthTotal.totalTokens, 100)
        let monthShare = TotalSpendShareCardView(
            total: monthTotal, metric: .tokens, appearance: .dark, selection: changedSelection
        )
        XCTAssertEqual(monthShare.subtitle, "30 Days")
        XCTAssertEqual(TotalSpendShareCardView(total: customTotal, metric: .tokens,
                                               appearance: .dark).subtitle, "Today")

        let relaunched = WidgetDataStore(registry: registry, providers: [], defaults: defaults, now: { now })
        XCTAssertEqual(relaunched.spendPeriods, store.spendPeriods)
    }

    func testCustomPeriodNeverRelabelsAnUnrelatedLegacySnapshot() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "QuotaBarTests.SpendPeriods.Legacy.\(UUID())"))
        let provider = Provider(id: "devin", displayName: "Devin", icon: .providerMark("devin"))
        let descriptors = WidgetDescriptor.spendTiles(provider: provider)
        let registry = WidgetRegistry(providers: [provider], descriptors: descriptors)
        let store = WidgetDataStore(registry: registry, providers: [], defaults: defaults)
        store.snapshots = [provider.id: ProviderSnapshot(
            providerID: provider.id, displayName: provider.displayName,
            lines: [.values(label: "Yesterday", values: [.init(number: 50, kind: .count)])]
        )]
        let middle = try XCTUnwrap(registry.descriptor(id: "devin.yesterday"))
        XCTAssertEqual(store.data(for: middle).title, "7 Days")
        XCTAssertFalse(store.data(for: middle).hasData)
        store.spendPeriods.middle.preset = .yesterday
        XCTAssertEqual(tokenCount(store.data(for: middle)), 50)
    }

    func testNoPeriodCanShowTwice() throws {
        typealias Selection = SpendPeriodSettings.Selection
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "QuotaBarTests.SpendPeriods.Repeat.\(UUID())"))
        func store() -> WidgetDataStore {
            WidgetDataStore(registry: .init(providers: [], descriptors: []), providers: [], defaults: defaults)
        }
        func titles(_ store: WidgetDataStore) -> [String] {
            [store.spendPeriods.first, store.spendPeriods.middle, store.spendPeriods.last].map(\.title)
        }
        let edited = store()
        XCTAssertEqual(titles(edited), ["Today", "7 Days", "30 Days"])
        edited.spendPeriods.middle = .init(preset: .today)
        XCTAssertEqual(titles(edited), ["7 Days", "Today", "30 Days"], "The two slots trade places")
        edited.spendPeriods.last = .init(preset: .custom, customDays: 7)
        XCTAssertEqual(titles(edited), ["30 Days", "Today", "7 Days"], "A custom 7 days is still 7 Days")
        edited.spendPeriods.first = .init(preset: .custom, customDays: 90)
        XCTAssertEqual(titles(edited), ["90 Days", "Today", "7 Days"])
        XCTAssertEqual(titles(store()), titles(edited), "The repaired choice is what gets saved")

        // Settings saved before periods had to differ.
        let repeated = SpendPeriodSettings(first: .init(preset: .today), middle: .init(preset: .today),
                                           last: .init(preset: .custom, customDays: 1))
        defaults.set(try JSONEncoder().encode(repeated), forKey: SpendPeriodSettings.key)
        XCTAssertEqual(titles(store()), ["Today", "7 Days", "30 Days"])
        XCTAssertEqual(Set(SpendPeriodSettings.choices.map(\.title)).count, SpendPeriodSettings.choices.count)
    }

    func testCachedDailySpendRollsOverWithoutRescanning() throws {
        let name = "QuotaBarTests.SpendPeriods.Rollover.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var now = TestLocalInstant.date(2026, 11, 25, 23)
        let provider = Provider(id: "devin", displayName: "Devin", icon: .providerMark("devin"))
        let registry = WidgetRegistry(providers: [provider], descriptors: WidgetDescriptor.spendTiles(provider: provider))
        let store = WidgetDataStore(registry: registry, providers: [], defaults: defaults, now: { now })
        store.spendPeriods.middle.preset = .yesterday
        let history = ProviderUsageHistory(series: .init(daily: [
            .init(date: "2026-11-25", totalTokens: 40, costUSD: 4),
            .init(date: "2026-11-24", totalTokens: 20, costUSD: 2)
        ]))
        var lines: [MetricLine] = []
        SpendTileMapper.appendTokenUsage(history.series, to: &lines, now: now)
        let snapshot = ProviderSnapshot(
            providerID: provider.id, displayName: provider.displayName, lines: lines,
            refreshedAt: now, usageHistory: history
        )
        store.snapshots[provider.id] = snapshot
        let today = try XCTUnwrap(registry.descriptor(id: "devin.today"))
        let yesterday = try XCTUnwrap(registry.descriptor(id: "devin.yesterday"))
        XCTAssertEqual(tokenCount(store.data(for: today)), 40)
        let totals = TotalSpendAggregationCache()
        XCTAssertEqual(totals.total(for: .today, providers: [provider], snapshots: store.snapshots,
                                    dormantHistories: [:], now: now).totalTokens, 40)

        now = TestLocalInstant.date(2026, 11, 26, 0)
        XCTAssertEqual(tokenCount(store.data(for: today)) ?? 0, 0)
        XCTAssertEqual(tokenCount(store.data(for: yesterday)), 40)
        XCTAssertEqual(store.snapshots[provider.id], snapshot)
        XCTAssertEqual(totals.total(for: .today, providers: [provider], snapshots: store.snapshots,
                                    dormantHistories: [:], now: now).totalTokens, 0)
        let prior = totals.total(for: .yesterday, providers: [provider], snapshots: store.snapshots,
                                 dormantHistories: [:], now: now)
        XCTAssertEqual(prior.totalTokens, 40)
        XCTAssertEqual(prior.totalUSD, 4)
        XCTAssertEqual(TotalSpendAggregator.total(for: .today, providers: [provider],
                                                  snapshots: store.snapshots, now: now).totalTokens, 0)
    }

    private func tokenCount(_ data: WidgetData) -> Double? {
        data.selectedValues.first { $0.kind == .count }?.number
    }
}
