import Foundation

/// The inputs that decide which day and which card a token is counted under. When one changes, the
/// same tokens can move, so totals recorded under the old grouping only partly compare with new ones.
struct UsageHistoryGrouping: Codable, Equatable, Sendable {
    let timeZone: String
    let sourceIDs: [String]
}

extension ProviderUsageHistory {
    /// Keep recorded days that a new scan reports lower or no longer reports at all.
    ///
    /// Sources forget: logs rotate, chats get cleaned up, and some exports only cover 30 days. A
    /// recorded day therefore only grows. Each retained day is kept whole, so its tokens, models and
    /// costs all describe the same observation. Equal totals take the new scan, so price updates apply.
    ///
    /// When `savedGrouping` differs from `grouping`, tokens may have moved between days or cards, and
    /// keeping the larger total would count them twice. Only days older than everything the scan
    /// still covers are kept then.
    ///
    /// Returns nil when the scan already covers everything recorded.
    func preservingRecordedUsage(
        from saved: ProviderUsageHistory,
        within lifetimeDayKeys: Set<String>,
        savedGrouping: UsageHistoryGrouping?,
        grouping: UsageHistoryGrouping,
        legacyCostsAreEstimated: Bool
    ) -> (history: ProviderUsageHistory, retainedDays: Set<String>)? {
        var scannedTokensByDay: [String: Int] = [:]
        for day in series.daily {
            scannedTokensByDay[day.date] = max(scannedTokensByDay[day.date, default: 0], day.totalTokens)
        }
        let regrouped = savedGrouping.map { $0 != grouping } ?? false
        // An empty scan under different sources can mean every token moved to another card.
        let sourcesChanged = savedGrouping.map { $0.sourceIDs != grouping.sourceIDs } ?? false
        let earliestScannedDay = scannedTokensByDay.keys.min()
        let retainedDays = Set(saved.series.daily.compactMap { day -> String? in
            guard lifetimeDayKeys.contains(day.date),
                  day.totalTokens > scannedTokensByDay[day.date, default: 0] else { return nil }
            if regrouped {
                guard earliestScannedDay.map({ day.date < $0 }) ?? !sourcesChanged else { return nil }
            }
            return day.date
        })
        guard !retainedDays.isEmpty else { return nil }

        let retained = saved.retainingHistory(lifetimeDayKeys: retainedDays)
        let scanned = retainingHistory(lifetimeDayKeys: lifetimeDayKeys.subtracting(retainedDays))
        let modelDays = (scanned.modelUsage?.daily ?? []) + (retained.modelUsage?.daily ?? [])
        let apiEstimates = (scanned.apiEstimateByDay ?? [:])
            .merging(retained.apiEstimateByDay ?? [:]) { _, saved in saved }
        let partialDays = (scanned.partialDays ?? []).union(retained.partialDays ?? [])
        var estimatedCostDays: Set<String>?
        if scanned.estimatedCostDays != nil || retained.estimatedCostDays != nil {
            // Histories written before this field existed relied on the provider-wide estimate flag.
            func estimatedDays(in history: ProviderUsageHistory) -> Set<String> {
                history.estimatedCostDays
                    ?? (legacyCostsAreEstimated ? Set(history.series.daily.map(\.date)) : [])
            }
            estimatedCostDays = estimatedDays(in: scanned).union(estimatedDays(in: retained))
        }
        let scannedDays = Dictionary(series.daily.map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first })
        let retainedEntries = retained.series.daily.map { $0.keepingHours(from: scannedDays[$0.date]) }
        let history = ProviderUsageHistory(
            series: DailyUsageSeries(
                daily: (scanned.series.daily + retainedEntries).sorted { $0.date > $1.date }
            ),
            modelUsage: modelDays.isEmpty ? nil : ModelUsageSeries(daily: modelDays.sorted { $0.date > $1.date }),
            unknownModelsByDay: scanned.unknownModelsByDay
                .merging(retained.unknownModelsByDay) { _, saved in saved },
            apiEstimateByDay: apiEstimates.isEmpty ? nil : apiEstimates,
            apiEstimateIncompleteDays: (scanned.apiEstimateIncompleteDays ?? [])
                .union(retained.apiEstimateIncompleteDays ?? []),
            partialDays: partialDays.isEmpty ? nil : partialDays,
            estimatedCostDays: estimatedCostDays
        )
        return (history, retainedDays)
    }
}
