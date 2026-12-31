import Foundation

struct SpendPeriodSettings: Codable, Equatable {
    enum Preset: String, CaseIterable, Identifiable, Codable {
        case today = "Today"
        case yesterday = "Yesterday"
        case week = "Last 7 Days"
        case month = "Last 30 Days"
        case custom = "Custom"

        var id: Self { self }

        var displayTitle: String {
            switch self {
            case .week: "7 Days"
            case .month: "30 Days"
            default: rawValue
            }
        }
    }

    struct Selection: Codable, Equatable {
        var preset: Preset
        var customDays = 14

        // Bound the picker to the app's retained local history window.
        static let dayRange = 1...3653

        var days: Int {
            switch preset {
            case .today, .yesterday: 1
            case .week: 7
            case .month: 30
            case .custom: min(max(customDays, Self.dayRange.lowerBound), Self.dayRange.upperBound)
            }
        }

        var legacyLineLabel: String? {
            if preset == .yesterday { return "Yesterday" }
            if days == 1 { return "Today" }
            return days == 30 ? "Last 30 Days" : nil
        }

        var title: String {
            if preset == .yesterday { return "Yesterday" }
            if days == 1 { return "Today" }
            return "\(days) Days"
        }

        var shortTitle: String { title }

        /// Whether both show the same days, however they were picked ("7 Days" or a custom 7).
        func isSamePeriod(as other: Self) -> Bool { title == other.title }

        func dayKeys(through now: Date, calendar: Calendar = .current) -> Set<String> {
            let end = preset == .yesterday ? calendar.date(byAdding: .day, value: -1, to: now) : now
            guard let end else { return [] }
            return UsageHistoryWindow.dayKeys(through: end, count: days, calendar: calendar)
        }
    }

    static let key = "QuotaBar.spendPeriodSettings"
    var first = Selection(preset: .today)
    var middle = Selection(preset: .week)
    var last = Selection(preset: .month)

    /// The choices offered when editing a period, shortest first.
    static let choices: [Selection] = [
        .init(preset: .today), .init(preset: .yesterday), .init(preset: .week),
        .init(preset: .custom, customDays: 14), .init(preset: .month), .init(preset: .custom, customDays: 90)
    ]

    private static var slots: [WritableKeyPath<Self, Selection>] { [\.first, \.middle, \.last] }

    /// Keeps the three periods different. When an edit picks a period another slot already shows, the two
    /// trade places. A repeat with no earlier value to trade, from older settings, becomes an unused default.
    func withoutRepeats(replacing previous: Self? = nil) -> Self {
        var next = self
        if let previous {
            for slot in Self.slots where !next[keyPath: slot].isSamePeriod(as: previous[keyPath: slot]) {
                for other in Self.slots where other != slot
                    && next[keyPath: other].isSamePeriod(as: next[keyPath: slot])
                    && next[keyPath: other] == previous[keyPath: other] {
                    next[keyPath: other] = previous[keyPath: slot]
                }
            }
        }
        for (index, slot) in Self.slots.enumerated()
        where Self.slots[..<index].contains(where: { next[keyPath: $0].isSamePeriod(as: next[keyPath: slot]) }) {
            let shown = Self.slots.map { next[keyPath: $0] }
            let defaults = Self.slots.map { Self()[keyPath: $0] }
            if let unused = defaults.first(where: { candidate in !shown.contains { $0.isSamePeriod(as: candidate) } }) {
                next[keyPath: slot] = unused
            }
        }
        return next
    }

    static func slot(for period: TotalSpendPeriod) -> WritableKeyPath<Self, Selection> {
        switch period {
        case .today: \.first
        case .yesterday: \.middle
        case .last30: \.last
        }
    }

    func selection(for period: TotalSpendPeriod) -> Selection {
        self[keyPath: Self.slot(for: period)]
    }

    func selection(for descriptor: WidgetDescriptor) -> Selection? {
        guard descriptor.isSpendTile, let period = TotalSpendPeriod(rawValue: descriptor.metricLabel) else {
            return nil
        }
        return selection(for: period)
    }

    /// The name shown for a metric. Spend rows are named after the period picked for their slot, so
    /// the "Yesterday" slot reads "7 Days" when it shows a week.
    func title(for descriptor: WidgetDescriptor) -> String {
        selection(for: descriptor)?.title ?? descriptor.title
    }
}
