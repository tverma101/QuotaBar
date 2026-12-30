import Foundation

@MainActor
final class FreebuffProvider: ProviderRuntime {
    private static let usageFailureDiagnosticPrefix = "auth.freebuff.usage.failure."

    let provider = Provider(
        id: "freebuff",
        displayName: "Freebuff",
        icon: .providerMark("freebuff"),
        links: [
            ProviderLink(label: "Dashboard", url: "https://codebuff.com/account")
        ]
    )

    let authStore: FreebuffAuthStore
    let usageClient: FreebuffUsageClient
    let customQuotaTransport: FreebuffCustomQuotaTransport?
    let historyScanner: FreebuffDesktopUsageScanner
    let hostedScanner: FreebuffHostedUsageScanner
    let modelCatalog: FreebuffModelCatalog
    let historyTrigger: FreebuffHistoryTrigger
    /// Supplements hosted receipts with steps a local TPS feeder already measured for the same run.
    let receiptLedger: FreebuffReceiptLedger?
    let defaults: UserDefaults
    let pricing: @Sendable () async -> ModelPricing
    let now: @Sendable () -> Date
    private(set) var quotaObservation: FreebuffQuotaObservation?

    func unloadLocalAccountingCachesForMemoryPressure() async {
        await historyScanner.unloadCachesForMemoryPressure()
        await hostedScanner.unloadCachesForMemoryPressure()
    }

    init(
        historyScanner: FreebuffDesktopUsageScanner = FreebuffDesktopUsageScanner(),
        hostedScanner: FreebuffHostedUsageScanner = FreebuffHostedUsageScanner(),
        authStore: FreebuffAuthStore = FreebuffAuthStore(),
        usageClient: FreebuffUsageClient = FreebuffUsageClient(),
        customQuotaTransport: FreebuffCustomQuotaTransport? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        modelCatalog: FreebuffModelCatalog = FreebuffModelCatalog(),
        historyTrigger: FreebuffHistoryTrigger? = nil,
        receiptLedger: FreebuffReceiptLedger? = nil,
        defaults: UserDefaults = .standard,
        pricing: @escaping @Sendable () async -> ModelPricing = { ModelPricingStore.shared.current() }
    ) {
        self.authStore = authStore
        self.historyScanner = historyScanner
        self.hostedScanner = hostedScanner
        self.usageClient = usageClient
        self.customQuotaTransport = customQuotaTransport
        self.now = now
        self.modelCatalog = modelCatalog
        self.historyTrigger = historyTrigger ?? FreebuffHistoryTrigger()
        self.receiptLedger = receiptLedger
        self.defaults = defaults
        self.pricing = pricing
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .boundedCount(id: "freebuff.session", provider: provider, title: "Session Pool",
                          metricLabel: "Session Pool", limit: 1, suffix: "sessions")
                .exportingLimit("sessionPool", unit: "sessions")
                .hidingWhenEmpty(),
            .boundedCount(id: "freebuff.daily", provider: provider, title: "Daily",
                          metricLabel: "Daily", limit: 1, suffix: "sessions",
                          periodDurationMs: MetricPeriod.dayMs)
                .exportingLimit("daily", unit: "sessions")
                .hidingWhenEmpty(),
            .boundedCount(id: "freebuff.weekly", provider: provider, title: "Weekly",
                          metricLabel: "Weekly", limit: 1, suffix: "sessions",
                          periodDurationMs: MetricPeriod.weekMs)
                .exportingLimit("weekly", unit: "sessions")
                .hidingWhenEmpty(),
            .boundedCount(id: "freebuff.fiveDay", provider: provider, title: "5-Day",
                          metricLabel: "5-Day", limit: 1, suffix: "sessions",
                          periodDurationMs: FreebuffUsageMapper.fiveDayPeriodMs)
                .exportingLimit("fiveDay", unit: "sessions")
                .hidingWhenEmpty(),
            .boundedCount(id: "freebuff.monthly", provider: provider, title: "Monthly",
                          metricLabel: "Monthly", limit: 1, suffix: "sessions")
                .exportingLimit("monthly", unit: "sessions")
                .hidingWhenEmpty(),
            .boundedCount(id: "freebuff.premiumSessions", provider: provider, title: "Premium Sessions",
                          metricLabel: "Premium Sessions", limit: 1, suffix: "sessions",
                          periodDurationMs: MetricPeriod.dayMs)
                .exportingLimit("premiumSessions", unit: "sessions")
                .hidingWhenEmpty(),
            .boundedCount(id: "freebuff.freePremiumSessions", provider: provider, title: "Free Premium Sessions",
                          metricLabel: "Free Premium Sessions", limit: 1, suffix: "sessions",
                          periodDurationMs: MetricPeriod.dayMs)
                .exportingLimit("freePremiumSessions", unit: "sessions")
                .hidingWhenEmpty(),
            .boundedCount(id: "freebuff.freebucksDaily", provider: provider, title: "Daily Hours",
                          metricLabel: "Daily Hours", limit: 1, suffix: "hours",
                          periodDurationMs: MetricPeriod.dayMs)
                .exportingLimit("dailyHours", unit: "hours")
                .hidingWhenEmpty()
                .showingSessionTimersInMenuBar(metricLabel: "Active Sessions"),
            .values(id: "freebuff.freebucksBalance", provider: provider, title: "Hours Balance",
                    metricLabel: "Hours Balance", selection: .kind(.count))
                .exportingLimit("hoursBalance", kind: .balance, unit: "hours", source: .value(kind: .count))
                .hidingWhenEmpty()
                .exportingHistory(scope: .accountWide, estimatedCost: true,
                                  sourceNote: Self.historySourceNote),
            .values(id: "freebuff.monthlySpend", provider: provider, title: "Monthly Spend",
                    metricLabel: "Monthly Spend", selection: .kind(.dollars), valueWord: "spent")
                .hidingWhenEmpty(),
            .usageTrend(provider: provider)
        ] + WidgetDescriptor.spendTiles(provider: provider)
    }

    func hasLocalCredentials() async -> Bool {
        await loadOffMainActor { [authStore] in authStore.hasLocalCredentials() }
    }

    var permitsCachedQuota: Bool {
        customQuotaTransport?.hasRecipe ?? usageClient.hasTransport
    }

    func refresh() async -> ProviderSnapshot {
        guard !Task.isCancelled else { return cancelledRefreshSnapshot(provider: provider) }
        let scope = ProviderRefreshContext.scope
        // `.localAccounting` only rereads saved receipts, so it doesn't count as a history read.
        if scope == .panelAccounting || scope == .full { historyTrigger.historyWasFolded(now: now()) }
        if scope.suppressesLiveQuota {
            return await ScanWorkerClient.shared.foldOnlySnapshot(provider: provider) {
                await self.refreshInProcess()
            }
        }
        return await refreshInProcess()
    }

    private func refreshInProcess() async -> ProviderSnapshot {
        guard !Task.isCancelled else { return cancelledRefreshSnapshot(provider: provider) }
        let scope = ProviderRefreshContext.scope
        let usageClient: FreebuffUsageClient
        let configurationWarning: String?
        do {
            usageClient = try await loadOffMainActor { [customQuotaTransport, fallback = self.usageClient] in
                try customQuotaTransport?.client() ?? fallback
            }
            configurationWarning = nil
            DiagnosticGate.clearFailure("auth.freebuff.quota-configuration")
        } catch {
            if ProviderCancellation.isCancellation(error) { return cancelledRefreshSnapshot(provider: provider) }
            DiagnosticGate.logOnce(for: "auth.freebuff.quota-configuration") {
                AppLog.error(LogTag.auth("freebuff"), "Custom quota configuration could not be loaded")
            }
            usageClient = FreebuffUsageClient()
            configurationWarning = "Check your Freebuff custom quota configuration with quotabar provider quota list."
        }
        let canFetch = usageClient.hasTransport
        let hostedDetailEnabled = usageClient.supportsHostedDetail && defaults.bool(forKey: Self.hostedDetailDefaultsKey)
        var auth: FreebuffAuth?
        var authError: (any Error)?
        if canFetch || !scope.skipsLocalAccounting {
            do {
                auth = try await loadOffMainActor { [authStore] in try authStore.loadAuth() }
                if auth == nil { authError = FreebuffAuthError.notLoggedIn }
            } catch {
                if ProviderCancellation.isCancellation(error) { return cancelledRefreshSnapshot(provider: provider) }
                authError = error
            }
        }
        let snapshot: ProviderSnapshot
        if !canFetch {
            quotaObservation = nil
            // Empty live value rows replace cached wallet and session values during partial snapshot merges.
            snapshot = .make(provider: provider, plan: nil, lines: [
                .values(label: "Hours Balance", values: []),
                .values(label: "Monthly Spend", values: []),
                .values(label: "Active Sessions", values: [], expiriesAt: [])
            ], refreshedAt: now(), warning: configurationWarning ?? FreebuffUsageError.liveAccessUnavailable.localizedDescription,
                             clearsPriorMenuBarQuotaState: true, activeSessions: [])
        } else if scope.suppressesLiveQuota {
            snapshot = .make(provider: provider, plan: nil, lines: [], refreshedAt: now())
        } else if let auth {
            snapshot = await refreshQuota(client: usageClient, auth: auth)
            if scope.skipsLocalAccounting, hostedDetailEnabled, let quotaObservation {
                historyTrigger.quotaWasRead(
                    quotaObservation, hasActiveSession: snapshot.activeSessions?.isEmpty == false,
                    accountToken: auth.token, now: now()
                )
            }
        } else {
            snapshot = .error(provider: provider, error: authError ?? FreebuffAuthError.notLoggedIn)
        }
        guard !scope.skipsLocalAccounting, !Task.isCancelled else { return snapshot }
        var result = snapshot
        do {
            let scanNow = now()
            var hostedReceipts: [FreebuffUsageReceipt] = []
            // Only receipts read fresh in this pass are eligible for extension: a cached
            // "running" receipt may belong to a run that has since finished.
            var receiptsAreFresh = false
            var incompleteHistory = !canFetch || auth == nil
            if auth == nil, canFetch { result.historyWarning = authError?.localizedDescription }
            if let auth {
                // The transport and preference both have to authorize fetching new receipts.
                if !canFetch || scope == .localAccounting || !hostedDetailEnabled {
                    hostedReceipts = try await hostedScanner.cachedReceipts(auth: auth)
                } else {
                    do {
                        hostedReceipts = try await hostedScanner.scan(auth: auth, client: usageClient, now: scanNow)
                        receiptsAreFresh = true
                        DiagnosticGate.clearFailure("auth.freebuff.hosted-history.failure")
                    } catch FreebuffHostedReceiptStore.ReadError.changingReceipts {
                        throw FreebuffHostedReceiptStore.ReadError.changingReceipts
                    } catch {
                        try ProviderCancellation.rethrowIfCancellation(error)
                        DiagnosticGate.logOnce(for: "auth.freebuff.hosted-history.failure") {
                            AppLog.warn(LogTag.auth("freebuff"), "hosted token history read failed: \(error.localizedDescription)")
                        }
                        hostedReceipts = try await hostedScanner.cachedReceipts(auth: auth)
                        incompleteHistory = true
                        result.historyWarning = "Freebuff's hosted token history couldn't be refreshed. Totals may be incomplete."
                    }
                }
                var shouldRefreshCatalog = usageClient.supportsModelCatalog && scope != .localAccounting && hostedDetailEnabled
                    && !ProviderRefreshContext.skipModelCatalogRefresh
                if shouldRefreshCatalog, hostedReceipts.isEmpty {
                    shouldRefreshCatalog = try await historyScanner.hasHistory(now: scanNow)
                }
                if shouldRefreshCatalog {
                    do {
                        try await modelCatalog.refresh(auth: auth, client: usageClient, now: scanNow)
                        DiagnosticGate.clearFailure("auth.freebuff.catalog.failure")
                    } catch {
                        try ProviderCancellation.rethrowIfCancellation(error)
                        DiagnosticGate.logOnce(for: "auth.freebuff.catalog.failure") {
                            AppLog.warn(LogTag.auth("freebuff"), "model catalogue refresh failed: \(error.localizedDescription)")
                        }
                        if result.historyWarning == nil {
                            result.historyWarning = "Freebuff model names couldn't be refreshed. Saved model data is still available."
                        }
                    }
                }
            }
            let catalog = await modelCatalog.currentOrBundled()
            // A running run's hosted receipt trails steps a local TPS feeder already measured.
            // Extend only runs the hosted store knows, keeping the larger count per run.
            if let receiptLedger {
                if receiptsAreFresh, !hostedReceipts.isEmpty {
                    do {
                        let toExtend = hostedReceipts
                        hostedReceipts = try await loadOffMainActor { try receiptLedger.extending(toExtend) }
                        DiagnosticGate.clearFailure("auth.freebuff.receipt-ledger")
                    } catch {
                        try ProviderCancellation.rethrowIfCancellation(error)
                        DiagnosticGate.logOnce(for: "auth.freebuff.receipt-ledger") {
                            AppLog.warn(LogTag.auth("freebuff"), "local step ledger could not be read; hosted receipts are unchanged")
                        }
                    }
                } else {
                    // Nothing was eligible, so a previous failure must not stay latched forever.
                    DiagnosticGate.clearFailure("auth.freebuff.receipt-ledger")
                }
            }
            if var scan = try await historyScanner.scan(now: scanNow, pricing: pricing(), modelCatalog: catalog,
                                                       hostedReceipts: hostedReceipts) {
                DiagnosticGate.clearFailure("auth.freebuff.history.failure")
                let usage = scan.usage
                let firstDay = DailyUsageAccumulator.dayKey(from: Calendar.current.date(byAdding: .day, value: -29, to: scanNow)!)
                let today = DailyUsageAccumulator.dayKey(from: scanNow)
                if scan.unexplainedPartialDays.contains(where: { $0 >= firstDay && $0 <= today }) {
                    DiagnosticGate.logOnce(for: "auth.freebuff.history.missing-receipts") {
                        AppLog.warn(LogTag.auth("freebuff"), "token history contains incomplete or missing usage receipts")
                    }
                    if result.historyWarning == nil {
                        result.historyWarning = "Some Freebuff runs have no complete token receipt. Totals include only measured usage."
                    }
                } else {
                    DiagnosticGate.clearFailure("auth.freebuff.history.missing-receipts")
                }
                if incompleteHistory { scan.partialDays.formUnion(usage.series.daily.map(\.date)) }
                result.usageHistory = ProviderUsageHistory(
                    series: usage.series, modelUsage: usage.modelUsage,
                    unknownModelsByDay: usage.unknownModelsByDay, apiEstimateByDay: usage.apiEstimateByDay,
                    apiEstimateIncompleteDays: usage.apiEstimateIncompleteDays,
                    partialDays: scan.partialDays, estimatedCostDays: usage.estimatedCostDays
                )
                SpendTileMapper.appendTokenUsage(
                    usage.series, to: &result.lines, now: scanNow, estimated: true,
                    unknownModelsByDay: usage.unknownModelsByDay,
                    modelUsage: usage.modelUsage,
                    modelSourceNote: Self.historySourceNote,
                    partialDays: scan.partialDays,
                    apiEstimateByDay: usage.apiEstimateByDay, estimatedCostDays: usage.estimatedCostDays
                )
                SpendTileMapper.appendUsageTrend(
                    usage.series, to: &result.lines, now: scanNow,
                    note: Self.historySourceNote,
                    partialDays: scan.partialDays
                )
            }
        } catch is CancellationError {
            return cancelledRefreshSnapshot(provider: provider)
        } catch FreebuffHostedReceiptStore.ReadError.changingReceipts {
            // A writer was still committing after the bounded retry budget. Do not fold a torn or
            // incomplete receipt set: leaving `usageHistory` nil lets the snapshot merge carry the
            // previous complete history forward until the next pass.
            DiagnosticGate.logOnce(for: "auth.freebuff.history.changing") {
                AppLog.warn(LogTag.auth("freebuff"), "hosted receipt history remained busy through the read retry budget")
            }
            result.historyWarning = "Freebuff's saved token history is busy updating. Totals may be incomplete."
        } catch {
            DiagnosticGate.logOnce(for: "auth.freebuff.history.failure") {
                AppLog.warn(LogTag.auth("freebuff"), "token history read failed: \(error.localizedDescription)")
            }
            result.historyWarning = FreebuffUsageError.localHistoryUnreadable.localizedDescription
        }
        return result
    }

    private func refreshQuota(client: FreebuffUsageClient, auth: FreebuffAuth) async -> ProviderSnapshot {
        quotaObservation = nil
        guard !Task.isCancelled else { return cancelledRefreshSnapshot(provider: provider) }
        do {
            let response = try await client.fetchSession(auth: auth)
            if Task.isCancelled { return cancelledRefreshSnapshot(provider: provider) }
            DiagnosticGate.clearFailure(Self.usageFailureDiagnosticKey(FreebuffUsageError.connectionFailed))
            if response.statusCode == 401 {
                return ProviderSnapshot.error(provider: provider, error: FreebuffAuthError.tokenInvalid)
            }
            guard (200..<300).contains(response.statusCode) || response.statusCode == 404 else {
                return ProviderSnapshot.error(provider: provider, error: FreebuffUsageError.requestFailed(response.statusCode))
            }
            let mapped = try FreebuffUsageMapper.map(response: response)
            let resolvedSessions = await historyScanner.resolveLocalSessions(mapped.activeSessions)
            quotaObservation = FreebuffQuotaObservation(response: response)
            DiagnosticGate.clearFailures(prefix: Self.usageFailureDiagnosticPrefix)
            return ProviderSnapshot.make(provider: provider, plan: mapped.plan, lines: mapped.lines,
                                         refreshedAt: now(), warning: mapped.warning,
                                         clearsPriorMenuBarQuotaState: true,
                                         activeSessions: resolvedSessions)
        } catch is CancellationError {
            return cancelledRefreshSnapshot(provider: provider)
        } catch {
            DiagnosticGate.logOnce(
                for: Self.usageFailureDiagnosticKey(error)
            ) {
                AppLog.warn(LogTag.auth("freebuff"), "usage refresh failed: \(error.localizedDescription)")
            }
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }

    private static let historySourceNote = "Freebuff Desktop and saved receipts"

    /// A transport must explicitly support hosted detail before the preference can enable it.
    static let hostedDetailDefaultsKey = "quotabar.freebuffHostedDetail"
    private static func usageFailureDiagnosticKey(_ error: Error) -> String {
        usageFailureDiagnosticPrefix + String(reflecting: type(of: error))
    }
}
