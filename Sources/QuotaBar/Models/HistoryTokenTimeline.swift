import Foundation

struct HistoryTokenSeries: Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    var tokensByDay: [String: Int] = [:]
}

enum HistoryTimelineRange: String, CaseIterable {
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
}

struct HistoryTokenTimeline {
    struct Bucket: Identifiable {
        let date: Date
        var end: Date
        var tokensByProvider: [String: Int]
        var id: Date { date }
    }

    let buckets: [Bucket]
    let providers: [HistoryTokenSeries]
    let isWeekly: Bool

    init(series: [HistoryTokenSeries], through now: Date, range: HistoryTimelineRange, calendar: Calendar) {
        let today = calendar.startOfDay(for: now)
        let todayKey = DailyUsageAccumulator.dayKey(from: today, calendar: calendar)
        let firstKey = series.lazy.flatMap { $0.tokensByDay.keys }.filter { $0 <= todayKey }.min()
        let first = firstKey.flatMap { key -> Date? in
            let parts = key.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        } ?? today
        let start = range.days.flatMap { calendar.date(byAdding: .day, value: 1 - $0, to: today) } ?? first
        let length = calendar.dateComponents([.day], from: start, to: today).day ?? 0
        isWeekly = length >= 90
        var output: [Bucket] = []
        var totals: [String: Int] = [:]
        let size = isWeekly ? 7 : 1
        // Anchor weekly buckets at the right edge so the newest point uses seven full calendar days.
        var offset = 0
        while offset <= length {
            let width = offset == 0 ? (length % size) + 1 : size
            guard let date = calendar.date(byAdding: .day, value: offset, to: start) else { break }
            var bucket = Bucket(date: date, end: date, tokensByProvider: [:])
            for index in offset..<(offset + width) {
                guard let day = calendar.date(byAdding: .day, value: index, to: start) else { break }
                bucket.end = day
                let key = DailyUsageAccumulator.dayKey(from: day, calendar: calendar)
                for provider in series {
                    guard let tokens = provider.tokensByDay[key], tokens > 0 else { continue }
                    bucket.tokensByProvider[provider.id] = ProviderParse.addingSaturating(bucket.tokensByProvider[provider.id, default: 0], tokens)
                    totals[provider.id] = ProviderParse.addingSaturating(totals[provider.id, default: 0], tokens)
                }
            }
            output.append(bucket)
            offset += width
        }
        buckets = output
        providers = series.filter { totals[$0.id] != nil }.sorted {
            let left = totals[$0.id, default: 0]
            let right = totals[$1.id, default: 0]
            return left == right ? $0.id < $1.id : left > right
        }
    }
}
