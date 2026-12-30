import XCTest
@testable import QuotaBar

/// The History card's derived-data cache: the timeline fold and the per-metric projection/chart are
/// built once per (series, day, range, calendar, metric) and reused across hover/pin renders.
final class HistoryTimelineDerivedCacheTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    /// Local midday on 2026-12-11 (UTC), so no fixture straddles a midnight in any zone.
    private var now: Date {
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 11
        components.hour = 12
        return calendar.date(from: components)!
    }

    /// The audit reproduction fixture: 731 days across 8 sources, tokens and cost every day.
    private func fixtureSeries() -> [HistoryTokenSeries] {
        (0..<8).map { source in
            var series = HistoryTokenSeries(id: "source-\(source)", name: "Source \(source)")
            for dayOffset in stride(from: -730, through: 0, by: 1) {
                let date = calendar.date(byAdding: .day, value: dayOffset, to: calendar.startOfDay(for: now))!
                let key = DailyUsageAccumulator.dayKey(from: date, calendar: calendar)
                let tokens = (source + 1) * 1_000 + (abs(dayOffset) % 97)
                series.tokensByDay[key] = tokens
                series.costByDay[key] = Double(tokens) / 1_000_000
            }
            if source == 0 {
                let saturatedDay = calendar.date(byAdding: .day, value: -10, to: calendar.startOfDay(for: now))!
                series.saturatedDays.insert(DailyUsageAccumulator.dayKey(from: saturatedDay, calendar: calendar))
            }
            if source == 1 {
                series.estimatedCostDays = Set(series.costByDay.keys)
            }
            return series
        }
    }

    func testPinDimsOnlyOtherColumnsWithoutChangingTheCachedSegments() throws {
        let model = HistoryTimelineDerivedCache().derived(
            series: fixtureSeries(), through: now, range: .all, metric: .tokens, calendar: calendar
        ).chartModel
        let original = model.segments
        let pin = try XCTUnwrap(original.first?.bucketID)
        let highlighted = model.segments(highlighting: pin)
        XCTAssertEqual(highlighted.map(\.id), original.map(\.id))
        XCTAssertTrue(original.contains { $0.bucketID != pin })
        for (before, after) in zip(original, highlighted) {
            XCTAssertEqual(after.color, before.bucketID == pin ? before.color : before.color.opacity(0.35))
        }
        XCTAssertEqual(model.segments(highlighting: nil).map(\.color), original.map(\.color))
    }

    func testHoverAndPinRendersReuseFoldedTimeline() {
        let cache = HistoryTimelineDerivedCache()
        let series = fixtureSeries()

        let first = cache.derived(series: series, through: now, range: .all, metric: .tokens, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 1)
        XCTAssertEqual(cache.derivedCount, 1)
        XCTAssertTrue(first.timeline.isWeekly, "731 days of All Time folds to weekly columns")

        // Hover/pin state never reaches the cache: re-resolving with the same inputs — what a hover
        // render does — returns the folded timeline, projection, and chart model untouched.
        for _ in 0..<3 {
            let hovered = cache.derived(series: series, through: now, range: .all, metric: .tokens, calendar: calendar)
            XCTAssertEqual(hovered.rangeProjection, first.rangeProjection)
            XCTAssertEqual(hovered.timeline.buckets.map(\.id), first.timeline.buckets.map(\.id))
            XCTAssertEqual(hovered.chartModel.segments.map(\.id), first.chartModel.segments.map(\.id))
        }
        XCTAssertEqual(cache.foldCount, 1, "hover must not refold the timeline")
        XCTAssertEqual(cache.derivedCount, 1, "hover must not rebuild the projection/chart")

        // The generation revalidation in the view resolves through the same cache.
        _ = cache.timeline(series: series, through: now, range: .all, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 1)

        // A metric switch builds that metric's projection/chart off the same fold — no refold —
        // and switching back hits the per-metric entry instead of rebuilding.
        _ = cache.derived(series: series, through: now, range: .all, metric: .cost, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 1, "metric switch must not refold the timeline")
        XCTAssertEqual(cache.derivedCount, 2)
        _ = cache.derived(series: series, through: now, range: .all, metric: .tokens, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 1)
        XCTAssertEqual(cache.derivedCount, 2, "switching back reuses the tokens entry")
    }

    func testInvalidationOnSeriesDayRangeAndCalendar() {
        let cache = HistoryTimelineDerivedCache()
        var series = fixtureSeries()
        _ = cache.derived(series: series, through: now, range: .all, metric: .tokens, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 1)

        // Same series, later the same day: the fold windows against start-of-day, so it reuses.
        let laterToday = now.addingTimeInterval(3_600)
        _ = cache.derived(series: series, through: laterToday, range: .all, metric: .tokens, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 1, "a same-day refresh with unchanged series reuses the fold")

        // Changed series refolds.
        let someDay = series[0].tokensByDay.keys.first!
        let current = series[0].tokensByDay[someDay]!
        series[0].tokensByDay[someDay] = current + 1
        _ = cache.derived(series: series, through: now, range: .all, metric: .tokens, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 2, "changed series refolds")

        // Next day refolds even with unchanged series: every bucket window shifts.
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
        _ = cache.derived(series: series, through: tomorrow, range: .all, metric: .tokens, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 3, "a new day refolds")

        // Range switch refolds.
        _ = cache.derived(series: series, through: tomorrow, range: .quarter, metric: .tokens, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 4, "range switch refolds")

        // Calendar switch refolds: day boundaries and labels belong to the calendar.
        var shifted = Calendar(identifier: .gregorian)
        shifted.timeZone = TimeZone(secondsFromGMT: 12 * 3_600)!
        shifted.locale = Locale(identifier: "en_US_POSIX")
        _ = cache.derived(series: series, through: tomorrow, range: .quarter, metric: .tokens, calendar: shifted)
        XCTAssertEqual(cache.foldCount, 5, "calendar switch refolds")
    }

    func testDerivedMatchesDirectFoldForBothMetrics() {
        let series = fixtureSeries()
        let direct = HistoryTokenTimeline(series: series, through: now, range: .all, calendar: calendar)
        let cache = HistoryTimelineDerivedCache()

        for metric in TotalSpendMetric.allCases {
            let derived = cache.derived(series: series, through: now, range: .all, metric: metric, calendar: calendar)
            XCTAssertEqual(derived.rangeProjection, direct.projection(metric: metric),
                           "\(metric.title): cached range projection matches a direct fold")
            XCTAssertEqual(derived.rangePair.companion, direct.projection(metric: metric.other))
            XCTAssertEqual(derived.palette,
                           cache.derived(series: series, through: now, range: .all, metric: metric.other,
                                         calendar: calendar).palette,
                           "swapping focus keeps every provider's color")
            XCTAssertTrue(Set(derived.order).isSubset(of: derived.palette.keys))
            XCTAssertEqual(derived.order, derived.rangeProjection.slices.map(\.id))

            let model = derived.chartModel
            XCTAssertLessThanOrEqual(
                model.domain.lowerBound,
                direct.columnStart(of: direct.buckets.first!, calendar: calendar))
            XCTAssertGreaterThanOrEqual(
                model.domain.upperBound,
                direct.columnEnd(of: direct.buckets.last!, calendar: calendar))
            XCTAssertFalse(model.ticks.isEmpty)
            XCTAssertFalse(model.tickLabels.values.contains(""))

            // Segments reconcile: each bucket's stacked heights sum to its amount under the metric.
            for bucket in [direct.buckets.first!, direct.buckets[direct.buckets.count / 2], direct.buckets.last!] {
                let stacked = model.segments
                    .filter { $0.bucketID == bucket.id }
                    .reduce(0.0) { $0 + ($1.yEnd - $1.yStart) }
                let expected = derived.order.reduce(0.0) { $0 + bucket.amount(of: $1, metric: metric) }
                XCTAssertEqual(stacked, expected, accuracy: 1e-9,
                               "\(metric.title): segments for \(bucket.id) stack to the bucket amount")
            }
            XCTAssertGreaterThan(model.yMax, 0)
        }
        XCTAssertEqual(cache.foldCount, 1, "both metrics share the one fold")
    }

    func testReturningToPreviousRangeReusesFoldAndDerived() {
        let cache = HistoryTimelineDerivedCache()
        var series = fixtureSeries()

        let all = cache.derived(series: series, through: now, range: .all, metric: .tokens, calendar: calendar)
        let month = cache.derived(series: series, through: now, range: .month, metric: .tokens, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 2, "first visit to each range folds once")
        XCTAssertEqual(cache.derivedCount, 2)
        XCTAssertTrue(all.timeline.isWeekly)
        XCTAssertEqual(month.timeline.buckets.count, 30)

        // Toggling back to a range already folded this day reuses its timeline and its
        // per-metric projection/chart instead of refolding (the single-slot cache thrashed:
        // every switch overwrote the other range's slot).
        let allAgain = cache.derived(series: series, through: now, range: .all, metric: .tokens, calendar: calendar)
        let monthAgain = cache.derived(series: series, through: now, range: .month, metric: .tokens, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 2, "returning to a folded range must not refold")
        XCTAssertEqual(cache.derivedCount, 2, "returning to a folded range must not rebuild the chart")
        XCTAssertEqual(allAgain.timeline.buckets.map(\.id), all.timeline.buckets.map(\.id))
        XCTAssertEqual(monthAgain.timeline.buckets.map(\.id), month.timeline.buckets.map(\.id))
        XCTAssertEqual(allAgain.chartModel.segments.map(\.id), all.chartModel.segments.map(\.id))
        XCTAssertEqual(monthAgain.rangeProjection, month.rangeProjection)

        // The other metric also reuses the retained per-range fold, and is itself retained
        // per range: building Cost for All Time does not evict Tokens for 30 Days.
        _ = cache.derived(series: series, through: now, range: .all, metric: .cost, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 2, "a new metric on a retained range must not refold")
        XCTAssertEqual(cache.derivedCount, 3)
        _ = cache.derived(series: series, through: now, range: .month, metric: .tokens, calendar: calendar)
        XCTAssertEqual(cache.derivedCount, 3, "the month tokens entry survives the all-time cost build")

        // Retention does not weaken invalidation: changed series refolds and rebuilds even
        // for a range visited before the change.
        let someDay = series[0].tokensByDay.keys.first!
        series[0].tokensByDay[someDay] = series[0].tokensByDay[someDay]! + 1
        _ = cache.derived(series: series, through: now, range: .all, metric: .tokens, calendar: calendar)
        XCTAssertEqual(cache.foldCount, 3, "changed series refolds a retained range")
        XCTAssertEqual(cache.derivedCount, 4, "changed series rebuilds the retained range's chart")
    }

    func testEmptySeriesDerivesEmptyProjectionAndChart() {
        let cache = HistoryTimelineDerivedCache()
        let derived = cache.derived(series: [], through: now, range: .all, metric: .tokens, calendar: calendar)
        XCTAssertTrue(derived.rangeProjection.isEmpty)
        XCTAssertTrue(derived.order.isEmpty)
        XCTAssertTrue(derived.chartModel.segments.isEmpty)
        XCTAssertEqual(cache.foldCount, 1)
    }
}
