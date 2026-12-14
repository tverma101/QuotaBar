import Foundation

struct HistoryTokenSeries: Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    var tokensByDay: [String: Int] = [:]
    /// Day keys whose count clipped at `Int.max` (a saturated source day, or a family-day sum that
    /// overflowed while folding accounts). Any span containing one is a lower bound, shown with `≥`.
    var saturatedDays: Set<String> = []
    /// Displayable dollars per day (provider-recorded, or imputed at public API rates): the same
    /// per-day figure the period cards total. Drives the card's Cost view.
    var costByDay: [String: Double] = [:]
    /// Days whose cost is incomplete (unpriced usage, an active session, an overflow). A span
    /// containing one shows its known subtotal as a lower bound.
    var incompleteCostDays: Set<String> = []
    /// Days whose dollars were imputed rather than recorded by the provider.
    var estimatedCostDays: Set<String> = []
}

enum HistoryTimelineRange: String, CaseIterable, Sendable {
    case month = "30 Days"
    case quarter = "90 Days"
    case all = "All Time"

    var days: Int? {
        switch self {
        case .month: 30
        case .quarter: 90
        case .all: nil
        }
    }

    /// The caption shown under the chart when the whole range (not one bucket) is selected.
    var captionTitle: String {
        switch self {
        case .month: "Last 30 Days"
        case .quarter: "Last 90 Days"
        case .all: "All Time"
        }
    }
}

/// What the History card totals: the dashboard card's metric menu, minus the dashboard-only
/// Cost/MTok and Token Speed entries. Listed in the dashboard menu's order.
enum HistoryTimelineMetric: String, CaseIterable, Identifiable {
    case cost
    case tokens

    var id: String { rawValue }

    var spendMetric: TotalSpendMetric { self == .cost ? .cost : .tokens }
    var title: String { spendMetric.title }
}

struct HistoryTokenTimeline: Sendable {
    struct Bucket: Identifiable, Sendable {
        let date: Date
        var end: Date
        var tokensByProvider: [String: Int] = [:]
        /// Providers whose token count in this bucket is a lower bound: a saturated day inside it, or
        /// a bucket sum that itself clipped at `Int.max`.
        var saturatedProviders: Set<String> = []
        var costByProvider: [String: Double] = [:]
        /// Providers whose dollars in this bucket are a known subtotal (some day's cost incomplete).
        var incompleteCostProviders: Set<String> = []
        var estimatedCostProviders: Set<String> = []
        var id: Date { date }

        var totalTokens: Int {
            tokensByProvider.values.reduce(0) { ProviderParse.addingSaturating($0, $1) }
        }

        var totalCost: Double {
            costByProvider.values.reduce(0, +)
        }

        /// The bucket's token total and whether it is a lower bound: a provider's own count is, or the
        /// cross-provider sum clipped at `Int.max`.
        var tokenTotal: (value: Int, isLowerBound: Bool) {
            var sum = 0
            var clipped = false
            for tokens in tokensByProvider.values {
                if sum > Int.max - tokens { clipped = true }
                sum = ProviderParse.addingSaturating(sum, tokens)
            }
            return (sum, clipped || isSaturated)
        }

        var isSaturated: Bool { !saturatedProviders.isEmpty }
        var hasIncompleteCost: Bool { !incompleteCostProviders.isEmpty }
        var hasEstimatedCost: Bool { !estimatedCostProviders.isEmpty }

        func amount(of providerID: String, metric: HistoryTimelineMetric) -> Double {
            switch metric {
            case .tokens: Double(tokensByProvider[providerID, default: 0])
            case .cost: costByProvider[providerID, default: 0]
            }
        }

        /// "Dec 11" for a day bucket, "Dec 5 – Dec 11" for a weekly one.
        func label(calendar: Calendar, isWeekly: Bool) -> String {
            let start = HistoryTokenTimeline.dayLabel(date, calendar: calendar)
            guard isWeekly else { return start }
            let finish = HistoryTokenTimeline.dayLabel(end, calendar: calendar)
            return start == finish ? start : "\(start) – \(finish)"
        }
    }

    let buckets: [Bucket]
    let providers: [HistoryTokenSeries]
    let isWeekly: Bool
    /// The whole span folded into one bucket: per-provider totals and their lower-bound flags.
    let total: Bucket

    @concurrent
    static func prepareRanges(
        series: [HistoryTokenSeries], through now: Date, calendar: Calendar
    ) async -> [HistoryTimelineRange: Self]? {
        var timelines: [HistoryTimelineRange: Self] = [:]
        for range in HistoryTimelineRange.allCases {
            guard !Task.isCancelled else { return nil }
            timelines[range] = Self(series: series, through: now, range: range, calendar: calendar)
        }
        return Task.isCancelled ? nil : timelines
    }

    init(series: [HistoryTokenSeries], through now: Date, range: HistoryTimelineRange, calendar: Calendar) {
        let calendar = UsageHistoryWindow.gregorianCalendar(for: calendar)
        let today = calendar.startOfDay(for: now)
        let todayKey = DailyUsageAccumulator.dayKey(from: today, calendar: calendar)
        let firstKey = series.lazy
            .flatMap { Array($0.tokensByDay.keys) + Array($0.costByDay.keys) }
            .filter { $0 <= todayKey }
            .min()
        let first = firstKey.flatMap { UsageHistoryWindow.date(forDayKey: $0, calendar: calendar) } ?? today
        let start = range.days.flatMap { calendar.date(byAdding: .day, value: 1 - $0, to: today) } ?? first
        let length = calendar.dateComponents([.day], from: start, to: today).day ?? 0
        // Weekly columns only for All Time, once it reaches 90 days (inclusive). The fixed ranges stay
        // daily, so 90 Days is always ninety columns.
        isWeekly = range == .all && length + 1 >= 90
        var output: [Bucket] = []
        var total = Bucket(date: start, end: today)
        let size = isWeekly ? 7 : 1
        // Anchor weekly buckets at the right edge so the newest point uses seven full calendar days.
        var offset = 0
        while offset <= length {
            let width = offset == 0 ? (length % size) + 1 : size
            guard let date = calendar.date(byAdding: .day, value: offset, to: start) else { break }
            var bucket = Bucket(date: date, end: date)
            for index in offset..<(offset + width) {
                guard let day = calendar.date(byAdding: .day, value: index, to: start) else { break }
                bucket.end = day
                let key = DailyUsageAccumulator.dayKey(from: day, calendar: calendar)
                for provider in series {
                    if let tokens = provider.tokensByDay[key], tokens > 0 {
                        let saturated = provider.saturatedDays.contains(key)
                        Self.add(tokens, saturated: saturated, for: provider.id, to: &bucket)
                        Self.add(tokens, saturated: saturated, for: provider.id, to: &total)
                    }
                    let incomplete = provider.incompleteCostDays.contains(key)
                    if let cost = provider.costByDay[key] {
                        let estimated = provider.estimatedCostDays.contains(key)
                        Self.add(cost, incomplete: incomplete, estimated: estimated, for: provider.id, to: &bucket)
                        Self.add(cost, incomplete: incomplete, estimated: estimated, for: provider.id, to: &total)
                    } else if incomplete {
                        bucket.incompleteCostProviders.insert(provider.id)
                        total.incompleteCostProviders.insert(provider.id)
                    }
                }
            }
            output.append(bucket)
            offset += width
        }
        buckets = output
        self.total = total
        providers = series.filter { total.tokensByProvider[$0.id] != nil || total.costByProvider[$0.id] != nil }
            .sorted {
                let left = total.tokensByProvider[$0.id, default: 0]
                let right = total.tokensByProvider[$1.id, default: 0]
                return left == right ? $0.id < $1.id : left > right
            }
    }

    /// Adds a day's tokens, flagging the provider as a lower bound when the day was saturated or
    /// when this sum itself clips at `Int.max`.
    private static func add(_ tokens: Int, saturated: Bool, for providerID: String, to bucket: inout Bucket) {
        let prior = bucket.tokensByProvider[providerID, default: 0]
        if saturated || prior > Int.max - tokens {
            bucket.saturatedProviders.insert(providerID)
        }
        bucket.tokensByProvider[providerID] = ProviderParse.addingSaturating(prior, tokens)
    }

    /// Adds a day's dollars. A sum that stops being finite keeps the known subtotal and marks it
    /// incomplete, like the report's own period totals.
    private static func add(_ cost: Double, incomplete: Bool, estimated: Bool, for providerID: String,
                            to bucket: inout Bucket) {
        if incomplete { bucket.incompleteCostProviders.insert(providerID) }
        if estimated { bucket.estimatedCostProviders.insert(providerID) }
        let next = bucket.costByProvider[providerID, default: 0] + cost
        if next.isFinite {
            bucket.costByProvider[providerID] = next
        } else {
            bucket.incompleteCostProviders.insert(providerID)
        }
    }

    /// Where a bucket's column starts on the chart. Weekly columns are all seven days wide, so a
    /// partial oldest week draws as a full column instead of a sliver; its height already says it
    /// holds fewer days.
    func columnStart(of bucket: Bucket, calendar: Calendar) -> Date {
        guard isWeekly else { return bucket.date }
        return calendar.date(byAdding: .day, value: -6, to: bucket.end) ?? bucket.date
    }

    /// Where a bucket's column ends: the start of the day after its last day.
    func columnEnd(of bucket: Bucket, calendar: Calendar) -> Date {
        calendar.date(byAdding: .day, value: 1, to: bucket.end) ?? bucket.end
    }

    /// The bucket whose column is under `date`, clamped to the first or last column outside them.
    func bucket(at date: Date, calendar: Calendar) -> Bucket? {
        guard !buckets.isEmpty else { return nil }
        var lower = 0
        var upper = buckets.count - 1
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if date < columnEnd(of: buckets[middle], calendar: calendar) {
                upper = middle
            } else {
                lower = middle + 1
            }
        }
        return buckets[lower]
    }

    static func dayLabel(_ date: Date, calendar: Calendar) -> String {
        var style = Date.FormatStyle().month(.abbreviated).day()
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    /// The dashboard card's projection for one bucket — or, with `nil`, for the whole span. Slices
    /// are ranked by the shown amounts (largest first, name as the tiebreak, like
    /// `TotalSpend.projection`). Tokens count a span's saturated days as a lower bound; Cost shows
    /// each known subtotal and marks it a lower bound when any of its days is incomplete.
    func projection(for bucket: Bucket? = nil, metric: HistoryTimelineMetric = .tokens) -> TotalSpendProjection {
        let span = bucket.flatMap { candidate in buckets.first { $0.id == candidate.id } } ?? total
        let contributions: [(series: HistoryTokenSeries, amount: Double, lowerBound: Bool, estimated: Bool)]
        contributions = providers.compactMap { series in
            switch metric {
            case .tokens:
                let tokens = span.tokensByProvider[series.id, default: 0]
                guard tokens > 0 else { return nil }
                return (series, Double(tokens), span.saturatedProviders.contains(series.id), false)
            case .cost:
                guard let cost = span.costByProvider[series.id], cost > 0 else { return nil }
                return (series, cost, span.incompleteCostProviders.contains(series.id),
                        span.estimatedCostProviders.contains(series.id))
            }
        }
        let ranked = contributions.sorted(by: { lhs, rhs in
            if lhs.amount != rhs.amount { return lhs.amount > rhs.amount }
            let byName = lhs.series.name.localizedStandardCompare(rhs.series.name)
            return byName == .orderedAscending || (byName == .orderedSame && lhs.series.id < rhs.series.id)
        })
        let lowerBound: Bool
        let incompleteCost: Bool
        switch metric {
        case .tokens:
            lowerBound = ranked.contains { $0.lowerBound }
            incompleteCost = false
        case .cost:
            // A provider with usage but no known price is missing from the slices entirely, so the
            // span's total is a lower bound too.
            incompleteCost = span.hasIncompleteCost
            lowerBound = incompleteCost
        }
        return TotalSpendProjection(
            metric: metric.spendMetric,
            slices: ranked.map { contribution in
                TotalSpendProjectedSlice(
                    provider: Provider(id: contribution.series.id, displayName: contribution.series.name,
                                       icon: .providerMark(contribution.series.id)),
                    displayAmount: contribution.amount,
                    displayAmountIsLowerBound: contribution.lowerBound,
                    estimated: contribution.estimated
                )
            },
            centerValue: ranked.reduce(0.0) { $0 + $1.amount },
            isEstimated: ranked.contains { $0.estimated },
            hasIncompleteCost: incompleteCost,
            hasPartialData: lowerBound,
            centerValueIsLowerBound: lowerBound,
            hasActiveSessionData: false,
            hasSaturatedTokenData: metric == .tokens && lowerBound
        )
    }
}
