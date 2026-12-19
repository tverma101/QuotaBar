import SwiftUI

/// One source's speed analytics, laid out like a Usage card: each model's rate as a metric row, a
/// strip of typical-response stats under a hairline, and a compact trend across the period.
struct GenerationSpeedProviderCard: View {
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    let section: GenerationSpeedReport.Section
    let analytics: GenerationSpeedAnalytics
    let selection: SpendPeriodSettings.Selection
    let isHighlighted: Bool
    let density: DensitySetting

    @State private var showsAllModels = false
    private static let collapsedModelCount = 3

    var body: some View {
        DashboardMetricCard {
            header
        } rows: {
            modelList
            if analytics.distribution != nil || analytics.totals.averageSeconds != nil || analytics.streaming != nil {
                statStrip
            }
            if analytics.trend.count > 1 {
                GenerationSpeedTrendRow(
                    points: analytics.trend,
                    byHour: selection.days == 1,
                    showsDates: selection.days > 7,
                    density: density
                )
                    .padding(.horizontal, WidgetRowView.horizontalInset)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
                    .overlay(alignment: .top) { GenerationSpeedRule() }
            }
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
        guard let streaming = analytics.streaming else { return section.timing }
        let span = analytics.streamingSpansWeek ? " over 7 days" : ""
        return "\(section.timing) Streaming is estimated from \(streaming.calls) calls\(span) by separating "
            + "start-up and prompt reading from writing time."
    }

    // MARK: - Models

    private var modelList: some View {
        let models = analytics.models
        let fastest = models.compactMap(\.rate).max() ?? 0
        let visible = showsAllModels ? models : Array(models.prefix(Self.collapsedModelCount))
        return VStack(spacing: 0) {
            if models.count > 1 {
                ForEach(visible) { model in
                    GenerationSpeedModelRow(
                        name: model.name, rate: model.rate, isRequested: model.isRequested, change: model.change,
                        ranking: .init(fastestRate: fastest, responses: model.totals.samples,
                                       median: model.distribution?.median),
                        comparison: selection.previousLabel, density: density
                    )
                }
            } else {
                // The header and the stat strip already describe the only model, so its row is the rate.
                let model = models.first
                GenerationSpeedModelRow(
                    name: model?.name ?? "Unattributed", rate: model?.rate ?? analytics.rate,
                    isRequested: model?.isRequested ?? false,
                    change: (model?.id ?? "").isEmpty ? analytics.change : model?.change,
                    ranking: nil, comparison: selection.previousLabel, density: density
                )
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
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Stats

    /// Same cells and rhythm as a Usage card's spend strip.
    private var statStrip: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .topLeading), count: 3),
            alignment: .leading,
            spacing: 12
        ) {
            if let distribution = analytics.distribution {
                stat("Median", GenerationSpeedFormat.rate(distribution.median, unit: false))
                stat("Top 10%", GenerationSpeedFormat.rate(distribution.p90, unit: false))
            }
            if let seconds = analytics.totals.averageSeconds {
                stat("Avg Time", GenerationSpeedFormat.seconds(seconds))
            }
            if let streaming = analytics.streaming {
                let span = analytics.streamingSpansWeek && selection.days != 7 ? "7-day estimate" : "estimate"
                stat("Streaming", GenerationSpeedFormat.rate(streaming.tokensPerSecond, unit: false), detail: span)
                stat("Start Delay", GenerationSpeedFormat.seconds(streaming.startSeconds), detail: span)
            }
        }
        .padding(.horizontal, WidgetRowView.horizontalInset)
        .padding(.vertical, 12)
        .overlay(alignment: .top) { GenerationSpeedRule() }
        .padding(.top, 4)
    }

    private func stat(_ title: String, _ value: String, detail: String? = nil) -> some View {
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
                if let detail {
                    Text(detail)
                        .font(.system(size: density.supportingPointSize - 1.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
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

/// A model's rate, laid out like a Usage meter row. With several models in the card, a line meter
/// places each against the fastest one.
private struct GenerationSpeedModelRow: View {
    struct Ranking {
        let fastestRate: Double
        let responses: Int
        let median: Double?
    }

    let name: String
    let rate: Double?
    let isRequested: Bool
    let change: Double?
    let ranking: Ranking?
    let comparison: String?
    let density: DensitySetting

    var body: some View {
        VStack(alignment: .leading, spacing: density.rowInnerSpacing + 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(name)
                    .font(.system(size: density.supportingPointSize + 1, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(rate.map { GenerationSpeedFormat.rate($0, unit: false) } ?? "—")
                        .font(.system(size: density.headlineValuePointSize, weight: .semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    if rate != nil {
                        Text("tok/s")
                            .font(.system(size: density.supportingPointSize))
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize()
            }
            if let ranking {
                LineMeter(
                    fraction: ranking.fastestRate > 0 ? (rate ?? 0) / ranking.fastestRate : 0,
                    hasData: rate != nil,
                    fill: AnyShapeStyle(Theme.activityMark),
                    knobSize: density.meterKnobSize
                )
                .accessibilityHidden(true)
            }
            if ranking != nil || isRequested || shownChange != nil { footer }
        }
        .padding(.horizontal, WidgetRowView.horizontalInset)
        .padding(.vertical, ranking == nil ? density.textRowPadding : density.barRowPadding)
        .accessibilityElement(children: .combine)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text([ranking.map { GenerationSpeedFormat.responses($0.responses) }, isRequested ? "requested" : nil]
                .compactMap { $0 }.joined(separator: " · "))
                .lineLimit(1)
            Spacer(minLength: 4)
            if let median = ranking?.median {
                Text("median \(GenerationSpeedFormat.rate(median, unit: false))")
                    .fixedSize()
            }
            if let shownChange {
                GenerationSpeedChangeBadge(change: shownChange.change, comparedTo: shownChange.period,
                                           isCompact: ranking != nil, density: density)
            }
        }
        .font(.system(size: density.supportingPointSize - 0.5))
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private var shownChange: (change: Double, period: String)? {
        guard let change, let comparison else { return nil }
        return (change, comparison)
    }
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

/// The speed trend, laid out like Usage Trend: a title with the peak, and thin bars for each hour
/// (single-day periods) or day at the trailing edge. One canvas draws every bar.
struct GenerationSpeedTrendRow: View {
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    let points: [GenerationSpeedAnalytics.TrendPoint]
    let byHour: Bool
    let showsDates: Bool
    let density: DensitySetting

    /// The bar under the pointer; its reading replaces the peak line while hovered.
    @State private var hovered: Int?

    private static let maxChartWidth: CGFloat = 130
    private static let maxBarWidth: CGFloat = 10
    private static let barSpacing: CGFloat = 1

    var body: some View {
        let peak = points.filter { $0.rate != nil }.max { ($0.rate ?? 0) < ($1.rate ?? 0) }
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Speed Trend")
                    .font(.system(size: density.supportingPointSize + 0.5, weight: .medium))
                if let line = detailLine(peak: peak) {
                    Text(line)
                        .font(.system(size: density.supportingPointSize - 0.5))
                        .monospacedDigit()
                        .foregroundStyle(hovered == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                }
            }
            .lineLimit(1)
            .fixedSize()
            Spacer(minLength: 0)
            bars(peak: peak?.rate ?? 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Speed Trend")
        .accessibilityValue(points.map(reading).joined(separator: ", "))
        .onChange(of: points.count) { hovered = nil }
    }

    /// The hovered bar's rate, or the period's peak.
    private func detailLine(peak: GenerationSpeedAnalytics.TrendPoint?) -> String? {
        if let hovered, points.indices.contains(hovered) {
            let point = points[hovered]
            guard let rate = point.rate else { return "None \(when(point.id))" }
            return "\(GenerationSpeedFormat.rate(rate)) \(when(point.id))"
        }
        guard let peak, let rate = peak.rate else { return nil }
        return "Peak \(GenerationSpeedFormat.rate(rate, unit: false)) \(when(peak.id))"
    }

    private var chartWidth: CGFloat {
        min(Self.maxChartWidth, CGFloat(points.count) * (Self.maxBarWidth + Self.barSpacing))
    }

    private func bars(peak: Double) -> some View {
        let hovered = hovered
        return Canvas { context, size in
            let slot = (size.width + Self.barSpacing) / CGFloat(points.count)
            for (index, point) in points.enumerated() {
                let height = barHeight(point.rate, peak: peak, available: size.height)
                let bar = CGRect(x: CGFloat(index) * slot, y: size.height - height,
                                 width: max(1, slot - Self.barSpacing), height: height)
                let color = point.rate == nil ? Theme.meterTrack : Theme.activityMark
                // While one bar is read, the others step back so it stands out.
                context.fill(Path(bar), with: .color(hovered == nil || hovered == index ? color : color.opacity(0.4)))
            }
        }
        .frame(width: chartWidth, height: density.trendChartHeight + 8)
        .background {
            panelStyle.shape(cornerRadius: 6)
                .fill(.quaternary)
                .padding(.horizontal, -5)
                .padding(.vertical, -3)
                .opacity(hovered == nil ? 0 : 1)
        }
        .animation(.easeOut(duration: 0.12), value: hovered == nil)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                let slot = (chartWidth + Self.barSpacing) / CGFloat(max(1, points.count))
                self.hovered = min(points.count - 1, max(0, Int(location.x / slot)))
            case .ended:
                self.hovered = nil
            }
        }
    }

    /// Proportional to the peak, with a visible floor; a slot without responses keeps a thin stub.
    private func barHeight(_ rate: Double?, peak: Double, available: CGFloat) -> CGFloat {
        guard let rate, peak > 0 else { return 2 }
        return max(available * 0.18, available * rate / peak)
    }

    private func label(_ date: Date) -> String {
        if byHour { return date.formatted(.dateTime.hour()) }
        if showsDates { return date.formatted(.dateTime.month(.defaultDigits).day()) }
        return date.formatted(.dateTime.weekday(.abbreviated))
    }

    private func when(_ date: Date) -> String {
        "\(byHour ? "at" : "on") \(label(date))"
    }

    private func reading(_ point: GenerationSpeedAnalytics.TrendPoint) -> String {
        guard let rate = point.rate else { return "\(label(point.id)): no responses" }
        return "\(label(point.id)): \(GenerationSpeedFormat.rate(rate)), \(GenerationSpeedFormat.responses(point.totals.samples))"
    }
}

enum GenerationSpeedFormat {
    static func rate(_ value: Double, unit: Bool = true) -> String {
        let number = value < 0.1 ? "<0.1"
            : value >= 100 ? value.formatted(.number.precision(.fractionLength(0)))
            : value.formatted(.number.precision(.fractionLength(1)))
        return unit ? "\(number) tok/s" : number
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
