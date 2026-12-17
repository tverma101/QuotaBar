import SwiftUI

/// The Total Spend body, shared by the live card and the share-card export so the PNG can't drift
/// from what's on screen: the combined figure set large and light, an optional accessory under it (the
/// live card's period control), a segmented share bar, and a ranked one-column legend with each
/// provider's share. Slices come ranked by the selected metric from `TotalSpend.projection`, so the bar
/// reads left to right in the same order the legend reads top to bottom.
///
/// A period or metric switch animates each provider's segment to its new width. Segments are keyed by
/// provider ID, so a segment never changes color mid-animation.
struct TotalSpendHeroContent<Accessory: View>: View {
    let projection: TotalSpendProjection
    private let allowsAccountDisclosure: Bool
    /// Caller-supplied colors keyed by provider ID, so a surrounding chart can share this bar's and
    /// legend's exact colors. Nil keeps the standard per-provider palette.
    private let paletteOverride: [String: Color]?
    private let accessory: Accessory

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @State private var expandedFamilies: Set<String> = []

    private static var barHeight: CGFloat { 6 }

    init(projection: TotalSpendProjection, allowsAccountDisclosure: Bool = true,
         paletteOverride: [String: Color]? = nil, @ViewBuilder accessory: () -> Accessory) {
        self.projection = projection
        self.allowsAccountDisclosure = allowsAccountDisclosure
        self.paletteOverride = paletteOverride
        self.accessory = accessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: density == .compact ? 8 : 12) {
            figure
            accessory
            shareBar
            legend
        }
    }

    // MARK: - Figure

    /// The combined value, split so cents (or the unit) sit smaller beside the main number.
    private var figureParts: (main: String, minor: String?) {
        let lowerBound = projection.centerValueIsLowerBound ? "≥" : ""
        switch projection.metric {
        case .cost:
            let full = formatValue(projection.centerValue, style: .full)
            if let dot = full.lastIndex(of: "."), full.distance(from: dot, to: full.endIndex) == 3 {
                return (lowerBound + String(full[..<dot]), String(full[dot...]))
            }
            return (lowerBound + full, nil)
        case .tokens:
            return (lowerBound + formatValue(projection.centerValue, style: .row), "tokens")
        case .costPerMtok:
            let center = MetricFormatter.totalSpendRingCenter(projection.centerValue, metric: .costPerMtok)
            return (lowerBound + center.primary, "/ MTok")
        }
    }

    private var figure: some View {
        let parts = figureParts
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(parts.main)
                .font(.system(size: density == .compact ? 32 : 40, weight: .light))
                .tracking(-1.2)
                .monospacedDigit()
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
            if let minor = parts.minor {
                Text(minor)
                    .font(.system(size: density == .compact ? 13 : 15, weight: .regular))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 3)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .hoverTooltip(centerTooltip)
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
            return "Total tokens \(displayedCenter) across \(projection.slices.count) providers\(partial)"
        case .costPerMtok:
            return "Blended cost per megatoken \(displayedCenter) across \(projection.slices.count) providers\(partial)"
        }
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

    // MARK: - Share bar

    private var shareBar: some View {
        let segments = TotalSpendShareBar.segments(for: projection)
        return GeometryReader { proxy in
            let sizing = TotalSpendShareBar.sizing(width: proxy.size.width, segments: segments.count)
            HStack(spacing: sizing.gap) {
                ForEach(segments) { segment in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(color(for: segment.providerID))
                        .frame(width: sizing.barWidth * CGFloat(segment.share))
                }
            }
        }
        .frame(height: Self.barHeight)
        .accessibilityHidden(true)
    }

    // MARK: - Legend

    private var paletteMap: [String: Color] {
        if let paletteOverride { return paletteOverride }
        let ids = projection.slices.map(\.id)
            + projection.accountsByFamily.values.flatMap { $0.map(\.id) }.sorted()
        var seen = Set<String>()
        return TotalSpendPalette.palette(for: ids.filter { seen.insert($0).inserted })
    }

    private func color(for providerID: String) -> Color {
        paletteMap[providerID] ?? TotalSpendPalette.color(for: providerID)
    }

    /// One column in the bar's ranked order (largest first): full provider names, the amount, and —
    /// for additive metrics — the provider's share of the total.
    private var legend: some View {
        let shares = TotalSpendShareBar.shareLabels(for: projection)
        return VStack(alignment: .leading, spacing: density == .compact ? 6 : 8) {
            ForEach(projection.slices) { slice in
                legendEntries(for: slice, shares: shares)
            }
        }
    }

    @ViewBuilder
    private func legendEntries(for slice: TotalSpendProjectedSlice, shares: [String: String]) -> some View {
        if allowsAccountDisclosure, let accounts = projection.accountsByFamily[slice.id] {
            let expanded = expandedFamilies.contains(slice.id)
            VStack(alignment: .leading, spacing: density == .compact ? 6 : 8) {
                Button {
                    if expanded { expandedFamilies.remove(slice.id) } else { expandedFamilies.insert(slice.id) }
                } label: {
                    legendRow(slice, share: shares[slice.id], disclosureExpanded: expanded)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Accounts expanded" : "Accounts collapsed")
                if expanded {
                    ForEach(accounts) { account in
                        legendRow(account, share: nil)
                            .padding(.leading, 16)
                    }
                }
            }
        } else {
            legendRow(slice, share: shares[slice.id])
        }
    }

    private func legendRow(
        _ slice: TotalSpendProjectedSlice,
        share: String?,
        disclosureExpanded: Bool? = nil
    ) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(color(for: slice.provider.id))
                .frame(width: 8, height: 8)
            AccountNameText(
                text: slice.provider.displayName,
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
            // The legend abbreviates (`$7.12K`, `12.4M`); the figure above and its tooltip carry the
            // exact total.
            let value = formatValue(slice.displayAmount, style: .row)
            Text(slice.displayAmountIsLowerBound ? "≥\(value)" : value)
                .font(.system(size: density.supportingPointSize + 0.5))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
            if let share {
                Text(share)
                    .font(.system(size: density.supportingPointSize - 0.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 30, alignment: .trailing)
                    .fixedSize()
            }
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

extension TotalSpendHeroContent where Accessory == EmptyView {
    init(projection: TotalSpendProjection) {
        self.init(projection: projection, allowsAccountDisclosure: false) { EmptyView() }
    }
}

/// Share math for the Total Spend bar and legend, kept off the generic view so it stays testable.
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

    /// Reserve space for gaps first, without letting gaps crowd the marks out of a narrow bar.
    static func sizing(width: CGFloat, segments: Int) -> (gap: CGFloat, barWidth: CGFloat) {
        guard width.isFinite, width > 0, segments > 0 else { return (0, 0) }
        let gapCount = CGFloat(segments - 1)
        guard gapCount > 0 else { return (0, width) }
        let gap = min(2, width / (2 * gapCount))
        return (gap, width - gap * gapCount)
    }

    /// The legend's true share per provider ("61%", "<1%"). Cost per MTok is a rate, not an additive
    /// amount, so it has no shares.
    static func shareLabels(for projection: TotalSpendProjection) -> [String: String] {
        guard projection.metric != .costPerMtok,
              let shares = normalizedShares(for: projection) else { return [:] }
        var labels: [String: String] = [:]
        for (slice, share) in zip(projection.slices, shares) {
            let percent = share * 100
            labels[slice.provider.id] = percent > 0 && percent < 1 ? "<1%" : "\(Int(percent.rounded()))%"
        }
        return labels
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
