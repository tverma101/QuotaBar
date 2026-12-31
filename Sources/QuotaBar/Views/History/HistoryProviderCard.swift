import SwiftUI

/// One provider's selected range: its tokens and API cost, led by the metric in focus on the card above,
/// then its models in that range. When several accounts share the card, its name opens each account's own total.
struct HistoryProviderCard: View {
    let section: HistoryProviderSection
    /// The accounts added up in `section`; empty for a single-account card.
    var accounts: [HistoryProviderSection] = []
    /// The selected range's cost across every provider, for this provider's share.
    let periodCost: Double?
    let density: DensitySetting
    var range: HistoryDateRange = .recent
    /// Whether the period total behind `periodCost` is itself a priced subtotal. A share of
    /// two lower bounds reads as an exact percent, so it is suppressed when either side is
    /// incomplete instead of printed as a precise "N% of cost".
    var periodCostIsIncomplete: Bool = false
    var periodTitle: String?
    var onModel: ((HistoryModelSelection) -> Void)?

    @Environment(LayoutStore.self) private var layout
    @AppStorage(TotalSpendSetting.metricKey) private var metric = TotalSpendSetting.metricFallback
    @State var showsAccounts = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if accounts.isEmpty {
                header
            } else {
                Button {
                    withAnimation(Motion.spring) { showsAccounts.toggle() }
                } label: {
                    header.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showsAccounts ? "Accounts expanded" : "Accounts collapsed")
                if showsAccounts { accountList }
            }
            if section.hasIncompleteCost {
                Text("Some usage couldn’t be priced; cost is a minimum.")
                    .font(.system(size: density.supportingPointSize - 2))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !section.rows.isEmpty {
                Divider()
                if range == .allTime {
                    Text("Models (\(periodTitle ?? "All Time"))")
                        .font(.system(size: density.supportingPointSize - 1, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                HistoryModelList(rows: section.rows, density: density, metric: metric, onModel: onModel)
                if let missing = unattributedTokens {
                    Text("\(HistoryFormat.compactTokens(missing, saturated: false)) tokens without model detail")
                        .font(.system(size: density.supportingPointSize - 2))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private var unattributedTokens: Int? {
        guard !section.tokenCountSaturated, !section.rows.contains(where: \.tokenCountSaturated) else { return nil }
        let attributed = section.rows.reduce(0) { ProviderParse.addingSaturating($0, $1.tokens) }
        return section.tokens > attributed ? section.tokens - attributed : nil
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 8) {
                if let icon {
                    ProviderIcon(source: icon, inset: 0.04)
                        .frame(width: density.headerIconSize, height: density.headerIconSize)
                }
                AccountNameText(
                    text: section.displayName,
                    font: .system(size: density.headerPointSize, weight: .semibold),
                    foregroundStyle: AnyShapeStyle(.primary)
                )
                .lineLimit(1)
                if !accounts.isEmpty {
                    Image(systemName: showsAccounts ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 8)
                Text(amount(of: section, metric))
                    .font(.system(size: density.headerPointSize, weight: .bold))
                    .foregroundStyle(amountStyle(of: section, metric))
                    .monospacedDigit()
                    .fixedSize()
            }
            HStack(spacing: 4) {
                Text("\(amount(of: section, metric.other)) \(metric == .cost ? "tokens" : "API cost")")
                if !accounts.isEmpty {
                    Text("·")
                    Text("\(accounts.count) accounts")
                }
                if metric == .cost, let share {
                    Text("·")
                    Text(periodTitle != nil ? "\(share) of selected cost"
                         : range == .allTime ? "\(share) of all-time cost" : "\(share) of 30-day cost")
                }
            }
            .font(.system(size: density.supportingPointSize - 1))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    /// A card standing for several accounts has no account of its own to look an icon up by.
    private var icon: IconSource? {
        layout.provider(id: section.providerID)?.icon
            ?? (accounts.isEmpty ? nil : .providerMark(section.providerID))
    }

    private var accountList: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(accounts) { account in
                HStack(spacing: 8) {
                    AccountNameText(text: account.displayName, font: .system(size: density.supportingPointSize),
                                    foregroundStyle: AnyShapeStyle(.secondary))
                    Spacer(minLength: 8)
                    Text(amount(of: account, metric))
                        .font(.system(size: density.supportingPointSize))
                        .foregroundStyle(amountStyle(of: account, metric))
                        .fixedSize()
                    Text(amount(of: account, metric.other))
                        .font(.system(size: density.supportingPointSize - 1))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .frame(width: 58, alignment: .trailing)
                }
                .monospacedDigit()
            }
        }
        .padding(.leading, 16)
    }

    private func amount(of section: HistoryProviderSection, _ metric: TotalSpendMetric) -> String {
        switch metric {
        case .cost: HistoryFormat.cost(section.cost, isPartial: section.hasIncompleteCost)
        case .tokens: HistoryFormat.compactTokens(section.tokens, saturated: section.tokenCountSaturated)
        }
    }

    private func amountStyle(of section: HistoryProviderSection, _ metric: TotalSpendMetric) -> AnyShapeStyle {
        metric == .cost && section.cost == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary)
    }

    /// "42%", only when there is more than one provider's cost to share and both amounts are
    /// complete — a share computed from lower-bound subtotals would present an estimate as exact.
    private var share: String? {
        guard !section.hasIncompleteCost, !periodCostIsIncomplete,
              let cost = section.cost, let periodCost, periodCost > 0, cost < periodCost * 0.9995 else { return nil }
        let fraction = cost / periodCost
        return fraction < 0.01 ? "<1%" : fraction.formatted(.percent.precision(.fractionLength(0)))
    }
}
