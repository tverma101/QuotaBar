import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

@MainActor
final class ProviderCardRowsTests: XCTestCase {
    private let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))

    private func limit(_ title: String, used: Double = 40, showsPace: Bool = false) -> ResolvedMetricRow {
        var data = WidgetData(title: title, icon: provider.icon, kind: .percent, used: used, limit: 100)
        data.alwaysShowPacing = showsPace
        return resolved(.init(id: "claude.\(title)", providerID: provider.id, metricLabel: title, sample: data), data)
    }

    private func resolved(_ descriptor: WidgetDescriptor, _ data: WidgetData) -> ResolvedMetricRow {
        ResolvedMetricRow(widget: PlacedWidget(descriptorID: descriptor.id), descriptor: descriptor, data: data)
    }

    private func spend(_ title: String, dollars: Double? = nil, tokens: Double? = nil) -> WidgetData {
        var data = WidgetData(title: title, icon: provider.icon, kind: .dollars, used: 0, values: [
            dollars.map { MetricValue(number: $0, kind: .dollars) },
            tokens.map { MetricValue(number: $0, kind: .count, label: "tokens") }
        ].compactMap { $0 }, isUsagePeriod: true)
        data.hasData = dollars != nil || tokens != nil
        return data
    }

    private var chart: WidgetData {
        var data = WidgetDescriptor.usageTrend(provider: provider).sample
        data.hasData = true
        data.chartPoints = (0..<30).map {
            MetricChartPoint(value: Double($0 * 900), label: "Day \($0)", costUSD: Double($0))
        }
        return data
    }

    func testLimitsShareLinesByCountAndPaceCopyGetsWiderTiles() {
        func columns(_ count: Int, showsPace: Bool = false) -> [Int] {
            ProviderCardRow.section((0..<count).map { limit("L\($0)", showsPace: showsPace) }).compactMap {
                if case .limit(_, let columns) = $0 { columns } else { nil }
            }
        }
        XCTAssertEqual(columns(1), [1])
        XCTAssertEqual(columns(2), [2, 2])
        XCTAssertEqual(columns(3), [3, 3, 3])
        XCTAssertEqual(columns(4), [2, 2, 2, 2])
        XCTAssertEqual(columns(5), [3, 3, 3, 3, 3])
        XCTAssertEqual(columns(3, showsPace: true), [2, 2, 2])
    }

    func testFullWidthRowsFollowTheLimits() {
        let descriptor = WidgetDescriptor.values(id: "claude.balance", provider: provider,
                                                 title: "Balance", metricLabel: "Balance")
        let rows = ProviderCardRow.section([limit("Session"), resolved(descriptor, spend("Balance", dollars: 3)), limit("Weekly")])
        XCTAssertEqual(rows.map(\.id), ["claude.Session", "claude.Weekly", "claude.balance"])
    }

    func testTokenLineLeadsWithTodayInTheFocusedMetric() throws {
        let tiles = WidgetDescriptor.spendTiles(provider: provider)
        let week = spend("7 Days", dollars: 40, tokens: 9_000)
        let today = spend("Today", dollars: 12.5, tokens: 2_000)
        let entries = [ProviderTokenLine.Entry(period: .week, data: week), .init(period: .today, data: today)]
        XCTAssertEqual(ProviderTokenLine.lead(in: entries, period: .today)?.period, .today)
        XCTAssertEqual(ProviderTokenLine.lead(in: entries, period: .week)?.period, .week)
        XCTAssertEqual(ProviderTokenLine.lead(in: entries, period: .month)?.period, .week,
                       "A period the card can't report falls back to one it can")
        XCTAssertEqual(ProviderTokenLine.reading(today, focus: .tokens)?.phrase, "Today 2K tokens")
        XCTAssertEqual(ProviderTokenLine.reading(today, focus: .cost)?.phrase, "Today $12.50 API cost")
        XCTAssertEqual(ProviderTokenLine.reading(spend("Today", tokens: 500), focus: .cost)?.metric, .tokens,
                       "A provider without prices keeps showing tokens")

        XCTAssertNil(ProviderCardRow.tokenLine([resolved(tiles[0], spend("Today"))]),
                     "An empty period does not produce a token line")
        let trend = resolved(WidgetDescriptor.usageTrend(provider: provider), chart)
        guard case .tokens(let spend, let shownTrend) = try XCTUnwrap(
            ProviderCardRow.tokenLine([trend, resolved(tiles[0], today)])
        ) else { return XCTFail("Expected a token line") }
        XCTAssertEqual(spend.map(\.descriptor.id), [tiles[0].id])
        XCTAssertEqual(shownTrend?.descriptor.id, trend.descriptor.id)
    }

    func testEmptySpendTilesNeverSpillIntoOrdinaryNoDataRowsOrOrphanDivider() {
        let tiles = WidgetDescriptor.spendTiles(provider: provider)
        let trendDesc = WidgetDescriptor.usageTrend(provider: provider)
        let sessionDesc = WidgetDescriptor.percent(id: "claude.session", provider: provider, title: "Session")
        let descriptors = Dictionary(uniqueKeysWithValues: (tiles + [trendDesc, sessionDesc]).map { ($0.id, $0) })

        let always = [PlacedWidget(descriptorID: sessionDesc.id), PlacedWidget(descriptorID: trendDesc.id)]
        let onDemand = tiles.map { PlacedWidget(descriptorID: $0.id) }

        var emptyTrend = trendDesc.sample
        emptyTrend.hasData = false

        // Card with Session limit + empty spend tiles on demand: no "More" divider, no "Today/7d/30d: No data" rows.
        let withLimit = ProviderCardRow.assemble(
            always: always,
            onDemand: onDemand,
            isExpanded: true,
            descriptor: { descriptors[$0.descriptorID] },
            resolve: { widget in
                guard let desc = descriptors[widget.descriptorID] else { return nil }
                if desc.id == sessionDesc.id {
                    return ResolvedMetricRow(widget: widget, descriptor: desc, data: self.limit("Session").data)
                }
                if desc.sample.isChart {
                    return ResolvedMetricRow(widget: widget, descriptor: desc, data: emptyTrend)
                }
                return ResolvedMetricRow(widget: widget, descriptor: desc, data: self.spend(desc.title))
            }
        )
        XCTAssertNil(withLimit.tokenLine)
        XCTAssertEqual(withLimit.cardRows.map(\.id), ["claude.session"])

        // Card with no always-visible rows and an available On Demand metric: promotes directly with NO top divider.
        let extraDesc = WidgetDescriptor.percent(id: "claude.extra", provider: provider, title: "Extra")
        let promotedDescriptors = descriptors.merging([extraDesc.id: extraDesc]) { _, new in new }
        let promoted = ProviderCardRow.assemble(
            always: [PlacedWidget(descriptorID: trendDesc.id)],
            onDemand: [PlacedWidget(descriptorID: extraDesc.id)] + onDemand,
            isExpanded: true,
            descriptor: { promotedDescriptors[$0.descriptorID] },
            resolve: { widget in
                guard let desc = promotedDescriptors[widget.descriptorID] else { return nil }
                if desc.id == extraDesc.id {
                    return ResolvedMetricRow(widget: widget, descriptor: desc, data: self.limit("Extra").data)
                }
                if desc.sample.isChart {
                    return ResolvedMetricRow(widget: widget, descriptor: desc, data: emptyTrend)
                }
                return ResolvedMetricRow(widget: widget, descriptor: desc, data: self.spend(desc.title))
            }
        )
        XCTAssertEqual(promoted.cardRows.map(\.id), ["claude.extra"],
                       "must promote directly instead of rendering an orphan Less/More divider at the top")

        // Standalone Usage Trend with data renders when spend tiles are off.
        let standaloneTrend = ProviderCardRow.assemble(
            always: [PlacedWidget(descriptorID: trendDesc.id)],
            onDemand: [],
            isExpanded: false,
            descriptor: { descriptors[$0.descriptorID] },
            resolve: { widget in
                guard let desc = descriptors[widget.descriptorID] else { return nil }
                return ResolvedMetricRow(widget: widget, descriptor: desc, data: self.chart)
            }
        )
        XCTAssertNil(standaloneTrend.tokenLine)
        XCTAssertEqual(standaloneTrend.cardRows.map(\.id), [trendDesc.id])
    }

    func testLimitTilePaceLineShowsCriticalAndWarningEvenWhenAlwaysShowPacingIsOff() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        var spent = limit("Session", used: 100, showsPace: false).data
        spent.resetsAt = now.addingTimeInterval(3_600)
        spent.periodDurationMs = 5 * 3_600_000
        let spentPace = LimitTile.paceLine(for: spent, now: now)
        XCTAssertEqual(spentPace, .init(text: "Limit reached", severity: .critical, showsFlame: true))

        // 60% used with 75% of the window still remaining -> running out before reset!
        var runningOut = limit("Weekly", used: 60, showsPace: false).data
        runningOut.resetsAt = now.addingTimeInterval(5.25 * 86_400)
        runningOut.periodDurationMs = 7 * 86_400_000
        let runningOutPace = LimitTile.paceLine(for: runningOut, now: now)
        XCTAssertEqual(runningOutPace?.severity, .critical)
        XCTAssertEqual(runningOutPace?.showsFlame, true)
        XCTAssertTrue(runningOutPace?.text.hasPrefix("Limit in") == true, "\(String(describing: runningOutPace))")

        // 48% used halfway through -> projected ~96% used (~4% spare) -> close to limit!
        var close = limit("Weekly", used: 48, showsPace: false).data
        close.resetsAt = now.addingTimeInterval(3.5 * 86_400)
        close.periodDurationMs = 7 * 86_400_000
        let closePace = LimitTile.paceLine(for: close, now: now)
        XCTAssertEqual(closePace?.severity, .warning)
        XCTAssertEqual(closePace?.showsFlame, false)
        XCTAssertEqual(closePace?.text, "~4% spare")

        // Healthy: hidden when alwaysShowPacing is false, shown when true.
        var healthy = limit("Weekly", used: 20, showsPace: false).data
        healthy.resetsAt = now.addingTimeInterval(3.5 * 86_400)
        healthy.periodDurationMs = 7 * 86_400_000
        XCTAssertNil(LimitTile.paceLine(for: healthy, now: now))
        healthy.alwaysShowPacing = true
        let healthyPace = LimitTile.paceLine(for: healthy, now: now)
        XCTAssertNil(healthyPace?.severity)
        XCTAssertEqual(healthyPace?.showsFlame, false)
        XCTAssertEqual(healthyPace?.text, "~60% left at reset")

        // Three tiles where one is running out (with alwaysShowPacing = false) still get 2-column width.
        let desc = WidgetDescriptor.percent(id: "claude.running", provider: provider, title: "Running")
        let cols = ProviderCardRow.section([
            resolved(desc, runningOut),
            limit("L2", showsPace: false),
            limit("L3", showsPace: false)
        ], now: now).compactMap { if case .limit(_, let c) = $0 { c } else { nil } }
        XCTAssertEqual(cols, [2, 2, 2])
    }

    func testHoverCarriesTheTimingATileLeavesOut() {
        let now = Date()
        var data = limit("Session", used: 100).data
        data.displayMode = .remaining
        data.resetsAt = now.addingTimeInterval(3_600)
        let details = LimitTile.details(for: data, now: now)
        XCTAssertEqual(details.first, "0% left")
        XCTAssertEqual(details.filter { $0 == "Limit reached" }.count, 1)
        XCTAssertTrue(details.last?.hasPrefix("Resets in") == true, "\(details)")
        data.hasData = false
        XCTAssertEqual(LimitTile.details(for: data, now: now), ["No data"])
    }

    /// A long amount beside 30 bars once pushed one card wider than the others.
    func testTokenLineNeverWidensItsCard() throws {
        let suite = "quotabar.token-line.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("claude", forKey: CostFocusedCards.key)
        var amount = spend("30 Days", dollars: 808.68, tokens: 9)
        amount.values[0].isLowerBound = true
        let spend = CardPeriod.allCases.map { ProviderTokenLine.Entry(period: $0, data: amount) }
        let line = ProviderTokenLine(providerName: "Claude", spend: spend, trend: chart)
            .environment(\.dashboardCardID, "claude")
            .environment(\.hoverTooltipsDisabled, true)
            .defaultAppStorage(defaults)
        // The narrowest the card's content gets in the 320-point panel.
        let host = NSHostingController(rootView: line)
        let narrowest = host.sizeThatFits(in: NSSize(width: 1, height: 200)).width
        XCTAssertGreaterThan(narrowest, 100, "The amount and chart should both have measured")
        XCTAssertLessThanOrEqual(narrowest, 256)
    }

    func testSwitchingOneCardToCostLeavesTheOthersOnTokens() {
        var cards = CostFocusedCards()
        cards["claude@work"] = .cost
        cards["capy"] = .cost
        cards["capy"] = .tokens
        let restored = CostFocusedCards(rawValue: cards.rawValue)
        XCTAssertEqual(restored["claude@work"], .cost)
        XCTAssertEqual(restored["claude"], .tokens)
        XCTAssertEqual(restored["capy"], .tokens)
    }

    func testLayoutSetsNeighborsSideBySideAndEverythingElseOnItsOwnLine() {
        func height(_ columns: [Int], ideal: CGFloat = 10) -> CGFloat {
            let view = ProviderCardLayout(inset: 10, lineSpacing: 9, runPadding: 6) {
                ForEach(Array(columns.enumerated()), id: \.offset) { _, columns in
                    Color.red.frame(idealWidth: ideal).frame(height: 20).layoutValue(key: ProviderCardLayout.Columns.self, value: columns)
                }
            }.frame(width: 300)
            return NSHostingView(rootView: view).fittingSize.height
        }
        XCTAssertEqual(height([0, 0]), 40)
        XCTAssertEqual(height([2, 2]), 32)
        XCTAssertEqual(height([3, 3, 3, 3]), 61)
        XCTAssertEqual(height([2, 2, 0, 1]), 84, "A full-width row ends one run and starts the next")
        XCTAssertEqual(height([]), 0)
        XCTAssertEqual(height([3, 3, 3], ideal: 100), 61, "Limits too wide for thirds share halves")
        XCTAssertEqual(height([2, 2, 2], ideal: 200), 90, "A name that needs the line gets it")
    }

    /// Clicking a tile only changed a format the tile never displayed, so nothing happened.
    func testFlippedLimitTileShowsItsResetTimeAndFlipsBack() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var data = limit("Weekly", used: 20, showsPace: true).data
        data.alwaysShowPacing = true
        data.resetsAt = now.addingTimeInterval(3.5 * 86_400)
        data.periodDurationMs = 7 * 86_400_000
        XCTAssertEqual(LimitTile.footer(for: data, showsReset: false, now: now)?.text, "~60% left at reset")
        XCTAssertEqual(LimitTile.footer(for: data, showsReset: true, now: now)?.text, "Resets in 3d 12h")

        // A spent limit still gives way to the reset, and a limit without one keeps its own line.
        var spent = limit("Weekly", used: 100, showsPace: true).data
        spent.resetsAt = data.resetsAt
        spent.periodDurationMs = data.periodDurationMs
        XCTAssertEqual(LimitTile.footer(for: spent, showsReset: false, now: now)?.text, "Limit reached")
        XCTAssertEqual(LimitTile.footer(for: spent, showsReset: true, now: now)?.text, "Resets in 3d 12h")
        data.resetsAt = nil
        data.periodDurationMs = 5 * 3_600_000
        XCTAssertNil(LimitTile.footer(for: data, showsReset: false, now: now))
        XCTAssertEqual(LimitTile.footer(for: data, showsReset: true, now: now)?.text, "Resets in 5h")
        data.periodDurationMs = nil
        XCTAssertEqual(LimitTile.footer(for: data, showsReset: true, now: now),
                       LimitTile.paceLine(for: data, now: now))
    }

    /// "Cursor Models" was cut short beside "Total Usage".
    func testEverydayLimitNamesFitTwoAcross() {
        let half: CGFloat = (256 - 14) / 2
        for title in ["Total Usage", "Cursor Models", "Other Models", "Spark Weekly"] {
            for showsPace in [false, true] {
                let row = limit(title, used: 0, showsPace: showsPace)
                XCTAssertLessThanOrEqual(NSHostingView(rootView: LimitTile(data: row.data).fixedSize()).fittingSize.width, half, title)
            }
        }
    }
}
