import Foundation

/// The spend card's chart: every counted provider added together, covering exactly the period the card is
/// showing, so the bars break down the total beside them.
struct SpendTrend: Equatable, Sendable {
    var points: [MetricChartPoint] = []
    /// Names the last bar on the axis.
    var endLabel = ""
    /// Bars that have begun. Fewer than `points` only for today, whose remaining hours are still to come.
    var elapsed = 0

    /// The first day or hour drawn, for the axis; a grouped bar's own label names its whole range.
    var startLabel: String {
        points.first?.label.components(separatedBy: TotalSpendTrend.rangeSeparator).first ?? ""
    }

    /// The bar under a pointer resting `fraction` of the way across; nil over hours still to come.
    func index(at fraction: Double) -> Int? {
        guard !points.isEmpty else { return nil }
        let index = min(max(Int(fraction * Double(points.count)), 0), points.count - 1)
        return index < elapsed ? index : nil
    }
}

enum TotalSpendTrend {
    /// Longer periods group neighbouring days, so a bar never gets too thin to see.
    static let maximumBars = 30

    /// A single day is drawn hour by hour, a longer period day by day.
    static func chart(
        _ histories: [ProviderUsageHistory], now: Date,
        selection: SpendPeriodSettings.Selection = .init(preset: .month)
    ) -> SpendTrend {
        if selection.days == 1 {
            return hourly(histories, now: now, daysAgo: selection.preset == .yesterday ? 1 : 0)
        }
        let days = dayCount(histories, now: now, selection: selection)
        // Every series covers the same calendar days, so days line up by position.
        let daily = histories
            .map { SpendTileMapper.trendPoints($0.series, now: now, partialDays: $0.partialDays ?? [], days: days) }
            .filter { !$0.isEmpty }
            .reduce([]) { total, series in
                total.isEmpty ? series : zip(total, series).map { adding($0, $1) }
            }
        let points = grouped(daily)
        return SpendTrend(points: points, endLabel: "Today", elapsed: points.count)
    }

    /// One bar per hour from midnight to midnight, so the shape of the day keeps its place as it fills in.
    private static func hourly(_ histories: [ProviderUsageHistory], now: Date, daysAgo: Int) -> SpendTrend {
        let calendar = Calendar.current
        guard let date = calendar.date(byAdding: .day, value: -daysAgo, to: now),
              let day = calendar.dateInterval(of: .day, for: date) else { return SpendTrend() }
        let key = DailyUsageAccumulator.dayKey(from: date)
        var usage = HourlyUsage()
        for hours in histories.lazy.flatMap(\.series.daily).filter({ $0.date == key }).compactMap(\.hours) {
            usage.add(hours)
        }
        // 23 or 25 hours when the clocks change.
        let points = (0..<Int(day.duration / 3600)).map { hour in
            let amount = usage.byHour[hour]
            return MetricChartPoint(
                value: Double(amount?.tokens ?? 0),
                label: TimeFormatSetting.current.shortHour(day.start.addingTimeInterval(Double(hour) * 3600)),
                costUSD: amount.map(\.costUSD) ?? 0,
                costIsLowerBound: amount?.costIsComplete == false ? true : nil
            )
        }
        let begun = Int(now.timeIntervalSince(day.start) / 3600) + 1
        return SpendTrend(points: points, endLabel: points.last?.label ?? "", elapsed: min(points.count, begun))
    }

    /// Custom periods reach back ten years; stop at the first saved day instead of drawing empty years.
    private static func dayCount(
        _ histories: [ProviderUsageHistory], now: Date, selection: SpendPeriodSettings.Selection
    ) -> Int {
        let month = UsageHistoryWindow.totalDays
        guard selection.days > 1 else { return month }
        guard selection.days > month else { return selection.days }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        guard let key = histories.lazy.flatMap(\.series.daily).map(\.date).filter(ProviderParse.hasISODayShape).min(),
              let oldest = HistoryDashboardAggregator.parseDay(key, calendar: calendar),
              let recorded = calendar.dateComponents([.day], from: oldest, to: today).day
        else { return selection.days }
        return min(selection.days, max(month, recorded + 1))
    }

    /// Groups from today backwards, so the newest bar always spans a full group.
    private static func grouped(_ daily: [MetricChartPoint]) -> [MetricChartPoint] {
        guard daily.count > maximumBars else { return daily }
        let size = (daily.count + maximumBars - 1) / maximumBars
        return stride(from: daily.count, to: 0, by: -size).reversed().map { end in
            let group = daily[max(0, end - size)..<end]
            var bar = group.dropFirst().reduce(group[group.startIndex]) { adding($0, $1) }
            if let last = group.last, group.count > 1 { bar.label += rangeSeparator + last.label }
            return bar
        }
    }

    static let rangeSeparator = " – "

    /// A bar's amount without its unit, short enough to sit under the chart. A dash means no reliable price.
    static func amount(_ point: MetricChartPoint, in metric: TotalSpendMetric) -> String {
        metric == .cost ? point.asCostPoint.readout : MetricFormatter.number(point.value, kind: .count, style: .row)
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

/// Reuses the trend while the histories, the period, the hour and the clock style stay the same.
final class TotalSpendTrendCache {
    private var histories: [ProviderUsageHistory]?
    private var selection: SpendPeriodSettings.Selection?
    private var hour: DateInterval?
    private var timeFormat: TimeFormatSetting?
    private var value = SpendTrend()

    func chart(
        _ histories: [ProviderUsageHistory], now: Date, selection: SpendPeriodSettings.Selection
    ) -> SpendTrend {
        let hour = Calendar.current.dateInterval(of: .hour, for: now)
        let timeFormat = TimeFormatSetting.current
        if hour != self.hour || timeFormat != self.timeFormat || selection != self.selection
            || histories != self.histories {
            value = TotalSpendTrend.chart(histories, now: now, selection: selection)
            self.histories = histories
            self.selection = selection
            self.hour = hour
            self.timeFormat = timeFormat
        }
        return value
    }
}
