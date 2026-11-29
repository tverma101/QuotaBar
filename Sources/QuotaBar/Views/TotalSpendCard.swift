import AppKit
import SwiftUI

/// The dashboard's cross-provider Total Spend section: a native segmented period picker
/// (Today / Yesterday / Last 30 Days) over a donut ring whose segments are each provider's share of
/// the selected metric, with the total in the center and a ranked legend beside it. The title is a
/// pull-down menu for Cost / Cost/MTok / Tokens. Data comes from `TotalSpendAggregator` over
/// the same snapshots the provider cards render. Shown whenever any enabled provider tracks spend
/// (`LayoutStore.hasSpendCapableProvider`) and the toggle at the top of Settings is on; a period
/// (or metric) with nothing to show uses a quiet empty state instead of hiding the card.
struct TotalSpendCard: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var pickerNamespace

    /// The selected period survives popover closes and relaunches, like the meter-style toggles.
    @AppStorage(TotalSpendSetting.periodKey) private var periodRawValue = TotalSpendPeriod.today.rawValue
    /// The selected metric (Cost / Cost/MTok / Tokens) survives the same way.
    @AppStorage(TotalSpendSetting.metricKey) private var metricRawValue = TotalSpendMetric.cost.rawValue
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    /// Plain-box memo like `ReorderFrameStore`: caches the aggregate on exactly the inputs it reads,
    /// so a `snapshots` republish that changed no spend data skips re-windowing every daily history.
    @State private var aggregationCache = TotalSpendAggregationCache()

    @State private var aggregationCache = TotalSpendAggregationCache()

    private var period: TotalSpendPeriod {
        TotalSpendPeriod(rawValue: periodRawValue) ?? .today
    }

    private var metric: TotalSpendMetric {
        TotalSpendMetric(rawValue: metricRawValue) ?? .cost
    }

    /// The spend-tile providers the card may aggregate — capability-based (see
    /// `LayoutStore.spendCapableProviders`), so a provider stays counted even when its own rows are
    /// hidden in Customize, and providers with merely similar-looking dollar rows never leak in.
    /// Turned-off providers are included too: they still recorded the usage being totalled, and are
    /// folded in from their retained history (see `dormantHistories`).
    private var providers: [Provider] {
        layout.spendCapableProviders + layout.dormantSpendCapableProviders
    }

    /// Dated history for the turned-off contributors, so their periods follow the calendar instead of
    /// the frozen spend tiles they were left with.
    private var dormantHistories: [String: ProviderUsageHistory] {
        dataStore.dormantUsageHistories(for: layout.dormantSpendCapableProviders.map(\.id))
    }

    private var total: TotalSpend {
<<<<<<< HEAD
        aggregationCache.total(
=======
        // The store precomputes one total per period at snapshot publish; the cache is the
        // fallback before the first publish.
        dataStore.totalSpendByPeriod[period] ?? aggregationCache.total(
>>>>>>> t3/complete-rust-port
            for: period,
            providers: providers,
            snapshots: dataStore.snapshots,
            dormantHistories: dormantHistories,
            selection: dataStore.spendPeriods.selection(for: period)
        )
    }

    private var projection: TotalSpendProjection {
        total.projection(for: metric)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: density.headerToCardSpacing) {
            header
            card
        }
    }

    // MARK: - Header

    /// Section header matching the provider headers' scale: title menu leading, the share control
    /// trailing where a provider header shows its mark.
    private var header: some View {
        HStack(spacing: 5) {
            metricMenu
            Image(systemName: "info.circle")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .hoverTooltip { infoTooltip }
            Spacer(minLength: 8)
            shareButton
        }
        .padding(.leading, 4)
        .padding(.trailing, 4)
        .padding(.vertical, 2)
    }

    /// Title that is itself the metric switch — a plain pull-down with zero extra chrome.
    private var metricMenu: some View {
        Menu {
            ForEach(TotalSpendMetric.allCases) { option in
                Button {
                    metricRawValue = option.rawValue
                } label: {
                    if option == metric {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(metric.title)
                    .font(.system(size: density.headerPointSize, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel("Total Spend Metric")
        .accessibilityValue(metric.title)
    }

    /// Names the providers actually feeding the ring — the enabled spend-capable set — instead of a
    /// hardcoded list, so disabling a provider (or a new spend provider shipping) can't make the
    /// tooltip lie about what the total reflects.
    private var infoTooltip: String {
        // Account-scoped cards (“Codex — alice@example.com”) stay nameable only as their family
        // while account names are blurred, matching everywhere else the names render.
        var seen = Set<String>()
        let names = providers.map { candidate -> String in
            guard AccountNamePrivacySetting.isBlurEnabled(),
                  let split = AccountNameText.splitAccountSuffix(candidate.displayName) else {
                return candidate.displayName
            }
            return split.family
        }.filter { seen.insert($0).inserted }
        let coverageNote: String
        switch metric {
        case .cost:
            coverageNote = "Dollar totals show known subtotals when cost data is incomplete; active-session usage can still grow."
        case .costPerMtok:
            coverageNote = "Providers with incomplete cost or saturated token totals are excluded from the rate."
        case .tokens:
            coverageNote = "Saturated token totals are lower bounds; active-session usage can still grow."
        }
        return "Only includes \(names.formatted(.list(type: .and))). \(coverageNote)"
    }

    private var shareButton: some View {
        CopyFeedbackButton(accessibilityLabel: "Copy \(metric.title) Screenshot") {
            ShareCardRenderer.shareTotalSpend(
                total: total,
                metric: metric,
                appearance: colorScheme,
                layout: layout
            )
        }
    }

    // MARK: - Card

    private var card: some View {
        VStack(spacing: 12) {
            periodPicker
            if projection.isEmpty {
                emptyState
            } else {
                TotalSpendRingContent(projection: projection)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .cardSurface()
        .animation(Motion.spring, value: periodRawValue)
        .animation(Motion.spring, value: metricRawValue)
        .contextMenu {
            Button("Share Screenshot") {
                ShareCardRenderer.shareTotalSpend(
                    total: total,
                    metric: metric,
                    appearance: colorScheme,
                    layout: layout
                )
            }
        }
    }

    /// A capsule segmented switcher in the app's own design language (the footer's glass capsule
    /// controls), replacing the stock `.segmented` picker whose legacy rounded-rect chrome clashes
    /// with the Tahoe look. The selected segment is a Liquid Glass capsule (frosted material on
    /// macOS 15) that slides between segments via `matchedGeometryEffect`.
    private var periodPicker: some View {
        HStack(spacing: 2) {
            ForEach(TotalSpendPeriod.allCases) { candidate in
                periodSegment(candidate)
            }
        }
        .padding(3)
        .background(.quinary, in: Capsule())
        .frame(maxWidth: .infinity)
    }

    private func periodSegment(_ candidate: TotalSpendPeriod) -> some View {
        let isSelected = candidate == period
        return Button {
            periodRawValue = candidate.rawValue
        } label: {
            Text(dataStore.spendPeriods.selection(for: candidate).shortTitle)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background {
            if isSelected {
                Capsule()
                    .fill(.background)
                    .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                    .matchedGeometryEffect(id: "totalSpendPeriod", in: pickerNamespace)
            }
        }
        .animation(Motion.spring, value: periodRawValue)
    }

    /// A metric/period combination with nothing to show mirrors the spend tiles' "No data" rule —
    /// never a fabricated zero ring.
    private var emptyState: some View {
        let message: String
        if projection.hasIncompleteCost {
            switch metric {
            case .cost: message = "No priced usage for this period"
            case .costPerMtok: message = "No complete cost-per-token data for this period"
            case .tokens: message = metric.emptyMessage
            }
        } else {
            message = metric.emptyMessage
        }
        return Text(message)
            .font(.system(size: density.supportingPointSize))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
    }
}

/// One TotalSpendCard's memoized `TotalSpendAggregator.total`. `dataStore.snapshots` republishes on
/// every refresh pass — including quota-only passes that carry the same spend tiles forward — but the
/// aggregate is a pure function of a narrow input set: the period, the ordered providers, each
/// provider's spend line for that period (enabled) or retained daily history (dormant), and the local
/// day the histories re-window against. A republish that changed none of those hits the cache.
final class TotalSpendAggregationCache {
    private var key: Key?
    private var value: TotalSpend?

    func total(
        for period: TotalSpendPeriod,
        providers: [Provider],
        snapshots: [String: ProviderSnapshot],
        dormantHistories: [String: ProviderUsageHistory],
        now: Date = Date(),
<<<<<<< HEAD
        calendar: Calendar = .current,
        selection: SpendPeriodSettings.Selection? = nil
    ) -> TotalSpend {
        // `now` doubles as the key's day component and the aggregator's window anchor, so the two
        // can't disagree across a midnight boundary.
        let usesHistory = selection.map { $0.legacyLineLabel == nil } ?? false
        let label = selection?.legacyLineLabel ?? period.lineLabel
        let key = Key(
            period: period,
            selection: selection,
=======
        calendar: Calendar = .current
    ) -> TotalSpend {
        // `now` doubles as the key's day component and the aggregator's window anchor, so the two
        // can't disagree across a midnight boundary.
        let key = Key(
            period: period,
>>>>>>> t3/complete-rust-port
            day: DailyUsageAccumulator.dayKey(from: now, calendar: calendar),
            calendarID: calendar.identifier,
            timeZoneID: calendar.timeZone.identifier,
            inputs: providers.map { provider in
                Input(
                    provider: provider,
<<<<<<< HEAD
                    line: !usesHistory && dormantHistories[provider.id] == nil
                        ? snapshots[provider.id]?.line(label: label)
                        : nil,
                    history: dormantHistories[provider.id]
                        ?? (usesHistory ? snapshots[provider.id]?.usageHistory : nil)
=======
                    line: dormantHistories[provider.id] == nil
                        ? snapshots[provider.id]?.line(label: period.lineLabel)
                        : nil,
                    history: dormantHistories[provider.id]
>>>>>>> t3/complete-rust-port
                )
            }
        )
        if key == self.key, let value { return value }
        let value = TotalSpendAggregator.total(
            for: period,
            providers: providers,
            snapshots: snapshots,
            dormantHistories: dormantHistories,
            now: now,
<<<<<<< HEAD
            calendar: calendar,
            selection: selection
=======
            calendar: calendar
>>>>>>> t3/complete-rust-port
        )
        self.key = key
        self.value = value
        return value
    }

    private struct Key: Equatable {
        let period: TotalSpendPeriod
<<<<<<< HEAD
        let selection: SpendPeriodSettings.Selection?
=======
>>>>>>> t3/complete-rust-port
        /// The local day the period windows against — the same inputs on a different day are
        /// different inputs (dormant histories and the 30-day window move with the calendar).
        let day: String
        /// Same inputs under a different calendar/timezone produce different buckets, so the key
        /// must carry the zone identity — matching `UsageHistoryWindow.DayKeysCacheKey`.
        let calendarID: Calendar.Identifier
        let timeZoneID: String
        let inputs: [Input]
    }

    /// The one thing the aggregator reads from each provider: its period spend line when enabled,
    /// or its retained daily history when dormant — never the whole snapshot.
    private struct Input: Equatable {
        let provider: Provider
        let line: MetricLine?
        let history: ProviderUsageHistory?
    }
}

/// The ring + legend body, shared by the live card and the share-card export so the PNG can't drift
/// from what's on screen. Slices come ranked by the selected metric from `TotalSpend.projection`,
/// so the ring reads clockwise from 12 o'clock in the same order the legend reads top-down.
///
/// A period or metric switch **morphs** the arcs: each provider's slice slides and resizes to its
/// new share. Swift Charts' `SectorMark` can't do this — it matches sectors by array position when
/// animating, so any re-sort smears one provider's arc into another's color mid-morph (there is no
/// identity hook for sectors). The ring therefore draws its own sectors: one `RingSectorShape` per
/// provider, identity-keyed by provider ID, with the start/end angles as `animatableData`. SwiftUI
/// animates each provider's own arc, and the color can't swap because each arc view owns its
/// provider's color. The shape reproduces the SectorMark look — golden-ratio hole, hairline gaps,
/// rounded sector corners — so nothing changes visually at rest.
struct TotalSpendRingContent: View {
    let projection: TotalSpendProjection

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    private static let ringDiameter: CGFloat = 104

    var body: some View {
        HStack(spacing: 18) {
            ring
            legend
        }
    }

    // MARK: - Ring

    /// Every slice is guaranteed at least this share of the circle, so a tiny provider next to a
    /// dominant one still shows a visible sliver instead of vanishing. Presentation-only — the
    /// legend and center keep the true amounts.
    private static let minimumSliceShare = 0.025

    private var ring: some View {
        ZStack {
            // Identity is the provider ID: a provider that exists in both states keeps its view,
            // so a switch animates that arc's angles. A provider entering or leaving fades in/out
            // (the default transition) while the survivors re-flow around it.
            ForEach(arcs) { arc in
                RingSectorShape(startFraction: arc.start, endFraction: arc.end)
                    .fill(paletteMap[arc.providerID] ?? TotalSpendPalette.color(for: arc.providerID))
            }
            centerLabel
        }
        .frame(width: Self.ringDiameter, height: Self.ringDiameter)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        let center = formatValue(projection.centerValue, style: .full)
        let displayedCenter = projection.centerValueIsLowerBound ? "≥\(center)" : center
        var notes: [String] = []
        switch projection.metric {
        case .cost:
            if projection.hasIncompleteCost { notes.append("some cost data is incomplete; known subtotals are shown") }
            if projection.hasActiveSessionData { notes.append("active-session usage can still grow") }
        case .costPerMtok:
            if projection.hasIncompleteCost { notes.append("providers with incomplete cost or saturated token counts are excluded") }
        case .tokens:
            if projection.hasActiveSessionData { notes.append("active-session usage can still grow") }
            if projection.hasSaturatedTokenData { notes.append("saturated token totals are lower bounds") }
        }
        let partial = notes.isEmpty ? "" : ", " + notes.joined(separator: "; ")
        switch projection.metric {
        case .cost:
            return "Total cost \(displayedCenter) across \(projection.slices.count) providers\(partial)"
        case .tokens:
            return "Total tokens \(displayedCenter) across \(projection.slices.count) providers"
        case .costPerMtok:
            return "Blended cost per megatoken \(displayedCenter) across \(projection.slices.count) providers\(partial)"
        }
    }

    private struct RingArc: Identifiable, Equatable {
        let providerID: String
        var start: Double
        var end: Double

        var id: String { providerID }
    }

    /// The ranked slices as cumulative ring fractions, with the minimum-sliver floor applied and the
    /// result renormalized so the ring always closes exactly.
    private var arcs: [RingArc] {
        // Normalize before summing so very large, still-finite values cannot make the denominator
        // infinite and collapse every arc to zero.
        let largestDisplay = projection.slices.map(\.displayAmount).max() ?? 0
        guard largestDisplay.isFinite, largestDisplay > 0 else { return [] }
        let normalized = projection.slices.map { $0.displayAmount / largestDisplay }
        let totalDisplay = normalized.reduce(0, +)
        guard totalDisplay.isFinite, totalDisplay > 0 else { return [] }
        let floored = normalized.map { max($0 / totalDisplay, Self.minimumSliceShare) }
        let sum = floored.reduce(0, +)
        guard sum.isFinite, sum > 0 else { return [] }

        var cursor = 0.0
        return zip(projection.slices, floored).map { slice, share in
            let width = share / sum
            defer { cursor += width }
            return RingArc(providerID: slice.provider.id, start: cursor, end: cursor + width)
        }
    }

    /// Quiet two-line center — short primary on top, unit underneath — so Cost/MTok (and big token
    /// totals) never force a long one-liner into the hole. Legend and tooltip still carry the
    /// exact one-line forms.
    private var centerLabel: some View {
        let center = MetricFormatter.totalSpendRingCenter(projection.centerValue, metric: projection.metric)
        let primary = projection.centerValueIsLowerBound ? "≥\(center.primary)" : center.primary
        return VStack(spacing: 1) {
            Text(primary)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(center.unit)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .hoverTooltip { centerTooltip }
    }

    private var centerTooltip: String {
        let center = formatValue(projection.centerValue, style: .full)
        let exact = projection.centerValueIsLowerBound ? "≥\(center)" : center
        var notes: [String] = []
        if projection.hasPartialData {
            switch projection.metric {
            case .cost:
                if projection.hasIncompleteCost {
                    notes.append("Partial: known dollar subtotals are shown when other cost data is incomplete")
                }
                if projection.hasActiveSessionData { notes.append("Active-session usage can still grow") }
            case .costPerMtok:
                if projection.hasIncompleteCost {
                    notes.append("Providers with incomplete cost or saturated token counts are excluded")
                }
            case .tokens:
                if projection.hasActiveSessionData { notes.append("Active-session usage can still grow") }
                if projection.hasSaturatedTokenData { notes.append("Saturated token totals are lower bounds") }
            }
        }
        return notes.isEmpty ? exact : "\(exact) · \(notes.joined(separator: " · "))"
    }

    // MARK: - Legend

    private var paletteMap: [String: Color] {
        TotalSpendPalette.palette(for: projection.slices.map(\.provider.id))
    }

    /// Rows in the ring's ranked order (largest first), so scanning the ring clockwise from
    /// 12 o'clock matches reading the legend top-down.
    private var legend: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(projection.slices) { slice in
                legendRow(slice)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func legendRow(_ slice: TotalSpendProjectedSlice) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(paletteMap[slice.provider.id] ?? TotalSpendPalette.color(for: slice.provider.id))
                .frame(width: 8, height: 8)
            AccountNameText(
                text: slice.provider.displayName,
                font: .system(size: density.supportingPointSize),
                foregroundStyle: AnyShapeStyle(.primary)
            )
            Spacer(minLength: 8)
            // Tokens always abbreviate in the legend (12.4M), matching spend rows elsewhere —
            // `.full` would spill every digit. Cost modes keep cents via `.row` / `.full`.
            let value = formatValue(slice.displayAmount, style: legendValueStyle)
            Text(slice.displayAmountIsLowerBound ? "≥\(value)" : value)
                .font(.system(size: density.supportingPointSize, weight: .medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    /// Legend amounts: tokens always abbreviated; dollar modes keep exact cents like before.
    private var legendValueStyle: MetricFormatter.Style {
        switch projection.metric {
        case .tokens: .row
        case .cost, .costPerMtok: .full
        }
    }

    private func formatValue(_ value: Double, style: MetricFormatter.Style) -> String {
        switch projection.metric {
        case .cost:
            return MetricFormatter.number(value, kind: .dollars, style: style)
        case .tokens:
            return MetricFormatter.number(value, kind: .count, style: style)
        case .costPerMtok:
            return MetricFormatter.costPerMtok(value, style: style)
        }
    }
}
