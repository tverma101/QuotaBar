import SwiftUI

/// The Total Spend body, shared by the live card and the share-card export so the PNG can't drift
/// from what's on screen: the combined figure set large and light, an optional accessory under it (the
/// live card's period control), a segmented share bar, and a ranked one-column legend. Slices come
/// ranked by the focused metric, so the bar reads left to right in the same order the legend reads top
/// to bottom.
///
/// Both metrics show at once: the other total sits small under the focused one, and each legend row
/// carries both amounts. Usage History's top card is the same view over its own range.
///
/// A period or metric switch animates each provider's segment to its new width. Segments are keyed by
/// provider ID, so a segment never changes color mid-animation.
struct TotalSpendHeroContent<Accessory: View>: View {
    private let pair: TotalSpendPair
    private let onSwap: (() -> Void)?
    private let allowsAccountDisclosure: Bool
    /// Caller-supplied colors keyed by provider ID, so a surrounding chart can share this bar's and
    /// legend's exact colors. Nil keeps the standard per-provider palette.
    private let paletteOverride: [String: Color]?
    private let accessory: Accessory

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @State private var expandedFamilies: Set<String> = []

    private static var barHeight: CGFloat { 6 }
    private static var gap: CGFloat { 2 }

    /// `onSwap` makes the figures a button that trades their places.
    init(pair: TotalSpendPair, allowsAccountDisclosure: Bool = true, paletteOverride: [String: Color]? = nil,
         onSwap: (() -> Void)? = nil, @ViewBuilder accessory: () -> Accessory) {
        self.pair = pair
        self.onSwap = onSwap
        self.allowsAccountDisclosure = allowsAccountDisclosure
        self.paletteOverride = paletteOverride
        self.accessory = accessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            figures
            accessory
            shareBar
            legend
        }
    }

    // MARK: - Figures

    @ViewBuilder
    private var figures: some View {
        if let onSwap {
            FocusSwapButton(
                label: "\(accessibilityLabel(pair.focused)). \(accessibilityLabel(pair.companion))",
                hint: "Swaps focus to \(pair.companion.metric.title)",
                action: onSwap
            ) {
                figureStack
            }
        } else {
            figureStack
        }
    }

    /// Keyed by metric, so a swap moves and resizes each figure instead of rewriting its digits.
    private var figureStack: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach([pair.focused, pair.companion], id: \.metric) { item in
                figure(item, isFocused: item.metric == pair.focused.metric)
            }
        }
    }

    /// The combined value and its unit, compact because both metrics share the card; the tooltip carries
    /// the exact amount.
    private func figureParts(_ item: TotalSpendProjection) -> (main: String, minor: String) {
        let unit = item.metric == .cost ? "API cost" : "tokens"
        guard !item.isEmpty else { return ("\u{2014}", unit) }
        let lowerBound = item.centerValueIsLowerBound ? "≥" : ""
        return (lowerBound + formatValue(item.centerValue, metric: item.metric, style: .row), unit)
    }

    private func figure(_ item: TotalSpendProjection, isFocused: Bool) -> some View {
        let parts = figureParts(item)
        return FocusFigure(main: parts.main, minor: parts.minor, isFocused: isFocused, density: density)
        .hoverTooltip(centerTooltip(item))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(item))
    }

    private func accessibilityLabel(_ item: TotalSpendProjection) -> String {
        guard !item.isEmpty else { return item.metric.emptyMessage }
        let center = formatValue(item.centerValue, metric: item.metric, style: .full)
        let displayedCenter = item.centerValueIsLowerBound ? "≥\(center)" : center
        let notes = coverageNotes(item)
        let partial = notes.isEmpty ? "" : ", " + notes.joined(separator: "; ")
        let name = item.metric == .cost ? "Total cost" : "Total tokens"
        return "\(name) \(displayedCenter) across \(item.slices.count) providers\(partial)"
    }

    private func centerTooltip(_ item: TotalSpendProjection) -> String {
        guard !item.isEmpty else { return item.metric.emptyMessage }
        let center = formatValue(item.centerValue, metric: item.metric, style: .full)
        let exact = item.centerValueIsLowerBound ? "≥\(center)" : center
        return ([exact] + coverageNotes(item)).joined(separator: " · ")
    }

    private func coverageNotes(_ item: TotalSpendProjection) -> [String] {
        guard item.hasPartialData else { return [] }
        var notes: [String] = []
        if item.metric == .cost, item.hasIncompleteCost {
            notes.append("Partial: known dollar subtotals are shown when other cost data is incomplete")
        }
        if item.hasActiveSessionData { notes.append("Active-session usage can still grow") }
        if item.metric == .tokens, item.hasSaturatedTokenData {
            notes.append("Saturated token totals are lower bounds")
        }
        return notes
    }

    // MARK: - Share bar

    @ViewBuilder
    private var shareBar: some View {
        let segments = TotalSpendShareBar.segments(for: pair.focused)
        GeometryReader { proxy in
            let usable = max(0, proxy.size.width - Self.gap * CGFloat(max(segments.count - 1, 0)))
            HStack(spacing: Self.gap) {
                ForEach(segments) { segment in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(color(for: segment.providerID))
                        .frame(width: max(2, usable * segment.share))
                }
            }
        }
        .frame(height: Self.barHeight)
        .accessibilityHidden(true)
    }

    // MARK: - Legend

    private var paletteMap: [String: Color] {
        if let paletteOverride { return paletteOverride }
        // Sorted, not ranked: swapping focus reorders the rows and must not reassign colors.
        let ids = pair.rows.map(\.id) + [pair.focused, pair.companion].flatMap {
            $0.accountsByFamily.values.flatMap { $0.map(\.id) }
        }
        return TotalSpendPalette.palette(for: Set(ids).sorted())
    }

    private func color(for providerID: String) -> Color {
        paletteMap[providerID] ?? TotalSpendPalette.color(for: providerID)
    }

    /// One column in the bar's ranked order (largest first): full provider names, the focused amount,
    /// and beside it the other metric's amount.
    private var legend: some View {
        VStack(alignment: .leading, spacing: density == .compact ? 6 : 8) {
            ForEach(pair.rows) { row in
                legendEntries(for: row)
            }
        }
    }

    @ViewBuilder
    private func legendEntries(for row: TotalSpendPair.Row) -> some View {
        if allowsAccountDisclosure, let accounts = pair.accounts(in: row.id) {
            let expanded = expandedFamilies.contains(row.id)
            VStack(alignment: .leading, spacing: density == .compact ? 6 : 8) {
                Button {
                    if expanded { expandedFamilies.remove(row.id) } else { expandedFamilies.insert(row.id) }
                } label: {
                    legendRow(row, disclosureExpanded: expanded)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Accounts expanded" : "Accounts collapsed")
                if expanded {
                    ForEach(accounts) { account in
                        legendRow(account)
                            .padding(.leading, 16)
                    }
                }
            }
        } else {
            legendRow(row)
        }
    }

    private func legendRow(
        _ row: TotalSpendPair.Row,
        disclosureExpanded: Bool? = nil
    ) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(color(for: row.id))
                .frame(width: 8, height: 8)
            AccountNameText(
                text: row.provider.displayName,
                font: .system(size: density.supportingPointSize + 0.5),
                foregroundStyle: AnyShapeStyle(.secondary)
            )
            if let disclosureExpanded {
                Image(systemName: disclosureExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 8)
            // The legend abbreviates (`$7.1K`, `12.4M`); the figure above and its tooltip carry the
            // exact total.
            Text(rowValue(row.focused, metric: pair.focused.metric))
                .font(.system(size: density.supportingPointSize + 0.5))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
            Text(rowValue(row.companion, metric: pair.companion.metric))
                .font(.system(size: density.supportingPointSize - 0.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .frame(width: 58, alignment: .trailing)
        }
    }

    private func rowValue(_ slice: TotalSpendProjectedSlice?, metric: TotalSpendMetric) -> String {
        guard let slice else { return "\u{2014}" }
        let value = formatValue(slice.displayAmount, metric: metric, style: .row)
        return slice.displayAmountIsLowerBound ? "≥\(value)" : value
    }

    private func formatValue(_ value: Double, metric: TotalSpendMetric, style: MetricFormatter.Style) -> String {
        MetricFormatter.number(value, kind: metric == .cost ? .dollars : .count, style: style)
    }
}

extension TotalSpendHeroContent where Accessory == EmptyView {
    init(pair: TotalSpendPair) {
        self.init(pair: pair, allowsAccountDisclosure: false) { EmptyView() }
    }
}

/// Share math for the Total Spend bar, kept off the generic view so it stays testable.
enum TotalSpendShareBar {
    struct Segment: Identifiable, Equatable {
        let providerID: String
        let share: Double
        var id: String { providerID }
    }

    /// Every segment keeps at least this share of the bar, so a tiny provider next to a dominant one
    /// still shows a visible sliver. Presentation-only — the figure and legend keep the true amounts.
    static let minimumSegmentShare = 0.02

    /// The ranked slices as bar shares, with the minimum-sliver floor applied and renormalized so the
    /// segments always fill the bar exactly.
    static func segments(for projection: TotalSpendProjection) -> [Segment] {
        // Normalize before summing so very large, still-finite values cannot make the denominator
        // infinite and collapse every segment to zero.
        guard let normalized = normalizedShares(for: projection) else { return [] }
        let floored = normalized.map { max($0, minimumSegmentShare) }
        let sum = floored.reduce(0, +)
        guard sum.isFinite, sum > 0 else { return [] }
        return zip(projection.slices, floored).map { slice, share in
            Segment(providerID: slice.provider.id, share: share / sum)
        }
    }

    private static func normalizedShares(for projection: TotalSpendProjection) -> [Double]? {
        let largest = projection.slices.map(\.displayAmount).max() ?? 0
        guard largest.isFinite, largest > 0 else { return nil }
        let normalized = projection.slices.map { $0.displayAmount / largest }
        let total = normalized.reduce(0, +)
        guard total.isFinite, total > 0 else { return nil }
        return normalized.map { $0 / total }
    }
}
