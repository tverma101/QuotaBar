import Foundation

/// How one day's usage was spread over the day, for charting a single day. Keyed by whole hours since the
/// day began, which stays correct on days that gain or lose an hour.
///
/// Best effort: a source that only knows the day places nothing here, so the hours can add up to less than
/// the day's total. The day's total is always the figure to show.
struct HourlyUsage: Hashable, Sendable, Codable {
    struct Amount: Hashable, Sendable, Codable {
        var tokens: Int
        /// Priced dollars, or nil when nothing in the hour has a price.
        var costUSD: Double?
        /// False when some of the hour's tokens have no price, so `costUSD` is a lower bound.
        var costIsComplete: Bool
    }

    private(set) var byHour: [Int: Amount] = [:]

    mutating func add(_ amount: Amount, hour: Int) {
        guard amount.tokens > 0 || (amount.costUSD ?? 0) > 0 else { return }
        guard var total = byHour[hour] else {
            byHour[hour] = amount
            return
        }
        total.tokens = ProviderParse.addingSaturating(total.tokens, amount.tokens)
        if let cost = amount.costUSD {
            let sum = (total.costUSD ?? 0) + cost
            if sum.isFinite { total.costUSD = sum } else { total.costIsComplete = false }
        }
        total.costIsComplete = total.costIsComplete && amount.costIsComplete
        byHour[hour] = total
    }

    mutating func add(_ other: HourlyUsage) {
        for (hour, amount) in other.byHour { add(amount, hour: hour) }
    }

    var tokens: Int { byHour.values.reduce(0) { ProviderParse.addingSaturating($0, $1.tokens) } }
}

extension DailyUsageEntry {
    /// A saved day can outlive the scan that replaces it, but only the scan may know its hours.
    func keepingHours(from scanned: DailyUsageEntry?) -> DailyUsageEntry {
        guard let placed = scanned?.hours, placed.tokens > (hours?.tokens ?? 0) else { return self }
        var day = self
        day.hours = placed
        return day
    }
}

extension LogUsageScan {
    /// True for a reused total from before hours were kept that still covers today or yesterday, so the
    /// source needs one more fold. Only for sources that time every row.
    func lacksHours(now: Date) -> Bool {
        let calendar = Calendar.current
        let yesterday = DailyUsageAccumulator.dayKey(
            from: calendar.date(byAdding: .day, value: -1, to: now) ?? now, calendar: calendar)
        return series.daily.contains { $0.date >= yesterday && $0.totalTokens > 0 && $0.hours == nil }
    }
}

/// Collects hours for the newest days only. Nothing charts an older day by the hour, and a lifetime of
/// hours would bloat every saved history.
struct HourlyUsageAccumulator: Codable, Sendable {
    /// Today and yesterday.
    static let keptDays = 2

    private(set) var byDay: [String: HourlyUsage] = [:]

    /// Whether `day` is still among the newest days seen. Lets callers skip work for older rows.
    func keeps(_ day: String) -> Bool {
        byDay[day] != nil || byDay.count < Self.keptDays || byDay.keys.contains { $0 < day }
    }

    mutating func add(day: String, _ update: (inout HourlyUsage) -> Void) {
        guard keeps(day) else { return }
        update(&byDay[day, default: HourlyUsage()])
        // Day keys are zero-padded `yyyy-MM-dd`, so the smallest key is the oldest day.
        if byDay.count > Self.keptDays, let oldest = byDay.keys.min() { byDay[oldest] = nil }
    }
}
