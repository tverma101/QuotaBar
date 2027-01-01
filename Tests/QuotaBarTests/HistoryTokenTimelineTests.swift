import XCTest
@testable import QuotaBar

/// The Token Activity projection builder: range vs. bucket selection, ranking, lower-bound
/// (saturated) flags, and the empty range — the numbers behind the History card's figure,
/// share bar, and legend.
final class HistoryTokenTimelineTests: XCTestCase {
    private let calendar = Calendar.current

    /// Local midday, so no fixture can straddle a local midnight in any zone.
    private var now: Date { TestLocalInstant.date(2026, 12, 11, 12) }

    private func dayKey(offsetFromToday offset: Int) -> String {
        let date = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))!
        return DailyUsageAccumulator.dayKey(from: date, calendar: calendar)
    }

    private func series(_ id: String, _ name: String, days: [(offset: Int, tokens: Int)], saturatedOffsets: [Int] = []) -> HistoryTokenSeries {
        HistoryTokenSeries(
            id: id, name: name,
            tokensByDay: Dictionary(uniqueKeysWithValues: days.map { (dayKey(offsetFromToday: $0.offset), $0.tokens) }),
            saturatedDays: Set(saturatedOffsets.map { dayKey(offsetFromToday: $0) })
        )
    }

    func testRangeProjectionRanksByTokensAndSumsToCenter() {
        let timeline = HistoryTokenTimeline(series: [
            series("codex", "Codex", days: [(0, 100), (-1, 50)]),
            series("muse", "Muse Code", days: [(0, 300)]),
            series("freebuff", "Freebuff", days: [(-2, 200)]),
        ], through: now, range: .month, calendar: calendar)

        let projection = timeline.projection()
        XCTAssertEqual(projection.metric, .tokens)
        XCTAssertEqual(projection.slices.map(\.id), ["muse", "freebuff", "codex"])
        XCTAssertEqual(projection.slices.map(\.displayAmount), [300, 200, 150])
        XCTAssertEqual(projection.centerValue, 650)
        XCTAssertEqual(projection.slices.map(\.provider.displayName), ["Muse Code", "Freebuff", "Codex"])
        XCTAssertTrue(projection.slices.allSatisfy { !$0.displayAmountIsLowerBound && !$0.estimated })
        XCTAssertFalse(projection.centerValueIsLowerBound)
        XCTAssertFalse(projection.hasSaturatedTokenData)
    }

    // MARK: - Card trends

    func testACardTrendCoversTheRangeAndShowsOnlyItsProvider() throws {
        let timeline = HistoryTokenTimeline(series: [
            series("codex", "Codex", days: [(0, 100), (-1, 50), (-40, 900)]),
            series("muse", "Muse Code", days: [(0, 300)]),
        ], through: now, range: .month, calendar: calendar)

        // An account card shares its family's columns.
        let trend = try XCTUnwrap(HistoryCardTrend(timeline: timeline, providerID: "codex@two", focus: .tokens,
                                                   selected: nil, calendar: calendar))
        XCTAssertEqual(trend.columns.count, 30)
        XCTAssertEqual(trend.columns.suffix(3).map(\.value), [0, 50, 100])
        XCTAssertEqual(trend.columns.reduce(0) { $0 + $1.value }, 150, "usage outside the range stays out")
        XCTAssertTrue(trend.columns.allSatisfy(\.isSelected))
        XCTAssertEqual(trend.columns.suffix(3).map(trend.height), [0, 0.5, 1])
        XCTAssertNil(HistoryCardTrend(timeline: timeline, providerID: "claude", focus: .tokens,
                                      selected: nil, calendar: calendar))
    }

    func testPickingADayKeepsTheWholeCardTrendAndMarksThatDay() throws {
        let timeline = HistoryTokenTimeline(series: [series("codex", "Codex", days: [(0, 100), (-1, 50)])],
                                            through: now, range: .month, calendar: calendar)
        let day = timeline.buckets[28]
        let trend = try XCTUnwrap(HistoryCardTrend(timeline: timeline, providerID: "codex", focus: .tokens,
                                                   selected: day.id, calendar: calendar))
        XCTAssertEqual(trend.columns.indices.filter { trend.columns[$0].isSelected }, [28])
        XCTAssertEqual(trend.columns.last?.value, 100)
        let picked = HistoryReportPeriod(range: .month, bucket: day, through: now, weekly: false, calendar: calendar)
        XCTAssertEqual(picked?.column, day.id)
        let range = HistoryReportPeriod(range: .month, bucket: nil, through: now, weekly: false, calendar: calendar)
        XCTAssertNotNil(range)
        XCTAssertNil(range?.column, "a whole range picks no column")
    }

    func testACardTrendFallsBackToTokensWithoutDollars() throws {
        var priced = series("codex", "Codex", days: [(0, 100), (-1, 50)])
        priced.costByDay = [dayKey(offsetFromToday: -1): 2]
        let timeline = HistoryTokenTimeline(series: [priced, series("muse", "Muse Code", days: [(0, 300)])],
                                            through: now, range: .month, calendar: calendar)
        func metric(_ id: String) -> TotalSpendMetric? {
            HistoryCardTrend(timeline: timeline, providerID: id, focus: .cost, selected: nil, calendar: calendar)?.metric
        }
        XCTAssertEqual(metric("codex"), .cost)
        XCTAssertEqual(metric("muse"), .tokens)
    }

    func testBucketProjectionReranksAndUsesOnlyThatBucket() {
        let timeline = HistoryTokenTimeline(series: [
            series("codex", "Codex", days: [(0, 100), (-1, 900)]),
            series("muse", "Muse Code", days: [(0, 400), (-1, 10)]),
        ], through: now, range: .month, calendar: calendar)
        let today = timeline.buckets.last!

        let bucket = timeline.projection(for: today)
        XCTAssertEqual(bucket.slices.map(\.id), ["muse", "codex"], "the bucket ranks by bucket amounts, not range totals")
        XCTAssertEqual(bucket.slices.map(\.displayAmount), [400, 100])
        XCTAssertEqual(bucket.centerValue, 500)

        let range = timeline.projection()
        XCTAssertEqual(range.slices.map(\.id), ["codex", "muse"])
        XCTAssertEqual(range.centerValue, 1410)
        XCTAssertEqual(
            timeline.buckets.reduce(0) { $0 + timeline.projection(for: $1).centerValue },
            range.centerValue,
            "bucket centers reconcile to the range center"
        )
    }

    func testSaturatedDaysFlagOnlyTheirProviderAndSpan() {
        let timeline = HistoryTokenTimeline(series: [
            series("muse", "Muse Code", days: [(0, .max), (-5, 10)], saturatedOffsets: [0]),
            series("codex", "Codex", days: [(0, 25), (-5, 5)]),
        ], through: now, range: .month, calendar: calendar)

        let range = timeline.projection()
        XCTAssertEqual(range.slices.first?.id, "muse")
        XCTAssertTrue(range.slices.first?.displayAmountIsLowerBound == true)
        XCTAssertFalse(range.slices.last?.displayAmountIsLowerBound ?? true)
        XCTAssertTrue(range.centerValueIsLowerBound)
        XCTAssertTrue(range.hasSaturatedTokenData)
        XCTAssertTrue(range.hasPartialData)

        // The -5 bucket carries no saturated day, so neither projection is a lower bound there.
        let cleanBucket = timeline.buckets.first { $0.tokensByProvider["muse"] == 10 }!
        XCTAssertFalse(cleanBucket.isSaturated)
        let clean = timeline.projection(for: cleanBucket)
        XCTAssertTrue(clean.slices.allSatisfy { !$0.displayAmountIsLowerBound })
        XCTAssertFalse(clean.centerValueIsLowerBound)

        let saturatedBucket = timeline.projection(for: timeline.buckets.last!)
        XCTAssertTrue(saturatedBucket.slices.first { $0.id == "muse" }?.displayAmountIsLowerBound == true)
        XCTAssertFalse(saturatedBucket.slices.first { $0.id == "codex" }?.displayAmountIsLowerBound ?? true)
    }

    func testEmptyRangeHasNoSlices() {
        // Data exists, but only outside the 30-day window.
        let timeline = HistoryTokenTimeline(series: [
            series("codex", "Codex", days: [(-100, 500)]),
        ], through: now, range: .month, calendar: calendar)
        let projection = timeline.projection()
        XCTAssertTrue(projection.isEmpty)
        XCTAssertTrue(projection.slices.isEmpty)
        XCTAssertEqual(projection.centerValue, 0)

        let noSeries = HistoryTokenTimeline(series: [], through: now, range: .all, calendar: calendar)
        XCTAssertTrue(noSeries.projection().isEmpty)
        XCTAssertTrue(noSeries.buckets.last.map { noSeries.projection(for: $0).isEmpty } ?? false)
    }

    func testCaptionTitlesAndBucketLabels() {
        XCTAssertEqual(HistoryTimelineRange.month.captionTitle, "Last 30 Days")
        XCTAssertEqual(HistoryTimelineRange.quarter.captionTitle, "Last 90 Days")
        XCTAssertEqual(HistoryTimelineRange.all.captionTitle, "All Time")

        let timeline = HistoryTokenTimeline(series: [
            series("codex", "Codex", days: [(0, 10), (-200, 20)]),
        ], through: now, range: .all, calendar: calendar)
        XCTAssertTrue(timeline.isWeekly)
        XCTAssertEqual(timeline.buckets.last?.label(calendar: calendar, isWeekly: true),
                       "\(HistoryTokenTimeline.dayLabel(timeline.buckets.last!.date, calendar: calendar)) – \(HistoryTokenTimeline.dayLabel(timeline.buckets.last!.end, calendar: calendar))")
    }

    private func costSeries(_ id: String, _ name: String, days: [(offset: Int, tokens: Int, cost: Double?)],
                            incompleteOffsets: [Int] = [], estimated: Bool = false) -> HistoryTokenSeries {
        var result = series(id, name, days: days.map { ($0.offset, $0.tokens) })
        for day in days {
            if let cost = day.cost { result.costByDay[dayKey(offsetFromToday: day.offset)] = cost }
        }
        result.incompleteCostDays = Set(incompleteOffsets.map { dayKey(offsetFromToday: $0) })
        if estimated { result.estimatedCostDays = Set(result.costByDay.keys) }
        return result
    }

    func testCostProjectionRanksByDollarsAndMarksIncompleteAndEstimated() {
        let timeline = HistoryTokenTimeline(series: [
            costSeries("codex", "Codex", days: [(0, 900, 2.5), (-1, 100, 1.0)], estimated: true),
            costSeries("cursor", "Cursor", days: [(0, 10, 9.0)]),
            // Usage with no known price: no slice, but the total becomes a lower bound.
            costSeries("muse", "Muse Code", days: [(0, 5_000, nil)], incompleteOffsets: [0]),
        ], through: now, range: .month, calendar: calendar)

        let cost = timeline.projection(metric: .cost)
        XCTAssertEqual(cost.metric, .cost)
        XCTAssertEqual(cost.slices.map(\.id), ["cursor", "codex"], "ranked by dollars, not tokens")
        XCTAssertEqual(cost.slices.map(\.displayAmount), [9.0, 3.5])
        XCTAssertEqual(cost.centerValue, 12.5)
        XCTAssertTrue(cost.isEstimated)
        XCTAssertEqual(cost.slices.map(\.estimated), [false, true])
        XCTAssertTrue(cost.hasIncompleteCost)
        XCTAssertTrue(cost.centerValueIsLowerBound)
        XCTAssertFalse(cost.hasSaturatedTokenData)

        let tokens = timeline.projection(metric: .tokens)
        XCTAssertEqual(tokens.slices.map(\.id), ["muse", "codex", "cursor"])
        XCTAssertFalse(tokens.centerValueIsLowerBound, "unpriced usage never makes the token count a lower bound")

        let yesterday = timeline.projection(for: timeline.buckets[timeline.buckets.count - 2], metric: .cost)
        XCTAssertEqual(yesterday.slices.map(\.id), ["codex"])
        XCTAssertFalse(yesterday.centerValueIsLowerBound, "only the incomplete day's spans are lower bounds")
    }

    func testCostOnlyProviderStillCharts() {
        let timeline = HistoryTokenTimeline(series: [
            costSeries("cursor", "Cursor", days: [(0, 0, 4.0)]),
        ], through: now, range: .month, calendar: calendar)
        XCTAssertEqual(timeline.providers.map(\.id), ["cursor"])
        XCTAssertEqual(timeline.projection(metric: .cost).centerValue, 4.0)
        XCTAssertTrue(timeline.projection(metric: .tokens).isEmpty)
    }

    func testAggregationOverflowIsALowerBound() {
        // Two unsaturated days that only clip once summed into the range total.
        let big = Int.max / 2 + 1
        let timeline = HistoryTokenTimeline(series: [
            series("muse", "Muse Code", days: [(0, big), (-1, big)]),
        ], through: now, range: .month, calendar: calendar)
        XCTAssertFalse(timeline.buckets.last!.isSaturated, "each day on its own is exact")
        let range = timeline.projection()
        XCTAssertTrue(range.centerValueIsLowerBound)
        XCTAssertTrue(range.slices.first?.displayAmountIsLowerBound == true)
        XCTAssertTrue(timeline.total.tokenTotal.isLowerBound)
    }

    func testOnlyAllTimeGoesWeeklyAndOnlyFromNinetyDays() {
        let ninetyDays = HistoryTokenTimeline(series: [
            series("codex", "Codex", days: [(0, 10), (-89, 20)]),
        ], through: now, range: .all, calendar: calendar)
        XCTAssertTrue(ninetyDays.isWeekly, "an All Time span of exactly 90 days is weekly")

        let eightyNine = HistoryTokenTimeline(series: [
            series("codex", "Codex", days: [(0, 10), (-88, 20)]),
        ], through: now, range: .all, calendar: calendar)
        XCTAssertFalse(eightyNine.isWeekly)
        XCTAssertEqual(eightyNine.buckets.count, 89)

        let quarter = HistoryTokenTimeline(series: [
            series("codex", "Codex", days: [(0, 10), (-200, 20)]),
        ], through: now, range: .quarter, calendar: calendar)
        XCTAssertFalse(quarter.isWeekly, "90 Days always draws ninety daily columns")
        XCTAssertEqual(quarter.buckets.count, 90)
    }

    func testHitTestingFollowsTheDrawnColumns() {
        let daily = HistoryTokenTimeline(series: [
            series("codex", "Codex", days: [(0, 10), (-1, 20)]),
        ], through: now, range: .month, calendar: calendar)
        let today = daily.buckets.last!
        let lateToday = calendar.date(byAdding: .hour, value: 22, to: today.date)!
        XCTAssertEqual(daily.bucket(at: lateToday, calendar: calendar)?.id, today.id,
                       "10 pm sits inside today's column, not the next day's")
        let lateYesterday = calendar.date(byAdding: .hour, value: -2, to: today.date)!
        XCTAssertEqual(daily.bucket(at: lateYesterday, calendar: calendar)?.id, daily.buckets[daily.buckets.count - 2].id)

        let weekly = HistoryTokenTimeline(series: [
            series("codex", "Codex", days: [(0, 10), (-100, 20)]),
        ], through: now, range: .all, calendar: calendar)
        let oldest = weekly.buckets.first!
        XCTAssertLessThan(oldest.end.timeIntervalSince(oldest.date), 6 * 86_400, "fixture's oldest week is partial")
        let start = weekly.columnStart(of: oldest, calendar: calendar)
        XCTAssertEqual(calendar.dateComponents([.day], from: start, to: oldest.end).day, 6,
                       "the partial oldest week still draws seven days wide")
        XCTAssertEqual(weekly.bucket(at: start, calendar: calendar)?.id, oldest.id)
        XCTAssertEqual(weekly.bucket(at: .distantFuture, calendar: calendar)?.id, weekly.buckets.last?.id)
    }

    func testAxisLabelsSurviveCountsPastIntMax() {
        // Two saturated providers stack to twice `Int.max`, so the axis ticks beyond what `Int` holds.
        XCTAssertFalse(HistoryFormat.compact(Double(Int.max) * 2).isEmpty)
        XCTAssertEqual(HistoryFormat.compact(1_200_000_000), 1_200_000_000.formatted(
            .number.notation(.compactName).precision(.fractionLength(0...1))))
    }
}
