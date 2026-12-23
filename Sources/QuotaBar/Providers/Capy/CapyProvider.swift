import Foundation

/// Capy usage from the chats saved on this Mac. An API key is optional and adds billing.
@MainActor
final class CapyProvider: ProviderRuntime {
    let provider: Provider
    private let history: CapyLocalHistory
    private let billing: ProviderCardRuntime
    private let pricing: @Sendable () async -> ModelPricing
    private let now: @Sendable () -> Date

    private static let sourceNote = "From Capy chats saved on this Mac; estimated at public API rates"

    /// Capy's official usage API: the numbers only the account knows.
    static let billingRecipe = ProviderCardRecipe(
        version: 1, id: "capy", name: "Capy", host: "api.capy.ai",
        links: [.init(label: "Usage", url: "https://capy.ai/settings/org/usage")],
        metrics: [
            .init(id: "billed", title: "Billed This Month",
                  request: .init(path: "/api/v1/usage", query: ["from": "{start}"]), period: .month,
                  values: [.init(fields: ["totals.billedDollars"], unit: "dollars")], onDemand: true, optional: true),
            // Unlimited accounts and project keys have no balance to report.
            .init(id: "balance", title: "Balance", request: .init(path: "/api/v1/usage/balance"),
                  values: [.init(fields: ["remainingDollars"], unit: "dollars")], word: "left",
                  onDemand: true, optional: true)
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

    /// An unchanged Capy folder costs one directory listing, so every pass can include it.
    var panelMetersRefreshIncludesHistory: Bool { true }
    var usesAccountingWorker: Bool { false }

    var widgetDescriptors: [WidgetDescriptor] {
        let tiles = WidgetDescriptor.spendTiles(provider: provider)
        return [
            tiles[0],
            .values(id: "capy.month", provider: provider, title: "This Month", isUsagePeriod: true),
            .usageTrend(provider: provider)
                .exportingHistory(scope: .machineLocal, estimatedCost: true, sourceNote: Self.sourceNote),
            tiles[1], tiles[2]
        ] + billing.widgetDescriptors
    }

    func hasLocalCredentials() async -> Bool {
        let history = history
        if await loadOffMainActor({ history.hasLocalHistory() }) { return true }
        return await billing.hasLocalCredentials()
    }

    func refresh() async -> ProviderSnapshot {
        let date = now()
        let history = history
        let pricing = await pricing()
        let hasHistory = await loadOffMainActor { history.hasLocalHistory() }
        let scan = hasHistory ? await loadOffMainActor { history.scan(now: date, pricing: pricing) } : nil

        var snapshot = ProviderSnapshot.make(provider: provider, plan: nil, lines: [], refreshedAt: date)
        if !ProviderRefreshContext.scope.suppressesLiveQuota {
            let hasKey = await billing.hasLocalCredentials()
            guard hasKey || scan != nil else { return .error(provider: provider, error: CapyError.notFound) }
            if hasKey {
                let billed = await billing.refresh()
                if scan == nil { return billed }
                if billed.errorCategory == nil {
                    snapshot.lines = billed.lines.filter { $0 != .noUsageData }
                    snapshot.warning = billed.warning
                } else {
                    // Local usage stays useful while billing is unavailable.
                    snapshot.warning = "Could not load Capy billing. Check the API key in Customize."
                }
            }
        }
        guard let scan else { return snapshot }
        append(scan.usage, to: &snapshot, now: date)
        if scan.isIncomplete { snapshot.historyWarning = "Some Capy chats could not be read. QuotaBar will retry." }
        return snapshot
    }

    private func append(_ usage: LogUsageScan, to snapshot: inout ProviderSnapshot, now: Date) {
        SpendTileMapper.appendTokenUsage(
            usage.series, to: &snapshot.lines, now: now, unknownModelsByDay: usage.unknownModelsByDay,
            modelUsage: usage.modelUsage, modelSourceNote: Self.sourceNote,
            apiEstimateByDay: usage.apiEstimateByDay, estimatedCostDays: usage.estimatedCostDays
        )
        let month = DailyUsageAccumulator.dayKey(from: now, calendar: history.calendar).prefix(8)
        if let line = SpendTileMapper.windowUsageLine(
            label: "This Month", usage: usage.series, windowKeys: Set((1...31).map { month + String(format: "%02d", $0) }),
            estimated: true, unknownModelsByDay: usage.unknownModelsByDay, modelUsage: usage.modelUsage,
            modelSourceNote: Self.sourceNote, partialDays: [], estimatedCostDays: usage.estimatedCostDays
        ) {
            snapshot.lines.append(line)
        }
        SpendTileMapper.appendUsageTrend(usage.series, to: &snapshot.lines, now: now, note: "Local Capy tokens")
        snapshot.usageHistory = ProviderUsageHistory(
            series: usage.series, modelUsage: usage.modelUsage, unknownModelsByDay: usage.unknownModelsByDay,
            apiEstimateByDay: usage.apiEstimateByDay, apiEstimateIncompleteDays: usage.apiEstimateIncompleteDays,
            estimatedCostDays: usage.estimatedCostDays
        )
        snapshot.historyRefreshedAt = now
        MetricLine.appendNoDataIfNeeded(&snapshot.lines)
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
