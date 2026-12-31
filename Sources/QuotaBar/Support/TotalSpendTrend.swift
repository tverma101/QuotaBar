import Foundation

/// The last 30 days of every counted provider added into one daily series, for the spend card's chart.
enum TotalSpendTrend {
    static func points(_ histories: [ProviderUsageHistory], now: Date) -> [MetricChartPoint] {
        // Every series covers the same calendar days, so days line up by position.
        histories.map { SpendTileMapper.trendPoints($0.series, now: now, partialDays: $0.partialDays ?? []) }
            .filter { !$0.isEmpty }
            .reduce([]) { total, series in
                total.isEmpty ? series : zip(total, series).map(adding)
            }
    }

    private static func adding(_ a: MetricChartPoint, _ b: MetricChartPoint) -> MetricChartPoint {
        let tokens = a.value + b.value
        let costs = [a.costUSD, b.costUSD].compactMap { $0 }
        // A day one provider couldn't price is still worth showing, as a lower bound.
        let isLowerBound = a.costIsLowerBound == true || b.costIsLowerBound == true || costs.count == 1
        return .init(value: tokens, label: a.label, costUSD: costs.isEmpty ? nil : costs.reduce(0, +),
                     costIsLowerBound: isLowerBound ? true : nil)
    }
}

/// Reuses the trend while the histories and the day stay the same.
final class TotalSpendTrendCache {
    private var histories: [ProviderUsageHistory]?
    private var day = ""
    private var value: [MetricChartPoint] = []

    func points(_ histories: [ProviderUsageHistory], now: Date) -> [MetricChartPoint] {
        let day = DailyUsageAccumulator.dayKey(from: now)
        if day != self.day || histories != self.histories {
            value = TotalSpendTrend.points(histories, now: now)
            self.histories = histories
            self.day = day
        }
        return value
    }
}
