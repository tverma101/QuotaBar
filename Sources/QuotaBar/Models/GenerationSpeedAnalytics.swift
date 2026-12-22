import Foundation

/// One source's speed for a period, built from the scan's timed responses: the headline rate and its
/// change against the period before, the typical (median) reply, and each model with its curve over time.
struct GenerationSpeedAnalytics: Sendable {
    static let sourceMinimumSamples = 5
    static let modelMinimumSamples = 3
    /// The earlier period needs this many responses before a change is shown.
    static let comparisonMinimumSamples = 3

    struct Model: Identifiable, Sendable {
        /// The wire key: empty when unattributed, tab-prefixed for a requested (not served) model.
        let id: String
        let totals: GenerationSpeedTotals
        /// The median reply's rate, when there are enough replies to have one.
        let medianRate: Double?
        let previousRate: Double?
        let displayName: String?
        let curve: GenerationSpeedCurve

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
        /// The rate a row shows: the median, which a few odd replies can't skew, or the average of too few.
        var typicalRate: Double? { medianRate ?? rate }

        func value(_ focus: GenerationSpeedFocus) -> Double? {
            focus == .speed ? typicalRate : totals.averageSeconds
        }
    }

    let totals: GenerationSpeedTotals
    let medianRate: Double?
    let models: [Model]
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

    /// The model a card shows: the picked one while it has replies, otherwise the first: the most
    /// used, with unnamed replies last.
    func model(picked id: String?) -> Model? {
        models.first { $0.id == id } ?? models.first
    }

    var hasResponses: Bool { totals.samples > 0 }

    private static func median(_ rates: [Double], minimumSamples: Int) -> Double? {
        rates.count >= minimumSamples ? GenerationSpeedCurve.median(rates) : nil
    }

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

        var repliesByName: [String: [GenerationSpeedCurve.Reply]] = [:]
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
                let name = pointModels.indices.contains(point.model) ? pointModels[point.model] : ""
                repliesByName[name, default: []].append(.init(finishedAt: finished, rate: rate, seconds: Double(point.durationMs) / 1000))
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
                    medianRate: Self.median(ratesByName[model.id] ?? [], minimumSamples: Self.modelMinimumSamples),
                    previousRate: model.id.isEmpty ? nil : prior.flatMap {
                        $0.samples >= Self.comparisonMinimumSamples ? $0.rate : nil
                    },
                    displayName: model.displayName,
                    curve: GenerationSpeedCurve(replies: repliesByName[model.id] ?? [], range: range)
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
                    medianRate: Self.median(ratesByName[id] ?? [], minimumSamples: Self.modelMinimumSamples),
                    previousRate: id.isEmpty ? nil : previousModelTotals[id].flatMap {
                        $0.samples >= Self.comparisonMinimumSamples ? $0.rate : nil
                    },
                    displayName: reading.modelDisplayNames?[id],
                    curve: GenerationSpeedCurve(replies: repliesByName[id] ?? [], range: range)
                )
            }
            .sorted { left, right in
                if left.id.isEmpty != right.id.isEmpty { return right.id.isEmpty }
                if left.totals.samples != right.totals.samples { return left.totals.samples > right.totals.samples }
                return left.id < right.id
            }
        }
        medianRate = Self.median(allRates, minimumSamples: Self.sourceMinimumSamples)
        let own = bucket.flatMap { reading.streaming(for: $0) }
        streaming = own ?? reading.streaming(for: .week)
        streamingSpansWeek = bucket == .week || (own == nil && streaming != nil)
        if bucket == .today {
            previousRate = reading.yesterday.samples >= Self.comparisonMinimumSamples ? reading.yesterday.rate : nil
        } else {
            previousRate = previous.samples >= Self.comparisonMinimumSamples ? previous.rate : nil
        }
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
