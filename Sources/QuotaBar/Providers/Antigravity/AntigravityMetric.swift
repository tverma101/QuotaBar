import Foundation

/// The Antigravity widget IDs and metric labels. Each label must match the engine's metric line exactly
/// (`WidgetDescriptor.metricLabel` == `MetricLine.label`, resolved in `WidgetDataStore.data(for:)`) —
/// label drift there is a silent "No data" failure.
///
/// Antigravity merged its quota pools on 2026-05-19: Gemini Pro and Flash now draw from one shared
/// pool, every non-Gemini model (Claude, GPT-OSS) shares a second, and each pool has a rolling 5-hour
/// window plus a weekly window. The Gemini pool pair is titled "Session" / "Weekly" to match the
/// Claude/Codex rows; the non-Gemini pool keeps its "Claude" name, mirroring Codex's Spark /
/// Spark Weekly pair. `geminiID` keeps its historical `antigravity.geminiPro` raw value so existing
/// users' layout state (enabled/pin/order) carries over to the merged meter with zero migration.
enum AntigravityMetric {
    static let geminiID = "antigravity.geminiPro"
    static let geminiWeeklyID = "antigravity.geminiWeekly"
    static let argonWeeklyID = "antigravity.argonWeekly"
    static let claudeID = "antigravity.claude"
    static let claudeWeeklyID = "antigravity.claudeWeekly"

    /// QuotaBar never reads Antigravity's login, so saved limits carry this fixed stamp.
    static let unresolvedCacheIdentityKey = "antigravity-unresolved"

    static let sessionLabel = "Session"
    static let weeklyLabel = "Weekly"
    static let argonWeeklyLabel = "Argon Weekly"
    static let claudeLabel = "Claude"
    static let claudeWeeklyLabel = "Claude Weekly"
}
