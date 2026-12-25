import Foundation

/// Usage recorded for a Grok Build account that is not the active one. The usage export only covers
/// 30 days, so older days cannot be downloaded again after a sign-in switch or a missed sign-in read.
struct GrokBuildAccountHistory: Codable, Equatable {
    static let providerID = "cursor"

    var usage: ProviderUsageHistory
    let refreshedAt: Date
    let grouping: UsageHistoryGrouping?

    /// `nil` unless the snapshot has usage from a verified account.
    init?(snapshot: ProviderSnapshot?, identityKey: String?, grouping: UsageHistoryGrouping?) {
        guard let identityKey, !identityKey.hasPrefix(CursorAuthStore.unresolvedCacheIdentityPrefix),
              let snapshot, let usage = snapshot.usageHistory, !usage.series.daily.isEmpty else { return nil }
        self.usage = usage
        refreshedAt = snapshot.historyRefreshedAt ?? snapshot.refreshedAt
        self.grouping = grouping
    }

    /// History without quota, ready to merge under the account's next successful refresh.
    func snapshot(displayName: String) -> ProviderSnapshot {
        var snapshot = ProviderSnapshot(
            providerID: Self.providerID, displayName: displayName,
            lines: [], refreshedAt: .distantPast, usageHistory: usage
        )
        snapshot.historyRefreshedAt = refreshedAt
        return snapshot
    }
}
