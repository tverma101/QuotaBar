import SwiftUI

/// One source's speed, one model at a time: the shown model's typical speed and average reply time with
/// one in focus (tap to swap), a line per model (tap to show it), and the shown model's period as a curve.
struct GenerationSpeedProviderCard: View {
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    let section: GenerationSpeedReport.Section
    let analytics: GenerationSpeedAnalytics
    let selection: SpendPeriodSettings.Selection
    let isHighlighted: Bool
    let density: DensitySetting

    /// Shared by every card, so a swap keeps them comparable.
    @AppStorage(GenerationSpeedFocus.key) private var focusRaw = GenerationSpeedFocus.speed.rawValue
    @State private var showsAllModels = false
    /// The model picked in this card; the most used one until then.
    @State private var pickedModelID: String?
    private static let collapsedModelCount = 3

    private var shown: GenerationSpeedAnalytics.Model? { analytics.model(picked: pickedModelID) }
    private var focus: GenerationSpeedFocus { GenerationSpeedFocus(rawValue: focusRaw) ?? .speed }

    var body: some View {
        DashboardMetricCard {
            header
        } rows: {
            VStack(alignment: .leading, spacing: 10) {
                shownModel
                figures
                if analytics.models.count > 1 { modelList }
                if let shown, let typical = value(focus), shown.curve.extremes(focus) != nil {
                    GenerationSpeedCurveView(curve: shown.curve, focus: focus, typical: typical)
                }
            }
            .padding(.horizontal, WidgetRowView.horizontalInset)
            .padding(.bottom, 12)
            if let streaming = analytics.streaming { streamingStrip(streaming) }
        }
        .overlay {
            panelStyle.shape(cornerRadius: Theme.cardCornerRadius)
                .strokeBorder(Theme.activityInk.opacity(isHighlighted ? 0.8 : 0), lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .animation(Motion.spring, value: isHighlighted)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                GenerationSpeedSourceIcon(section: section)
                    .frame(width: density.headerIconSize, height: density.headerIconSize)
                Text(section.title)
                    .font(Theme.sectionTitleFont(size: density.headerPointSize))
                    .lineLimit(1)
                    // The source name wins over the count, which drops its word before the name truncates.
                    .layoutPriority(1)
                Spacer(minLength: 8)
                ViewThatFits(in: .horizontal) {
                    Text(GenerationSpeedFormat.responses(analytics.totals.samples))
                    Text(analytics.totals.samples.formatted())
                }
                .font(.system(size: density.supportingPointSize - 0.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityLabel(GenerationSpeedFormat.responses(analytics.totals.samples))
                Image(systemName: "info.circle")
                    .font(.system(size: density.supportingPointSize - 0.5))
                    .foregroundStyle(.tertiary)
                    .hoverTooltip { timingNote }
                    .accessibilityLabel("Timing")
                    .accessibilityValue(timingNote)
            }
            if section.reading?.issue == .unavailable {
                Text("Some history couldn’t be read.")
                    .font(.system(size: density.supportingPointSize - 0.5))
                    .foregroundStyle(Theme.notice)
                    .padding(.leading, WidgetRowView.horizontalInset - 14)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    /// How this source's responses are timed, and what the estimates are drawn from.
    private var timingNote: String {
        let line = "Each point on the line covers the replies that finished around then."
        guard let streaming = analytics.streaming else { return "\(section.timing) \(line)" }
        let span = analytics.streamingSpansWeek ? " over 7 days" : ""
        return "\(section.timing) \(line) Streaming is estimated from \(streaming.calls) calls\(span) by separating "
            + "start-up and prompt reading from writing time."
    }

    // MARK: - Figures

    private var figures: some View {
        let label = [focus, focus.other].map { "\($0.title) \(GenerationSpeedFormat.reading(value($0), $0, unit: true))" }
        return FocusSwapButton(
            label: label.joined(separator: ", "),
            hint: "Swaps focus to \(focus.other.title)",
            action: { withAnimation(Motion.spring) { focusRaw = focus.other.rawValue } }
        ) {
            // Keyed by measurement, so a swap moves and resizes each figure instead of rewriting it.
            VStack(alignment: .leading, spacing: 2) {
                ForEach([focus, focus.other], id: \.self) { item in
                    FocusFigure(main: GenerationSpeedFormat.reading(value(item), item),
                                minor: item == .speed ? "tok/s" : "avg response",
                                isFocused: item == focus, density: density)
                }
            }
        }
    }

    private func value(_ focus: GenerationSpeedFocus) -> Double? {
        shown?.value(focus)
    }

    // MARK: - Models

    /// Names the model the figures and the line belong to.
    private var shownModel: some View {
        let model = shown
        let isOnlyModel = analytics.models.count <= 1
        let change = isOnlyModel && (model?.id ?? "").isEmpty ? analytics.change : model?.change
        return HStack(spacing: 8) {
            Text((model?.name ?? "Unattributed") + (model?.isRequested == true ? " · requested" : ""))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if let change, let comparison = selection.previousLabel {
                GenerationSpeedChangeBadge(change: change, comparedTo: comparison, density: density)
            }
        }
        .font(.system(size: density.supportingPointSize))
        .foregroundStyle(.secondary)
    }

    private var modelList: some View {
        let models = analytics.models
        let highest = models.compactMap { $0.value(focus) }.max() ?? 0
        let visible = showsAllModels ? models : Array(models.prefix(Self.collapsedModelCount))
        return VStack(spacing: density == .compact ? 8 : 10) {
            ForEach(visible) { model in
                Button {
                    withAnimation(Motion.spring) { pickedModelID = model.id }
                } label: {
                    GenerationSpeedModelRow(model: model, focus: focus, highest: highest, isShown: model.id == shown?.id,
                                            comparison: selection.previousLabel, density: density)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.id == shown?.id ? .isSelected : [])
                .accessibilityHint("Shows this model’s speed")
            }
            if models.count > Self.collapsedModelCount {
                Button {
                    withAnimation(Motion.spring) { showsAllModels.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(showsAllModels ? "Fewer Models" : "All \(models.count) Models")
                            .microLabel(size: 9)
                        Image(systemName: showsAllModels ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Streaming

    /// Writing speed with start-up separated out, for sources that only time whole calls.
    private func streamingStrip(_ streaming: GenerationSpeedReading.StreamingEstimate) -> some View {
        let span = analytics.streamingSpansWeek && selection.days != 7 ? "7-day estimate" : "estimate"
        return HStack(alignment: .top, spacing: 10) {
            stat("Streaming", GenerationSpeedFormat.rate(streaming.tokensPerSecond, unit: false), detail: span)
            stat("Start Delay", GenerationSpeedFormat.seconds(streaming.startSeconds), detail: span)
        }
        .padding(.horizontal, WidgetRowView.horizontalInset)
        .padding(.vertical, 12)
        .overlay(alignment: .top) { GenerationSpeedRule() }
    }

    private func stat(_ title: String, _ value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .microLabel(size: 9)
                .lineLimit(1)
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.system(size: density.supportingPointSize + 3, weight: .medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(detail)
                    .font(.system(size: density.supportingPointSize - 1.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct GenerationSpeedRule: View {
    var body: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(height: 1)
            .padding(.horizontal, WidgetRowView.horizontalInset)
    }
}

/// The provider mark for a built-in source, or a terminal glyph for tools without one.
struct GenerationSpeedSourceIcon: View {
    let section: GenerationSpeedReport.Section

    var body: some View {
        if let id = section.iconProviderID {
            ProviderIcon(source: .providerMark(id), inset: 0.04)
        } else {
            Image(systemName: "terminal")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.iconGray)
        }
    }
}

/// One model on one line: its name and reply count, the focused reading, and the other one beside it, over
/// a plain bar that places it against the card's highest.
private struct GenerationSpeedModelRow: View {
    let model: GenerationSpeedAnalytics.Model
    let focus: GenerationSpeedFocus
    let highest: Double
    /// Whether the card's figures and line are this model's.
    let isShown: Bool
    let comparison: String?
    let density: DensitySetting

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // The full name wins over the count when a row can't hold both.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        name.fixedSize()
                        Text(model.isRequested ? "\(model.totals.samples.formatted()) · requested" : model.totals.samples.formatted())
                            .font(.system(size: density.supportingPointSize - 0.5))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .accessibilityLabel(GenerationSpeedFormat.responses(model.totals.samples)
                                + (model.isRequested ? ", requested" : ""))
                    }
                    name
                }
                Spacer(minLength: 4)
                if let change = model.change, let comparison {
                    GenerationSpeedChangeBadge(change: change, comparedTo: comparison, isCompact: true, density: density)
                        .font(.system(size: density.supportingPointSize - 0.5))
                }
                Text(GenerationSpeedFormat.reading(value(focus), focus))
                    .font(.system(size: density.supportingPointSize + 0.5, weight: .medium))
                    .fixedSize()
                Text(GenerationSpeedFormat.reading(value(focus.other), focus.other))
                    .font(.system(size: density.supportingPointSize - 0.5))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .frame(width: 42, alignment: .trailing)
            }
            .monospacedDigit()
            GeometryReader { proxy in
                Capsule().fill(Theme.meterTrack)
                    .overlay(alignment: .leading) {
                        if let value = value(focus), highest > 0 {
                            Capsule().fill(Theme.activityMark.opacity(isShown ? 1 : 0.4))
                                .frame(width: max(3, proxy.size.width * CGFloat(value / highest)))
                        }
                    }
            }
            .frame(height: 3)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }

    private var name: some View {
        Text(model.name)
            .font(.system(size: density.supportingPointSize + 0.5, weight: isShown ? .semibold : .regular))
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private func value(_ focus: GenerationSpeedFocus) -> Double? { model.value(focus) }
}

/// "↑ 12% vs Yesterday", green when faster and orange when slower. Compact drops the period, which
/// the tooltip and accessibility label keep.
struct GenerationSpeedChangeBadge: View {
    let change: Double
    let comparedTo: String
    var isCompact = false
    let density: DensitySetting

    var body: some View {
        let percent = Int((abs(change) * 100).rounded())
        let full = percent == 0 ? "Same as \(comparedTo)" : "\(percent)% vs \(comparedTo)"
        HStack(spacing: 2) {
            if percent > 0 {
                Image(systemName: change > 0 ? "arrow.up" : "arrow.down")
                    .font(.system(size: density.supportingPointSize - 3, weight: .bold))
            }
            Text(isCompact ? (percent == 0 ? "same" : "\(percent)%") : full)
                .monospacedDigit()
        }
        .foregroundStyle(percent == 0 ? AnyShapeStyle(.secondary) : change > 0 ? Theme.positive : Theme.notice)
        .fixedSize()
        .hoverTooltip(isCompact ? full : nil)
        .accessibilityLabel(percent == 0
            ? "Same speed as \(comparedTo)"
            : "\(percent) percent \(change > 0 ? "faster" : "slower") than \(comparedTo)")
    }
}

enum GenerationSpeedFormat {
    static func rate(_ value: Double, unit: Bool = true) -> String {
        let number = value < 0.1 ? "<0.1"
            : value >= 100 ? value.formatted(.number.precision(.fractionLength(0)))
            : value.formatted(.number.precision(.fractionLength(1)))
        return unit ? "\(number) tok/s" : number
    }

    /// A measurement in its own terms, or a dash when there isn't one.
    static func reading(_ value: Double?, _ focus: GenerationSpeedFocus, unit: Bool = false) -> String {
        guard let value else { return "\u{2014}" }
        return focus == .speed ? rate(value, unit: unit) : seconds(value)
    }

    static func responses(_ count: Int) -> String {
        "\(count.formatted()) \(count == 1 ? "response" : "responses")"
    }

    static func seconds(_ value: Double) -> String {
        value >= 60
            ? "\(Int(value / 60))m \(Int(value.truncatingRemainder(dividingBy: 60)))s"
            : "\(value.formatted(.number.precision(.fractionLength(1))))s"
    }
}
