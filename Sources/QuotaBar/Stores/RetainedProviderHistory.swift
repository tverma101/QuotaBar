/// Saved usage from a source that no longer has a card in the runtime catalog.
struct RetainedProviderHistory {
    let provider: Provider
    let identityKey: String?
    let usage: ProviderUsageHistory

    var id: String { provider.id }

    var usesEstimatedCost: Bool {
        usage.estimatedCostDays == nil || ProviderAccountID.families.contains(ProviderAccountID.family(of: id))
    }
}
