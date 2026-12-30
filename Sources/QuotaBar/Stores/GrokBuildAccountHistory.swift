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

/// Machine-wide history is independent of whichever account is currently signed in.
struct GrokBuildLocalHistory: Codable, Equatable {
    var usage: ProviderUsageHistory
    var refreshedAt: Date

    // Old records predate both fields and represented a failed account export.
    var grouping: UsageHistoryGrouping?
    var awaitingExport: Bool?

    static func recording(
        _ usage: ProviderUsageHistory, over saved: Self?, refreshedAt: Date, now: Date, awaitingExport: Bool
    ) -> Self {
        let grouping = UsageHistoryGrouping(timeZone: TimeZone.current.identifier, sourceIDs: [])
        let days = UsageHistoryWindow.lifetimeDayKeys(through: now)
        let scanned = usage.retainingHistory(lifetimeDayKeys: days)
        // T3's account exports roll forward. Keep days and model detail after the source expires.
        let preserved = saved.flatMap {
            scanned.preservingRecordedUsage(
                from: $0.usage, within: days, savedGrouping: $0.grouping, grouping: grouping,
                legacyCostsAreEstimated: true
            )?.history
        }
        return Self(usage: preserved ?? scanned, refreshedAt: refreshedAt,
                    grouping: grouping, awaitingExport: awaitingExport)
    }

    /// Fills days the saved account histories do not cover. A day where this Mac's copy holds more
    /// usage replaces the saved one, so the same usage is never counted twice.
    func filling(_ saved: [ProviderUsageHistory], now: Date) -> ProviderUsageHistory {
        var savedTokens: [String: Int] = [:]
        var reported = ReportedUsageCostAccumulator()
        var days = Set(usage.series.daily.map(\.date))
        for history in saved {
            for day in history.series.daily {
                days.insert(day.date)
                if let cost = day.reportedCost {
                    reported.add(day: day.date, dollars: cost.dollars, tokens: cost.coveredTokens)
                }
                let (sum, overflow) = savedTokens[day.date, default: 0].addingReportingOverflow(day.totalTokens)
                savedTokens[day.date] = overflow ? .max : sum
            }
        }
        let localDays = Set(usage.series.daily.compactMap { day in
            day.totalTokens > savedTokens[day.date, default: 0] ? day.date : nil
        })
        let savedDays = days.subtracting(localDays)
        var local = usage.retainingHistory(lifetimeDayKeys: localDays)
        // A fuller local observation has estimates only. Preserve the exact reported subtotal
        // and its original token coverage, without extending that coverage to local-only runs.
        for index in local.series.daily.indices {
            let date = local.series.daily[index].date
            local.series.daily[index].reportedCost = reported.byDay[date]
        }
        return UsageHistoryAggregator.combinedCardHistory(
            saved.map { $0.retainingHistory(lifetimeDayKeys: savedDays) } + [local],
            now: now
        )
    }
}
