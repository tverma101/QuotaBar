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

/// Grok Build usage saved on this Mac, shown while the account's usage export cannot be read.
struct GrokBuildLocalHistory: Codable, Equatable {
    var usage: ProviderUsageHistory
    var refreshedAt: Date

    /// Fills days the saved account histories do not cover. A day where this Mac's copy holds more
    /// usage replaces the saved one, so the same usage is never counted twice.
    func filling(_ saved: [ProviderUsageHistory], now: Date) -> ProviderUsageHistory {
        var savedTokens: [String: Int] = [:]
        var days = Set(usage.series.daily.map(\.date))
        for history in saved {
            for day in history.series.daily {
                days.insert(day.date)
                let (sum, overflow) = savedTokens[day.date, default: 0].addingReportingOverflow(day.totalTokens)
                savedTokens[day.date] = overflow ? .max : sum
            }
        }
        let localDays = Set(usage.series.daily.compactMap { day in
            day.totalTokens > savedTokens[day.date, default: 0] ? day.date : nil
        })
        let savedDays = days.subtracting(localDays)
        return UsageHistoryAggregator.combinedCardHistory(
            saved.map { $0.retainingHistory(lifetimeDayKeys: savedDays) } + [usage.retainingHistory(lifetimeDayKeys: localDays)],
            now: now
        )
    }
}
