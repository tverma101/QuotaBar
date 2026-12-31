import SwiftUI

/// The dashboard spend card's body: the total beside the period's daily activity, a share bar, and a strip
/// of providers that opens into the full breakdown.
struct TotalSpendDashboardContent: View {
    let pair: TotalSpendPair
    /// Every provider's usage over the period added up (`TotalSpendTrend`); empty without saved history.
    let trend: SpendTrend
    let onSwap: () -> Void

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(TotalSpendSetting.breakdownKey) private var isExpanded = false

    var body: some View {
        let palette = TotalSpendPalette.palette(for: pair)
        VStack(alignment: .leading, spacing: density == .compact ? 8 : 10) {
            HStack(alignment: .bottom, spacing: 8) {
                // The total keeps its full size; the chart fills what's left.
                figures.layoutPriority(1)
                if trend.points.contains(where: { $0.value > 0 || ($0.costUSD ?? 0) > 0 }) {
                    SpendTrendChart(trend: trend, metric: pair.focused.metric, density: density)
                }
            }
            TotalSpendShareBarView(projection: pair.focused, palette: palette, height: 4)
            providers(palette)
            if isExpanded {
                TotalSpendLegend(pair: pair, palette: palette)
            }
        }
    }

    private var figures: some View {
        FocusSwapButton(
            label: "\(pair.focused.accessibilitySummary). \(pair.companion.accessibilitySummary)",
            hint: "Swaps focus to \(pair.companion.metric.title)",
            showsGlyph: false,
            action: onSwap
        ) {
            // Keyed by metric, so a swap moves and resizes each figure instead of rewriting its digits.
            VStack(alignment: .leading, spacing: 0) {
                ForEach([pair.focused, pair.companion], id: \.metric) { item in
                    let isFocused = item.metric == pair.focused.metric
                    HStack(spacing: 6) {
                        FocusFigure(main: item.compactTotal, minor: isFocused ? nil : item.metric.unit,
                                    isFocused: isFocused, density: density)
                            .hoverTooltip(item.exactTotalNote)
                        if !isFocused { FocusSwapGlyph() }
                    }
                }
            }
        }
    }

    private func providers(_ palette: [String: Color]) -> some View {
        Button {
            withAnimation(Motion.spring) { isExpanded.toggle() }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if isExpanded {
                    Text("By Provider").microLabel()
                } else {
                    WrappingLine(spacing: 11, lineSpacing: 5) {
                        ForEach(pair.rows) { row in
                            HStack(spacing: 4) {
                                ProviderIcon(source: row.provider.icon, inset: 0.04,
                                             tint: palette[row.id] ?? TotalSpendPalette.color(for: row.id))
                                    .frame(width: 12, height: 12)
                                Text(TotalSpendProjectedSlice.compactAmount(row.focused, metric: pair.focused.metric))
                                    .font(.system(size: density.supportingPointSize))
                                    .monospacedDigit()
                                    .foregroundStyle(.primary)
                                    .fixedSize()
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isExpanded ? "Hide Provider Breakdown" : "Show Provider Breakdown")
    }
}

/// Lays small items left to right and wraps them, like words.
struct WrappingLine: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, origin) in zip(subviews, arrange(width: bounds.width, subviews: subviews).origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            widest = max(widest, x + size.width)
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return (origins, CGSize(width: widest, height: y + lineHeight))
    }
}
