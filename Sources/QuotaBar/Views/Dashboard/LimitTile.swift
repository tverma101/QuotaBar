import SwiftUI

/// One limit as a small tile: its name, how much is left (or used), and a thin bar in the pace color with
/// the even-pace tick. Hovering reads everything at once.
///
/// Clicking the percentage flips Used/Left everywhere; clicking the rest flips every tile on the card
/// between its pace line and its reset time.
struct LimitTile: View {
    let data: WidgetData
    var showsReset = false
    var onToggleReset: (() -> Void)?
    var onToggleMeterStyle: (() -> Void)?

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    struct PaceLine: Equatable {
        let text: String
        let severity: WidgetData.MeterSeverity?
        let showsFlame: Bool
    }

    /// Whether a metric reads as a tile. Rows that carry live sessions or several lines of detail keep
    /// their full width.
    nonisolated static func fits(_ data: WidgetData) -> Bool {
        data.isBounded && data.activeSessions.isEmpty && data.visibleBoundedDetail()?.contains("\n") != true
    }

    /// Compact pace line shown below the bar: critical and warning verdicts always show so a
    /// running-out, spent, or close-to-limit meter never hides its warning; healthy pace shows only
    /// when Always Show Pacing is on.
    nonisolated static func paceLine(
        for data: WidgetData,
        state: WidgetData.MeterState? = nil,
        now: Date = Date()
    ) -> PaceLine? {
        let resolved = state ?? data.meterState(now: now)
        switch resolved {
        case .spent:
            return PaceLine(text: "Limit reached", severity: .critical, showsFlame: true)
        case .runningOut(let eta, _):
            return PaceLine(text: eta ?? resolved.tooltip ?? "Will reach limit", severity: .critical, showsFlame: true)
        case .closeToLimit(let spare, _):
            return PaceLine(text: spare, severity: .warning, showsFlame: false)
        case .healthy:
            guard data.alwaysShowPacing, let pace = resolved.tooltip else { return nil }
            return PaceLine(text: pace, severity: nil, showsFlame: false)
        case .level, .noData:
            return nil
        }
    }

    /// The line under the bar: the pace verdict, or the reset time while the card is flipped to resets.
    /// A limit without a reset keeps its pace line either way.
    nonisolated static func footer(
        for data: WidgetData,
        showsReset: Bool,
        state: WidgetData.MeterState? = nil,
        now: Date = Date()
    ) -> PaceLine? {
        // An unstarted window has no reset date yet, only its length: "Resets in 5h".
        let hasReset = data.hasData && data.subtitleOverride == nil
            && (data.resetsAt != nil || data.periodDurationMs != nil || data.isFreshSessionWindow(now: now))
        if showsReset, hasReset,
           let reset = data.boundedTrailingText(now: now) {
            return PaceLine(text: reset, severity: nil, showsFlame: false)
        }
        return paceLine(for: data, state: state, now: now)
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
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                name
                Spacer(minLength: 0)
                value(state)
            }
            bar(state)
            if let pace = Self.footer(for: data, showsReset: showsReset, state: state) {
                HStack(spacing: 3) {
                    if pace.showsFlame {
                        Image(systemName: "flame.fill")
                            .font(.system(size: density.supportingPointSize - 2))
                            .accessibilityHidden(true)
                    }
                    Text(pace.text)
                        .font(.system(size: density.supportingPointSize - 1.5,
                                      weight: pace.severity != nil ? .medium : .regular))
                        .lineLimit(1)
                }
                .foregroundStyle(pace.severity.map(Theme.meterFill) ?? AnyShapeStyle(.secondary))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle().inset(by: -3))
        .onTapGesture { onToggleReset?() }
        .hoverTooltip { Self.details(for: data).joined(separator: "\n") }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(data.title): \(Self.details(for: data).joined(separator: ". "))")
        .accessibilityActions {
            if data.hasMeterStyleToggle, let onToggleMeterStyle {
                Button("Switch Between Used and Left", action: onToggleMeterStyle)
            }
            if let onToggleReset {
                Button(showsReset ? "Show Pacing" : "Show Reset Times", action: onToggleReset)
            }
        }
    }

    private var name: some View {
        Text(data.title)
            .font(.system(size: density.supportingPointSize - 1, weight: .medium))
            .foregroundStyle(.secondary)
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
