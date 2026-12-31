import Foundation

/// Whether the cross-provider Total Spend card shows at the top of the dashboard. On by default;
/// the toggle sits in Settings → Usage & Spend. Hiding it only affects the card — the
/// per-provider spend rows it aggregates stay wherever the user put them.
enum TotalSpendSetting {
    static let key = "showTotalSpend"
    /// The card's selected period (Today / Yesterday / 30 Days), persisted by `TotalSpendCard`.
    static let periodKey = "openusage.totalSpend.period"
    /// The metric every spend figure leads with (Tokens / API Cost): the spend card, provider cards, trends
    /// and Usage History all read and flip this one choice.
    static let metricKey = "openusage.totalSpend.metric"
    static let metricFallback = TotalSpendMetric.tokens
}
