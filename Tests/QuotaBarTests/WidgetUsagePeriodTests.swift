import XCTest
@testable import QuotaBar

/// The "No usage in this period" note is scoped to spend-period rows — Today / Yesterday /
/// Last 30 Days — through `WidgetData.isUsagePeriod`. A balance/availability row that happens to read
/// zero (Codex "Rate Limit Resets" with none available, an exhausted "Extra Usage" credit) is depleted,
/// not idle, so it stays off the note even though every selected value is zero.
@MainActor
final class WidgetUsagePeriodTests: XCTestCase {
    private let provider = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))

    func testSpendTilesAreUsagePeriods() {
        // Today, Yesterday, Last 30 Days. The All-At-API-Rates estimate is deliberately NOT a tile —
        // the owner rejected the dashboard estimate row; the comparison lives on the history screen.
        let tiles = WidgetDescriptor.spendTiles(provider: provider)
        XCTAssertEqual(tiles.count, 3)
        XCTAssertTrue(tiles.allSatisfy { $0.sample.isUsagePeriod })
        XCTAssertFalse(tiles.contains { $0.id == "codex.apiEstimate" })
    }



    func testValuesAndCombinedDefaultToNotUsagePeriod() {
        // The exact shape the Codex balance rows use: `.values(...)` for Rate Limit Resets and
        // `.combined(...)` for Extra Usage credits, neither opting into a usage period.
        let resets = WidgetDescriptor.values(id: "codex.rateLimitResets", provider: provider,
                                             title: "Rate Limit Resets", metricLabel: "Rate Limit Resets")
        let credits = WidgetDescriptor.combined(id: "codex.credits", provider: provider,
                                                title: "Extra Usage", metricLabel: "Credits")
        XCTAssertFalse(resets.sample.isUsagePeriod)
        XCTAssertFalse(credits.sample.isUsagePeriod)
    }

    func testCodexBalanceRowsAreNotUsagePeriods() {
        let descriptors = CodexProvider().widgetDescriptors
        XCTAssertEqual(descriptors.first { $0.id == "codex.rateLimitResets" }?.sample.isUsagePeriod, false)
        XCTAssertEqual(descriptors.first { $0.id == "codex.credits" }?.sample.isUsagePeriod, false)
        // The spend tiles on the same provider do carry the flag.
        XCTAssertEqual(descriptors.first { $0.id == "codex.today" }?.sample.isUsagePeriod, true)
    }

    /// A depleted balance (every value zero, not a usage period): `isZeroUsage` is still true, but the
    /// note gate `isZeroUsage && isUsagePeriod` is false, so no "No usage in this period" note shows.
    func testZeroBalanceRowIsGatedOutOfTheNote() {
        var row = WidgetData(title: "Rate Limit Resets", icon: .providerMark("codex"), kind: .count, used: 0,
                             limit: nil, values: [MetricValue(number: 0, kind: .count)])
        row.isUsagePeriod = false
        XCTAssertTrue(row.isZeroUsage)
        XCTAssertFalse(row.isZeroUsage && row.isUsagePeriod)
    }

    /// A zero spend day (every value zero, a usage period): both true, so the note shows.
    func testZeroSpendPeriodKeepsTheNote() {
        var row = WidgetData(title: "Today", icon: .providerMark("codex"), kind: .dollars, used: 0, limit: nil,
                             values: [MetricValue(number: 0, kind: .dollars),
                                      MetricValue(number: 0, kind: .count)])
        row.isUsagePeriod = true
        XCTAssertTrue(row.isZeroUsage)
        XCTAssertTrue(row.isZeroUsage && row.isUsagePeriod)
    }

    func testSpendValueShowsPricingDetailsWithOrWithoutAbbreviatedFigures() {
        var row = WidgetData(title: "7 Days", icon: .providerMark("cursor"), kind: .dollars, used: 0,
                             limit: nil, values: [MetricValue(number: 1, kind: .dollars, isLowerBound: true)])
        row.isUsagePeriod = true
        row.unknownModels = ["GLM 5.2", "Some Other Model"]
        let pricingNote = "Unpriced Models\n- GLM 5.2\n- Some Other Model\nOnly priced usage contributes to the cost."
        XCTAssertEqual(row.unboundedDetail, "≥$1.00")
        XCTAssertEqual(row.unboundedValueTooltip, pricingNote)

        row.values[0].number = 0
        XCTAssertEqual(row.unboundedDetail, "≥$0.00")
        XCTAssertEqual(row.unboundedValueTooltip, pricingNote)

        row.values[0].number = 1
        row.values.append(MetricValue(number: 1500, kind: .count, label: "tokens"))
        row.valueTooltipNote = WidgetData.cursorUsageHistoryNote
        XCTAssertEqual(row.unboundedValueTooltip, "≥$1.00 · 1,500 tokens\n\(WidgetData.cursorUsageHistoryNote)\n\(pricingNote)")
    }

    func testSpendValueOmitsPricingDetailsWhenPricedOrUnavailable() {
        var row = WidgetData(title: "Yesterday", icon: .providerMark("cursor"), kind: .dollars, used: 0, limit: nil,
                             values: [MetricValue(number: 1.0, kind: .dollars)])
        XCTAssertNil(row.unboundedValueTooltip)
        row.unknownModels = ["GLM 5.2"]
        row.valueTooltipNote = WidgetData.cursorUsageHistoryNote
        row.hasData = false
        XCTAssertNil(row.unboundedValueTooltip)
    }

    func testZeroCostTileDoesNotCallFreeUsageIdle() {
        var row = WidgetData(title: "Today", icon: .providerMark("codex"), kind: .dollars, used: 0, limit: nil,
                             values: [MetricValue(number: 0, kind: .dollars),
                                      MetricValue(number: 200, kind: .count, label: "tokens")])
        row.isUsagePeriod = true
        row.selection = .kind(.dollars)
        XCTAssertEqual(row.unboundedDetail, "$0.00")
        XCTAssertFalse(row.isZeroUsage)
        XCTAssertNil(row.unboundedValueTooltip)
    }

    func testZeroSpendPeriodWithSourceNoteKeepsTheNoUsageTooltip() {
        var row = WidgetData(title: "Last 30 Days", icon: .providerMark("cursor"), kind: .dollars, used: 0,
                             limit: nil,
                             values: [MetricValue(number: 0, kind: .dollars),
                                      MetricValue(number: 0, kind: .count, label: "tokens")])
        row.isUsagePeriod = true
        row.valueTooltipNote = WidgetData.cursorUsageHistoryNote

        XCTAssertEqual(row.unboundedDetail, "$0.00 · 0 tokens")
        XCTAssertEqual(row.unboundedValueTooltip, "No usage in this period\n\(WidgetData.cursorUsageHistoryNote)")
    }
}
