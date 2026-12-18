import Foundation

/// Display-safe limits for one account on a provider card. Use a display name and keep login
/// credentials out of the snapshot.
struct ProviderAccountQuota: Codable, Hashable, Identifiable, Sendable {
    let id: Int
    let name: String
    let plan: String?
    let meters: [MetricLine]
    let notice: String?
}

/// A provider can group the same percentage window across its account inventory.
struct ProviderAccountQuotaWindow: Hashable, Sendable {
    let title: String
    let meterLabel: String
    var hidesWhenUnused = false
}
