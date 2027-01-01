import SwiftUI

/// The period a provider card's token line shows. Cards always offer these three; the Total Spend card's
/// own periods, and how the user edits them, never change a card.
enum CardPeriod: String, CaseIterable, Identifiable {
    case today, week, month

    var id: Self { self }

    var selection: SpendPeriodSettings.Selection {
        switch self {
        case .today: .init(preset: .today)
        case .week: .init(preset: .week)
        case .month: .init(preset: .month)
        }
    }

    var title: String { selection.title }

    /// The label on the card's period buttons.
    var shortTitle: String {
        switch self {
        case .today: "Today"
        case .week: "7D"
        case .month: "30D"
        }
    }

    /// The period a provider's spend metric fills on its card, or nil for a metric with its own period.
    init?(descriptor: WidgetDescriptor) {
        guard descriptor.isSpendTile, let slot = TotalSpendPeriod(rawValue: descriptor.metricLabel) else { return nil }
        switch slot {
        case .today: self = .today
        case .yesterday: self = .week
        case .last30: self = .month
        }
    }
}

/// The period picked on each provider card, so one card's choice never changes its neighbors. Stored as the
/// period every card starts on, then one `providerID=period` line per card that differs.
struct CardPeriods: RawRepresentable, Equatable {
    static let key = "dashboard.cardPeriods"

    private var shared = CardPeriod.today
    private var picked: [String: CardPeriod] = [:]

    init() {}

    init(rawValue: String) {
        for line in rawValue.split(separator: "\n") {
            guard let split = line.lastIndex(of: "="),
                  let period = CardPeriod(rawValue: String(line[line.index(after: split)...])) else { continue }
            let providerID = String(line[..<split])
            if providerID.isEmpty { shared = period } else { picked[providerID] = period }
        }
    }

    var rawValue: String {
        (["=\(shared.rawValue)"] + picked.map { "\($0.key)=\($0.value.rawValue)" }.sorted()).joined(separator: "\n")
    }

    subscript(providerID: String) -> CardPeriod {
        get { picked[providerID] ?? shared }
        set { picked[providerID] = newValue == shared ? nil : newValue }
    }

    /// Puts every card, including ones added later, on one period.
    mutating func setAll(_ period: CardPeriod) {
        shared = period
        picked = [:]
    }
}

/// The period of the surrounding provider card.
@MainActor
@propertyWrapper
struct CardPeriodChoice: DynamicProperty {
    @AppStorage(CardPeriods.key) private var cards = CardPeriods()
    @Environment(\.dashboardCardID) private var cardID

    var wrappedValue: CardPeriod {
        get { cards[cardID] }
        nonmutating set { cards[cardID] = newValue }
    }
}
