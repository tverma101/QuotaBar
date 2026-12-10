import SwiftUI

/// Reuses the total while its provider inputs, date and spend period stay the same.
final class TotalSpendAggregationCache {
    private var key: Key?
    private var value: TotalSpend?

    func total(
        for period: TotalSpendPeriod,
        providers: [Provider],
        snapshots: [String: ProviderSnapshot],
        dormantHistories: [String: ProviderUsageHistory],
        now: Date = Date(),
        calendar: Calendar = .current,
        selection: SpendPeriodSettings.Selection? = nil
    ) -> TotalSpend {
        // `now` doubles as the key's day component and the aggregator's window anchor, so the two
        // can't disagree across a midnight boundary.
        let usesHistory = selection.map { $0.legacyLineLabel == nil } ?? false
        let label = selection?.legacyLineLabel ?? period.lineLabel
        let key = Key(
            period: period,
            selection: selection,
            day: DailyUsageAccumulator.dayKey(from: now, calendar: calendar),
            calendarID: calendar.identifier,
            timeZoneID: calendar.timeZone.identifier,
            inputs: providers.map { provider in
                Input(
                    provider: provider,
                    line: !usesHistory && dormantHistories[provider.id] == nil
                        ? snapshots[provider.id]?.line(label: label)
                        : nil,
                    history: dormantHistories[provider.id]
                        ?? (usesHistory ? snapshots[provider.id]?.usageHistory : nil)
                )
            }
        )
        if key == self.key, let value { return value }
        let value = TotalSpendAggregator.total(
            for: period,
            providers: providers,
            snapshots: snapshots,
            dormantHistories: dormantHistories,
            now: now,
            calendar: calendar,
            selection: selection
        )
        self.key = key
        self.value = value
        return value
    }

    private struct Key: Equatable {
        let period: TotalSpendPeriod
        let selection: SpendPeriodSettings.Selection?
        /// The local day the period windows against — the same inputs on a different day are
        /// different inputs (dormant histories and the 30-day window move with the calendar).
        let day: String
        /// Same inputs under a different calendar/timezone produce different buckets, so the key
        /// must carry the zone identity — matching `UsageHistoryWindow.DayKeysCacheKey`.
        let calendarID: Calendar.Identifier
        let timeZoneID: String
        let inputs: [Input]
    }

    /// The one thing the aggregator reads from each provider: its period spend line when enabled,
    /// or its retained daily history when dormant — never the whole snapshot.
    private struct Input: Equatable {
        let provider: Provider
        let line: MetricLine?
        let history: ProviderUsageHistory?
    }
}
