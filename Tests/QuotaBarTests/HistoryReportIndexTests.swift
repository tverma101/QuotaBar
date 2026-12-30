import Foundation
import XCTest
@testable import QuotaBar

final class HistoryReportIndexTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 12))! }

    private func key(_ offset: Int) -> String {
        let date = calendar.date(byAdding: .day, value: offset, to: now)!
        return DailyUsageAccumulator.dayKey(from: date, calendar: calendar)
    }

    private func report() -> HistoryReport {
        let base: [(Int, Int, Double?, String)] = [
            (0, 100, 1, "vendor/fast"), (-1, 200, nil, "vendor/small"), (-6, 10, 0, "vendor/fast"),
            (-7, 20, 2, "vendor/fast"), (-29, 40, 4, "other/fast"), (-30, 80, 8, "legacy"),
            (-89, 160, 16, "legacy"), (-90, 320, 32, "legacy"), (-91, 640, 64, "legacy"),
        ]
        func history(_ entries: [(Int, Int, Double?, String)]) -> ProviderUsageHistory {
            ProviderUsageHistory(
                series: .init(daily: entries.map { .init(date: key($0.0), totalTokens: $0.1, costUSD: $0.2) }),
                modelUsage: .init(daily: entries.map { entry in
                    .init(date: key(entry.0), models: [.init(model: entry.3, totalTokens: entry.1, costUSD: entry.2)])
                }),
                apiEstimateByDay: [key(0): 200], estimatedCostDays: [key(-30)]
            )
        }
        return HistoryDashboardAggregator.report(.init(
            enabledProviderIDs: ["codex", "codex@work", "grok"],
            displayNameByProviderID: ["codex": "Codex", "codex@work": "Work", "grok": "Grok"],
            historyByProviderID: [
                "codex": history(base), "codex@work": history([(0, 25, 0.25, "vendor/fast")]),
                "grok": history([(-31, 50, 5, "vendor/fast")]),
                "disabled": history([(0, 5_000, 100, "vendor/fast")]),
            ]
        ), now: now, calendar: calendar, range: .allTime)
    }

    func testAllColumnsAgreeWithDetailsIncludingShortWeekDSTAndEmptyDays() async throws {
        let full = report()
        let index = try XCTUnwrap(full.detailIndex)
        for range in HistoryTimelineRange.allCases {
            let chart = HistoryTokenTimeline(series: full.tokenSeries, through: now, range: range, calendar: calendar)
            for bucket in chart.buckets {
                let period = try XCTUnwrap(HistoryReportPeriod(range: range, bucket: bucket, through: now,
                                                              weekly: chart.isWeekly, calendar: calendar))
                let selection = await index.prepare(period: period, now: now, calendar: calendar)
                let detail = try XCTUnwrap(selection)
                XCTAssertEqual(detail.lifetime.tokens, bucket.tokensByProvider.values.reduce(0, +))
                XCTAssertEqual(detail.lifetime.cost, bucket.costByProvider.isEmpty ? nil : bucket.costByProvider.values.reduce(0, +))
                XCTAssertEqual(detail.lifetime.hasIncompleteCost, !bucket.incompleteCostProviders.isEmpty)
                XCTAssertEqual(detail.sections.flatMap(\.rows).reduce(0) { $0 + $1.tokens }, detail.lifetime.tokens)
                XCTAssertNil(detail.detailIndex)
            }
        }
    }

    func testThirtyAndNinetyDayCutoffsPreservePricingAndAccountBoundaries() async throws {
        let index = try XCTUnwrap(report().detailIndex)
        let selection = HistoryReportPeriod(range: .month, bucket: nil, through: now, weekly: false, calendar: calendar)
        let result = await index.prepare(period: selection, now: now, calendar: calendar)
        let month = try XCTUnwrap(result)
        XCTAssertEqual(month.lifetime.tokens, 395)
        XCTAssertEqual(month.lifetime.cost, 7.25)
        XCTAssertTrue(month.lifetime.hasIncompleteCost)
        XCTAssertFalse(month.lifetimeCostIsEstimated)
        let groups = HistorySectionGroup.groups(for: month)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.accounts.count, 2)
        XCTAssertEqual(Set(groups[0].section.rows.map(\.slug)), ["vendor/fast", "vendor/small", "other/fast"])
        let quarter = HistoryReportPeriod(range: .quarter, bucket: nil, through: now, weekly: false, calendar: calendar)
        let longer = await index.prepare(period: quarter, now: now, calendar: calendar)
        XCTAssertEqual(longer?.lifetime.tokens, 685)
        XCTAssertEqual(longer?.lifetimeCostIsEstimated, true)
        XCTAssertEqual(longer?.sections.count, 3)
    }

    func testModelFocusUsesOnlyRecordedModelAmountsInTheSelectedFamily() async throws {
        let index = try XCTUnwrap(report().detailIndex)
        let filter = HistoryModelFilter(family: "codex", slug: "vendor/fast")
        let result = await index.prepare(model: filter, now: now, calendar: calendar)
        let filtered = try XCTUnwrap(result)
        XCTAssertEqual(filtered.lifetime.tokens, 155)
        XCTAssertEqual(filtered.lifetime.cost, 3.25)
        XCTAssertFalse(filtered.lifetime.hasIncompleteCost)
        XCTAssertNil(filtered.apiEstimateTotal)
        XCTAssertEqual(filtered.tokenSeries.map(\.id), ["codex"])
        XCTAssertEqual(filtered.sections.count, 2)
        let chart = HistoryTokenTimeline(series: filtered.tokenSeries, through: now, range: .month, calendar: calendar)
        let today = HistoryReportPeriod(range: .month, bucket: chart.buckets.last, through: now, weekly: false, calendar: calendar)
        let focused = await filtered.detailIndex?.prepare(period: today, now: now, calendar: calendar)
        XCTAssertEqual(focused?.lifetime.tokens, 125)
        XCTAssertEqual(focused?.lifetime.cost, 1.25)
    }
}
