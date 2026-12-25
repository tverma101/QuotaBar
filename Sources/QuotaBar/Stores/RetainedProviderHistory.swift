import Foundation

/// Saved usage from a source or account that no longer has a card in the runtime catalog.
struct RetainedProviderHistory: Equatable {
    let provider: Provider
    let identityKey: String?
    let usage: ProviderUsageHistory
    let refreshedAt: Date

    var id: String { provider.id }

    var usesEstimatedCost: Bool {
        usage.estimatedCostDays == nil || ProviderAccountID.families.contains(ProviderAccountID.family(of: id))
    }
}
