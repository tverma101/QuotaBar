import Foundation

/// Capy usage from the chats saved on this Mac. An API key is optional and adds billing.
@MainActor
final class CapyProvider: ProviderRuntime {
    let provider: Provider
    private let history: CapyLocalHistory
    private let billing: ProviderCardRuntime
    private let pricing: @Sendable () async -> ModelPricing
    private let now: @Sendable () -> Date

    private static let historyDescriptor = UsageHistoryDescriptor(
        scope: .machineLocal, estimatedCost: true,
        sourceNote: "From Capy chats saved on this Mac; estimated at public API rates", includesThisMonth: true
    )

    /// Capy's official usage API: the numbers only the account knows.
    static let billingRecipe = ProviderCardRecipe(
        version: 1, id: "capy", name: "Capy", host: "api.capy.ai",
        links: [.init(label: "Usage", url: "https://capy.ai/settings/org/usage")],
        metrics: [
            .init(id: "billed", title: "Billed This Month",
                  request: .init(path: "/api/v1/usage", query: ["from": "{start}"]), period: .month,
                  values: [.init(fields: ["totals.billedDollars"], unit: "dollars")], optional: true),
            // Unlimited accounts and project keys have no balance to report.
            .init(id: "balance", title: "Balance", request: .init(path: "/api/v1/usage/balance"),
                  values: [.init(fields: ["remainingDollars"], unit: "dollars")], word: "left",
                  optional: true)
        ]
    )

    init(
        history: CapyLocalHistory = CapyLocalHistory(),
        keys: ProviderCardStore = ProviderCardStore(),
        http: any HTTPClient = NoRedirectHTTPClient(),
        pricing: @escaping @Sendable () async -> ModelPricing = { ModelPricingStore.shared.current() },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.history = history
        self.pricing = pricing
        self.now = now
        billing = ProviderCardRuntime(
            recipe: Self.billingRecipe, keys: keys.keyStore(for: Self.billingRecipe), http: http,
            now: now, calendar: history.calendar
        )
        provider = billing.provider
    }

    /// Only changed files are read, so there is little to hand to a worker. The scan keeps to the CPU limit
    /// that work inside the app shares.
    var usesAccountingWorker: Bool { false }

    var widgetDescriptors: [WidgetDescriptor] {
        let tiles = WidgetDescriptor.spendTiles(provider: provider)
        return [
            .usageTrend(provider: provider).exportingHistory(
                scope: .machineLocal, estimatedCost: true,
                sourceNote: Self.historyDescriptor.sourceNote, includesThisMonth: true
            ),
            tiles[0], tiles[1], tiles[2],
            .values(id: "capy.month", provider: provider, title: "This Month", isUsagePeriod: true)
        ] + billing.widgetDescriptors
    }

    func hasLocalCredentials() async -> Bool {
        let history = history
        if await loadOffMainActor({ history.hasLocalHistory() }) { return true }
        return await billing.hasLocalCredentials()
    }

    func refresh() async -> ProviderSnapshot {
        let scope = ProviderRefreshContext.scope
        let date = now()
        let history = history
        let hasHistory = await loadOffMainActor { history.hasLocalHistory() }

        var snapshot = ProviderSnapshot.make(provider: provider, plan: nil, lines: [], refreshedAt: date)
        if !scope.suppressesLiveQuota {
            let hasKey = await billing.hasLocalCredentials()
            guard hasKey || hasHistory else { return .error(provider: provider, error: CapyError.notFound) }
            if hasKey {
                let billed = await billing.refresh()
                if !hasHistory { return billed }
                if billed.errorCategory == nil {
                    snapshot.lines = billed.lines.filter { $0 != .noUsageData }
                    snapshot.warning = billed.warning
                } else {
                    // Local usage stays useful while billing is unavailable.
                    snapshot.warning = "Could not load Capy billing. Check the API key in Customize."
                }
            }
        }
        guard hasHistory, !scope.skipsLocalAccounting else { return snapshot }

        let pricing = await pricing()
        let scan = await loadOffMainActor { history.scan(now: date, pricing: pricing) }
        guard !Task.isCancelled else { return cancelledRefreshSnapshot(provider: provider) }
        snapshot = UsageHistorySnapshotRenderer.render(
            local: snapshot,
            history: ProviderUsageHistory(
                series: scan.usage.series, modelUsage: scan.usage.modelUsage,
                unknownModelsByDay: scan.usage.unknownModelsByDay, apiEstimateByDay: scan.usage.apiEstimateByDay,
                apiEstimateIncompleteDays: scan.usage.apiEstimateIncompleteDays,
                partialDays: scan.usage.unmeasuredUsageDays, estimatedCostDays: scan.usage.estimatedCostDays
            ),
            descriptor: Self.historyDescriptor, now: date, combined: false
        )
        snapshot.historyRefreshedAt = date
        if scan.isIncomplete { snapshot.historyWarning = "Some Capy chats could not be read. QuotaBar will retry." }
        return snapshot
    }
}

extension CapyProvider: APIKeyManaging {
    var apiKeyStatus: APIKeyStatus { billing.apiKeyStatus }
    func currentAPIKey() -> String? { billing.currentAPIKey() }
    func saveAPIKey(_ key: String) throws { try billing.saveAPIKey(key) }
    func deleteAPIKey() throws { try billing.deleteAPIKey() }
}

enum CapyError: LocalizedError, CategorizedError {
    case notFound

    var errorDescription: String? { "No Capy chats found on this Mac. Open the Capy app, then refresh." }
    var errorCategory: ErrorCategory { .notLoggedIn }
}
