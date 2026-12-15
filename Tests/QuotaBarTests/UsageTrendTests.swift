import XCTest
@testable import QuotaBar

/// Covers the Usage Trend feature: the per-day token sparkline built from scanned daily data, its
/// chart `MetricLine`, and how it flows through the descriptor / data store (non-pinnable, no-data safe).
@MainActor
final class UsageTrendTests: XCTestCase {
    func testAppendUsageTrendZeroFillsTheCalendarWindow() throws {
        var lines: [MetricLine] = []
        SpendTileMapper.appendUsageTrend(
            DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-06-21", totalTokens: 222_000_000, costUSD: nil),
                DailyUsageEntry(date: "2026-06-19", totalTokens: 500, costUSD: nil),
                DailyUsageEntry(date: "2026-06-20", totalTokens: 1_500_000, costUSD: nil)
            ]),
            to: &lines,
            now: date(2026, 6, 21),
            note: "Estimated from local Claude logs at API rates."
        )

        guard case .chart(let label, let points, let note) = lines.first else {
            return XCTFail("expected a chart line")
        }
        XCTAssertEqual(label, "Usage Trend")
        XCTAssertEqual(note, "Estimated from local Claude logs at API rates.")
        // One bar per calendar day across the 30-day window, oldest first. This is the window the
        // "Last 30 Days" tile reports and the cross-provider Total sums, so the bar count and the tile
        // count must be the same number.
        XCTAssertEqual(points.count, UsageHistoryWindow.totalDays)
        XCTAssertEqual(
            points.first?.label,
            dayLabel(2026, 5, 23),
            "window starts 29 days before today, so today plus 29 back is exactly 30 days"
        )
        XCTAssertEqual(points.last?.label, dayLabel(2026, 6, 21), "window ends today")
        XCTAssertEqual(
            Set(points.map(\.label)).count,
            UsageHistoryWindow.totalDays,
            "every day in the window is a distinct bar"
        )
        // Labels are the app's month/day style ("Jun 21"), not the old hardcoded "6/21" — pinned without
        // a locale-specific literal: no slash, and a month name rather than a bare number.
        let lastLabel = try XCTUnwrap(points.last?.label)
        XCTAssertFalse(lastLabel.contains("/"), "not the old numeric M/d format")
        XCTAssertTrue(lastLabel.contains(where: \.isLetter), "carries a localized month name")
        // The three active days carry their tokens; every other day is a zero bar, not a dropped gap.
        // Indexes are relative to the 30-day window: the last bar is today, so the three active days
        // are the final three.
        XCTAssertEqual(points[27].value, 500)          // 6/19
        XCTAssertEqual(points[28].value, 1_500_000)    // 6/20
        XCTAssertEqual(points[29].value, 222_000_000)  // 6/21
        XCTAssertEqual(points[0].value, 0, "an idle day is a zero bar")
        // Pre-formatted readouts: compact counts with a "tokens" unit.
        XCTAssertEqual(points[27...29].map(\.valueLabel), ["500 tokens", "1.5M tokens", "222M tokens"])
        XCTAssertEqual(points[0].valueLabel, "0 tokens")
    }

    func testSaturatedTrendReadoutUsesLowerBoundMarker() throws {
        var lines: [MetricLine] = []
        SpendTileMapper.appendUsageTrend(
            DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-06-21", totalTokens: Int.max, costUSD: nil, tokenCountSaturated: true)
            ]),
            to: &lines,
            now: date(2026, 6, 21),
            note: "n"
        )

        guard case .chart(_, let points, _) = try XCTUnwrap(lines.first) else {
            return XCTFail("expected the Usage Trend chart")
        }
        XCTAssertTrue(try XCTUnwrap(points.last?.valueLabel).hasPrefix("≥"))
    }

    func testTrendCarriesAdjacentDayCostsAndLowerBounds() throws {
        var lines: [MetricLine] = []
        SpendTileMapper.appendUsageTrend(
            DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-06-19", totalTokens: 100, costUSD: 2),
                DailyUsageEntry(date: "2026-06-20", totalTokens: 200, costUSD: 3),
                DailyUsageEntry(date: "2026-06-21", totalTokens: 300, costUSD: nil)
            ]),
            to: &lines,
            now: date(2026, 6, 21),
            note: "n",
            partialDays: ["2026-06-20"]
        )

        guard case .chart(_, let points, _) = try XCTUnwrap(lines.first) else {
            return XCTFail("expected the Usage Trend chart")
        }
        XCTAssertEqual(points[27].value, 100)
        XCTAssertEqual(points[28].value, 200)
        XCTAssertEqual(points[29].value, 300)
        XCTAssertEqual(points[0].costUSD, 0, "an idle day costs nothing")
        XCTAssertNil(points[0].costIsLowerBound)
        XCTAssertEqual(points[27].costUSD, 2)
        XCTAssertNil(points[27].costIsLowerBound)
        XCTAssertEqual(points[28].costUSD, 3)
        XCTAssertEqual(points[28].costIsLowerBound, true, "a partial day's complete-looking cost is still a lower bound")
        XCTAssertNil(points[29].costUSD, "an active unpriced day has no reliable dollar amount")
        XCTAssertNil(points[29].costIsLowerBound)

        let exactCost = points[27].asCostPoint
        XCTAssertEqual(exactCost.value, 2)
        XCTAssertEqual(exactCost.label, points[27].label)
        XCTAssertEqual(exactCost.valueLabel, MetricFormatter.number(2, kind: .dollars, style: .row))
        let partialCost = points[28].asCostPoint
        XCTAssertEqual(partialCost.value, 3)
        XCTAssertEqual(
            partialCost.valueLabel,
            "≥" + MetricFormatter.number(3, kind: .dollars, style: .row)
        )
        let unpricedCost = points[29].asCostPoint
        XCTAssertEqual(unpricedCost.value, 0)
        XCTAssertEqual(unpricedCost.label, points[29].label)
        XCTAssertEqual(unpricedCost.valueLabel, "\u{2014}")
    }

    func testPartialDaysWithoutExplicitNoteUseGenericIncompleteWording() throws {
        var lines: [MetricLine] = []
        SpendTileMapper.appendUsageTrend(
            DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-06-21", totalTokens: 100, costUSD: 1)
            ]),
            to: &lines,
            now: date(2026, 6, 21),
            note: "src",
            partialDays: ["2026-06-21"]
        )

        guard case .chart(_, _, let note) = lines.first else {
            return XCTFail("expected a chart line")
        }
        XCTAssertEqual(note, "src · Some days are incomplete")
    }

    func testFreebuffHistoryTrendUsesShortSourceNoteAndGenericIncompleteWording() throws {
        // The history-reconstruction path (UsageHistorySnapshotRenderer) is where a Freebuff
        // trend previously inherited the Hermes-specific default wording.
        let now = date(2026, 6, 21)
        let history = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-06-21", totalTokens: 100, costUSD: 1)
            ]),
            partialDays: ["2026-06-21"]
        )
        let snapshot = ProviderSnapshot(providerID: "freebuff", displayName: "Freebuff", lines: [])
        let rendered = UsageHistorySnapshotRenderer.render(
            local: snapshot, history: history,
            descriptor: UsageHistoryDescriptor(
                scope: .accountWide, estimatedCost: true,
                sourceNote: "Freebuff Desktop and saved receipts"
            ),
            now: now, combined: false
        )

        guard case .chart(_, _, let chartNote) = rendered.line(label: "Usage Trend") else {
            return XCTFail("expected a usage trend")
        }
        let note = try XCTUnwrap(chartNote)
        XCTAssertEqual(note, "Freebuff Desktop and saved receipts · Some days are incomplete")
        XCTAssertFalse(note.contains("Hermes"), "a Freebuff trend must not blame a Hermes session")
        XCTAssertFalse(note.contains(". ·"), "the source note must not end with a period before the separator")
    }

    func testHermesHistoryTrendKeepsActiveSessionWording() throws {
        let now = date(2026, 6, 21)
        let history = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-06-21", totalTokens: 100, costUSD: 1)
            ]),
            partialDays: ["2026-06-21"]
        )
        let snapshot = ProviderSnapshot(providerID: "hermes", displayName: "Hermes", lines: [])
        let rendered = UsageHistorySnapshotRenderer.render(
            local: snapshot, history: history,
            descriptor: UsageHistoryDescriptor(
                scope: .machineLocal, estimatedCost: true,
                sourceNote: "From your Hermes state database"
            ),
            now: now, combined: false
        )

        guard case .chart(_, _, let note) = rendered.line(label: "Usage Trend") else {
            return XCTFail("expected a usage trend")
        }
        XCTAssertEqual(
            note,
            "From your Hermes state database · days with an active Hermes session are partial until it ends"
        )
    }

    func testTrendZeroFillsGapsBetweenActiveDays() {
        // Usage on 6/19 and 6/21 but none on 6/20: the gap stays in place as a zero bar rather than
        // collapsing the two active days into neighbors.
        var lines: [MetricLine] = []
        SpendTileMapper.appendUsageTrend(
            DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-06-19", totalTokens: 500, costUSD: nil),
                DailyUsageEntry(date: "2026-06-21", totalTokens: 222_000_000, costUSD: nil)
            ]),
            to: &lines, now: date(2026, 6, 21), note: "n"
        )

        guard case .chart(_, let points, _) = lines.first else { return XCTFail("expected a chart line") }
        // Today is the final bar, which is index 29 in a 30-day window.
        XCTAssertEqual(points[27].label, dayLabel(2026, 6, 19))
        XCTAssertEqual(points[28].label, dayLabel(2026, 6, 20))
        XCTAssertEqual(points[28].value, 0, "the gap day is a zero bar, not removed")
        XCTAssertEqual(points[29].label, dayLabel(2026, 6, 21))
    }

    func testTrendWindowEndsAtTodayEvenWhenUsageIsOlder() {
        // Last activity was 6/19 but today is 6/21: the window still ends today, so the two trailing
        // idle days are zero bars rather than the chart stopping at the last active day.
        var lines: [MetricLine] = []
        SpendTileMapper.appendUsageTrend(
            DailyUsageSeries(daily: [DailyUsageEntry(date: "2026-06-19", totalTokens: 500, costUSD: nil)]),
            to: &lines, now: date(2026, 6, 21), note: "n"
        )

        guard case .chart(_, let points, _) = lines.first else { return XCTFail("expected a chart line") }
        XCTAssertEqual(points.last?.label, dayLabel(2026, 6, 21))
        XCTAssertEqual(points[27].value, 500, "the one active day keeps its tokens")
        XCTAssertEqual(points[28].value, 0)
    }

    func testTrendDropsDaysOlderThanTheWindow() {
        // 2026-05-10 is 30 days before 2026-06-09 and so outside the 30-day window; 2026-05-11 is
        // exactly the first day inside it. Pinned either side of the boundary on purpose.
        let daily = [
            DailyUsageEntry(date: "2026-05-10", totalTokens: 9_000, costUSD: nil),
            DailyUsageEntry(date: "2026-05-11", totalTokens: 1_000, costUSD: nil)
        ]

        var lines: [MetricLine] = []
        SpendTileMapper.appendUsageTrend(DailyUsageSeries(daily: daily), to: &lines, now: date(2026, 6, 9), note: "n")

        guard case .chart(_, let points, _) = lines.first else { return XCTFail("expected a chart line") }
        XCTAssertEqual(points.count, UsageHistoryWindow.totalDays)
        XCTAssertEqual(
            points.first?.label,
            dayLabel(2026, 5, 11),
            "the first day of the 30-day window; 30 days back is outside it"
        )
        XCTAssertEqual(points.last?.label, dayLabel(2026, 6, 9), "window ends today")
        XCTAssertEqual(points.map(\.value).reduce(0, +), 1_000, "out-of-window usage is excluded")
    }

    func testTrendAggregatesDuplicateDaysAndParsesCompactDates() {
        // Two source rows that normalize to the same calendar day (8-digit + hyphenated) collapse into
        // one bar carrying their summed tokens, not two bars splitting it.
        var lines: [MetricLine] = []
        SpendTileMapper.appendUsageTrend(
            DailyUsageSeries(daily: [
                DailyUsageEntry(date: "20260620", totalTokens: 1000, costUSD: 0.25),
                DailyUsageEntry(date: "2026-06-20", totalTokens: 500, costUSD: nil)
            ]),
            to: &lines, now: date(2026, 6, 20), note: "n"
        )

        guard case .chart(_, let points, _) = lines.first else { return XCTFail("expected a chart line") }
        XCTAssertEqual(points.last?.label, dayLabel(2026, 6, 20))
        XCTAssertEqual(points.last?.value, 1500, "the day's tokens are summed, not split across bars")
        XCTAssertEqual(points.last?.costUSD, 0.25)
        XCTAssertEqual(points.last?.costIsLowerBound, true, "the positive-token unpriced duplicate makes the priced subtotal a lower bound")
    }

    func testAppendUsageTrendSkippedWhenWindowHasNoUsage() {
        // No rows at all, and rows that are all zero, both leave "No data" rather than a flat zero chart.
        var empty: [MetricLine] = []
        SpendTileMapper.appendUsageTrend(DailyUsageSeries(daily: []), to: &empty, now: date(2026, 6, 21), note: "n")
        XCTAssertTrue(empty.isEmpty, "no rows means no chart")

        var allZero: [MetricLine] = []
        SpendTileMapper.appendUsageTrend(
            DailyUsageSeries(daily: [DailyUsageEntry(date: "2026-06-20", totalTokens: 0, costUSD: nil)]),
            to: &allZero, now: date(2026, 6, 21), note: "n"
        )
        XCTAssertTrue(allZero.isEmpty, "a fully idle window has no trend to draw")
    }

    func testChartLineCodableRoundTrips() throws {
        let line = MetricLine.chart(
            label: "Usage Trend",
            points: [MetricChartPoint(value: 1_500_000, label: "6/20", valueLabel: "1.5M tokens")],
            note: "src"
        )
        let data = try JSONEncoder().encode(line)
        let decoded = try JSONDecoder().decode(MetricLine.self, from: data)
        XCTAssertEqual(decoded, line)
    }

    func testChartPointDecodesLegacyShapeWithoutCostFields() throws {
        let data = Data(#"{"value":1500000,"label":"Jun 20","valueLabel":"1.5M tokens"}"#.utf8)
        let point = try JSONDecoder().decode(MetricChartPoint.self, from: data)
        XCTAssertEqual(point.value, 1_500_000)
        XCTAssertEqual(point.valueLabel, "1.5M tokens")
        XCTAssertNil(point.costUSD)
        XCTAssertNil(point.costIsLowerBound)
    }

    func testUsageTrendDescriptorIsNotPinnable() {
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let descriptor = WidgetDescriptor.usageTrend(provider: provider)
        let suite = makeDefaults("pinnable")
        let store = LayoutStore(
            registry: WidgetRegistry(providers: [provider], descriptors: [descriptor]),
            defaults: suite,
            storageKey: "layout"
        )
        XCTAssertFalse(store.canPin("claude.trend"), "a chart can't be drawn in the tray, so it can't be pinned")
    }

    func testDataStoreResolvesChartLineToAChartTile() {
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let descriptor = WidgetDescriptor.usageTrend(provider: provider)
        let store = makeDataStore(provider: provider, descriptor: descriptor)
        store.snapshots["claude"] = ProviderSnapshot(
            providerID: "claude", displayName: "Claude",
            lines: [.chart(label: "Usage Trend",
                           points: [MetricChartPoint(value: 5000, label: "6/20", valueLabel: "5K tokens")],
                           note: "src")]
        )

        let data = store.data(for: descriptor)
        XCTAssertTrue(data.isChart)
        XCTAssertTrue(data.hasData)
        XCTAssertEqual(data.chartPoints.count, 1)
        XCTAssertEqual(data.chartNote, "src")
    }

    func testChartTileWithoutABackingLineRendersNoData() {
        // A placed row with no `.chart` line must not treat descriptor template data as live usage — it
        // falls back to the no-data state.
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let descriptor = WidgetDescriptor.usageTrend(provider: provider)
        let store = makeDataStore(provider: provider, descriptor: descriptor)

        let data = store.data(for: descriptor)
        XCTAssertFalse(data.hasData)
    }

    // The hover-reveal coordinator is now the shared `HoverPopoverState`, covered once in
    // ModelUsageHoverTests (open/close-around-both-regions, quick-pass, dismiss).

    // MARK: - Helpers

    /// A fixed `now` at midday in the current calendar, so `startOfDay` math is stable regardless of the
    /// machine's clock and the day-key strings line up with the hyphenated input dates.
    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    /// The expected axis label for a day, in the app's localized month/day style — via the same shared
    /// formatter the producer uses, so the slot-mapping assertions hold in any test-machine locale.
    private func dayLabel(_ year: Int, _ month: Int, _ day: Int) -> String {
        Formatters.monthDayLabel(date(year, month, day))
    }

    private func makeDataStore(provider: Provider, descriptor: WidgetDescriptor) -> WidgetDataStore {
        let runtime = TestProviderRuntime(
            provider: provider, descriptors: [descriptor],
            snapshot: ProviderSnapshot(providerID: provider.id, displayName: provider.displayName, lines: [])
        )
        return WidgetDataStore(
            registry: WidgetRegistry(providers: [provider], descriptors: [descriptor]),
            providers: [runtime],
            defaults: makeDefaults("trend")
        )
    }

    private func makeDefaults(_ name: String) -> UserDefaults {
        let suiteName = "OpenUsageTests.Trend.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}
