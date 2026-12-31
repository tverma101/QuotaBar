import SwiftUI

/// The first line of a provider's card: one amount beside its usage trend. Clicking the amount flips every
/// spend figure in the app between tokens and API cost. The other periods wait in the trend's hover, or
/// show beside the amount when there is no trend.
struct ProviderTokenLine: View {
    let providerName: String
    let spend: [WidgetData]
    let trend: WidgetData?

    @AppStorage(TotalSpendSetting.metricKey) private var metric = TotalSpendSetting.metricFallback
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    @Environment(\.reduceAnimations) private var reduceAnimations
    @State private var models = HoverPopoverState()

    struct Reading: Equatable {
        let period: String
        let amount: String
        let metric: TotalSpendMetric

        var phrase: String { "\(period) \(amount) \(metric.unit)" }
    }

    /// The amount in the wanted metric, or the other one when that is all the provider reports.
    static func reading(_ data: WidgetData, focus: TotalSpendMetric) -> Reading? {
        guard data.hasData else { return nil }
        func amount(_ metric: TotalSpendMetric) -> String? {
            data.selectedValues.first {
                metric == .cost ? $0.kind == .dollars : $0.kind == .count && $0.label == "tokens"
            }.map { MetricFormatter.number(for: $0, style: .row) }
        }
        for metric in [focus, focus.other] {
            if let amount = amount(metric) { return .init(period: data.title, amount: amount, metric: metric) }
        }
        return nil
    }

    /// Today leads when it is one of the periods; otherwise the first period with an amount.
    static func leadIndex(in spend: [WidgetData]) -> Int? {
        let reported = spend.indices.filter { reading(spend[$0], focus: .tokens) != nil }
        return reported.first { spend[$0].title == "Today" } ?? reported.first
    }

    var body: some View {
        if let index = Self.leadIndex(in: spend), let lead = Self.reading(spend[index], focus: metric) {
            let others = spend.indices.filter { $0 != index }.compactMap { Self.reading(spend[$0], focus: metric) }
            HStack(alignment: .bottom, spacing: 14) {
                amount(lead, data: spend[index])
                if let trend {
                    UsageSparkline(data: trend, barsOnly: true,
                                   totals: others.map(\.phrase).joined(separator: " · "))
                } else {
                    Spacer(minLength: 0)
                    if let last = others.last {
                        Text("\(last.amount) \(last.period.lowercased())")
                            .font(.system(size: density.supportingPointSize - 1))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private func amount(_ lead: Reading, data: WidgetData) -> some View {
        Button {
            models.dismiss()
            withAnimation(Motion.spring) { metric = metric.other }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(lead.amount)
                    .font(.system(size: density == .compact ? 21 : 24, weight: .light))
                    .tracking(-0.7)
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .figureTransition()
                HStack(spacing: 3) {
                    Text(lead.period.lowercased())
                        .font(.system(size: density.supportingPointSize - 1))
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 8.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .fixedSize()
            .background {
                panelStyle.shape(cornerRadius: 6)
                    .fill(.quaternary)
                    .padding(.horizontal, -5)
                    .padding(.vertical, -1)
                    .opacity(models.overInline || models.isPresented ? 1 : 0)
            }
            .animation(.easeOut(duration: 0.12), value: models.overInline || models.isPresented)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onContinuousHover { phase in
            if case .active = phase { models.inlineHover(true) } else { models.inlineHover(false) }
        }
        .motionAwareHoverPopover(
            isPresented: Binding(get: { data.hasModelBreakdown && models.isPresented },
                                 set: { if !$0 { models.dismiss() } }),
            reduceAnimations: reduceAnimations
        ) {
            if let breakdown = data.modelBreakdown {
                ModelUsageDetail(title: data.title, breakdown: breakdown) { models.detailHover($0) }
            }
        }
        .onChange(of: data.modelBreakdown) { _, _ in models.dismiss() }
        .onDisappear { models.dismiss() }
        .accessibilityLabel("\(providerName): \(lead.phrase)")
        .accessibilityHint("Swaps focus to \(metric.other.title)")
    }
}
