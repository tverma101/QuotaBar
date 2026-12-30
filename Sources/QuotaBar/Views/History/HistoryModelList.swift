import SwiftUI

/// Keep the row's route disambiguation when the filter reduces the list to one
/// model. The index still receives only the original provider and model IDs.
struct HistoryModelSelection {
    let filter: HistoryModelFilter
    let automaticName: String
}

/// A card's models: one split bar for their token shares, then a line per model whose dot matches its
/// piece of the bar. Long lists collapse behind a button.
struct HistoryModelList: View {
    let rows: [HistoryModelRow]
    let density: DensitySetting
    /// Leads each line; the other metric sits after it.
    let metric: TotalSpendMetric
    var onModel: ((HistoryModelSelection) -> Void)?

    @AppStorage(UsagePresentationSettings.historyModelLimitKey)
    private var modelLimit = UsagePresentationSettings.historyModelLimit
    @AppStorage(UsagePresentationSettings.fullModelIDsKey) private var showFullIDs = false
    @AppStorage(ModelNameSetting.key) private var modelNameData = Data()
    @State private var showsAll = false
    private static let gap: CGFloat = 2

    var body: some View {
        let limit = modelLimit.rawValue
        let shares = HistoryModelShares(rows: rows, namedCount: limit)
        let family = ProviderAccountID.family(of: rows.first?.providerID ?? "")
        let preferred = ModelNameSetting.read(modelNameData, source: family)
        let labels = showFullIDs ? [:] : UsageModelLabel.labels(for: rows.map(\.slug), preferred: preferred)
        VStack(alignment: .leading, spacing: 9) {
            if shares.pieces.count > 1 {
                bar(shares.pieces, namedCount: limit)
            }
            ForEach(Array(rows.prefix(showsAll ? rows.count : limit).enumerated()), id: \.element.id) { index, row in
                let label = labels[row.slug] ?? row.slug
                let color = shares.pieces.count > 1 ? Self.color(rank: index, namedCount: limit) : nil
                if let onModel {
                    Button {
                        var defaults = preferred
                        defaults[row.slug] = nil
                        let automatic = UsageModelLabel.labels(for: rows.map(\.slug), preferred: defaults)
                        onModel(HistoryModelSelection(
                            filter: HistoryModelFilter(family: family, slug: row.slug),
                            automaticName: automatic[row.slug] ?? row.slug
                        ))
                    } label: {
                        line(row, label: label, color: color).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Filter history by this model")
                } else {
                    line(row, label: label, color: color)
                }
            }
            if rows.count > limit {
                expandButton
            }
        }
    }

    private func bar(_ pieces: [HistoryModelShares.Piece], namedCount: Int) -> some View {
        GeometryReader { proxy in
            let usable = max(0, proxy.size.width - Self.gap * CGFloat(pieces.count - 1))
            HStack(spacing: Self.gap) {
                ForEach(pieces) { piece in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Self.color(rank: piece.rank, namedCount: namedCount))
                        .frame(width: usable * piece.share)
                }
            }
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }

    private func line(_ row: HistoryModelRow, label: String, color: Color?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let color {
                Circle().fill(color).frame(width: 7, height: 7)
            }
            Text(label)
                .font(.system(size: density.supportingPointSize))
                .lineLimit(2)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            amount(row, metric)
                .font(.system(size: density.supportingPointSize, weight: .semibold))
                .foregroundStyle(metric == .cost && row.cost == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                .fixedSize()
            amount(row, metric.other)
                .font(.system(size: density.supportingPointSize - 1))
                .foregroundStyle(.secondary)
                .fixedSize()
                .frame(width: 54, alignment: .trailing)
        }
        .monospacedDigit()
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func amount(_ row: HistoryModelRow, _ metric: TotalSpendMetric) -> some View {
        switch metric {
        case .cost:
            Text(HistoryFormat.cost(row.cost, isPartial: row.hasIncompleteCost))
        case .tokens:
            Text(HistoryFormat.compactTokens(row.tokens, saturated: row.tokenCountSaturated))
                .accessibilityLabel(HistoryFormat.tokens(row.tokens, saturated: row.tokenCountSaturated))
        }
    }

    private var expandButton: some View {
        Button {
            withAnimation(Motion.spring) { showsAll.toggle() }
        } label: {
            HStack(spacing: 4) {
                Text(showsAll ? "Show Fewer Models" : "Show All \(rows.count) Models")
                Image(systemName: "chevron.down")
                    .rotationEffect(.degrees(showsAll ? 180 : 0))
            }
            .font(.system(size: density.supportingPointSize - 1, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Two blues, then greys; every model past the named ones shares the faintest grey.
    private static func color(rank: Int, namedCount: Int) -> Color {
        switch rank < namedCount ? rank : 4 {
        case 0: Theme.activityMark
        case 1: Color(nsColor: .adaptive(light: 0x7DB5FF, dark: 0x7DB2FF))
        case 2: Color(nsColor: .adaptive(light: 0x7C8088, dark: 0x9A9FA8))
        case 3: Color(nsColor: .adaptive(light: 0xAEB1B7, dark: 0x5C6069))
        default: Color(nsColor: .adaptive(light: 0xD6D7DA, dark: 0x383B41))
        }
    }
}

/// How a card's tokens split across its models: a piece for each of the first few rows, in row order,
/// and one for everything after them.
struct HistoryModelShares: Equatable {
    /// A tiny model next to a dominant one still shows a sliver.
    static let minimumShare = 0.015

    struct Piece: Identifiable, Equatable {
        /// The row's position, or `namedCount` for the rest.
        let rank: Int
        /// Fraction of the bar; the pieces add up to 1.
        let share: Double
        var id: Int { rank }
    }

    let pieces: [Piece]

    init(rows: [HistoryModelRow], namedCount: Int = UsagePresentationSettings.historyModelLimit.rawValue) {
        // Summed as doubles: a saturated count sits at `Int.max`.
        var tokens = rows.prefix(namedCount).map { Double($0.tokens) }
        tokens.append(rows.dropFirst(namedCount).reduce(0) { $0 + Double($1.tokens) })
        let total = tokens.reduce(0, +)
        let floored = tokens.enumerated().filter { $0.element > 0 }.map {
            (rank: $0.offset, share: max($0.element / total, Self.minimumShare))
        }
        let sum = floored.reduce(0) { $0 + $1.share }
        pieces = floored.map { Piece(rank: $0.rank, share: $0.share / sum) }
    }
}
