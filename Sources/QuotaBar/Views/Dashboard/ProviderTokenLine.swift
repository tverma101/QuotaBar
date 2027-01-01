import SwiftUI

/// The first line of a provider's card: one period's amount beside the usage trend. The buttons under the
/// amount pick this card's period, and clicking the amount flips this card between tokens and API cost.
struct ProviderTokenLine: View {
    let providerName: String
    let spend: [Entry]
    let trend: WidgetData?

    @CardSpendFocus private var metric
    @CardPeriodChoice private var period
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    @Environment(\.reduceAnimations) private var reduceAnimations
    @State private var models = HoverPopoverState()

    /// One of the card's spend metrics. A metric that always covers the same dates has no period to pick.
    struct Entry {
        let period: CardPeriod?
        let data: WidgetData
    }

    struct Reading: Equatable {
        let period: String
        let amount: String
        let metric: TotalSpendMetric

        var phrase: String { "\(period) \(amount) \(metric.unit)" }
    }

    /// The amount in the wanted metric, or the other one when that is all the provider reports.
    nonisolated static func reading(_ data: WidgetData, focus: TotalSpendMetric) -> Reading? {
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

    /// The chosen period leads, even while it is empty. A card that can't report it shows its first one that
    /// has an amount.
    nonisolated static func lead(in spend: [Entry], period: CardPeriod) -> Entry? {
        spend.first { $0.period == period && isReported($0) }
            ?? spend.first { reading($0.data, focus: .tokens) != nil }
    }

    /// Whether the provider can answer for this period, with an amount or by knowing why there is none.
    nonisolated static func isReported(_ entry: Entry) -> Bool {
        entry.data.emptyPeriod != nil || reading(entry.data, focus: .tokens) != nil
    }

    /// The figure to show: an amount, zero when nothing was used, or a dash before the history is read.
    nonisolated static func figure(_ data: WidgetData, focus: TotalSpendMetric) -> String? {
        switch data.emptyPeriod {
        case nil: reading(data, focus: focus)?.amount
        case .noUsage: MetricFormatter.number(0, kind: focus == .cost ? .dollars : .count, style: .row)
        case .unread: "—"
        }
    }

    nonisolated static func spokenFigure(_ data: WidgetData, focus: TotalSpendMetric) -> String {
        switch data.emptyPeriod {
        case nil: reading(data, focus: focus)?.phrase ?? data.title
        case .noUsage: "\(data.title) no usage"
        case .unread: "\(data.title) not read yet"
        }
    }

    var body: some View {
        if let lead = Self.lead(in: spend, period: period), let figure = Self.figure(lead.data, focus: metric) {
            let others = spend.filter { $0.data.title != lead.data.title }
                .compactMap { Self.reading($0.data, focus: metric) }
            HStack(alignment: .bottom, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    amount(figure, data: lead.data, namesPeriod: lead.period == nil)
                    if let shown = lead.period { periodButtons(shown: shown) }
                }
                .fixedSize()
                if let trend {
                    UsageSparkline(data: trend, barsOnly: true,
                                   totals: others.map(\.phrase).joined(separator: " · "))
                } else {
                    Spacer(minLength: 0)
                    if lead.period == nil, let last = others.last {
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

    private func periodButtons(shown: CardPeriod) -> some View {
        HStack(spacing: 2) {
            ForEach(CardPeriod.allCases) { option in
                if let entry = spend.first(where: { $0.period == option }) {
                    let isShown = option == shown
                    Button {
                        models.dismiss()
                        withAnimation(Motion.spring) { period = option }
                    } label: {
                        Text(option.shortTitle)
                            .font(.system(size: density.supportingPointSize - 1, weight: isShown ? .semibold : .regular))
                            .foregroundStyle(isShown ? .primary : .secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .disabled(!Self.isReported(entry))
                    .opacity(Self.isReported(entry) ? 1 : 0.4)
                    .accessibilityLabel("\(providerName): \(option.title)")
                    .accessibilityAddTraits(isShown ? .isSelected : [])
                }
            }
        }
        // The first label lines up with the amount; its padding only widens the click area.
        .padding(.leading, -5)
    }

    private func amount(_ figure: String, data: WidgetData, namesPeriod: Bool) -> some View {
        Button {
            models.dismiss()
            withAnimation(Motion.spring) { metric = metric.other }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(figure)
                    .font(.system(size: density == .compact ? 21 : 24, weight: .light))
                    .tracking(-0.7)
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .figureTransition()
                HStack(spacing: 3) {
                    if namesPeriod {
                        Text(data.title.lowercased())
                            .font(.system(size: density.supportingPointSize - 1))
                    }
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
        .accessibilityLabel("\(providerName): \(Self.spokenFigure(data, focus: metric))")
        .accessibilityHint("Swaps focus to \(metric.other.title)")
    }
}
