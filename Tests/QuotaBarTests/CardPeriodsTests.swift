import XCTest
@testable import QuotaBar

@MainActor
final class CardPeriodsTests: XCTestCase {
    private let now = TestLocalInstant.date(2026, 11, 25, 12)
    private let provider = Provider(id: "devin", displayName: "Devin", icon: .providerMark("devin"))

    private func makeStore(_ daily: [DailyUsageEntry], partialDays: Set<String>? = nil,
                           refreshedAt: Date? = nil) throws -> WidgetDataStore {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "QuotaBarTests.CardPeriods.\(UUID())"))
        let now = now
        let store = WidgetDataStore(
            registry: .init(providers: [provider], descriptors: WidgetDescriptor.spendTiles(provider: provider)),
            providers: [], defaults: defaults, now: { now }
        )
        var history = ProviderUsageHistory(series: .init(daily: daily))
        history.partialDays = partialDays
        var lines: [MetricLine] = []
        SpendTileMapper.appendTokenUsage(history.series, to: &lines, now: now)
        store.snapshots = [provider.id: ProviderSnapshot.make(
            provider: provider, plan: nil, lines: lines, refreshedAt: refreshedAt ?? now, usageHistory: history
        )]
        return store
    }

    private func tokens(_ period: CardPeriod, in store: WidgetDataStore) throws -> Double? {
        let descriptor = try XCTUnwrap(WidgetDescriptor.spendTiles(provider: provider)
            .first { CardPeriod(descriptor: $0) == period })
        let data = store.dashboardData(for: descriptor, in: store.dashboardSnapshot(for: provider.id), cardPeriod: period)
        XCTAssertEqual(data.title, period.title)
        return data.hasData ? data.values.first { $0.label == "tokens" }?.number : nil
    }

    func testEditingTheTotalSpendPeriodsNeverChangesACard() throws {
        let store = try makeStore([
            .init(date: "2026-11-25", totalTokens: 10, costUSD: 1),
            .init(date: "2026-11-20", totalTokens: 20, costUSD: 2),
            .init(date: "2026-11-02", totalTokens: 40, costUSD: 4)
        ])
        func check() throws {
            XCTAssertEqual(try tokens(.today, in: store), 10)
            XCTAssertEqual(try tokens(.week, in: store), 30)
            XCTAssertEqual(try tokens(.month, in: store), 70)
        }
        try check()
        store.spendPeriods.first = .init(preset: .yesterday)
        store.spendPeriods.middle = .init(preset: .custom, customDays: 14)
        store.spendPeriods.last = .init(preset: .custom, customDays: 90)
        try check()
        let middle = try XCTUnwrap(WidgetDescriptor.spendTiles(provider: provider).first { $0.metricLabel == "Yesterday" })
        let projection = store.dashboardSnapshot(for: provider.id)
        XCTAssertEqual(store.dashboardData(for: middle, in: projection).title, "14 Days",
                       "The menu bar keeps following the edited period")
    }

    func testAnEmptyPeriodIsZeroOnlyWhenTodaysHistoryWasReadInFull() throws {
        let week = DailyUsageEntry(date: "2026-11-24", totalTokens: 20, costUSD: 2)
        func empty(_ store: WidgetDataStore) -> WidgetData.EmptyPeriod? {
            store.emptyPeriod(.today, in: store.snapshots[provider.id])
        }
        XCTAssertEqual(empty(try makeStore([week])), .noUsage)
        XCTAssertEqual(empty(try makeStore([week], refreshedAt: now.addingTimeInterval(-86_400))), .unread)
        XCTAssertEqual(empty(try makeStore([week], partialDays: ["2026-11-25"])), .unread)
        XCTAssertEqual(empty(try makeStore([week, .init(
            date: "2026-11-25", totalTokens: 0, costUSD: nil, costIsComplete: false
        )])), .unread)
        let store = try makeStore([week])
        store.snapshots[provider.id]?.usageHistory = nil
        XCTAssertNil(empty(store), "Without daily history the card can't offer the period")
    }

    func testAnEmptyChosenPeriodStaysOnTheCard() {
        func entry(_ period: CardPeriod, _ empty: WidgetData.EmptyPeriod?) -> ProviderTokenLine.Entry {
            var data = WidgetData(title: period.title, icon: provider.icon, kind: .dollars, used: 0)
            data.hasData = false
            data.emptyPeriod = empty
            return .init(period: period, data: data)
        }
        var week = WidgetData(title: "7 Days", icon: provider.icon, kind: .dollars, used: 0,
                              values: [.init(number: 9_000, kind: .count, label: "tokens")])
        week.hasData = true
        let used = ProviderTokenLine.Entry(period: .week, data: week)

        let idle = entry(.today, .noUsage)
        XCTAssertEqual(ProviderTokenLine.lead(in: [idle, used], period: .today)?.period, .today)
        XCTAssertEqual(ProviderTokenLine.figure(idle.data, focus: .tokens), "0")
        XCTAssertEqual(ProviderTokenLine.figure(entry(.today, .unread).data, focus: .tokens), "—")
        XCTAssertEqual(ProviderTokenLine.lead(in: [entry(.today, nil), used], period: .today)?.period, .week,
                       "A period the provider can't report gives way to one it can")
    }

    func testEveryCardWithPeriodButtonsStartsWithAllThree() {
        let registry = WidgetRegistry.from(ProviderCatalog.make(openCodeAccountInventoryDeferred: true))
        let tiles = registry.descriptors.filter { CardPeriod(descriptor: $0) != nil }
        XCTAssertFalse(tiles.isEmpty)
        let offered = Set(DefaultLayout.metricIDs)
        let missing = tiles.map { tile in
            let family = ProviderAccountID.family(of: tile.providerID)
            return family + tile.id.dropFirst(tile.providerID.count)
        }.filter { !offered.contains($0) }
        XCTAssertEqual(Set(missing), [], "These cards would open without one of their period buttons")
    }

    func testEachCardKeepsItsPeriodUntilAllAreSet() {
        var cards = CardPeriods()
        XCTAssertEqual(cards["capy"], .today)
        cards["capy"] = .week
        cards["claude@work"] = .month
        cards = CardPeriods(rawValue: cards.rawValue)
        XCTAssertEqual(cards["capy"], .week)
        XCTAssertEqual(cards["claude@work"], .month)
        XCTAssertEqual(cards["claude"], .today)

        cards.setAll(.month)
        cards["capy"] = .today
        cards = CardPeriods(rawValue: cards.rawValue)
        XCTAssertEqual(cards["claude"], .month)
        XCTAssertEqual(cards["capy"], .today)
        XCTAssertEqual(CardPeriods(rawValue: "junk\ncapy=decade")["capy"], .today)
    }
}
