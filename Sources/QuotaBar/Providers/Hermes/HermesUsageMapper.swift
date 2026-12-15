import Foundation

/// Turns a Hermes scan into the card's rows: Today / This Week / This Month token rows (with cost when
/// Hermes priced the sessions and a per-model breakdown on hover) plus the Usage Trend chart. A period
/// with no usage at all is left unbacked so the tile reads "No data" — the same rule as every other
/// provider's spend tiles.
enum HermesUsageMapper {
    /// Names the local source on hover. Token counts are measured by Hermes itself; the cost is Hermes'
    /// own per-session estimate (`estimated_cost_usd`).
    static let sourceNote = "From your Hermes state database"

    /// Models above this count fold into "Other" (mirrors the spend tiles' `namedModelCap`).
    private static let namedModelCap = 3

    static func lines(scan: HermesUsageScan, now: Date) -> [MetricLine] {
        var lines: [MetricLine] = []

        for period in HermesPeriod.allCases {
            guard let usage = scan.periods.first(where: { $0.period == period }), hasUsage(usage) else {
                continue
            }
            lines.append(.values(
                label: period.displayName,
                values: values(usage),
                modelBreakdown: breakdown(
                    models: scan.modelUsageByPeriod[period] ?? [],
                    totalTokens: usage.counts.total,
                    totalCostUSD: usage.costUSD
                )
            ))
        }

        if !scan.daily.daily.isEmpty {
            SpendTileMapper.appendUsageTrend(
                scan.daily,
                to: &lines,
                now: now,
                note: sourceNote,
                partialDays: scan.partialDays,
                // The scanner only marks a day partial when a session is still running that day.
                partialNote: "days with an active Hermes session are partial until it ends"
            )
        }

        MetricLine.appendNoDataIfNeeded(&lines)
        return lines
    }

    /// A period with any real usage: tokens used or dollars priced. A zero-token, zero-cost period is
    /// idle and gets no tile (→ "No data"), not a fabricated "0 tokens".
    private static func hasUsage(_ usage: HermesPeriodUsage) -> Bool {
        usage.counts.total > 0 || (usage.costUSD ?? 0) > 0
    }

    /// The row's values: estimated dollars first (Hermes' own per-session estimate), then the measured
    /// token count — rendered combined as "$4.08 · 1.2M tokens", like every spend tile.
    private static func values(_ usage: HermesPeriodUsage) -> [MetricValue] {
        var values: [MetricValue] = []
        if let costUSD = usage.costUSD {
            values.append(MetricValue(number: costUSD, kind: .dollars, estimated: true, isPartial: usage.isPartial))
        }
        values.append(MetricValue(
            number: Double(usage.counts.total),
            kind: .count,
            label: "tokens",
            estimated: usage.isPartial,
            isPartial: usage.isPartial
        ))
        return values
    }

    /// Per-model attribution for the period's hover panel: ranked by tokens, top `namedModelCap` named
    /// and the rest folded into "Other" (which still lists them in its tooltip).
    private static func breakdown(
        models: [HermesModelUsage],
        totalTokens: Int,
        totalCostUSD: Double?
    ) -> ModelUsageBreakdown? {
        guard !models.isEmpty else { return nil }

        var named: [ModelUsageEntry] = []
        var otherTokens = 0
        var otherSaturated = false
        var otherCost: Double?
        var otherCostOverflowed = false
        var otherModels: [ModelUsageVariant] = []
        var otherHasPartial = false
        // Same fold policy as the spend tiles (Unattributed always folds; an unpriced tail model
        // folds unless its token volume is material — tenth of the leader's, ≥10M outright), though
        // Hermes ranks named rows by tokens while spend tiles rank by cost first.
        let unpricedTokenFloor = max((models.first?.tokens ?? 0) / 10, 10_000_000)

        for model in models {
            let name = model.model.nilIfEmpty ?? ModelUsageEntry.unattributedModelName
            let isUnattributed = name.caseInsensitiveCompare(ModelUsageEntry.unattributedModelName) == .orderedSame
            let unpricedHeavyweight = model.costUSD == nil && model.tokens >= unpricedTokenFloor
            let entry = ModelUsageEntry(
                model: name,
                totalTokens: model.tokens,
                costUSD: model.costUSD,
                costIsComplete: model.isPartial ? false : nil
            )
            if isUnattributed || (named.count >= namedModelCap && !unpricedHeavyweight) {
                if model.tokens > 0 && otherTokens > Int.max - model.tokens { otherSaturated = true }
                otherTokens = ProviderParse.addingSaturating(otherTokens, model.tokens)
                // Same cost policy as the spend-tile accumulator: a non-finite or overflowing
                // dollar sum stops being a total at all and marks Other incomplete instead of
                // rendering a clipped number.
                if let cost = model.costUSD, !otherCostOverflowed {
                    if cost.isFinite, cost >= 0, ((otherCost ?? 0) + cost).isFinite {
                        otherCost = (otherCost ?? 0) + cost
                    } else {
                        otherCostOverflowed = true
                        otherHasPartial = true
                    }
                }
                otherModels.append(ModelUsageVariant(
                    model: name,
                    totalTokens: model.tokens,
                    costUSD: model.costUSD,
                    costIsComplete: model.isPartial ? false : nil
                ))
                // A folded unpriced model leaves Other's dollar total a lower bound, same as a
                // partially-priced one — the collapsed row must not read as a complete spend.
                otherHasPartial = otherHasPartial || model.isPartial || (model.costUSD == nil && model.tokens > 0)
            } else {
                named.append(entry)
            }
        }
        if otherTokens > 0 || (otherCost ?? 0) > 0 {
            named.append(contentsOf: ModelUsageEntry(
                model: ModelUsageEntry.otherModelName,
                totalTokens: otherTokens,
                costUSD: otherCost,
                variants: otherModels,
                costIsComplete: otherHasPartial ? false : nil,
                tokenCountSaturated: otherSaturated ? true : nil
            ).presentedRows())
        }
        guard !named.isEmpty else { return nil }
        return ModelUsageBreakdown(
            totalTokens: totalTokens,
            totalCostUSD: totalCostUSD,
            models: named,
            sourceNote: sourceNote
        )
    }
}
