import Foundation

extension ProviderUsageHistory {
    /// A scan is a cumulative observation of a day. An absent or smaller observation can be
    /// caused by rotated logs, a rebuilt index, or a shortened export. Keep one intact version
    /// of each day so tokens, model detail and costs describe the same observation.
    func preservingRecordedUsage(
        from saved: ProviderUsageHistory,
        within lifetimeDayKeys: Set<String>,
        legacyCostsAreEstimated: Bool
    ) -> (history: ProviderUsageHistory, retainedDayCount: Int, hasSmallerObservation: Bool)? {
        var scannedTokensByDay: [String: Int] = [:]
        for day in series.daily {
            scannedTokensByDay[day.date] = max(scannedTokensByDay[day.date, default: 0], day.totalTokens)
        }
        let retainedDays = Set(saved.series.daily.compactMap { day -> String? in
            guard lifetimeDayKeys.contains(day.date),
                  day.totalTokens > scannedTokensByDay[day.date, default: 0] else { return nil }
            return day.date
        })
        guard !retainedDays.isEmpty else { return nil }

        let retained = saved.retainingHistory(lifetimeDayKeys: retainedDays)
        let scanned = retainingHistory(lifetimeDayKeys: lifetimeDayKeys.subtracting(retainedDays))
        let modelDays = (scanned.modelUsage?.daily ?? []) + (retained.modelUsage?.daily ?? [])
        let apiEstimates = (scanned.apiEstimateByDay ?? [:]).merging(retained.apiEstimateByDay ?? [:]) { _, saved in saved }
        let partialDays = (scanned.partialDays ?? []).union(retained.partialDays ?? [])
        var estimatedCostDays: Set<String>?
        if scanned.estimatedCostDays != nil || retained.estimatedCostDays != nil {
            func estimatedDays(in history: ProviderUsageHistory) -> Set<String> {
                history.estimatedCostDays ?? (legacyCostsAreEstimated ? Set(history.series.daily.map(\.date)) : [])
            }
            estimatedCostDays = estimatedDays(in: scanned).union(estimatedDays(in: retained))
        }
        let history = ProviderUsageHistory(
            series: DailyUsageSeries(daily: (scanned.series.daily + retained.series.daily).sorted { $0.date > $1.date }),
            modelUsage: modelDays.isEmpty ? nil : ModelUsageSeries(daily: modelDays.sorted { $0.date > $1.date }),
            unknownModelsByDay: scanned.unknownModelsByDay.merging(retained.unknownModelsByDay) { _, saved in saved },
            apiEstimateByDay: apiEstimates.isEmpty ? nil : apiEstimates,
            apiEstimateIncompleteDays: (scanned.apiEstimateIncompleteDays ?? []).union(retained.apiEstimateIncompleteDays ?? []),
            partialDays: partialDays.isEmpty ? nil : partialDays,
            estimatedCostDays: estimatedCostDays
        )
        return (history, retainedDays.count, retainedDays.contains { scannedTokensByDay[$0] != nil })
    }
}
