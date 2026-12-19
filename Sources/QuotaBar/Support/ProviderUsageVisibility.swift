import Foundation

/// Pure display-selection rules for the Show Turned-Off Providers setting. Keeping them here means
/// the dashboard, Total Spend and Usage History all decide from the same inputs, and the on/off
/// behavior is unit-testable without hosting SwiftUI.
///
/// These decide only what is *shown*. Refresh selection, notifications, the menu-bar strip and
/// account pooling keep reading provider enablement directly.
enum ProviderUsageVisibility {
    /// Provider groups the dashboard (and its share menu) show, in the caller's order.
    ///
    /// `groups` is `LayoutStore.displayGroups`, which already includes turned-off providers while
    /// the setting is on. A turned-off provider stays only when it has a last-known snapshot to
    /// render: every registered provider has placed metrics, so without that check the dashboard
    /// would fill with empty cards for providers that never ran.
    static func dashboardGroups(
        _ groups: [ProviderGroup],
        showsDisabledProviderUsage: Bool,
        isProviderEnabled: (String) -> Bool,
        hasSnapshot: (String) -> Bool
    ) -> [ProviderGroup] {
        groups.filter { group in
            if isProviderEnabled(group.provider.id) { return true }
            return showsDisabledProviderUsage && hasSnapshot(group.provider.id)
        }
    }

    /// Providers whose saved history Total Spend folds in on top of the enabled spend-capable set:
    /// turned-off providers while the setting is on, plus removed providers' retained history
    /// (which keeps its own per-provider include/exclude).
    static func dormantSpendProviders(
        turnedOff: [Provider],
        retained: [Provider],
        showsDisabledProviderUsage: Bool
    ) -> [Provider] {
        (showsDisabledProviderUsage ? turnedOff : []) + retained
    }

    /// Provider IDs Usage History lists, in the caller's order. Turned-off providers keep their
    /// saved history visible while the setting is on; they are never rescanned here.
    static func historyProviderIDs(
        _ orderedIDs: [String],
        showsDisabledProviderUsage: Bool,
        isProviderEnabled: (String) -> Bool
    ) -> [String] {
        orderedIDs.filter { isProviderEnabled($0) || showsDisabledProviderUsage }
    }
}
