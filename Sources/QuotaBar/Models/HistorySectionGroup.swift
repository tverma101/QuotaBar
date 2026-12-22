import Foundation

/// One Usage History card. Several accounts of one provider family (Claude, Codex) share a card, the way
/// the dashboard's Total Spend card gives them one row, with each account's own total behind a disclosure.
struct HistorySectionGroup: Identifiable, Equatable {
    /// The card's totals and models: the only section as it is, or every account's added together.
    let section: HistoryProviderSection
    /// Each account's section, in report order. Empty when the family has a single section.
    let accounts: [HistoryProviderSection]

    var id: String { section.id }

    /// Folds sections by family. A family takes the place of its first account.
    static func groups(for report: HistoryReport) -> [HistorySectionGroup] {
        let byFamily = Dictionary(grouping: report.sections) { ProviderAccountID.family(of: $0.providerID) }
        var emitted = Set<String>()
        return report.sections.compactMap { section in
            let family = ProviderAccountID.family(of: section.providerID)
            guard ProviderAccountID.families.contains(family), let accounts = byFamily[family], accounts.count > 1
            else { return HistorySectionGroup(section: section, accounts: []) }
            guard emitted.insert(family).inserted else { return nil }
            return HistorySectionGroup(section: merged(accounts, family: family, range: report.range),
                                       accounts: accounts)
        }
    }

    private static func merged(
        _ accounts: [HistoryProviderSection], family: String, range: HistoryDateRange
    ) -> HistoryProviderSection {
        let tokens = addTokens(accounts.map { ($0.tokens, $0.tokenCountSaturated) })
        let cost = addCosts(accounts.map { ($0.cost, $0.hasIncompleteCost) })
        let estimates = accounts.compactMap(\.apiEstimate)
        var order: [String] = []
        var rowsBySlug: [String: [HistoryModelRow]] = [:]
        for row in accounts.flatMap(\.rows) {
            let key = row.slug.lowercased()
            if rowsBySlug[key] == nil { order.append(key) }
            rowsBySlug[key, default: []].append(row)
        }
        let rows = order.compactMap { rowsBySlug[$0] }.map { matching in
            let tokens = addTokens(matching.map { ($0.tokens, $0.tokenCountSaturated) })
            let cost = addCosts(matching.map { ($0.cost, $0.hasIncompleteCost) })
            return HistoryModelRow(providerID: family, slug: matching[0].slug, tokens: tokens.total, cost: cost.total,
                                   hasIncompleteCost: cost.isIncomplete, tokenCountSaturated: tokens.isSaturated)
        }
        return HistoryProviderSection(
            providerID: family,
            displayName: family == "codex" ? "Codex" : "Claude",
            tokens: tokens.total,
            tokenCountSaturated: tokens.isSaturated,
            cost: cost.total,
            hasEstimatedCost: accounts.contains(where: \.hasEstimatedCost),
            hasIncompleteCost: cost.isIncomplete,
            // An account without an estimate has usage that couldn't be estimated, so no total stands.
            apiEstimate: estimates.count == accounts.count ? addCosts(estimates.map { ($0, false) }).total : nil,
            rows: rows.sorted { HistoryDashboardAggregator.modelRowPrecedes($0, $1, range: range) }
        )
    }

    private static func addTokens(_ values: [(tokens: Int, saturated: Bool)]) -> (total: Int, isSaturated: Bool) {
        var total = 0
        var saturated = false
        for value in values {
            saturated = saturated || value.saturated || total > Int.max - value.tokens
            total = ProviderParse.addingSaturating(total, value.tokens)
        }
        return (total, saturated)
    }

    /// Nil only when no value is priced. A sum past the finite range keeps its subtotal as a minimum.
    private static func addCosts(_ values: [(cost: Double?, incomplete: Bool)]) -> (total: Double?, isIncomplete: Bool) {
        var total: Double?
        var incomplete = false
        for value in values {
            incomplete = incomplete || value.incomplete
            guard let cost = value.cost else { continue }
            let next = (total ?? 0) + cost
            if next.isFinite { total = next } else { incomplete = true }
        }
        return (total, incomplete)
    }
}
