import Foundation

/// Swift reference for Antigravity's local usage accounting: token totals, spend estimates, and the
/// usage trend from conversations Antigravity already wrote to disk. It contacts nobody and reads no
/// login (see `GoogleTermsPolicy`). The app itself runs `RustAntigravityProvider`.
@MainActor
final class AntigravityProvider: ProviderRuntime {
    let provider = Provider(id: "antigravity", displayName: "Antigravity", icon: .providerMark("antigravity"))

    let dbUsageScanner: AntigravityDbUsageScanner
    let now: @Sendable () -> Date
    let pricing: @Sendable () async -> ModelPricing

    private static let usageSourceNote = "From your Antigravity conversations"

    init(
        dbUsageScanner: AntigravityDbUsageScanner = AntigravityDbUsageScanner(),
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = { ModelPricingStore.shared.current() }
    ) {
        self.dbUsageScanner = dbUsageScanner
        self.now = now
        self.pricing = pricing
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [WidgetDescriptor.usageTrend(provider: provider)
            .exportingHistory(
                scope: .machineLocal,
                estimatedCost: true,
                sourceNote: Self.usageSourceNote
            )] + WidgetDescriptor.spendTiles(provider: provider)
    }

    func hasLocalCredentials() async -> Bool {
        // Listing the conversation directories reads no credentials and contacts nobody.
        let dbUsageScanner = self.dbUsageScanner
        return await loadOffMainActor { dbUsageScanner.hasConversationStores() }
    }

    func refresh() async -> ProviderSnapshot {
        let scope = ProviderRefreshContext.scope
        let refreshedAt = now()
        let historyTask: Task<LocalHistoryResult?, Never>?
        if scope.skipsLocalAccounting {
            historyTask = nil
        } else {
            historyTask = Task { await scanLocalHistory(through: refreshedAt) }
        }

        return await withTaskCancellationHandler {
            do {
                // Meters-only passes (menu-bar ticks, panel phase 1) have no meters to read. They only
                // report whether any local history exists; the data store keeps prior history lines.
                if scope.skipsLocalAccounting {
                    let dbUsageScanner = self.dbUsageScanner
                    let hasHistory = await loadOffMainActor { dbUsageScanner.hasConversationStores() }
                    try Task.checkCancellation()
                    guard hasHistory else { throw AntigravityError.noLocalHistory }
                    return ProviderSnapshot.make(
                        provider: provider,
                        plan: nil,
                        lines: [],
                        refreshedAt: refreshedAt,
                        usageHistory: nil,
                        replacesPriorQuotaProgress: scope.refreshesQuotaDomain
                    )
                }

                let history = await historyTask?.value
                try Task.checkCancellation()
                guard let history else { throw AntigravityError.noLocalHistory }

                return ProviderSnapshot.make(
                    provider: provider,
                    plan: nil,
                    lines: history.lines,
                    refreshedAt: refreshedAt,
                    usageHistory: history.history,
                    historyWarning: history.warning,
                    replacesPriorQuotaProgress: scope.refreshesQuotaDomain
                )
            } catch is CancellationError {
                return cancelledRefreshSnapshot(provider: provider)
            } catch {
                guard !Task.isCancelled else { return cancelledRefreshSnapshot(provider: provider) }
                return ProviderSnapshot.error(provider: provider, error: error)
            }
        } onCancel: {
            historyTask?.cancel()
        }
    }

    private struct LocalHistoryResult: Sendable {
        let history: ProviderUsageHistory?
        let lines: [MetricLine]
        let warning: String?
    }

    private func scanLocalHistory(through refreshedAt: Date) async -> LocalHistoryResult? {
        guard !Task.isCancelled else { return nil }
        let scanResult = await dbUsageScanner.scanWithStatus(
            daysBack: UsageHistoryWindow.lifetimeDays(through: refreshedAt),
            now: refreshedAt,
            pricing: await pricing()
        )
        guard !Task.isCancelled else { return nil }
        guard let scan = scanResult.scan else {
            guard scanResult.hasReadFailures else { return nil }
            return LocalHistoryResult(
                history: nil,
                lines: [],
                warning: "Antigravity conversation history could not be updated. Any displayed totals are last known and may be stale."
            )
        }

        let partialDays = scan.unmeasuredUsageDays ?? []
        let hasOnlyUnmeasuredUsage = scan.series.daily.isEmpty && !partialDays.isEmpty
        let history = hasOnlyUnmeasuredUsage ? nil : ProviderUsageHistory(
            series: scan.series,
            modelUsage: scan.modelUsage,
            unknownModelsByDay: scan.unknownModelsByDay,
            apiEstimateByDay: scan.apiEstimateByDay,
            apiEstimateIncompleteDays: scan.apiEstimateIncompleteDays,
            partialDays: scan.unmeasuredUsageDays
        )
        var lines: [MetricLine] = []
        if !hasOnlyUnmeasuredUsage {
            SpendTileMapper.appendTokenUsage(
                scan.series,
                to: &lines,
                now: refreshedAt,
                unknownModelsByDay: scan.unknownModelsByDay,
                modelUsage: scan.modelUsage,
                modelSourceNote: Self.usageSourceNote,
                partialDays: partialDays,
                apiEstimateByDay: scan.apiEstimateByDay
            )
            SpendTileMapper.appendUsageTrend(
                scan.series,
                to: &lines,
                now: refreshedAt,
                note: Self.usageSourceNote,
                partialDays: partialDays,
                partialNote: "incomplete Antigravity history is shown as a lower bound"
            )
        }
        let warning = partialDays.isEmpty
            ? (scanResult.hasReadFailures
                ? "Some Antigravity conversation stores could not be read. Visible totals are lower bounds."
                : nil)
            : (scanResult.hasReadFailures
                ? "Some Antigravity conversation stores could not be read, and some history could not be dated or counted. Visible totals are lower bounds."
                : "Some Antigravity history could not be dated or counted. Visible totals are lower bounds.")
        return LocalHistoryResult(history: history, lines: lines, warning: warning)
    }
}
