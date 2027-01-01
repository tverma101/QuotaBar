import SwiftUI

extension TotalSpendMetric {
    /// The unit beside a combined figure.
    var unit: String { self == .cost ? "API cost" : "tokens" }

    func format(_ value: Double, style: MetricFormatter.Style) -> String {
        MetricFormatter.number(value, kind: self == .cost ? .dollars : .count, style: style)
    }
}

/// How a combined figure reads, shared by the dashboard card, Usage History and the share image.
extension TotalSpendProjection {
    var compactTotal: String {
        isEmpty ? "\u{2014}" : lowerBoundMark + metric.format(centerValue, style: .row)
    }

    /// The exact amount and anything that makes it incomplete.
    var exactTotalNote: String {
        isEmpty ? metric.emptyMessage : ([exactTotal] + coverageNotes).joined(separator: " · ")
    }

    var accessibilitySummary: String {
        guard !isEmpty else { return metric.emptyMessage }
        let partial = coverageNotes.isEmpty ? "" : ", " + coverageNotes.joined(separator: "; ")
        let name = metric == .cost ? "Total cost" : "Total tokens"
        return "\(name) \(exactTotal) across \(slices.count) providers\(partial)"
    }

    private var lowerBoundMark: String { centerValueIsLowerBound ? "≥" : "" }
    private var exactTotal: String { lowerBoundMark + metric.format(centerValue, style: .full) }

    private var coverageNotes: [String] {
        guard hasPartialData else { return [] }
        var notes: [String] = []
        if metric == .cost, hasIncompleteCost {
            notes.append("Partial: known dollar subtotals are shown when other cost data is incomplete")
        }
        if hasActiveSessionData { notes.append("Active-session usage can still grow") }
        if metric == .tokens, hasSaturatedTokenData {
            notes.append("Saturated token totals are lower bounds")
        }
        return notes
    }
}

extension TotalSpendProjectedSlice {
    static func compactAmount(_ slice: Self?, metric: TotalSpendMetric) -> String {
        guard let slice else { return "\u{2014}" }
        return (slice.displayAmountIsLowerBound ? "≥" : "") + metric.format(slice.displayAmount, style: .row)
    }
}

extension TotalSpendPalette {
    /// Sorted, not ranked: swapping focus reorders the rows and must not reassign colors.
    static func palette(for pair: TotalSpendPair) -> [String: Color] {
        let ids = pair.rows.map(\.id) + [pair.focused, pair.companion].flatMap {
            $0.accountsByFamily.values.flatMap { $0.map(\.id) }
        }
        return palette(for: Set(ids).sorted())
    }
}

/// Each provider's share of the focused metric, largest first.
struct TotalSpendShareBarView: View {
    let projection: TotalSpendProjection
    let palette: [String: Color]
    let height: CGFloat

    private static let gap: CGFloat = 2

    var body: some View {
        let segments = TotalSpendShareBar.segments(for: projection)
        GeometryReader { proxy in
            let usable = max(0, proxy.size.width - Self.gap * CGFloat(max(segments.count - 1, 0)))
            HStack(spacing: Self.gap) {
                ForEach(segments) { segment in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(palette[segment.providerID] ?? TotalSpendPalette.color(for: segment.providerID))
                        .frame(width: max(2, usable * segment.share))
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// One line per provider in the bar's ranked order: its full name, the focused amount, and beside it the
/// other metric's amount. A family with several accounts opens into one line each.
struct TotalSpendLegend: View {
    let pair: TotalSpendPair
    let palette: [String: Color]
    var allowsAccountDisclosure = true

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @State private var expandedFamilies: Set<String> = []
    /// Families whose hidden account names are showing. One tap reveals the whole family.
    @State private var revealedFamilies: Set<String> = []

    private var spacing: CGFloat { density == .compact ? 6 : 8 }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(pair.rows) { row in
                entries(for: row)
            }
        }
    }

    @ViewBuilder
    private func entries(for row: TotalSpendPair.Row) -> some View {
        if allowsAccountDisclosure, let accounts = pair.accounts(in: row.id) {
            let expanded = expandedFamilies.contains(row.id)
            VStack(alignment: .leading, spacing: spacing) {
                Button {
                    if expanded {
                        expandedFamilies.remove(row.id)
                        revealedFamilies.remove(row.id)
                    } else {
                        expandedFamilies.insert(row.id)
                    }
                } label: {
                    line(row, disclosureExpanded: expanded)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Accounts expanded" : "Accounts collapsed")
                if expanded {
                    let labels = TotalSpendAccountLabels.labels(for: accounts.map(\.provider))
                    ForEach(accounts) { account in
                        line(account, accountLabel: labels[account.id], family: row)
                            .padding(.leading, 16)
                    }
                }
            }
        } else {
            line(row)
        }
    }

    private func revealBinding(_ family: String) -> Binding<Bool> {
        Binding(
            get: { revealedFamilies.contains(family) },
            set: { if $0 { revealedFamilies.insert(family) } else { revealedFamilies.remove(family) } }
        )
    }

    /// `accountLabel` and `family` are set on the rows nested under a family, whose name the row above
    /// already shows.
    private func line(
        _ row: TotalSpendPair.Row,
        disclosureExpanded: Bool? = nil,
        accountLabel: String? = nil,
        family: TotalSpendPair.Row? = nil
    ) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(palette[row.id] ?? TotalSpendPalette.color(for: row.id))
                .frame(width: 8, height: 8)
            AccountNameText(
                text: accountLabel ?? row.provider.displayName,
                font: .system(size: density.supportingPointSize + 0.5),
                foregroundStyle: AnyShapeStyle(.secondary),
                // Keeps both ends readable, so similar long names stay distinguishable.
                truncationMode: accountLabel == nil ? .tail : .middle,
                masksEntireText: accountLabel != nil,
                maskedAccessibilityLabel: "\(family?.provider.displayName ?? "Provider"), account name hidden",
                sharedReveal: family.map { revealBinding($0.id) }
            )
            if let disclosureExpanded {
                Image(systemName: disclosureExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 8)
            // The legend abbreviates (`$7.1K`, `12.4M`); the figure above and its tooltip carry the
            // exact total.
            Text(TotalSpendProjectedSlice.compactAmount(row.focused, metric: pair.focused.metric))
                .font(.system(size: density.supportingPointSize + 0.5))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
            Text(TotalSpendProjectedSlice.compactAmount(row.companion, metric: pair.companion.metric))
                .font(.system(size: density.supportingPointSize - 0.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .frame(width: 58, alignment: .trailing)
        }
    }
}
