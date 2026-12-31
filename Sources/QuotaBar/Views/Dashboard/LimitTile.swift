import SwiftUI

/// One limit as a small tile: its name, how much is left (or used), and a thin bar in the pace color with
/// the even-pace tick. Everything timed, such as the reset and a projected run-out, waits for hover.
///
/// Clicking the percentage flips Used/Left everywhere; clicking the rest flips the reset-time format.
struct LimitTile: View {
    let data: WidgetData
    /// Name, bar and percentage on one line, for a provider with a single limit.
    var isInline = false
    var onToggleResetDisplay: (() -> Void)?
    var onToggleMeterStyle: (() -> Void)?

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    /// A tile in the narrowest grid is under this; anything wider is the single full-width limit.
    static let widestStacked: CGFloat = 190

    /// Whether a metric reads as a tile. Rows that carry live sessions or several lines of detail keep
    /// their full width.
    static func fits(_ data: WidgetData) -> Bool {
        data.isBounded && data.activeSessions.isEmpty && data.visibleBoundedDetail()?.contains("\n") != true
    }

    var body: some View {
        if data.resetsAt != nil {
            // The pace color and tick move with the clock, not only with a refresh.
            VisibilityGatedPeriodicTimeline(every: 30) { _ in content }
        } else {
            content
        }
    }

    private var content: some View {
        let state = data.meterState()
        return VStack(alignment: .leading, spacing: 5) {
            if isInline {
                HStack(spacing: 10) {
                    name
                    bar(state)
                    value(state)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    name
                    Spacer(minLength: 0)
                    value(state)
                }
                bar(state)
            }
            if data.alwaysShowPacing, case .healthy = state, let pace = state.tooltip {
                Text(pace)
                    .font(.system(size: density.supportingPointSize - 1.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle().inset(by: -3))
        .onTapGesture { if data.hasResetLabel() { onToggleResetDisplay?() } }
        .hoverTooltip { Self.details(for: data).joined(separator: "\n") }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(data.title): \(Self.details(for: data).joined(separator: ". "))")
        .accessibilityActions {
            if data.hasMeterStyleToggle, let onToggleMeterStyle {
                Button("Switch Between Used and Left", action: onToggleMeterStyle)
            }
            if data.hasResetLabel(), let onToggleResetDisplay {
                Button("Switch Reset Time Format", action: onToggleResetDisplay)
            }
        }
    }

    private var name: some View {
        Text(data.title)
            .microLabel(size: 9)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    @ViewBuilder
    private func value(_ state: WidgetData.MeterState) -> some View {
        let reading = Text(data.hasData ? data.valueTextOverride ?? data.valueText : "\u{2014}")
            .font(.system(size: data.kind == .percent ? density.supportingPointSize + 1 : density.supportingPointSize,
                          weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(state.severity == .critical ? Theme.meterFill(.critical) : AnyShapeStyle(.primary))
            .figureTransition()
            .lineLimit(1)
            .fixedSize()
        if data.hasMeterStyleToggle, let onToggleMeterStyle {
            Button(action: onToggleMeterStyle) { reading.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .focusEffectDisabled()
        } else {
            reading
        }
    }

    private func bar(_ state: WidgetData.MeterState) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.meterTrack)
                if data.hasData {
                    Capsule()
                        .fill(state.severity.map(Theme.meterFill) ?? AnyShapeStyle(Color.secondary))
                        .frame(width: proxy.size.width * min(max(data.fraction, 0), 1))
                }
                if let tick = data.paceTick(for: state) {
                    Rectangle()
                        .fill(.primary)
                        .frame(width: 1.5, height: density.meterHeight + 3)
                        .offset(x: proxy.size.width * tick - 0.75)
                }
            }
            .frame(height: proxy.size.height)
        }
        .frame(minWidth: 40, maxWidth: .infinity)
        .frame(height: density.meterHeight - 1)
        .animation(Motion.spring, value: data.fraction)
    }

    /// What hovering reads: the reading in words, any warning, where it lands at reset, and the reset time.
    static func details(for data: WidgetData, now: Date = Date()) -> [String] {
        guard data.hasData else { return ["No data"] }
        let state = data.meterState(now: now)
        let warning: String? = switch state {
        case .spent: "Limit reached"
        case .runningOut(let eta, _): eta ?? "Will reach limit"
        case .closeToLimit(let spare, _): spare
        case .healthy, .level, .noData: nil
        }
        let projection = state.tooltip == warning ? nil : state.tooltip
        return [data.headline, warning, projection, data.visibleBoundedDetail(at: now), data.boundedTrailingText(now: now)]
            .compactMap { $0 }
    }
}
