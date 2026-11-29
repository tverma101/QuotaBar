import Foundation

/// Tracks Hermes Agent usage from Hermes' own local session database (`~/.hermes/state.db`, or
/// `$HERMES_HOME/state.db`). All database scanning and metric mapping live in the Rust engine
/// (`Rust/quotabar-engine/src/providers/hermes`).
@MainActor
final class HermesProvider: ProviderRuntime {
    let provider = Provider(
        id: "hermes",
        displayName: "Hermes",
        icon: .providerMark("hermes"),
        links: [
            .init(label: "Dashboard", url: "https://hermes-agent.nousresearch.com/docs")
        ]
    )

    var panelMetersRefreshIncludesHistory: Bool { true }

    var widgetDescriptors: [WidgetDescriptor] {
        // Today / This Week / This Month above the fold — the period token rows are the card's core —
        // with the Usage Trend chart behind the caret.
        [
            .values(id: "hermes.today", provider: provider, title: "Today", isUsagePeriod: true),
            .values(id: "hermes.thisweek", provider: provider, title: "This Week", isUsagePeriod: true),
            .values(id: "hermes.thismonth", provider: provider, title: "This Month", isUsagePeriod: true),
            .usageTrend(provider: provider)
                .exportingHistory(
                    scope: .machineLocal,
                    estimatedCost: true,
                    sourceNote: "From your Hermes state database"
                )
        ]
    }

    func hasLocalCredentials() async -> Bool {
        await RustEngine.hasLocalCredentials(providerID: provider.id)
    }

    func refresh() async -> ProviderSnapshot {
<<<<<<< HEAD
        // History-skip note: Hermes has no remote quota API — Today/Week/Month tiles ARE the local
        // DB scan. Leave always-full; unpinned Hermes is omitted from `.menuBar` passes by the filter.
        let refreshedAt = now()

        let scan: HermesUsageScan?
        do {
            // The scanner is a Sendable struct whose async scan hops off the main actor itself.
            scan = try await usageScanner.scan(now: refreshedAt)
        } catch {
            return ProviderSnapshot.error(provider: provider, error: error)
        }

        guard let scan else {
            return ProviderSnapshot.error(provider: provider, error: HermesUsageError.notDetected)
        }

        let lines = HermesUsageMapper.lines(scan: scan, now: refreshedAt)
        return ProviderSnapshot.make(
            provider: provider,
            plan: nil,
            lines: lines,
            refreshedAt: refreshedAt,
            usageHistory: Self.usageHistory(from: scan)
        )
    }

    func unloadLocalAccountingCachesForMemoryPressure() async {
        usageScanner.unloadCachesForMemoryPressure()
    }

    /// Hermes' daily rows have no serving-model detail to price at public API rates. Mark every
    /// token-bearing day incomplete so Usage History does not present other providers' estimates as
    /// a complete cross-provider total.
    nonisolated static func usageHistory(from scan: HermesUsageScan) -> ProviderUsageHistory {
        let incompleteEstimateDays = Set(
            scan.daily.daily.lazy.filter { $0.totalTokens > 0 }.map(\.date)
        )
        return ProviderUsageHistory(
            series: scan.daily,
            modelUsage: nil,
            unknownModelsByDay: [:],
            apiEstimateIncompleteDays: incompleteEstimateDays,
            partialDays: scan.partialDays
        )
=======
        await RustEngine.refresh(provider: provider)
>>>>>>> t3/complete-rust-port
    }
}
