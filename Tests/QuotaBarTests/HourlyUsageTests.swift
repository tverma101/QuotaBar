import XCTest
@testable import QuotaBar

final class HourlyUsageTests: XCTestCase {
    private func scan(_ rows: [(day: Int, hour: Int, tokens: Int, model: String)]) -> LogUsageScan {
        var days = DailyUsageAccumulator()
        for row in rows {
            let date = TestLocalInstant.date(2026, 12, row.day, row.hour)
            days.add(day: DailyUsageAccumulator.dayKey(from: date), tokens: row.tokens, cost: 1, model: row.model, at: date)
        }
        return days.build()
    }

    private func tokens(_ series: DailyUsageSeries?, _ day: Int) -> [Int: Int]? {
        series?.daily.first { $0.date == "2026-12-\(day)" }?.hours?.byHour.mapValues(\.tokens)
    }

    func testOnlyTheNewestTwoDaysKeepHoursInAnyOrder() {
        let series = scan([(30, 8, 1, "a"), (3, 8, 1, "a"), (29, 7, 2, "a"), (28, 6, 3, "a"), (30, 8, 4, "a")]).series
        XCTAssertEqual(series.daily.count, 4)
        XCTAssertEqual(tokens(series, 30), [8: 5])
        XCTAssertEqual(tokens(series, 29), [7: 2])
        XCTAssertNil(tokens(series, 28))
    }

    func testHoursSurviveEveryWayScansAreCombined() {
        let a = scan([(29, 1, 1, "a"), (30, 2, 2, "a")])
        let b = scan([(30, 2, 3, "b"), (30, 5, 4, "b")])
        XCTAssertEqual(tokens(DailyUsageAccumulator.merged([a, b])?.series, 30), [2: 5, 5: 4])
        XCTAssertEqual(tokens(DailyUsageAccumulator.mergedPreferringPrimary(a, fillingGapsFrom: [b]).scan?.series, 30), [2: 2])
        XCTAssertEqual(
            tokens(DailyUsageAccumulator.mergedPreferringPrimaryByModel(a, fillingGapsFrom: [b]).scan?.series, 30),
            [2: 5, 5: 4])

        // The second source repeats model "a"; its hours can't be split by model, so none are double counted.
        let mixed = scan([(30, 2, 9, "a"), (30, 5, 4, "b")])
        XCTAssertEqual(
            tokens(DailyUsageAccumulator.mergedPreferringPrimaryByModel(a, fillingGapsFrom: [mixed]).scan?.series, 30),
            [2: 2])

        let card = UsageHistoryAggregator.combinedCardHistory(
            [a, b].map { ProviderUsageHistory(series: $0.series) }, now: TestLocalInstant.date(2026, 12, 30, 12))
        XCTAssertEqual(tokens(card.series, 30), [2: 5, 5: 4])
        XCTAssertEqual(tokens(card.series, 29), [1: 1])
    }

    func testHoursAreSavedAndHistoriesWithoutThemStillLoad() throws {
        let entry = try XCTUnwrap(scan([(30, 13, 5, "a")]).series.daily.first)
        XCTAssertEqual(try JSONDecoder().decode(DailyUsageEntry.self, from: JSONEncoder().encode(entry)), entry)
        let old = Data(#"{"date":"2026-12-30","totalTokens":5}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(DailyUsageEntry.self, from: old).hours)
    }

    func testASavedDayThatOutgrewItsScanTakesTheScansHours() throws {
        let day = "2026-12-30"
        let saved = ProviderUsageHistory(series: .init(daily: [.init(date: day, totalTokens: 9, costUSD: 1)]))
        let scanned = ProviderUsageHistory(series: scan([(30, 13, 5, "a")]).series)
        let grouping = UsageHistoryGrouping(timeZone: "x", sourceIDs: [])
        let kept = try XCTUnwrap(scanned.preservingRecordedUsage(
            from: saved, within: [day], savedGrouping: grouping, grouping: grouping, legacyCostsAreEstimated: true))
        XCTAssertEqual(kept.history.series.daily.first?.totalTokens, 9)
        XCTAssertEqual(tokens(kept.history.series, 30), [13: 5])
    }

    func testOnlyRecentTotalsWithoutHoursAreCountedAgain() {
        func saved(_ date: String, hours: HourlyUsage? = nil) -> LogUsageScan {
            LogUsageScan(series: .init(daily: [.init(date: date, totalTokens: 5, costUSD: 1, hours: hours)]),
                         modelUsage: nil, unknownModelsByDay: [:])
        }
        let now = TestLocalInstant.date(2026, 12, 30, 12)
        XCTAssertTrue(saved("2026-12-30").lacksHours(now: now))
        XCTAssertTrue(saved("2026-12-29").lacksHours(now: now))
        XCTAssertFalse(saved("2026-12-28").lacksHours(now: now))
        XCTAssertFalse(saved("2026-12-30", hours: HourlyUsage()).lacksHours(now: now))
    }

    func testWholeHoursFollowTheClockSetting() {
        let date = TestLocalInstant.date(2026, 12, 30, 15)
        let us = Locale(identifier: "en_US")
        XCTAssertEqual(TimeFormatSetting.twelveHour.shortHour(date, base: us).filter { !$0.isWhitespace }, "3PM")
        XCTAssertEqual(TimeFormatSetting.twentyFourHour.shortHour(date, base: us), "15:00")
    }
}
