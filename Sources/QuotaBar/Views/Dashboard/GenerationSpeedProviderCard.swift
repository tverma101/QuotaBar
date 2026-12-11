import SwiftUI

/// One source's speed analytics: the headline rate with its change against the previous period, the
/// spread of per-response rates, a trend across the period, and each model's rate.
struct GenerationSpeedProviderCard: View {
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    let section: GenerationSpeedReport.Section
    let analytics: GenerationSpeedAnalytics
    let period: GenerationSpeedPeriod
    let isHighlighted: Bool
    let density: DensitySetting

    @State private var showsAllModels = false
    private static let collapsedModelCount = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !analytics.models.isEmpty { modelList }
            statsStrip
            if let streaming = analytics.streaming {
                streamingStrip(streaming)
            }
            if analytics.trend.count > 1 {
                GenerationSpeedTrendBars(points: analytics.trend, period: period, density: density)
            }
            Text(footnote)
                .font(.system(size: density.supportingPointSize - 2))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
        .overlay {
            Theme.cardShape
                .strokeBorder(Theme.activityInk.opacity(isHighlighted ? 0.8 : 0), lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .animation(Motion.spring, value: isHighlighted)
    }

    private var footnote: String {
        var parts = [section.timing]
        if let streaming = analytics.streaming {
            let span = analytics.streamingSpansWeek ? " over 7 days" : ""
            parts.append("Streaming is estimated from \(streaming.calls) calls\(span) by separating start-up and prompt reading from writing time.")
        }
        if section.reading?.issue == .unavailable { parts.append("Some history couldn’t be read.") }
        return parts.joined(separator: " ")
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 8) {
                GenerationSpeedSourceIcon(section: section)
                    .frame(width: density.headerIconSize, height: density.headerIconSize)
                Text(section.title)
                    .font(.system(size: density.headerPointSize, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if analytics.models.allSatisfy({ $0.id.isEmpty }), let rate = analytics.rate {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(GenerationSpeedFormat.rate(rate, unit: false))
                            .font(.system(size: density.headerPointSize + 5, weight: .bold, design: .rounded))
                            .foregroundStyle(Theme.activityInk)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                        Text("tok/s")
                            .font(.system(size: density.supportingPointSize - 1))
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                }
            }
            if analytics.models.allSatisfy({ $0.id.isEmpty }), let change = analytics.change, let label = period.previousLabel {
                GenerationSpeedChangeBadge(change: change, comparedTo: label, density: density)
                    .font(.system(size: density.supportingPointSize - 1))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Stats

    private var statsStrip: some View {
        HStack(alignment: .top, spacing: 0) {
            stat("Median", analytics.distribution.map { GenerationSpeedFormat.rate($0.median, unit: false) } ?? "—")
            stat("Top 10%", analytics.distribution.map { GenerationSpeedFormat.rate($0.p90, unit: false) } ?? "—")
            stat("Responses", analytics.totals.samples.formatted(.number.notation(.compactName)))
            stat("Avg Time", analytics.totals.averageSeconds.map(GenerationSpeedFormat.seconds) ?? "—")
        }
        .padding(.vertical, 8)
        .background(.fill.quaternary, in: panelStyle.shape(cornerRadius: 8))
    }

    /// The estimated writing speed once output starts, beside the delay before it starts.
    private func streamingStrip(_ streaming: GenerationSpeedReading.StreamingEstimate) -> some View {
        HStack(alignment: .top, spacing: 0) {
            stat(analytics.streamingSpansWeek && period != .week ? "Streaming (7-Day Est.)" : "Streaming (Est.)",
                 GenerationSpeedFormat.rate(streaming.tokensPerSecond))
            stat("Start Delay (Est.)", GenerationSpeedFormat.seconds(streaming.startSeconds))
        }
        .padding(.vertical, 8)
        .background(.fill.quaternary, in: panelStyle.shape(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Estimated streaming speed \(GenerationSpeedFormat.rate(streaming.tokensPerSecond)), "
            + "estimated start delay \(GenerationSpeedFormat.seconds(streaming.startSeconds))")
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: density.supportingPointSize + 1, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(title)
                .font(.system(size: density.supportingPointSize - 2, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Models

    private var modelList: some View {
        let fastest = analytics.models.compactMap(\.rate).max() ?? 0
        let visible = showsAllModels ? analytics.models : Array(analytics.models.prefix(Self.collapsedModelCount))
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(visible) { model in
                GenerationSpeedModelRow(model: model, fastestRate: fastest, density: density, comparison: period.previousLabel)
            }
            if analytics.models.count > Self.collapsedModelCount {
                Button {
                    withAnimation(Motion.spring) { showsAllModels.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(showsAllModels ? "Show Fewer Models" : "Show All \(analytics.models.count) Models")
                        Image(systemName: "chevron.down")
                            .rotationEffect(.degrees(showsAllModels ? 180 : 0))
                    }
                    .font(.system(size: density.supportingPointSize - 1, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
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
        if let id = section.iconProviderID {
            ProviderIcon(source: .providerMark(id), inset: 0.04)
        } else {
            Image(systemName: "terminal")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.iconGray)
        }
    }
}

/// A model's rate with a bar scaled to the fastest model in the same card.
private struct GenerationSpeedModelRow: View {
    let model: GenerationSpeedAnalytics.Model
    let fastestRate: Double
    let density: DensitySetting
    let comparison: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(model.name)
                    .font(.system(size: density.supportingPointSize))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let rate = model.rate {
                    Text(GenerationSpeedFormat.rate(rate))
                        .font(.system(size: density.supportingPointSize, weight: .semibold))
                        .monospacedDigit()
                        .fixedSize()
                }
            }
            HStack(spacing: 8) {
                GeometryReader { proxy in
                    Capsule().fill(.quaternary)
                        .overlay(alignment: .leading) {
                            if let rate = model.rate, fastestRate > 0 {
                                Capsule()
                                    .fill(Theme.activityMark)
                                    .frame(width: max(4, proxy.size.width * rate / fastestRate))
                            }
                        }
                }
                .frame(height: 4)
                Text(detail)
                    .font(.system(size: density.supportingPointSize - 2))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize()
            }
            if let comparison, let change = model.change {
                GenerationSpeedChangeBadge(change: change, comparedTo: comparison, density: density)
                    .font(.system(size: density.supportingPointSize - 2))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        var parts = ["\(model.totals.samples) \(model.totals.samples == 1 ? "response" : "responses")"]
        if let distribution = model.distribution {
            parts.append("median \(GenerationSpeedFormat.rate(distribution.median, unit: false))")
        }
        if model.isRequested { parts.append("requested") }
        return parts.joined(separator: " · ")
    }
}

/// "↑ 12% vs Yesterday", green when faster and orange when slower.
struct GenerationSpeedChangeBadge: View {
    let change: Double
    let comparedTo: String
    let density: DensitySetting

    var body: some View {
        let percent = Int((abs(change) * 100).rounded())
        HStack(spacing: 2) {
            if percent > 0 {
                Image(systemName: change > 0 ? "arrow.up" : "arrow.down")
                    .font(.system(size: density.supportingPointSize - 3, weight: .bold))
            }
            Text(percent == 0 ? "Same as \(comparedTo)" : "\(percent)% vs \(comparedTo)")
                .monospacedDigit()
        }
        .foregroundStyle(percent == 0 ? AnyShapeStyle(.secondary) : change > 0 ? Theme.positive : Theme.notice)
        .fixedSize()
        .accessibilityLabel(percent == 0
            ? "Same speed as \(comparedTo)"
            : "\(percent) percent \(change > 0 ? "faster" : "slower") than \(comparedTo)")
    }
}

/// Bars for each hour (single-day periods) or day, heights proportional to that slot's rate.
struct GenerationSpeedTrendBars: View {
    let points: [GenerationSpeedAnalytics.TrendPoint]
    let period: GenerationSpeedPeriod
    let density: DensitySetting
    private static let height: CGFloat = 32

    var body: some View {
        let peak = points.compactMap(\.rate).max() ?? 0
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(points) { point in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(point.rate == nil ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Theme.activityMark))
                        .frame(height: barHeight(point.rate, peak: peak))
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel(accessibilityLabel(point))
                }
            }
            .frame(height: Self.height)
            HStack {
                Text(label(points.first?.id))
                Spacer(minLength: 4)
                if peak > 0 {
                    Text("Peak \(GenerationSpeedFormat.rate(peak))")
                }
                Spacer(minLength: 4)
                Text(period == .today ? "Now" : label(points.last?.id))
            }
            .font(.system(size: density.supportingPointSize - 2))
            .foregroundStyle(.tertiary)
            .monospacedDigit()
        }
    }

    private func barHeight(_ rate: Double?, peak: Double) -> CGFloat {
        guard let rate, peak > 0 else { return 2 }
        return max(3, Self.height * rate / peak)
    }

    private func label(_ date: Date?) -> String {
        guard let date else { return "" }
        return period == .week
            ? date.formatted(.dateTime.weekday(.abbreviated))
            : date.formatted(.dateTime.hour())
    }

    private func accessibilityLabel(_ point: GenerationSpeedAnalytics.TrendPoint) -> String {
        let when = label(point.id)
        guard let rate = point.rate else { return "\(when): no responses" }
        return "\(when): \(GenerationSpeedFormat.rate(rate)), \(point.totals.samples) responses"
    }
}

enum GenerationSpeedFormat {
    static func rate(_ value: Double, unit: Bool = true) -> String {
        let number = value < 0.1 ? "<0.1"
            : value >= 100 ? value.formatted(.number.precision(.fractionLength(0)))
            : value.formatted(.number.precision(.fractionLength(1)))
        return unit ? "\(number) tok/s" : number
    }

    static func seconds(_ value: Double) -> String {
        value >= 60
            ? "\(Int(value / 60))m \(Int(value.truncatingRemainder(dividingBy: 60)))s"
            : "\(value.formatted(.number.precision(.fractionLength(1))))s"
    }
}
