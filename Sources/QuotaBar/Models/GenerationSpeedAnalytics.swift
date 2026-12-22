import Foundation

/// Spread of per-response rates: the typical response and the fastest tenth.
struct GenerationSpeedDistribution: Equatable, Sendable {
    let p10: Double
    let median: Double
    let p90: Double

    init?(rates: [Double], minimumSamples: Int) {
        guard rates.count >= max(1, minimumSamples) else { return nil }
        let sorted = rates.sorted()
        func percentile(_ fraction: Double) -> Double {
            let position = fraction * Double(sorted.count - 1)
            let lower = Int(position.rounded(.down))
            let upper = min(lower + 1, sorted.count - 1)
            let weight = position - Double(lower)
            return sorted[lower] * (1 - weight) + sorted[upper] * weight
        }
        p10 = percentile(0.1)
        median = percentile(0.5)
        p90 = percentile(0.9)
    }
}

/// One source's speed for a period, built from the scan's timed responses: the headline rate and its
/// change against the period before, the spread of per-response rates, a trend, and each model.
struct GenerationSpeedAnalytics: Sendable {
    static let sourceMinimumSamples = 5
    static let modelMinimumSamples = 3
    /// The earlier period needs this many responses before a change is shown.
    static let comparisonMinimumSamples = 3

    struct Model: Identifiable, Sendable {
        /// The wire key: empty when unattributed, tab-prefixed for a requested (not served) model.
        let id: String
        let totals: GenerationSpeedTotals
        let distribution: GenerationSpeedDistribution?
        let previousRate: Double?
        let displayName: String?

        var change: Double? {
            guard let rate, let previousRate, previousRate > 0 else { return nil }
            return rate / previousRate - 1
        }

        var isRequested: Bool { id.hasPrefix("\t") }
        var name: String {
            displayName ?? (id.isEmpty ? "Unattributed"
                : GenerationSpeedReading.Model.shortened(isRequested ? String(id.dropFirst()) : id))
        }
        var rate: Double? { totals.rate }
    }

    struct TrendPoint: Identifiable, Sendable {
        let id: Date
        var totals = GenerationSpeedTotals()
        var rate: Double? { totals.rate }
    }

    let totals: GenerationSpeedTotals
    let distribution: GenerationSpeedDistribution?
    let models: [Model]
    let trend: [TrendPoint]
    let previousRate: Double?
    /// Writing speed with start-up and prompt reading separated out, when the source needs it.
    /// A period with too few calls for its own fit uses the 7-day one (`streamingSpansWeek`).
    let streaming: GenerationSpeedReading.StreamingEstimate?
    let streamingSpansWeek: Bool

    var rate: Double? { totals.rate }

    /// Fractional change against the previous period, when both sides have a rate.
    var change: Double? {
        guard let rate, let previousRate, previousRate > 0 else { return nil }
        return rate / previousRate - 1
    }

    var hasResponses: Bool { totals.samples > 0 }

    init(reading: GenerationSpeedReading, period: GenerationSpeedPeriod, now: Date, calendar: Calendar = .current) {
        let today = calendar.startOfDay(for: now)
        let day = { (offset: Int) in calendar.date(byAdding: .day, value: offset, to: today) ?? today }
        let range: Range<Date>
        switch period {
        case .today:
            range = today..<max(today, now).addingTimeInterval(0.001)
        case .yesterday:
            range = day(-1)..<today
        case .week:
            range = day(-6)..<max(today, now).addingTimeInterval(0.001)
        }
        self.init(reading: reading, range: range, byHour: period != .week, bucket: period, now: now, calendar: calendar)
    }

    /// A configurable period: any trailing day count, folded from the scan's timed responses.
    init(reading: GenerationSpeedReading, selection: SpendPeriodSettings.Selection, now: Date, calendar: Calendar = .current) {
        self.init(
            reading: reading,
            range: selection.dateRange(through: now, calendar: calendar),
            byHour: selection.days == 1,
            bucket: selection.matchingBucket,
            now: now,
            calendar: calendar
        )
    }

    private init(
        reading: GenerationSpeedReading,
        range: Range<Date>,
        byHour: Bool,
        bucket: GenerationSpeedPeriod?,
        now: Date,
        calendar: Calendar
    ) {
        let previousRange: Range<Date>? = byHour
            ? calendar.date(byAdding: .day, value: -1, to: range.lowerBound).map { $0..<range.lowerBound }
            : nil

        let slots = Self.trendSlots(range: range, byHour: byHour, calendar: calendar)
        var trend = slots.map { TrendPoint(id: $0) }
        var allRates: [Double] = []
        var modelRates: [Int: [Double]] = [:]
        var previous = GenerationSpeedTotals()
        var previousModelTotals: [String: GenerationSpeedTotals] = [:]
        let points = reading.points ?? []
        let pointModels = reading.pointModels ?? []
        allRates.reserveCapacity(points.count)
        for point in points where point.outputTokens > 0 && point.durationMs > 0 {
            let finished = point.finishedAt
            if range.contains(finished) {
                let rate = Double(point.outputTokens) * 1000 / Double(max(1, point.durationMs))
                allRates.append(rate)
                modelRates[point.model, default: []].append(rate)
                if let slot = Self.slotIndex(for: finished, in: slots) { trend[slot].totals.add(point.totals) }
            } else if previousRange?.contains(finished) == true {
                previous.add(point.totals)
                if pointModels.indices.contains(point.model) {
                    previousModelTotals[pointModels[point.model], default: .init()].add(point.totals)
                }
            }
        }

        var ratesByName: [String: [Double]] = [:]
        for (index, rates) in modelRates where pointModels.indices.contains(index) {
            ratesByName[pointModels[index], default: []].append(contentsOf: rates)
        }

        if let bucket {
            if bucket == .today { previousModelTotals = reading.models.yesterday }
            totals = reading.totals(for: bucket)
            models = reading.models(for: bucket).map { model in
                let prior = previousModelTotals[model.id]
                return Model(
                    id: model.id,
                    totals: model.totals,
                    distribution: GenerationSpeedDistribution(rates: ratesByName[model.id] ?? [],
                                                              minimumSamples: Self.modelMinimumSamples),
                    previousRate: model.id.isEmpty ? nil : prior.flatMap {
                        $0.samples >= Self.comparisonMinimumSamples ? $0.rate : nil
                    },
                    displayName: model.displayName
                )
            }
        } else {
            // A range with no matching bucket is folded from its own timed responses.
            var totalsByName: [String: GenerationSpeedTotals] = [:]
            for point in points where range.contains(point.finishedAt) {
                let name = pointModels.indices.contains(point.model) ? pointModels[point.model] : ""
                totalsByName[name, default: .init()].add(point.totals)
            }
            totals = totalsByName.values.reduce(into: GenerationSpeedTotals()) { $0.add($1) }
            models = totalsByName.map { id, totals in
                Model(
                    id: id,
                    totals: totals,
                    distribution: GenerationSpeedDistribution(rates: ratesByName[id] ?? [],
                                                              minimumSamples: Self.modelMinimumSamples),
                    previousRate: id.isEmpty ? nil : previousModelTotals[id].flatMap {
                        $0.samples >= Self.comparisonMinimumSamples ? $0.rate : nil
                    },
                    displayName: reading.modelDisplayNames?[id]
                )
            }
            .sorted { left, right in
                if left.id.isEmpty != right.id.isEmpty { return right.id.isEmpty }
                if left.totals.samples != right.totals.samples { return left.totals.samples > right.totals.samples }
                return left.id < right.id
            }
        }
        distribution = GenerationSpeedDistribution(rates: allRates, minimumSamples: Self.sourceMinimumSamples)
        self.trend = trend.contains(where: { $0.totals.samples > 0 }) ? trend : []
        let own = bucket.flatMap { reading.streaming(for: $0) }
        streaming = own ?? reading.streaming(for: .week)
        streamingSpansWeek = bucket == .week || (own == nil && streaming != nil)
        if bucket == .today {
            previousRate = reading.yesterday.samples >= Self.comparisonMinimumSamples ? reading.yesterday.rate : nil
        } else {
            previousRate = previous.samples >= Self.comparisonMinimumSamples ? previous.rate : nil
        }
    }

    /// Hour slots for a single day, day slots for up to a month, week slots beyond that.
    private static func trendSlots(range: Range<Date>, byHour: Bool, calendar: Calendar) -> [Date] {
        let days = calendar.dateComponents([.day], from: range.lowerBound, to: range.upperBound).day ?? 1
        let component: Calendar.Component = byHour ? .hour : (days <= 31 ? .day : .weekOfYear)
        let limit = byHour || days <= 31 ? 32 : 26
        var slots: [Date] = []
        var cursor = range.lowerBound
        while cursor < range.upperBound, slots.count < limit {
            slots.append(cursor)
            guard let next = calendar.date(byAdding: component, value: 1, to: cursor), next > cursor else { break }
            cursor = next
        }
        return slots
    }

    /// The last slot that starts at or before the date (slots are sorted).
    private static func slotIndex(for date: Date, in slots: [Date]) -> Int? {
        var low = 0
        var high = slots.count - 1
        var found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if slots[mid] <= date {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }
}

extension GenerationSpeedReport.Section {
    /// The dashboard provider mark for a built-in source; tools without one use a terminal glyph.
    var iconProviderID: String? {
        guard case .standard(let source) = id, source != .zcode else { return nil }
        return source.dashboardProviderID
    }

    var timing: String {
        switch id {
        case .standard(let source): source.timing
        case .custom: "Timed from the timings the tool reported."
        }
    }
}
