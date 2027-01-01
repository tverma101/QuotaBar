import Foundation

/// The dates are those of the plotted column, including a short first week.
/// Nil means the full report. Hovering never produces a period.
struct HistoryReportPeriod: Equatable, Sendable {
    let end: Date
    let days: Int
    let title: String
    /// The picked column, or nil for a whole range.
    let column: Date?

    init?(range: HistoryTimelineRange, bucket: HistoryTokenTimeline.Bucket?, through: Date,
          weekly: Bool, calendar: Calendar) {
        column = bucket?.date
        if let bucket {
            end = bucket.end
            days = 1 + (calendar.dateComponents([.day], from: bucket.date, to: end).day ?? 0)
            title = bucket.label(calendar: calendar, isWeekly: weekly)
        } else if let count = range.days {
            end = through
            days = count
            title = range.captionTitle
        } else {
            return nil
        }
    }
}

struct HistoryModelFilter: Equatable, Sendable {
    let family: String
    let slug: String
}

/// Immutable lookup for the exact input used by this report. A click reads one
/// to seven calendar days, independent of how many years are retained. No log
/// files, credentials, or additional copies of receipts are involved.
final class HistoryReportIndex: Equatable, Sendable {
    typealias Input = HistoryDashboardAggregator.Input

    private struct Offsets: Sendable {
        var days: [Int] = []
        var models: [Int] = []
    }

    let revision = UUID()
    private let input: Input
    private let offsets: [String: [String: Offsets]]

    init(_ input: Input) {
        self.input = input
        var providers: [String: [String: Offsets]] = [:]
        for id in input.enabledProviderIDs {
            guard let history = input.historyByProviderID[id] else { continue }
            var dates: [String: Offsets] = [:]
            for (position, day) in history.series.daily.enumerated() {
                dates[day.date, default: Offsets()].days.append(position)
            }
            for (position, day) in (history.modelUsage?.daily ?? []).enumerated() {
                dates[day.date, default: Offsets()].models.append(position)
            }
            providers[id] = dates
        }
        offsets = providers
    }

    static func == (lhs: HistoryReportIndex, rhs: HistoryReportIndex) -> Bool {
        lhs === rhs || lhs.input == rhs.input
    }

    @concurrent
    func prepare(period: HistoryReportPeriod? = nil, model: HistoryModelFilter? = nil,
                 now: Date, calendar: Calendar) async -> HistoryReport? {
        var selected = input
        let keys = period.map { UsageHistoryWindow.dayKeys(through: $0.end, count: $0.days, calendar: calendar).sorted() }
        if let model {
            selected.enabledProviderIDs = input.enabledProviderIDs.filter { ProviderAccountID.family(of: $0) == model.family }
        }
        selected.historyByProviderID = [:]
        for id in selected.enabledProviderIDs {
            guard !Task.isCancelled else { return nil }
            guard var history = input.historyByProviderID[id] else { continue }
            if let keys, let dates = offsets[id] {
                let retained = keys.compactMap { dates[$0] }
                let daily = history.series.daily
                let models = history.modelUsage?.daily ?? []
                history.series.daily = retained.flatMap { $0.days }.map { daily[$0] }
                history.modelUsage?.daily = retained.flatMap { $0.models }.map { models[$0] }
            }
            if let model {
                history = Self.project(history, onto: model)
            }
            selected.historyByProviderID[id] = history
        }
        return HistoryDashboardAggregator.buildReport(
            selected, now: now, calendar: calendar, range: .allTime, includeIndex: period == nil,
            shouldCancel: { Task.isCancelled }
        )
    }

    /// Model costs come only from the model entry. A provider's billing amount,
    /// unknown-model warning, or API estimate cannot be assigned pro rata.
    private static func project(_ history: ProviderUsageHistory, onto filter: HistoryModelFilter) -> ProviderUsageHistory {
        let target = filter.slug.lowercased()
        let unsafeDays = Set(history.series.daily.lazy.filter {
            $0.hasUnexplainedIncompleteCost == true || $0.costUSD.map { !$0.isFinite || $0 < 0 } == true
        }.map(\.date))
        var days: [DailyUsageEntry] = []
        var details: [DailyModelUsageEntry] = []
        for day in history.modelUsage?.daily ?? [] {
            let models = day.models.filter { $0.model.lowercased() == target }
            guard !models.isEmpty else { continue }
            details.append(DailyModelUsageEntry(date: day.date, models: models))
            for entry in models {
                let unsafe = unsafeDays.contains(day.date)
                days.append(DailyUsageEntry(
                    date: day.date, totalTokens: entry.totalTokens, costUSD: unsafe ? nil : entry.costUSD,
                    costIsComplete: !unsafe && !entry.hasIncompleteCost,
                    hasUnexplainedIncompleteCost: unsafe, tokenCountSaturated: entry.tokenCountSaturated
                ))
            }
        }
        return ProviderUsageHistory(
            series: DailyUsageSeries(daily: days), modelUsage: ModelUsageSeries(daily: details),
            partialDays: history.partialDays, estimatedCostDays: history.estimatedCostDays
        )
    }
}
