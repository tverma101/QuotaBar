import Foundation

/// Whether the cross-provider Total Spend card shows at the top of the dashboard. On by default;
/// the toggle sits in Settings → Usage & Spend. Hiding it only affects the card — the
/// per-provider spend rows it aggregates stay wherever the user put them.
enum TotalSpendSetting {
    static let key = "showTotalSpend"
    /// The card's selected period (Today / Yesterday / 30 Days), persisted by `TotalSpendCard`.
    static let periodKey = "openusage.totalSpend.period"
    /// Whether the card lists every provider by name (on) or keeps them on compact lines (off). The card's
    /// arrow and Settings → Usage & Spend change the same choice.
    static let breakdownKey = "showProviderBreakdown"
    /// The metric the spend card and Usage History lead with (Tokens / API Cost). Provider cards each keep
    /// their own choice; see `CostFocusedCards`.
    static let metricKey = "openusage.totalSpend.metric"
    static let metricFallback = TotalSpendMetric.tokens
}
