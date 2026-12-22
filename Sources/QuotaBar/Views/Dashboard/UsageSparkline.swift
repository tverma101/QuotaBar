import SwiftUI

/// The Usage Trend row: a compact, right-aligned day-by-day token sparkline that reads at a glance and
/// keeps the card's row rhythm. Hovering reveals a larger, readable chart (`UsageTrendDetail`) with the
/// peak, the date range, the source note, and per-bar highlight. The bars render already-priced per-day
/// numbers (`MetricChartPoint`); this view never computes usage, only draws it.
struct UsageSparkline: View {
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    let data: WidgetData
    /// The row's per-day points (the producer already validated and capped them); held directly so the
    /// bars, the popover, and the accessibility label all read one list.
    private let points: [MetricChartPoint]

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    /// Tokens (`#`) or API-rate dollars (`$`); one app-wide choice so every trend row compares alike.
    @AppStorage(UsageTrendUnit.key) private var unit = UsageTrendUnit.tokens
    @Environment(\.reduceAnimations) private var reduceAnimations
    @State private var hover = HoverPopoverState()

    /// Widest the bar strip grows to, and a floor so it can't collapse to a sliver next to a long title.
    private static let maxChartWidth: CGFloat = 150
    private static let minChartWidth: CGFloat = 64
    /// Thirty bars plus their gaps must fit at the minimum strip width.
    private static let minBarWidth: CGFloat = 1

    init(data: WidgetData) {
        self.data = data
        self.points = data.chartPoints
    }

    /// Whether any day carries a price — without one the `$` side would be an empty chart, so the
    /// switch is hidden and the row keeps showing tokens.
    private var canShowCost: Bool { points.contains { ($0.costUSD ?? 0) > 0 } }
    private var showsCost: Bool { unit == .cost && canShowCost }
    /// The points the bars, popover, and accessibility label draw for the current unit.
    private var shown: [MetricChartPoint] { showsCost ? points.map(\.asCostPoint) : points }
    private var shownNote: String? {
        guard showsCost else { return data.chartNote }
        let rates = "Daily Cost Can Include Estimates. Not a Bill."
        guard let note = data.chartNote, !note.isEmpty else { return rates }
        return "\(rates) \(note)"
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(data.title)
                .font(.system(size: density.supportingPointSize + 0.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .layoutPriority(1)
            if canShowCost {
                UsageTrendUnitSwitch(unit: $unit)
            }
            Spacer(minLength: 0)
            // Anchor the popover to the bar strip (not the whole row), so its arrow points straight up
            // at the chart rather than at the row's center, off to the left of the bars.
            Button {
                hover.presentForTap()
            } label: {
                bars
                    .accessibilityHidden(true)
                    .frame(minHeight: density.disclosureTargetHeight)
                    .contentShape(Rectangle())
            }
                .buttonStyle(.plain)
                // Match the spend/reset value affordance: light the sparkline as soon as the pointer
                // arrives, then hold the highlight while its detail popover is open so the chart still
                // reads as the popover's source. `hover.dismiss()` clears both flags on panel close.
                .background {
                    panelStyle.shape(cornerRadius: 6)
                        .fill(.quaternary)
                        .padding(.horizontal, -7)
                        .padding(.vertical, -4)
                        .opacity(showChartHighlight ? 1 : 0)
                }
                .animation(.easeOut(duration: 0.12), value: showChartHighlight)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityHint("Shows the daily trend in detail")
                // Only the bar strip is hoverable — hovering the title must not reveal the detail.
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active = phase { hover.inlineHover(true) } else { hover.inlineHover(false) }
                }
                // Dismissing from outside (click-away) removes the detail view without an `.ended`
                // hover event, so a plain assignment would strand `overDetail == true` and block
                // future hides — reset the whole hover state instead.
                .motionAwareHoverPopover(
                    isPresented: Binding(get: { hover.isPresented }, set: { if !$0 { hover.dismiss() } }),
                    reduceAnimations: reduceAnimations
                ) {
                    UsageTrendDetail(title: data.title, points: shown, note: shownNote) { inside in
                        hover.detailHover(inside)
                    }
                }
        }
        .accessibilityElement(children: .contain)
        .onDisappear { hover.dismiss() }
    }

    /// Immediate pointer affordance plus a persistent source highlight while the popover is visible.
    private var showChartHighlight: Bool {
        hover.overInline || hover.isPresented
    }

    private var bars: some View {
        let points = shown
        let maxValue = max(showsCost ? 0.01 : 1, points.map(\.value).max() ?? 1)
        // The bars use the shared analysis accent, distinct from quota severity, so the trend reads as
        // part of the activity visual language in both appearances.
        return HStack(alignment: .bottom, spacing: 1) {
            // Keyed by the day label (unique — the producer collapses duplicate days) so a refresh that
            // adds or drops a day re-lays-out cleanly instead of remapping bars by position.
            ForEach(points, id: \.label) { point in
                Rectangle()
                    .fill(Theme.activityMark)
                    .frame(minWidth: Self.minBarWidth, maxWidth: .infinity)
                    .frame(height: barHeight(point.value, max: maxValue))
            }
        }
        .frame(minWidth: Self.minChartWidth, maxWidth: Self.maxChartWidth)
        .frame(height: density.trendChartHeight, alignment: .bottom)
    }

    /// A bar's height: proportional to the window's peak, with a visible floor so a small non-zero day
    /// never collapses to nothing, and a thin stub for a true zero so gaps still read as days.
    private func barHeight(_ value: Double, max maxValue: Double) -> CGFloat {
        let height = density.trendChartHeight
        guard value > 0 else { return 2 }
        let ratio = min(1, value / maxValue)
        return max(height * 0.18, height * ratio)
    }

    private var accessibilityLabel: String {
        let points = shown
        guard let peak = points.max(by: { $0.value < $1.value }),
              let first = points.first, let last = points.last else { return data.title }
        return "\(data.title): \(points.count) days, \(first.label) to \(last.label), peak \(peak.readout)."
    }
}

/// What the Usage Trend bars measure.
enum UsageTrendUnit: String {
    case tokens
    case cost

    static let key = "usageTrendUnit"
}

/// A two-glyph mono switch (`#` tokens / `$` cost) sized to sit beside the row title.
private struct UsageTrendUnitSwitch: View {
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    @Binding var unit: UsageTrendUnit

    var body: some View {
        HStack(spacing: 0) {
            segment("#", .tokens, label: "Tokens")
            segment("$", .cost, label: "Daily Cost")
        }
        .padding(1.5)
        .background(panelStyle.shape(cornerRadius: 999).fill(panelStyle.isSquare ? Theme.traySurface : Theme.insetFill))
        .overlay(panelStyle.shape(cornerRadius: 999).strokeBorder(panelStyle.isSquare ? panelStyle.controlLine : Theme.hairline,
                                                                  lineWidth: panelStyle.isSquare ? 1 : 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Usage Trend Unit")
    }

    private func segment(_ glyph: String, _ value: UsageTrendUnit, label: String) -> some View {
        let selected = unit == value
        return Button {
            unit = value
        } label: {
            Text(glyph)
                .font(Theme.monoFont(size: 9))
                .fontWeight(selected ? .semibold : .regular)
                .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: 20, height: 18)
                .background {
                    if selected {
                        panelStyle.shape(cornerRadius: 999).fill(Color.primary.opacity(panelStyle.isSquare ? 0.14 : 0.09))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: selected)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
