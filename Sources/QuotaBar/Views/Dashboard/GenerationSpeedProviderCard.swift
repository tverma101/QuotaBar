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
    @AppStorage(UsagePresentationSettings.speedModelLimitKey)
    private var modelLimit = UsagePresentationSettings.speedModelLimit
    @State private var showsAllModels = false
    @AppStorage(ModelNameSetting.key) private var modelNameData = Data()
    @State private var editingModel: String?

    private var modelNames: [String: String] {
        ModelNameSetting.read(modelNameData, source: section.id.modelNameSource)
    }
    /// The model picked in this card; the most used one until then.
    @State private var pickedModelID: String?

    private var shown: GenerationSpeedAnalytics.Model? { analytics.model(picked: pickedModelID) }
    private var focus: GenerationSpeedFocus { GenerationSpeedFocus(rawValue: focusRaw) ?? .speed }

    var body: some View {
        DashboardMetricCard {
            header
        } rows: {
            VStack(alignment: .leading, spacing: 10) {
                shownModel
                if let shown, editingModel == shown.id {
                    ModelNameEditor(source: section.id.modelNameSource, model: shown.id, automaticName: shown.name) {
                        editingModel = nil
                    }
                    .id(shown.id)
                }
                figures
                if analytics.models.count > 1 { modelList }
                if let shown, let typical = value(focus), shown.curve.extremes(focus) != nil {
                    GenerationSpeedCurveView(curve: shown.curve, focus: focus, typical: typical)
                }
            }
            .padding(.horizontal, WidgetRowView.horizontalInset)
            .padding(.bottom, 12)
        }
        .overlay {
            panelStyle.shape(cornerRadius: Theme.cardCornerRadius)
                .strokeBorder(Theme.activityInk.opacity(isHighlighted ? 0.8 : 0), lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .animation(Motion.spring, value: isHighlighted)
        .onChange(of: shown?.id) { editingModel = nil }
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
        guard analytics.models.contains(where: \.isEstimated) else { return "\(section.timing) \(line)" }
        return "\(section.timing) \(line) Speeds marked est. leave out the wait before writing, prompt reading "
            + "included, which is estimated from the model’s replies once there are 80. Response time still counts it."
    }

    // MARK: - Figures

    private var figures: some View {
        let label = [focus, focus.other].map { item in
            "\(item.title) \(GenerationSpeedFormat.reading(value(item), item, unit: true))" + (item == .speed ? speedNote : "")
        }
        return FocusSwapButton(
            label: label.joined(separator: ", "),
            hint: "Swaps focus to \(focus.other.title)",
            action: { withAnimation(Motion.spring) { focusRaw = focus.other.rawValue } }
        ) {
            // Keyed by measurement, so a swap moves and resizes each figure instead of rewriting it.
            VStack(alignment: .leading, spacing: 2) {
                ForEach([focus, focus.other], id: \.self) { item in
                    FocusFigure(main: GenerationSpeedFormat.reading(value(item), item),
                                minor: item == .speed ? speedUnit : "avg response",
                                isFocused: item == focus, density: density)
                }
            }
        }
    }

    private func value(_ focus: GenerationSpeedFocus) -> Double? {
        shown?.value(focus)
    }

    private var speedNote: String {
        if shown?.isEstimated == true { return ", estimated without waiting" }
        return section.timesWaiting ? ", including waiting" : ""
    }

    /// Says what the shown speed covers, so a card that counts waiting isn't read as slow writing.
    private var speedUnit: String {
        if shown?.isEstimated == true { return "tok/s est." }
        return section.timesWaiting ? "tok/s incl. wait" : "tok/s"
    }

    // MARK: - Models

    /// Names the model the figures and the line belong to. The full model name wins over
    /// the comparison period, dropping "vs Yesterday" or moving it below before truncating.
    private var shownModel: some View {
        let model = shown
        let isOnlyModel = analytics.models.count <= 1
        let change = isOnlyModel && (model?.id ?? "").isEmpty ? analytics.change : model?.change
        let comparison = selection.previousLabel
        let title = (model.flatMap { modelNames[$0.id] ?? $0.name } ?? "Unattributed")
            + (model?.isRequested == true ? " · requested" : "")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                Text(title).fixedSize()
                editModelButton(for: model)
                Spacer(minLength: 2)
                if let change, let comparison {
                    GenerationSpeedChangeBadge(change: change, comparedTo: comparison, density: density)
                }
            }
            if let change, let comparison {
                HStack(spacing: 4) {
                    Text(title).fixedSize()
                    editModelButton(for: model)
                    Spacer(minLength: 2)
                    GenerationSpeedChangeBadge(change: change, comparedTo: comparison, isCompact: true, density: density)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .top, spacing: 4) {
                    Text(title)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                    editModelButton(for: model)
                    Spacer(minLength: 0)
                }
                if let change, let comparison {
                    GenerationSpeedChangeBadge(change: change, comparedTo: comparison, density: density)
                }
            }
        }
        .font(.system(size: density.supportingPointSize))
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func editModelButton(for model: GenerationSpeedAnalytics.Model?) -> some View {
        if let model, !model.id.isEmpty {
            Button {
                editingModel = editingModel == model.id ? nil : model.id
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: density.supportingPointSize - 1))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit Model Name")
        }
    }

    private var modelList: some View {
        let models = analytics.models
        let names = modelNames
        let highest = models.compactMap { $0.value(focus) }.max() ?? 0
        // Only a mix of both kinds needs telling apart row by row.
        let mixesWaiting = models.contains(where: \.isEstimated)
        let visible = showsAllModels ? models : Array(models.prefix(modelLimit.rawValue))
        return VStack(spacing: density == .compact ? 8 : 10) {
            ForEach(visible) { model in
                Button {
                    withAnimation(Motion.spring) { pickedModelID = model.id }
                } label: {
                    GenerationSpeedModelRow(model: model, label: names[model.id] ?? model.name, focus: focus, highest: highest, isShown: model.id == shown?.id,
                                            countsWaiting: mixesWaiting && !model.isEstimated,
                                            comparison: selection.previousLabel, density: density)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.id == shown?.id ? .isSelected : [])
                .accessibilityHint("Shows this model’s speed")
            }
            if models.count > modelLimit.rawValue {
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
}

/// The provider mark for a built-in source, or a terminal glyph for tools without one.
struct GenerationSpeedSourceIcon: View {
    let section: GenerationSpeedReport.Section

    var body: some View {
        if let source = section.iconSource {
            ProviderIcon(source: source, inset: 0.04)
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
    let label: String
    let focus: GenerationSpeedFocus
    let highest: Double
    /// Whether the card's figures and line are this model's.
    let isShown: Bool
    /// Whether this row's speed counts waiting while others in the card leave it out.
    let countsWaiting: Bool
    let comparison: String?
    let density: DensitySetting

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // The full name wins over the count when a row can't hold both, wrapping before truncating.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        singleLineName.fixedSize()
                        Text(model.totals.samples.formatted() + notes.map { " · \($0)" }.joined())
                            .font(.system(size: density.supportingPointSize - 0.5))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .accessibilityLabel(GenerationSpeedFormat.responses(model.totals.samples)
                                + notes.map { ", \($0)" }.joined())
                    }
                    singleLineName.fixedSize()
                    wrappedName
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

    private var notes: [String] {
        (model.isRequested ? ["requested"] : []) + (countsWaiting ? ["incl. wait"] : [])
    }

    private var singleLineName: some View {
        Text(label)
            .font(.system(size: density.supportingPointSize + 0.5, weight: isShown ? .semibold : .regular))
            .lineLimit(1)
    }

    private var wrappedName: some View {
        Text(label)
            .font(.system(size: density.supportingPointSize + 0.5, weight: isShown ? .semibold : .regular))
            .lineLimit(2)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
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
