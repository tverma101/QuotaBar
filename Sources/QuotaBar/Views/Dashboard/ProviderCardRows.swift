import SwiftUI

/// A placed widget paired with its resolved descriptor and data, so row assembly happens once per render.
/// Keyed off the `PlacedWidget` so `ForEach` identity follows the widget.
struct ResolvedMetricRow: Identifiable {
    let widget: PlacedWidget
    let descriptor: WidgetDescriptor
    let data: WidgetData
    var id: PlacedWidget.ID { widget.id }
}

/// One line, or one tile, of a provider's card.
enum ProviderCardRow: Identifiable {
    /// Today's amount beside the usage trend. Always first, wherever Customize places those metrics.
    case tokens(spend: [ResolvedMetricRow], trend: ResolvedMetricRow?)
    /// A limit sharing its line with up to `columns` limits, fewer when their names need the room.
    case limit(ResolvedMetricRow, columns: Int)
    case metric(ResolvedMetricRow)
    case divider

    var id: String {
        switch self {
        case .tokens: "token-line"
        // The raw descriptor id is unique here: the other ids can't collide with "provider.metric".
        case .limit(let row, _), .metric(let row): row.descriptor.id
        case .divider: "expanded-divider"
        }
    }

    static func isTokenMetric(_ descriptor: WidgetDescriptor) -> Bool {
        descriptor.isSpendTile || descriptor.sample.isChart
    }

    /// The token line, or nil when no period has an amount and the metrics should stay ordinary rows.
    static func tokenLine(_ rows: [ResolvedMetricRow]) -> ProviderCardRow? {
        let spend = rows.filter(\.descriptor.isSpendTile)
        guard ProviderTokenLine.leadIndex(in: spend.map(\.data)) != nil else { return nil }
        return .tokens(spend: spend, trend: rows.first { $0.data.isChart && $0.data.hasData })
    }

    /// Limits first, side by side, then everything that needs a full line.
    static func section(_ rows: [ResolvedMetricRow]) -> [ProviderCardRow] {
        let limits = rows.filter { LimitTile.fits($0.data) }
        let columns = columns(for: limits.count, showsPace: limits.contains(where: \.data.alwaysShowPacing))
        return limits.map { .limit($0, columns: columns) }
            + rows.filter { !LimitTile.fits($0.data) }.map(ProviderCardRow.metric)
    }

    /// One limit takes the line, two or four pair up, and the rest go three across. Pace copy needs
    /// the wider pair.
    static func columns(for count: Int, showsPace: Bool) -> Int {
        switch count {
        case ...1: 1
        case 2, 4: 2
        default: showsPace ? 2 : 3
        }
    }
}

/// Stacks a card's rows, setting neighboring limits side by side. A line takes fewer limits when one of them
/// would be cut short, and its limits always fill it, so no name is truncated and no gap is left. One flat container rather than a grid
/// inside a stack, so a limit dragged past the More line keeps its identity and its drag.
struct ProviderCardLayout: Layout {
    /// The most limits that share a line with this one; zero is an ordinary full-width row.
    struct Columns: LayoutValueKey {
        static let defaultValue = 0
    }

    let inset: CGFloat
    var columnSpacing: CGFloat = 14
    var lineSpacing: CGFloat = 9
    /// Above and below a run of limits.
    var runPadding: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        return CGSize(width: width, height: frames(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> (frames: [CGRect], height: CGFloat) {
        var frames: [CGRect] = []
        var y: CGFloat = 0
        while frames.count < subviews.count {
            let columns = subviews[frames.count][Columns.self]
            guard columns > 0 else {
                let height = subviews[frames.count].sizeThatFits(.init(width: width, height: nil)).height
                frames.append(CGRect(x: 0, y: y, width: width, height: height))
                y += height
                continue
            }
            let end = (frames.count..<subviews.count).first { subviews[$0][Columns.self] == 0 } ?? subviews.count
            y += runPadding
            while frames.count < end {
                var count = min(columns, end - frames.count)
                while count > 1, (0..<count).contains(where: {
                    subviews[frames.count + $0].sizeThatFits(.unspecified).width > widthForTiles(count, in: width)
                }) { count -= 1 }
                let tileWidth = widthForTiles(count, in: width)
                let line = frames.count..<(frames.count + count)
                let height = line.map {
                    subviews[$0].sizeThatFits(.init(width: tileWidth, height: nil)).height
                }.max() ?? 0
                for column in 0..<line.count {
                    frames.append(CGRect(x: inset + CGFloat(column) * (tileWidth + columnSpacing), y: y,
                                         width: tileWidth, height: height))
                }
                y += height + (frames.count < end ? lineSpacing : runPadding)
            }
        }
        return (frames, y)
    }

    private func widthForTiles(_ count: Int, in width: CGFloat) -> CGFloat {
        max(0, (width - 2 * inset - columnSpacing * CGFloat(count - 1)) / CGFloat(count))
    }
}
