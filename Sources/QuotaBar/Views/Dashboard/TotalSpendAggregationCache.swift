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
        let key = Key(
            period: period,
            selection: selection,
            day: DailyUsageAccumulator.dayKey(from: now, calendar: calendar),
            calendarID: calendar.identifier,
            timeZoneID: calendar.timeZone.identifier,
            inputs: providers.map { provider in
                Input(
                    provider: provider,
                    source: TotalSpendAggregator.inputSource(
                        period: period, snapshot: snapshots[provider.id], dormantHistory: dormantHistories[provider.id],
                        now: now, calendar: calendar, selection: selection
                    )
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

    /// The aggregator's exact selected line or dated history, including its provenance fallback.
    /// A change of history freshness can switch sources without changing the raw spend line.
    private struct Input: Equatable {
        let provider: Provider
        let source: TotalSpendAggregator.InputSource
    }
}
