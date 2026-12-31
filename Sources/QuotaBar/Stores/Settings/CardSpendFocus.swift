import SwiftUI

/// The provider cards switched to API cost. Every other card leads with tokens, so one card's switch never
/// changes its neighbors. Stored as one line per provider ID.
struct CostFocusedCards: RawRepresentable, Equatable {
    static let key = "dashboard.costFocusedCards"

    var providerIDs: Set<String> = []

    init() {}

    init(rawValue: String) {
        providerIDs = Set(rawValue.split(separator: "\n").map(String.init))
    }

    var rawValue: String { providerIDs.sorted().joined(separator: "\n") }

    subscript(providerID: String) -> TotalSpendMetric {
        get { providerIDs.contains(providerID) ? .cost : .tokens }
        set {
            if newValue == .cost { providerIDs.insert(providerID) } else { providerIDs.remove(providerID) }
        }
    }

    mutating func migrate(from oldID: String, to newID: String) {
        guard !oldID.isEmpty, !newID.isEmpty, oldID != newID else { return }
        if providerIDs.remove(oldID) != nil {
            providerIDs.insert(newID)
        }
    }

    func migrating(from oldID: String, to newID: String) -> Self {
        var copy = self
        copy.migrate(from: oldID, to: newID)
        return copy
    }
}

extension EnvironmentValues {
    /// The provider whose dashboard card a view sits in.
    @Entry var dashboardCardID = ""
}

/// Tokens or API cost for the surrounding provider card.
@MainActor
@propertyWrapper
struct CardSpendFocus: DynamicProperty {
    @AppStorage(CostFocusedCards.key) private var cards = CostFocusedCards()
    @Environment(\.dashboardCardID) private var cardID

    var wrappedValue: TotalSpendMetric {
        get { cards[cardID] }
        nonmutating set { cards[cardID] = newValue }
    }

    var projectedValue: Binding<TotalSpendMetric> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }
}
