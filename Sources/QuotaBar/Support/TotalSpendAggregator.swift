import CQuotabarCore
import Foundation

/// The spend period the Total Spend card can show — matching the three per-provider spend tiles
/// `SpendTileMapper` emits, whose line labels double as the lookup keys here.
enum TotalSpendPeriod: String, CaseIterable, Identifiable, Sendable {
    case today = "Today"
    case yesterday = "Yesterday"
    case last30 = "Last 30 Days"

    var id: String { rawValue }

    /// The metric-line label this period sums across providers (identical to the raw value today,
    /// but kept as its own accessor so the two meanings can diverge without a hunt).
    var lineLabel: String { rawValue }

    /// Compact segment title for the period switcher — "Last 30 Days" doesn't fit three-across
    /// in the 320pt popover without shrinking every segment.
    var shortLabel: String {
        switch self {
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .last30: "30 Days"
        }
    }
}

/// Which quantity leads the Total Spend card: it sets the large figure, the share bar, and the ranking,
/// while the other one stays visible beside it. Tapping the figures swaps and persists the choice; the
/// aggregator always collects both dollars and tokens so swapping doesn't re-scan.
/// Raw value `apiSpend` is kept so existing installs don't lose their stored Cost selection. A stored
/// choice this build no longer offers (the retired Cost/MTok) reads as Cost.
enum TotalSpendMetric: String, CaseIterable, Identifiable, Sendable {
    /// Cost is the default.
    case cost = "apiSpend"
    case tokens

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cost: "API Cost"
        case .tokens: "Tokens"
        }
    }

    /// The metric a tap on the card's figures brings into focus.
    var other: TotalSpendMetric { self == .cost ? .tokens : .cost }

    /// Empty-state copy when no provider qualifies for this metric in the selected period.
    var emptyMessage: String {
        switch self {
        case .cost: "No cost data for this period"
        case .tokens: "No token data for this period"
        }
    }

}

/// One provider's contribution to a period's total: dollars and tokens from the same spend line,
/// plus whether the dollars are a local estimate (log-scanned providers) or measured (Cursor's CSV).
struct TotalSpendSlice: Identifiable, Equatable {
    let provider: Provider
    let amountUSD: Double
    let hasDollarAmount: Bool
    let tokenCount: Double
    let tokenCountSaturated: Bool
    let estimated: Bool
    let isPartial: Bool
    let hasIncompleteCost: Bool

    var id: String { provider.id }
}

/// One provider's ready-to-draw contribution under a chosen metric: the amount that sizes the ring
/// and ranks the legend, plus the formatted value surfaces read through `MetricFormatter`.
struct TotalSpendProjectedSlice: Identifiable, Equatable {
    let provider: Provider
    let displayAmount: Double
    let displayAmountIsLowerBound: Bool
    let estimated: Bool

    var id: String { provider.id }
}

/// A period's cross-provider totals under one metric: ranked slices, center value, and estimate flag.
struct TotalSpendProjection: Equatable {
    let metric: TotalSpendMetric
    var slices: [TotalSpendProjectedSlice]
    let centerValue: Double
    let isEstimated: Bool
    let hasIncompleteCost: Bool
    let hasPartialData: Bool
    let centerValueIsLowerBound: Bool
    let hasActiveSessionData: Bool
    let hasSaturatedTokenData: Bool
    var accountsByFamily: [String: [TotalSpendProjectedSlice]] = [:]

    var isEmpty: Bool { slices.isEmpty }
}

/// A period's cross-provider raw totals: every spend-capable provider that contributed dollars and/or
/// tokens. Presentation (include / rank / center) is `projection(for:)`.
struct TotalSpend: Equatable {
    let period: TotalSpendPeriod
    let slices: [TotalSpendSlice]

    var totalUSD: Double {
        var total = 0.0
        for slice in slices {
            let next = total + slice.amountUSD
            guard next.isFinite else { return total }
            total = next
        }
        return total
    }
    var totalTokens: Double {
        var total = 0.0
        for slice in slices {
            let next = total + slice.tokenCount
            guard next.isFinite else { return total }
            total = next
        }
        return total
    }
    /// The combined number is an estimate as soon as any contributor's dollars are imputed locally.
    var isEstimated: Bool { slices.contains(where: \.estimated) }
    /// Raw storage empty — no provider had dollars or tokens for the period.
    var isEmpty: Bool { slices.isEmpty }

    /// Filters, ranks, and computes the center value for one metric.
    func projection(for metric: TotalSpendMetric) -> TotalSpendProjection {
        let included: [(slice: TotalSpendSlice, display: Double)] = slices.compactMap { slice in
            switch metric {
            case .cost:
                // Show each known priced subtotal; the projection keeps the Partial marker when
                // another model/provider contribution has no known price.
                guard slice.hasDollarAmount else { return nil }
                return (slice, slice.amountUSD)
            case .tokens:
                guard slice.tokenCount > 0 else { return nil }
                return (slice, slice.tokenCount)
            }
        }

        let ranked = included.sorted { lhs, rhs in
            if lhs.display != rhs.display { return lhs.display > rhs.display }
            return lhs.slice.provider.displayName.localizedStandardCompare(rhs.slice.provider.displayName) == .orderedAscending
        }

        let projected = ranked.map {
            TotalSpendProjectedSlice(
                provider: $0.slice.provider,
                displayAmount: $0.display,
                displayAmountIsLowerBound: (metric == .cost && $0.slice.hasIncompleteCost)
                    || (metric == .tokens && ($0.slice.tokenCountSaturated || $0.slice.isPartial)),
                estimated: $0.slice.estimated
            )
        }

        let center: Double
        let estimated: Bool
        var aggregateCostOverflowed = false
        var aggregateTokenOverflowed = false
        switch metric {
        case .cost:
            var total = 0.0
            for item in ranked {
                let next = total + item.slice.amountUSD
                guard next.isFinite else {
                    aggregateCostOverflowed = true
                    break
                }
                total = next
            }
            center = total
            estimated = ranked.contains { $0.slice.estimated }
        case .tokens:
            var total = 0.0
            for item in ranked {
                let next = total + item.slice.tokenCount
                guard next.isFinite else {
                    aggregateTokenOverflowed = true
                    break
                }
                total = next
            }
            center = total
            estimated = false
        }

        let hasIncompleteCost: Bool
        let hasPartialData: Bool
        switch metric {
        case .cost:
            hasIncompleteCost = aggregateCostOverflowed || slices.contains(where: \.hasIncompleteCost)
            hasPartialData = hasIncompleteCost
        case .tokens:
            hasIncompleteCost = false
            hasPartialData = aggregateTokenOverflowed || slices.contains(where: {
                $0.isPartial || $0.tokenCountSaturated
            })
        }
        return TotalSpendProjection(
            metric: metric,
            slices: projected,
            centerValue: center,
            isEstimated: estimated,
            hasIncompleteCost: hasIncompleteCost,
            hasPartialData: hasPartialData,
            centerValueIsLowerBound: (metric == .cost && hasIncompleteCost)
                || (metric == .tokens && hasPartialData),
            hasActiveSessionData: slices.contains(where: \.isPartial),
            hasSaturatedTokenData: slices.contains(where: \.tokenCountSaturated)
        )
    }

    /// Dashboard presentation of the standard projection: multi-account families are collapsed to
    /// one family row while their projected account rows remain available for disclosure. The center
    /// and coverage flags still come from the ungrouped projection, so this never changes the total.
    func dashboardProjection(for metric: TotalSpendMetric) -> TotalSpendProjection {
        var result = projection(for: metric)
        let original = result.slices
        let grouped = Dictionary(grouping: original) { ProviderAccountID.family(of: $0.id) }
        // Group by who used anything at all, not by who has this metric, so a family is one row under
        // both metrics even when only one of its accounts has a price.
        let rawByFamily = Dictionary(grouping: slices.filter { $0.hasDollarAmount || $0.tokenCount > 0 }) {
            ProviderAccountID.family(of: $0.id)
        }
        var accountsByFamily: [String: [TotalSpendProjectedSlice]] = [:]
        var emitted = Set<String>()
        let familySlices = original.compactMap { slice -> TotalSpendProjectedSlice? in
            let family = ProviderAccountID.family(of: slice.id)
            guard ProviderAccountID.families.contains(family), let members = grouped[family],
                  (rawByFamily[family]?.count ?? 0) > 1
            else { return slice }
            guard emitted.insert(family).inserted else { return nil }
            accountsByFamily[family] = members
            let rawFamilySlices = rawByFamily[family] ?? []
            let combined = TotalSpend(period: period, slices: rawFamilySlices).projection(for: metric)
            return TotalSpendProjectedSlice(
                provider: Provider(id: family, displayName: family == "codex" ? "Codex" : "Claude", icon: .providerMark(family)),
                displayAmount: combined.centerValue,
                displayAmountIsLowerBound: combined.centerValueIsLowerBound,
                estimated: combined.isEstimated
            )
        }
        result.slices = familySlices.sorted { lhs, rhs in
            if lhs.displayAmount != rhs.displayAmount { return lhs.displayAmount > rhs.displayAmount }
            return lhs.provider.displayName.localizedStandardCompare(rhs.provider.displayName) == .orderedAscending
        }
        result.accountsByFamily = accountsByFamily
        return result
    }

    /// Both metrics at once for the dashboard card, with `metric` in focus.
    func pair(focusing metric: TotalSpendMetric) -> TotalSpendPair {
        TotalSpendPair(focused: dashboardProjection(for: metric), companion: dashboardProjection(for: metric.other))
    }
}

/// The dashboard card's two metrics side by side. The focused one ranks the rows and sizes the bar.
struct TotalSpendPair: Equatable {
    let focused: TotalSpendProjection
    let companion: TotalSpendProjection

    /// One legend row. A side is nil when the provider has nothing for that metric, never zero.
    struct Row: Identifiable, Equatable {
        let provider: Provider
        let focused: TotalSpendProjectedSlice?
        let companion: TotalSpendProjectedSlice?

        var id: String { provider.id }
    }

    var isEmpty: Bool { focused.isEmpty && companion.isEmpty }

    /// Focus order, then providers that only have the other metric, so both columns add up to their
    /// figures.
    var rows: [Row] { Self.merge(focused.slices, companion.slices) }

    /// A multi-account family's accounts, or nil when the row has nothing to disclose.
    func accounts(in family: String) -> [Row]? {
        let rows = Self.merge(focused.accountsByFamily[family] ?? [], companion.accountsByFamily[family] ?? [])
        return rows.isEmpty ? nil : rows
    }

    private static func merge(
        _ focused: [TotalSpendProjectedSlice], _ companion: [TotalSpendProjectedSlice]
    ) -> [Row] {
        let focusedIDs = Set(focused.map(\.id))
        let companionByID = Dictionary(companion.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return focused.map { Row(provider: $0.provider, focused: $0, companion: companionByID[$0.id]) }
            + companion.filter { !focusedIDs.contains($0.id) }
                .map { Row(provider: $0.provider, focused: nil, companion: $0) }
    }
}

/// Sums per-provider daily spend into one cross-provider total — the data source for the dashboard's
/// Total Spend ring card. Pure and synchronous: it reads already-refreshed `ProviderSnapshot`s and
/// never fetches. A provider contributes when its snapshot carries a `.values` line with the period's
/// label *and* that line has dollars and/or tokens — idle periods (no line) are excluded, never zero.
enum TotalSpendAggregator {
    /// The exact input used for this provider and window. Cache and computation must agree.
    enum InputSource: Equatable {
        case history(ProviderUsageHistory, legacyCostsEstimated: Bool)
        case line(MetricLine)
        case unavailable
    }

    struct Input: Equatable {
        let provider: Provider
        let source: InputSource
    }

    private static func legacyCostsEstimated(
        for history: ProviderUsageHistory, snapshot: ProviderSnapshot?
    ) -> Bool {
        // Explicit per-day provenance (even an empty set) overrides the legacy fallback.
        guard history.estimatedCostDays == nil else { return false }
        guard let snapshot, snapshot.usageHistory == history else { return true }
        let costs = TotalSpendPeriod.allCases.flatMap { period -> [MetricValue] in
            guard let line = snapshot.line(label: period.lineLabel),
                  case .values(_, let values, _, _, _, _) = line else { return [] }
            return values.filter { $0.kind == .dollars }
        }
        // Without compatible source evidence, do not silently claim measured dollars.
        return costs.isEmpty || costs.contains(where: \.estimated)
    }

    static func inputSource(
        period: TotalSpendPeriod,
        snapshot: ProviderSnapshot?,
        dormantHistory: ProviderUsageHistory?,
        now: Date,
        calendar: Calendar,
        selection: SpendPeriodSettings.Selection?
    ) -> InputSource {
        if let history = dormantHistory {
            return .history(history, legacyCostsEstimated: legacyCostsEstimated(for: history, snapshot: snapshot))
        }
        guard let snapshot else { return .unavailable }
        let usesCustomWindow = selection.map { $0.legacyLineLabel == nil } ?? false
        let stamp = snapshot.historyRefreshedAt ?? snapshot.refreshedAt
        if usesCustomWindow || !calendar.isDate(stamp, inSameDayAs: now) {
            if let history = snapshot.usageHistory {
                return .history(history, legacyCostsEstimated: legacyCostsEstimated(for: history, snapshot: snapshot))
            }
            if usesCustomWindow { return .unavailable }
        }
        // A current-day legacy line stays authoritative. Providers without dated history
        // retain the existing line-only behavior, even when their snapshot is old.
        guard let line = snapshot.line(label: selection?.legacyLineLabel ?? period.lineLabel) else {
            return .unavailable
        }
        return .line(line)
    }

    /// Build a period's slice from a provider's retained daily history instead of its spend tiles.
    ///
    /// Used for **dormant** providers — spend-capable providers the user has turned off. Their last
    /// snapshot is never refreshed, so its "Today" tile describes whatever day it was last computed
    /// (possibly weeks ago) and must never be summed as today's spend. The dated series can be
    /// re-windowed against `now` however, so historical usage still lands on the days it happened.
    /// Without this, disabling a heavily used provider silently dropped it out of the total, so the
    /// combined figure understated real spend.
    ///
    /// `history.series` is filtered to the window here rather than trusting the caller, mirroring
    /// `SpendTileMapper`: a persisted series can outlive a window change.
    static func slice(
        for provider: Provider,
        period: TotalSpendPeriod,
        history: ProviderUsageHistory,
        now: Date = Date(),
        calendar: Calendar = .current,
        selection: SpendPeriodSettings.Selection? = nil,
        legacyCostsEstimated: Bool = false
    ) -> TotalSpendSlice? {
        let days = selection?.dayKeys(through: now, calendar: calendar)
            ?? windowDayKeys(for: period, now: now, calendar: calendar)
        guard !days.isEmpty else { return nil }

        let rows: [QbSpendDay] = history.series.daily.compactMap { entry in
            guard let day = dayKey(fromUsageDate: entry.date, calendar: calendar), days.contains(day)
            else { return nil }
            var flags: UInt8 = 0
            if entry.tokenCountSaturated { flags |= UInt8(QB_SPEND_TOKEN_SATURATED) }
            if !entry.costIsComplete { flags |= UInt8(QB_SPEND_COST_INCOMPLETE) }
            if entry.hasUnexplainedCostGap(
                hasUnknownModels: history.unknownModelsByDay[day]?.isEmpty == false,
                isPartial: history.partialDays?.contains(day) == true
            ) {
                flags |= UInt8(QB_SPEND_COST_UNEXPLAINED)
            }
            if history.estimatedCostDays?.contains(day) ?? legacyCostsEstimated {
                flags |= UInt8(QB_SPEND_COST_ESTIMATED)
            }
            return QbSpendDay(tokens: Int64(entry.totalTokens), dollars: entry.costUSD ?? .nan, flags: flags)
        }
        let windowIsPartial = history.partialDays?.contains(where: days.contains) == true
        let total = rows.withUnsafeBufferPointer { rows in
            qb_spend_window(rows.baseAddress, rows.count, windowIsPartial ? 1 : 0)
        }
        guard total.has_dollars != 0 || total.tokens > 0 || total.token_saturated != 0 else { return nil }

        return TotalSpendSlice(
            provider: provider,
            amountUSD: total.dollars,
            hasDollarAmount: total.has_dollars != 0,
            tokenCount: Double(total.tokens),
            tokenCountSaturated: total.token_saturated != 0,
            estimated: total.estimated != 0,
            isPartial: windowIsPartial,
            hasIncompleteCost: total.incomplete_cost != 0
        )
    }

    /// The `yyyy-MM-dd` keys one Total Spend period covers, including today: `today` and `yesterday`
    /// are single days, `last30` matches `UsageHistoryWindow.totalDays` so the ring and the per-provider
    /// "Last 30 Days" tile cannot disagree.
    static func windowDayKeys(
        for period: TotalSpendPeriod,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Set<String> {
        switch period {
        case .today:
            return [DailyUsageAccumulator.dayKey(from: now, calendar: calendar)]
        case .yesterday:
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: now) else { return [] }
            return [DailyUsageAccumulator.dayKey(from: yesterday, calendar: calendar)]
        case .last30:
            return UsageHistoryWindow.dayKeys(through: now, calendar: calendar)
        }
    }

    /// A history entry's `yyyy-MM-dd` key, accepting the bare, ISO-8601, and 8-digit shapes the
    /// scanners emit. Mirrors `SpendTileMapper`'s normalization so a dormant provider's day lands on
    /// the same key its live tiles would have used.
    private static func dayKey(fromUsageDate rawDate: String, calendar: Calendar) -> String? {
        let value = rawDate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        // Shape checks instead of a compiled regex on this per-row path.
        if ProviderParse.hasISODayShape(value) { return value }
        if let date = OpenUsageISO8601.date(from: value) {
            return DailyUsageAccumulator.dayKey(from: date, calendar: calendar)
        }
        if let prefix = ProviderParse.isoDayPrefix(value) {
            return prefix
        }
        if let compact = ProviderParse.compactDayKey(value) {
            return compact
        }
        return nil
    }

    /// The total for one period across `providers` (pass them in display order; ties keep it).
    /// Slices keep provider display order input only as a stable traversal; metric projection re-ranks.
    ///
    /// `dormantHistories` carries the retained history of spend-capable providers the user has turned
    /// off, keyed by provider ID. A dormant provider has no fresh spend tiles (its snapshot is frozen
    /// at whenever it was last refreshed), so its period is rebuilt from those dated rows instead —
    /// see `slice(for:period:history:)`. A dormant provider whose history has nothing in the window
    /// simply contributes nothing, exactly like an idle enabled one.
    static func total(
        for period: TotalSpendPeriod,
        providers: [Provider],
        snapshots: [String: ProviderSnapshot],
        dormantHistories: [String: ProviderUsageHistory] = [:],
        now: Date = Date(),
        calendar: Calendar = .current,
        selection: SpendPeriodSettings.Selection? = nil
    ) -> TotalSpend {
        let inputs = providers.map { provider in
            Input(provider: provider, source: inputSource(
                period: period, snapshot: snapshots[provider.id], dormantHistory: dormantHistories[provider.id],
                now: now, calendar: calendar, selection: selection
            ))
        }
        return total(for: period, inputs: inputs, now: now, calendar: calendar, selection: selection)
    }

    /// Fold previously resolved sources so a cache miss doesn't look them up a second time.
    static func total(
        for period: TotalSpendPeriod, inputs: [Input], now: Date, calendar: Calendar,
        selection: SpendPeriodSettings.Selection?
    ) -> TotalSpend {
        let slices = inputs.compactMap { input -> TotalSpendSlice? in
            let (provider, source) = (input.provider, input.source)
            if case .history(let history, let legacyCostsEstimated) = source {
                return slice(for: provider, period: period, history: history, now: now,
                             calendar: calendar, selection: selection, legacyCostsEstimated: legacyCostsEstimated)
            }
            guard case .line(let line) = source,
                  case .values(_, let values, _, _, let unknownModels, _) = line else { return nil }

            let dollars = values.filter { $0.kind == .dollars }
            var amount = 0.0
            var hasValidDollarAmount = false
            var dollarAggregationIncomplete = false
            let hasLowerBoundDollar = dollars.contains { $0.isLowerBound == true }
            var estimated = false
            for dollar in dollars {
                guard dollar.number.isFinite, dollar.number >= 0 else {
                    dollarAggregationIncomplete = true
                    continue
                }
                hasValidDollarAmount = true
                estimated = estimated || dollar.estimated
                guard !dollarAggregationIncomplete else { continue }
                let next = amount + dollar.number
                guard next.isFinite else {
                    dollarAggregationIncomplete = true
                    continue
                }
                amount = next
            }
            let tokenValues = values
                .filter { $0.kind == .count && $0.label == "tokens" }
            var tokens = 0.0
            var tokenCountSaturated = tokenValues.contains { $0.tokenCountSaturated == true }
            for tokenValue in tokenValues {
                guard tokenValue.number.isFinite, tokenValue.number >= 0 else {
                    tokenCountSaturated = true
                    continue
                }
                let next = tokens + tokenValue.number
                guard next.isFinite else {
                    tokenCountSaturated = true
                    continue
                }
                tokens = next
            }
            guard !dollars.isEmpty || tokens > 0 || tokenCountSaturated else { return nil }
            let isPartial = values.contains { $0.isPartial == true }

            return TotalSpendSlice(
                provider: provider,
                amountUSD: amount,
                hasDollarAmount: hasValidDollarAmount,
                tokenCount: tokens,
                tokenCountSaturated: tokenCountSaturated,
                estimated: estimated,
                isPartial: isPartial,
                hasIncompleteCost: !unknownModels.isEmpty || (tokens > 0 && !hasValidDollarAmount)
                    || dollarAggregationIncomplete || hasLowerBoundDollar || isPartial
            )
        }
        return TotalSpend(period: period, slices: slices)
    }
}
