import Foundation

/// One of the three Speed period segments. Each slot's meaning is configurable, mirroring the
/// Total Spend card's period control (press and hold a segment).
enum GenerationSpeedPeriodSlot: Int, CaseIterable, Identifiable, Sendable {
    case first, middle, last

    var id: Self { self }
}

/// The three configurable Speed periods, persisted as JSON in UserDefaults.
struct GenerationSpeedPeriodSettings: Codable, Equatable, Sendable {
    static let key = "quotabar.tps.periodSettings"
    static let slotKey = "quotabar.tps.periodSlot"
    /// Where the single selected period lived before the segments became configurable.
    static let legacyPeriodKey = "quotabar.tps.period"
    /// Long ranges read more local history; keep the scan bounded and responsive.
    static let maxDays = 90

    var first = SpendPeriodSettings.Selection(preset: .today)
    var middle = SpendPeriodSettings.Selection(preset: .yesterday)
    var last = SpendPeriodSettings.Selection(preset: .week)

    subscript(slot: GenerationSpeedPeriodSlot) -> SpendPeriodSettings.Selection {
        get {
            let value = switch slot {
            case .first: first
            case .middle: middle
            case .last: last
            }
            // A decoded value skips the setter's clamp; keep the displayed period inside the
            // scan bound even if stored defaults were edited or written by a newer version.
            var clamped = value
            clamped.customDays = min(max(value.customDays, SpendPeriodSettings.Selection.dayRange.lowerBound), Self.maxDays)
            return clamped
        }
        set {
            var value = newValue
            value.customDays = min(max(value.customDays, SpendPeriodSettings.Selection.dayRange.lowerBound), Self.maxDays)
            switch slot {
            case .first: first = value
            case .middle: middle = value
            case .last: last = value
            }
        }
    }

    /// The widest configured period, clamped to the scan bound; never less than the original week.
    var historyDays: Int {
        max(7, min(Self.maxDays, max(first.days, middle.days, last.days)))
    }

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
            ?? Self()
    }

    func data() -> Data {
        (try? JSONEncoder().encode(self)) ?? Data()
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(data(), forKey: Self.key)
    }

    static func selectedSlot(_ defaults: UserDefaults) -> GenerationSpeedPeriodSlot {
        if defaults.object(forKey: slotKey) != nil {
            return GenerationSpeedPeriodSlot(rawValue: defaults.integer(forKey: slotKey)) ?? .first
        }
        switch defaults.string(forKey: legacyPeriodKey) {
        case "Yesterday": return .middle
        case "7 Days": return .last
        default: return .first
        }
    }

    /// Maps the pre-slot selected period onto its segment once.
    static func migrateLegacySlot(_ defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: slotKey) == nil,
              defaults.string(forKey: legacyPeriodKey) != nil else { return }
        defaults.set(selectedSlot(defaults).rawValue, forKey: slotKey)
    }
}

extension SpendPeriodSettings.Selection {
    /// The trailing window ending now (or at the start of today for Yesterday), covering whole days.
    func dateRange(through now: Date, calendar: Calendar = .current) -> Range<Date> {
        let isYesterday = preset == .yesterday
        let end = isYesterday ? calendar.startOfDay(for: now) : now
        let lastDay = isYesterday ? (calendar.date(byAdding: .day, value: -1, to: end) ?? end) : end
        let startDay = calendar.startOfDay(for: lastDay)
        let start = calendar.date(byAdding: .day, value: -(days - 1), to: startDay) ?? startDay
        let upper = isYesterday ? max(start, end) : max(start, end).addingTimeInterval(0.001)
        return start..<upper
    }

    /// The fixed bucket with the same meaning, when the selection covers exactly that window.
    var matchingBucket: GenerationSpeedPeriod? {
        switch days {
        case 1: preset == .yesterday ? .yesterday : .today
        case 7: .week
        default: nil
        }
    }

    /// Whether the source recorded any timed response inside the selection.
    func hasSamples(in reading: GenerationSpeedReading, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        if let bucket = matchingBucket { return reading.totals(for: bucket).samples > 0 }
        guard let points = reading.points else { return false }
        let range = dateRange(through: now, calendar: calendar)
        return points.contains { $0.outputTokens > 0 && $0.durationMs > 0 && range.contains($0.finishedAt) }
    }

    /// What the change badge compares against. Only single-day periods have a comparable neighbor.
    var previousLabel: String? {
        guard days == 1 else { return nil }
        return preset == .yesterday ? "Day Before" : "Yesterday"
    }
}
