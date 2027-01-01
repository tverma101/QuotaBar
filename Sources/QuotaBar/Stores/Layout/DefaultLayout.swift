import Foundation

/// Metrics enabled on first launch. Core quota meters and trends stay visible above the fold, while
/// optional balance and spend-history rows are usually tucked behind each provider's caret. Capy's and
/// Freebuff's rows are always visible by owner choice, and Freebuff's Daily Hours meter carries the
/// owner-requested menu-bar pin. `LayoutStore` filters this to whatever the active registry actually knows, so
/// registries that don't define an ID (e.g. the test fixtures) silently ignore it. The provider-section
/// order isn't seeded here: an empty saved order reconciles to plain registry order in `LayoutStore`.
enum DefaultLayout {
    static let metricIDs: [String] = [
        "antigravity.geminiPro", "antigravity.geminiWeekly", "antigravity.argonWeekly", "antigravity.claude", "antigravity.claudeWeekly",
        "antigravity.trend", "antigravity.today", "antigravity.yesterday", "antigravity.last30",

        "capy.trend", "capy.today", "capy.yesterday", "capy.last30", "capy.billed", "capy.balance",

        "claude.session", "claude.weekly", "claude.fable", "claude.trend",
        "claude.extra", "claude.today", "claude.yesterday", "claude.last30",

        "codex.session", "codex.weekly", "codex.spark", "codex.sparkWeekly", "codex.trend",
        "codex.credits", "codex.rateLimitResets", "codex.today", "codex.yesterday", "codex.last30",

        "cursor.usage", "cursor.auto", "cursor.api", "cursor.grokBot", "cursor.trend",
        "cursor.onDemand", "cursor.today", "cursor.yesterday", "cursor.last30",

        "copilot.premium", "copilot.extra", "copilot.orgCredits", "copilot.orgSpend",
        "copilot.chat", "copilot.completions",

        "devin.daily", "devin.weekly", "devin.extra", "devin.trend",
        "devin.today", "devin.yesterday", "devin.last30",

        "factory.session", "factory.weekly", "factory.monthly", "factory.standard", "factory.premium",
        "factory.trend", "factory.today", "factory.yesterday", "factory.last30",

        "freebuff.session", "freebuff.daily", "freebuff.weekly", "freebuff.fiveDay",
        "freebuff.monthly", "freebuff.premiumSessions", "freebuff.freePremiumSessions", "freebuff.freebucksDaily",
        "freebuff.freebucksBalance", "freebuff.monthlySpend", "freebuff.trend",
        "freebuff.today", "freebuff.yesterday", "freebuff.last30",

        "grok.weekly", "grok.trend",
        "grok.payAsYouGo", "grok.today", "grok.yesterday", "grok.last30",

        "hermes.today", "hermes.thisweek", "hermes.thismonth", "hermes.trend",

        "muse.session", "muse.weekly", "muse.today", "muse.yesterday", "muse.last30",

        "opencode.session", "opencode.weekly", "opencode.monthly", "opencode.trend",
        "opencode.today", "opencode.yesterday", "opencode.last30",

        "openrouter.credits", "openrouter.balance",
        "openrouter.today", "openrouter.week", "openrouter.month", "openrouter.keyLimit",

        "zai.session", "zai.weekly", "zai.weekendBuild", "zai.webSearches",
        "zai.today", "zai.yesterday", "zai.last30"
    ]

    /// Frozen snapshot of the default-on metrics from the release that introduced default seeding.
    /// Existing users without a seeded-defaults key are treated as if these were already offered, so
    /// past opt-outs stay off while future additions to `metricIDs` can appear automatically once.
    static let migrationBaselineMetricIDs: [String] = [
        "claude.session", "claude.weekly", "claude.trend",
        "claude.extra", "claude.today", "claude.yesterday", "claude.last30",

        "codex.session", "codex.weekly", "codex.trend",
        "codex.credits", "codex.rateLimitResets", "codex.today", "codex.yesterday", "codex.last30",

        "devin.daily", "devin.weekly", "devin.extra",

        "grok.creditsUsed", "grok.trend",
        "grok.payAsYouGo", "grok.today", "grok.yesterday", "grok.last30",

        "cursor.usage", "cursor.auto", "cursor.api", "cursor.trend",
        "cursor.onDemand", "cursor.today", "cursor.yesterday", "cursor.last30"
    ]

    /// Metrics pinned to the menu bar on first launch, so the app shows real numbers out of the box
    /// instead of a lone icon. Two per provider for Antigravity, Claude, Codex, and Cursor — the
    /// per-provider cap (`LayoutStore.maxPinsPerProvider`). Freebuff's Daily Hours meter is pinned by
    /// owner request: its strip segment reads as a live timer for the active window (see
    /// `showingSessionTimersInMenuBar`), so active session countdowns show beside the provider mark.
    /// Filtered to the active registry by `LayoutStore`, like `metricIDs`.
    static let pinnedMetricIDs: [String] = [
        "antigravity.geminiPro", "antigravity.geminiWeekly",
        "claude.session", "claude.weekly",
        "codex.session", "codex.weekly",
        "cursor.auto", "cursor.api",
        "freebuff.freebucksDaily",
        "copilot.premium",
        "openrouter.credits",
        "zai.session", "zai.weekly"
    ]

    /// Pins shipped before the first default-pin seed ran. An existing user without the seed marker
    /// has already seen these — a fresh install pinned them and an existing install saved or unpinned
    /// them — so they start the marker instead of being re-pinned by a later default addition.
    static let migrationBaselinePinnedMetricIDs: [String] = [
        "antigravity.geminiPro", "antigravity.geminiWeekly",
        "claude.session", "claude.weekly",
        "codex.session", "codex.weekly",
        "cursor.auto", "cursor.api",
        "copilot.premium",
        "openrouter.credits",
        "zai.session", "zai.weekly"
    ]

    /// Metrics placed in the per-provider On Demand section on a fresh install. This is
    /// membership, not enablement: optional rows like Sonnet, Codex Spark, or Cursor Requests are
    /// listed here so they appear below the caret by default when data arrives or the user enables them.
    /// Filtered to the active registry by `LayoutStore`, and only seeded on a genuinely fresh launch
    /// (existing layouts keep everything always-shown unless they reset customization).
    static let expandedMetricIDs: [String] = [
        // Antigravity: the Gemini pool pair and usage trend stay above the fold; the non-Gemini
        // pool pair and spend-history rows sit below the caret, matching the other local scanners.
        "antigravity.argonWeekly", "antigravity.claude", "antigravity.claudeWeekly",
        "antigravity.today", "antigravity.yesterday", "antigravity.last30",
        // Claude's core meters (Session, Weekly, Fable, Extra, Usage Trend) stay above the fold;
        // optional Sonnet and spend-history rows sit below the caret.
        "claude.sonnet", "claude.today", "claude.yesterday", "claude.last30",
        // Codex's core Session/Weekly meters and Usage Trend stay above the fold; Spark (the optional
        // model-specific limits), credits, reset details, and spend rows sit below the caret.
        "codex.spark", "codex.sparkWeekly",
        "codex.credits", "codex.rateLimitResets", "codex.today", "codex.yesterday", "codex.last30",
        "cursor.grokBot", "cursor.onDemand", "cursor.requests", "cursor.credits",
        "cursor.today", "cursor.yesterday", "cursor.last30",
        // Copilot: Credits (the metered premium pool) + Extra Usage stay above the fold; the org
        // billing pair (org-managed Business/Enterprise seats) and Chat + Completions sit below the
        // caret. Org billing is role-dependent; Chat/Completions carry real counts on free only.
        // These optional rows hide when the response has no corresponding data.
        "copilot.orgCredits", "copilot.orgSpend", "copilot.chat", "copilot.completions",
        // Devin: Daily/Weekly quota and the Usage Trend stay above the fold;
        // Extra Balance and the spend tiles (local session usage) sit below the caret.
        "devin.extra", "devin.today", "devin.yesterday", "devin.last30",
        "factory.today", "factory.yesterday", "factory.last30",
        "grok.payAsYouGo", "grok.today", "grok.yesterday", "grok.last30",
        // Hermes: the period token rows (Today / This Week / This Month) are the card's core and stay
        // above the fold; the Usage Trend chart sits below the caret.
        "hermes.trend",
        // OpenCode: the three Go caps (Session/Weekly/Monthly) and Usage Trend stay above the fold —
        // matching every other provider — with the spend tiles (Today/Yesterday/Last 30 Days) below.
        "opencode.today", "opencode.yesterday", "opencode.last30",
        // OpenRouter: Credits meter + Balance stay above the fold; period spend and the per-key cap
        // sit below the caret.
        "openrouter.today", "openrouter.week", "openrouter.month", "openrouter.keyLimit",
        // Z.ai: Session and Weekend Build stay above the fold; spend tiles sit below the caret.
        "zai.webSearches", "zai.today", "zai.yesterday", "zai.last30"
    ]
}
