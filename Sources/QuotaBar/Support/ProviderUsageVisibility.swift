import Foundation

/// Pure display-selection rules for the Show Turned-Off Providers setting. Keeping them here means
/// the dashboard, Total Spend and Usage History all decide from the same inputs, and the on/off
/// behavior is unit-testable without hosting SwiftUI.
///
/// These decide only what is *shown*. Refresh selection, notifications, the menu-bar strip and
/// account pooling keep reading provider enablement directly.
enum ProviderUsageVisibility {
    /// A saved-usage exclusion applies only while the provider is off. Enabling it must always
    /// restore ordinary live visibility, regardless of its dormant preference.
    static func includesProvider(
        _ id: String,
        showsDisabledProviderUsage: Bool,
        excludedSavedUsageIDs: Set<String>,
        isProviderEnabled: (String) -> Bool
    ) -> Bool {
        isProviderEnabled(id) || (showsDisabledProviderUsage && !excludedSavedUsageIDs.contains(id))
    }

    /// Provider groups the dashboard (and its share menu) show, in the caller's order.
    ///
    /// `groups` is `LayoutStore.displayGroups`, which already includes turned-off providers while
    /// the setting is on. A turned-off provider stays only when it has a last-known snapshot to
    /// render: every registered provider has placed metrics, so without that check the dashboard
    /// would fill with empty cards for providers that never ran.
    static func dashboardGroups(
        _ groups: [ProviderGroup],
        showsDisabledProviderUsage: Bool,
        excludedSavedUsageIDs: Set<String> = [],
        isProviderEnabled: (String) -> Bool,
        hasSnapshot: (String) -> Bool
    ) -> [ProviderGroup] {
        groups.filter { group in
            if isProviderEnabled(group.provider.id) { return true }
            return includesProvider(group.provider.id, showsDisabledProviderUsage: showsDisabledProviderUsage,
                                    excludedSavedUsageIDs: excludedSavedUsageIDs, isProviderEnabled: isProviderEnabled)
                && hasSnapshot(group.provider.id)
        }
    }

    /// Which Claude group hosts the combined history card, and the history-only groups folded into
    /// it. Only enabled groups may host or fold: a turned-off host would remove an enabled
    /// history-only group from the dashboard and render its history under an "Off" card.
    static func claudeCombinedHistoryHost(
        claudeGroups: [ProviderGroup],
        isProviderEnabled: (String) -> Bool,
        isHistoryOnly: (String) -> Bool,
        hasVisibleHistoryRow: (ProviderGroup) -> Bool
    ) -> (host: ProviderGroup?, extraHistoryIDs: [String]) {
        let enabledGroups = claudeGroups.filter { isProviderEnabled($0.provider.id) }
        let historyGroups = enabledGroups.filter { isHistoryOnly($0.provider.id) }
        let historyIDs = Set(historyGroups.map(\.id))
        let host = enabledGroups.first { group in
            !historyIDs.contains(group.id) && hasVisibleHistoryRow(group)
        } ?? historyGroups.first
        return (host, historyGroups.map(\.id).filter { $0 != host?.id })
    }

    /// True when a provider snapshot carries at least one day of saved usage history. An
    /// empty-but-present history contributes nothing, so it must not name a provider in Total
    /// Spend or make the card appear.
    static func hasSavedDailyUsage(_ history: ProviderUsageHistory?) -> Bool {
        !(history?.series.daily.isEmpty ?? true)
    }

    /// Providers whose saved history Total Spend folds in on top of the enabled spend-capable set:
    /// turned-off providers while the setting is on (only those with saved history, so the card
    /// never names or appears for a provider that contributes nothing), plus removed providers'
    /// retained history (which keeps its own per-provider include/exclude).
    static func dormantSpendProviders(
        turnedOff: [Provider],
        retained: [Provider],
        showsDisabledProviderUsage: Bool,
        excludedSavedUsageIDs: Set<String> = [],
        hasSavedHistory: (String) -> Bool = { _ in true }
    ) -> [Provider] {
        let shownOff = showsDisabledProviderUsage
            ? turnedOff.filter { !excludedSavedUsageIDs.contains($0.id) && hasSavedHistory($0.id) } : []
        return shownOff + retained
    }

    /// Provider IDs Usage History lists, in the caller's order. Turned-off providers keep their
    /// saved history visible while the setting is on; they are never rescanned here.
    static func historyProviderIDs(
        _ orderedIDs: [String],
        showsDisabledProviderUsage: Bool,
        excludedSavedUsageIDs: Set<String> = [],
        isProviderEnabled: (String) -> Bool
    ) -> [String] {
        orderedIDs.filter {
            includesProvider($0, showsDisabledProviderUsage: showsDisabledProviderUsage,
                             excludedSavedUsageIDs: excludedSavedUsageIDs, isProviderEnabled: isProviderEnabled)
        }
    }
}
