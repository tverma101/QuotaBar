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
        /// The same replies timed over their writing alone, when the wait before it was estimated.
        let writing: GenerationSpeedTotals?
        /// The median reply's rate, when there are enough replies to have one. Estimated replies
        /// count by their output, since a short one's timing is mostly the wait.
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
        /// Whether speeds leave out an estimated wait.
        var isEstimated: Bool { writing != nil }
        var rate: Double? { (writing ?? totals).rate }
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

    private static func median(_ replies: [GenerationSpeedCurve.Reply], minimumSamples: Int) -> Double? {
        replies.count >= minimumSamples ? GenerationSpeedCurve.typicalRate(replies) : nil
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

        let points = reading.points ?? []
        let pointModels = reading.pointModels ?? []
        let estimated = Set((reading.writing ?? [:]).keys)
        let modelEstimated = pointModels.map { estimated.contains($0) }
        let fallbackEstimated = estimated.contains("")
        var replies: [String: [GenerationSpeedCurve.Reply]] = [:]
        var allReplies: [GenerationSpeedCurve.Reply] = []
        var pointTotals: [String: GenerationSpeedTotals] = [:]
        var writing: [String: GenerationSpeedTotals] = [:]
        var previous = GenerationSpeedTotals()
        var previousModels: [String: GenerationSpeedTotals] = [:]
        allReplies.reserveCapacity(points.count)
        for point in points where point.outputTokens > 0 && point.durationMs > 0 {
            let finished = point.finishedAt
            let validModel = pointModels.indices.contains(point.model)
            let name = validModel ? pointModels[point.model] : ""
            let isEstimated = validModel ? modelEstimated[point.model] : fallbackEstimated
            if range.contains(finished) {
                let reply = GenerationSpeedCurve.Reply(
                    finishedAt: finished,
                    rate: Double(point.outputTokens) * 1000 / Double(max(1, point.writingMs)),
                    seconds: Double(point.durationMs) / 1000,
                    weight: isEstimated ? Double(point.outputTokens) : 1
                )
                allReplies.append(reply)
                replies[name, default: []].append(reply)
                // Fixed periods already have exact per-model totals from the scanner.
                if bucket == nil { pointTotals[name, default: .init()].add(point.totals) }
                if isEstimated { writing[name, default: .init()].add(point.writing) }
            } else if previousRange?.contains(finished) == true {
                previous.add(point.totals)
                previousModels[name, default: .init()].add(isEstimated ? point.writing : point.totals)
            }
        }
        if bucket == .today {
            // The scan's own bucket, except where the comparison is between writing speeds.
            previousModels = reading.models.yesterday.merging(previousModels.filter { estimated.contains($0.key) }) { $1 }
        }

        func model(_ id: String, totals: GenerationSpeedTotals, displayName: String?) -> Model {
            let own = replies[id] ?? []
            return Model(
                id: id,
                totals: totals,
                writing: writing[id],
                medianRate: Self.median(own, minimumSamples: Self.modelMinimumSamples),
                previousRate: id.isEmpty ? nil : previousModels[id].flatMap {
                    $0.samples >= Self.comparisonMinimumSamples ? $0.rate : nil
                },
                displayName: displayName,
                curve: GenerationSpeedCurve(replies: own, range: range)
            )
        }
        if let bucket {
            totals = reading.totals(for: bucket)
            models = reading.models(for: bucket).map { model($0.id, totals: $0.totals, displayName: $0.displayName) }
        } else {
            // A range with no matching bucket is folded from its own timed responses.
            totals = pointTotals.values.reduce(into: GenerationSpeedTotals()) { $0.add($1) }
            let names = UsageModelLabel.labels(for: pointTotals.keys, preferred: reading.modelDisplayNames)
            models = pointTotals.map { model($0.key, totals: $0.value, displayName: names[$0.key]) }
                .sorted { left, right in
                    if left.id.isEmpty != right.id.isEmpty { return right.id.isEmpty }
                    if left.totals.samples != right.totals.samples { return left.totals.samples > right.totals.samples }
                    return left.id < right.id
                }
        }
        medianRate = Self.median(allReplies, minimumSamples: Self.sourceMinimumSamples)
        if bucket == .today {
            previousRate = reading.yesterday.samples >= Self.comparisonMinimumSamples ? reading.yesterday.rate : nil
        } else {
            previousRate = previous.samples >= Self.comparisonMinimumSamples ? previous.rate : nil
        }
    }
}

extension GenerationSpeedReport.Section {
    /// The dashboard provider mark for a built-in source; tools without one use a terminal glyph.
    var iconSource: IconSource? {
        if let linkedProvider { return linkedProvider.icon }
        guard case .standard(let source) = id, source != .zcode else { return nil }
        return source.dashboardProviderID.map(IconSource.providerMark)
    }

    /// Whether a speed taken from the whole recorded time counts waiting as well as writing.
    var timesWaiting: Bool {
        guard case .standard(let source) = id else { return false }
        return source.timesWaiting
    }

    var timing: String {
        switch id {
        case .standard(let source): source.timing
        case .custom: "Timed from the first output token to completion using local receipts."
        case .provider: "No local generation timing is available."
        }
    }
}
