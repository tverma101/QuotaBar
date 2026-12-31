import XCTest
@testable import QuotaBar

final class TotalSpendTrendTests: XCTestCase {
    func testAddsEveryProviderByDayAndMarksUnpricedUsage() {
        let now = TestLocalInstant.date(2026, 11, 25, 12)
        let first = ProviderUsageHistory(series: .init(daily: [
            .init(date: "2026-11-25", totalTokens: 10, costUSD: 1),
            .init(date: "2026-11-24", totalTokens: 20, costUSD: 2),
            .init(date: "2026-10-01", totalTokens: 999, costUSD: 99)
        ]))
        let unpriced = ProviderUsageHistory(series: .init(daily: [
            .init(date: "2026-11-25", totalTokens: 5, costUSD: nil)
        ]))
        let idle = ProviderUsageHistory(series: .init(daily: []))

        let points = TotalSpendTrend.chart([idle, first, unpriced], now: now).points
        XCTAssertEqual(points.count, 30)
        XCTAssertEqual(points.last?.value, 15)
        XCTAssertEqual(points.last?.costUSD, 1)
        XCTAssertEqual(points.last?.costIsLowerBound, true)
        XCTAssertEqual(points[28].value, 20)
        XCTAssertNil(points[28].costIsLowerBound)
        XCTAssertEqual(points.map(\.value).reduce(0, +), 35, "Days outside the window stay out")
        XCTAssertTrue(TotalSpendTrend.chart([idle], now: now).points.isEmpty)
    }

    func testPointingAtABarReadsItsDay() {
        let bar = MetricChartPoint(value: 1, label: "")
        var trend = SpendTrend(points: Array(repeating: bar, count: 30), elapsed: 30)
        XCTAssertEqual(trend.index(at: 0), 0)
        XCTAssertEqual(trend.index(at: 0.42), 12)
        XCTAssertEqual(trend.index(at: 1), 29, "The trailing edge is still the last bar")
        trend.elapsed = 12
        XCTAssertNil(trend.index(at: 0.42), "Nothing to read before an hour begins")
        XCTAssertNil(SpendTrend().index(at: 0.5))
        let day = MetricChartPoint(value: 2_500_000, label: "Dec 13", costUSD: 4.08, costIsLowerBound: true)
        XCTAssertEqual(TotalSpendTrend.amount(day, in: .cost), "≥$4.08")
        XCTAssertEqual(TotalSpendTrend.amount(day, in: .tokens), "2.5M")
        XCTAssertEqual(TotalSpendTrend.amount(.init(value: 5, label: "Dec 13"), in: .cost), "—")
    }

    func testChartFollowsTheSelectedPeriodAndItsBarsAddUpToTheTotal() {
        let now = TestLocalInstant.date(2026, 12, 30, 12)
        let days = (0..<100).map { back in
            DailyUsageEntry(date: DailyUsageAccumulator.dayKey(
                from: Calendar.current.date(byAdding: .day, value: -back, to: now)!), totalTokens: 1, costUSD: 1)
        }
        let history = ProviderUsageHistory(series: .init(daily: days))
        let cache = TotalSpendTrendCache()
        let cases: [(SpendPeriodSettings.Selection, bars: Int, total: Double)] = [
            (.init(preset: .week), 7, 7),
            (.init(preset: .month), 30, 30),
            (.init(preset: .custom, customDays: 45), 23, 45),
            // Only the 100 saved days are drawn, not ten years of empty bars.
            (.init(preset: .custom, customDays: 3653), 25, 100)
        ]
        for (selection, bars, total) in cases {
            let trend = cache.chart([history], now: now, selection: selection)
            XCTAssertEqual(trend.points.count, bars, selection.title)
            XCTAssertEqual(trend.elapsed, bars, selection.title)
            XCTAssertEqual(trend.points.reduce(0) { $0 + $1.value }, total, selection.title)
        }
        let week = cache.chart([history], now: now, selection: .init(preset: .week))
        XCTAssertEqual(week.points.first?.label, Formatters.monthDayLabel(TestLocalInstant.date(2026, 12, 24, 12)))
        XCTAssertEqual(week.endLabel, "Today")
        let grouped = cache.chart([history], now: now, selection: .init(preset: .custom, customDays: 45))
        XCTAssertEqual(grouped.points.last?.label, "Dec 29 – Dec 30")
        XCTAssertEqual(grouped.startLabel, "Nov 16")
    }

    func testASingleDayIsDrawnHourByHour() {
        let now = TestLocalInstant.date(2026, 12, 30, 15)
        func history(_ rows: [(day: Int, hour: Int, tokens: Int, cost: Double?)]) -> ProviderUsageHistory {
            var days = DailyUsageAccumulator()
            for row in rows {
                let date = TestLocalInstant.date(2026, 12, row.day, row.hour)
                days.add(day: DailyUsageAccumulator.dayKey(from: date), tokens: row.tokens, cost: row.cost,
                         model: "m", at: date)
            }
            return ProviderUsageHistory(series: days.build().series)
        }
        let first = history([(28, 9, 700, 7), (29, 0, 5, 1), (29, 23, 6, 2), (30, 9, 10, 1), (30, 9, 20, 2)])
        let second = history([(30, 9, 3, nil), (30, 15, 4, 0.5)])
        let cache = TotalSpendTrendCache()

        let today = cache.chart([first, second], now: now, selection: .init(preset: .today))
        XCTAssertEqual(today.points.count, 24)
        XCTAssertEqual(today.elapsed, 16, "The hour under way counts; the rest of the day is still to come")
        XCTAssertEqual(today.points.map(\.value).reduce(0, +), 37)
        XCTAssertEqual(today.points[9].value, 33)
        XCTAssertEqual(today.points[9].costUSD, 3)
        XCTAssertEqual(today.points[9].costIsLowerBound, true)
        XCTAssertEqual(today.points[15].value, 4)
        XCTAssertEqual(today.points[10].costUSD, 0, "An idle hour cost nothing rather than an unknown amount")
        XCTAssertEqual(today.startLabel, TimeFormatSetting.current.shortHour(TestLocalInstant.date(2026, 12, 30, 0)))
        XCTAssertEqual(today.endLabel, TimeFormatSetting.current.shortHour(TestLocalInstant.date(2026, 12, 30, 23)))

        let yesterday = cache.chart([first, second], now: now, selection: .init(preset: .yesterday))
        XCTAssertEqual(yesterday.elapsed, 24)
        XCTAssertEqual(yesterday.points.first?.value, 5)
        XCTAssertEqual(yesterday.points.last?.value, 6)
        XCTAssertEqual(yesterday.points.map(\.value).reduce(0, +), 11)
    }
}
