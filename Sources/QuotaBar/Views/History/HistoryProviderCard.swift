import SwiftUI

/// One provider's selected range: its API-equivalent cost and share of the total, then each model in
/// that range with a bar sized to its tokens. Long model lists collapse behind a button.
struct HistoryProviderCard: View {
    let section: HistoryProviderSection
    /// The selected range's cost across every provider, for this provider's share.
    let periodCost: Double?
    let density: DensitySetting
    var range: HistoryDateRange = .recent
    /// Whether the period total behind `periodCost` is itself a priced subtotal. A share of
    /// two lower bounds reads as an exact percent, so it is suppressed when either side is
    /// incomplete instead of printed as a precise "N% of cost".
    var periodCostIsIncomplete: Bool = false

    /// Whether the provider is currently turned off or removed, so its card shows an "Off" badge.
    var isProviderOff: Bool = false
    /// Removes a turned-off or removed provider's saved usage from All Time History and Total Spend.
    var onRemoveFromAllTime: (() -> Void)? = nil

    @Environment(LayoutStore.self) private var layout
    @State private var showsAllModels = false
    private static let collapsedModelCount = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if section.hasIncompleteCost {
                Text("Some usage couldn’t be priced, so this is a minimum.")
                    .font(.system(size: density.supportingPointSize - 2))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !section.rows.isEmpty {
                Divider()
                if range == .allTime {
                    Text("Models (All Time)")
                        .font(.system(size: density.supportingPointSize - 1, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                modelList
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
        .contextMenu {
            if let onRemoveFromAllTime {
                Button("Remove from All Time", systemImage: "trash", role: .destructive) {
                    onRemoveFromAllTime()
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 8) {
                if let icon = layout.provider(id: section.providerID)?.icon {
                    ProviderIcon(source: icon, inset: 0.04)
                        .frame(width: density.headerIconSize, height: density.headerIconSize)
                }
                AccountNameText(
                    text: section.displayName,
                    font: .system(size: density.headerPointSize, weight: .semibold),
                    foregroundStyle: AnyShapeStyle(.primary)
                )
                .lineLimit(1)
                if isProviderOff {
                    ProviderPlanBadge(plan: "Off")
                }
                Spacer(minLength: 8)
                Text(HistoryFormat.cost(section.cost, isPartial: section.hasIncompleteCost))
                    .font(.system(size: density.headerPointSize, weight: .bold))
                    .foregroundStyle(section.cost == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                    .monospacedDigit()
                    .fixedSize()
                if let onRemoveFromAllTime {
                    Menu {
                        Button("Remove from All Time", systemImage: "trash", role: .destructive) {
                            onRemoveFromAllTime()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: density.supportingPointSize, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .accessibilityLabel("Actions for \(section.displayName)")
                }
            }
            HStack(spacing: 4) {
                Text(HistoryFormat.tokens(section.tokens, saturated: section.tokenCountSaturated))
                if let share {
                    Text("·")
                    Text(range == .allTime ? "\(share) of all-time cost" : "\(share) of 30-day cost")
                }
            }
            .font(.system(size: density.supportingPointSize - 1))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
        }
        .accessibilityElement(children: onRemoveFromAllTime == nil ? .combine : .contain)
    }

    /// "42%", only when there is more than one provider's cost to share and both amounts are
    /// complete — a share computed from lower-bound subtotals would present an estimate as exact.
    private var share: String? {
        guard !section.hasIncompleteCost, !periodCostIsIncomplete,
              let cost = section.cost, let periodCost, periodCost > 0, cost < periodCost * 0.9995 else { return nil }
        let fraction = cost / periodCost
        return fraction < 0.01 ? "<1%" : fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    private var modelList: some View {
        let largest = section.rows.map(\.tokens).max() ?? 0
        let visible = showsAllModels ? section.rows : Array(section.rows.prefix(Self.collapsedModelCount))
        return VStack(alignment: .leading, spacing: 9) {
            ForEach(visible) { row in
                HistoryModelRowView(row: row, largestTokens: largest, density: density)
            }
            if section.rows.count > Self.collapsedModelCount {
                Button {
                    withAnimation(Motion.spring) { showsAllModels.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(showsAllModels ? "Show Fewer Models" : "Show All \(section.rows.count) Models")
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

/// A model's name and cost, with a bar sized to its tokens against the busiest model in the card.
private struct HistoryModelRowView: View {
    let row: HistoryModelRow
    let largestTokens: Int
    let density: DensitySetting

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(row.slug)
                    .font(.system(size: density.supportingPointSize))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(HistoryFormat.cost(row.cost, isPartial: row.hasIncompleteCost))
                    .font(.system(size: density.supportingPointSize, weight: .semibold))
                    .foregroundStyle(row.cost == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                    .monospacedDigit()
                    .fixedSize()
            }
            HStack(spacing: 8) {
                GeometryReader { proxy in
                    // The dashboard's line-meter look: a hairline track with a thin filled line.
                    Capsule().fill(Theme.meterTrack)
                        .frame(height: LineMeter.lineHeight)
                        .overlay(alignment: .leading) {
                            if row.tokens > 0, largestTokens > 0 {
                                Capsule()
                                    .fill(Theme.activityMark)
                                    .frame(width: max(LineMeter.lineHeight,
                                                      proxy.size.width * CGFloat(row.tokens) / CGFloat(largestTokens)))
                            }
                        }
                        .frame(maxHeight: .infinity)
                }
                .frame(height: 6)
                Text(HistoryFormat.tokens(row.tokens, saturated: row.tokenCountSaturated))
                    .font(.system(size: density.supportingPointSize - 2))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .combine)
    }
}
