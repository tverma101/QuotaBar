import SwiftUI

/// One provider's bars on its History card: the same columns as the chart above, in a single color.
/// A picked day or week stays bright while the others dim.
struct HistoryCardTrend: Equatable {
    struct Column: Equatable {
        let label: String
        let value: Double
        let isSelected: Bool
    }

    let columns: [Column]
    /// What the bars measure. Tokens stand in when the provider has no dollars in the range.
    let metric: TotalSpendMetric
    let isWeekly: Bool

    /// Nil when there is nothing to compare: one column, or no usage in the range.
    init?(timeline: HistoryTokenTimeline, providerID: String, focus: TotalSpendMetric,
          selected: Date?, calendar: Calendar) {
        let family = ProviderAccountID.family(of: providerID)
        let metric = timeline.total.amount(of: family, metric: focus) > 0 ? focus : focus.other
        guard timeline.buckets.count > 1, timeline.total.amount(of: family, metric: metric) > 0 else { return nil }
        self.metric = metric
        isWeekly = timeline.isWeekly
        columns = timeline.buckets.map {
            Column(label: $0.label(calendar: calendar, isWeekly: timeline.isWeekly),
                   value: $0.amount(of: family, metric: metric),
                   isSelected: selected == nil || $0.id == selected)
        }
    }

    var peak: Column? { columns.max { $0.value < $1.value } }

    /// A bar's share of the full height. Small days keep a visible bar.
    func height(of column: Column) -> Double {
        guard column.value > 0, let peak = peak?.value, peak > 0 else { return 0 }
        return max(0.18, column.value / peak)
    }

    var accessibilityLabel: String {
        let unit = isWeekly ? "Weekly" : "Daily"
        guard let peak else { return "\(unit) \(metric.title)" }
        let amount = switch metric {
        case .cost: HistoryFormat.cost(peak.value, isPartial: false)
        case .tokens: "\(HistoryFormat.compact(peak.value)) tokens"
        }
        return "\(unit) \(metric.title): peak \(amount), \(peak.label)"
    }
}

/// Drawn on one canvas, so ten cards of ninety days stay ten views.
struct HistoryCardTrendView: View {
    let trend: HistoryCardTrend
    let height: CGFloat

    private static let maxBarWidth: CGFloat = 10
    /// Days without usage keep a stub, so gaps still read as days.
    private static let stub: CGFloat = 2

    var body: some View {
        Canvas { context, size in
            let peakHeights = trend.columns.map { trend.height(of: $0) }
            let step = min(size.width / CGFloat(trend.columns.count), Self.maxBarWidth)
            let gap = min(1, step * 0.25)
            let start = size.width - step * CGFloat(trend.columns.count)
            for (index, column) in trend.columns.enumerated() {
                let barHeight = max(Self.stub, size.height * peakHeights[index])
                let bar = CGRect(x: start + step * CGFloat(index), y: size.height - barHeight,
                                 width: step - gap, height: barHeight)
                context.fill(Path(bar), with: .color(Theme.activityMark.opacity(column.isSelected ? 1 : 0.35)))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel(trend.accessibilityLabel)
    }
}
