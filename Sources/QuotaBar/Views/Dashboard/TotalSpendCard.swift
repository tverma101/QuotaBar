import AppKit
import SwiftUI

/// The dashboard's cross-provider Total Spend card: tokens and API cost together, one in focus.
/// The period control leads; under it sit both combined figures (tap them to swap) beside the period's daily
/// activity, a segmented share bar (each provider's share of the focused metric), and a strip of providers
/// that opens into a ranked legend (`TotalSpendDashboardContent`). Data comes from `TotalSpendAggregator` over
/// the same snapshots the provider cards render. Shown whenever any enabled provider tracks spend
/// (`LayoutStore.hasSpendCapableProvider`) and the toggle at the top of Settings is on; a period
/// with nothing to show uses a quiet empty state instead of hiding the card.
struct TotalSpendCard: View {

    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(\.colorScheme) private var colorScheme

    /// The selected period survives popover closes and relaunches, like the meter-style toggles.
    @AppStorage(TotalSpendSetting.periodKey) private var periodRawValue = TotalSpendPeriod.today.rawValue
    /// The focused metric (API Cost / Tokens) survives the same way.
    @AppStorage(TotalSpendSetting.metricKey) private var metricRawValue = TotalSpendSetting.metricFallback.rawValue
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @State private var aggregationCache = TotalSpendAggregationCache()
    @State private var trendCache = TotalSpendTrendCache()
    @State private var editingPeriod: TotalSpendPeriod?

    private var period: TotalSpendPeriod {
        TotalSpendPeriod(rawValue: periodRawValue) ?? .today
    }

    private var metric: TotalSpendMetric {
        TotalSpendMetric(rawValue: metricRawValue) ?? TotalSpendSetting.metricFallback
    }

    /// The spend-tile providers the card may aggregate — capability-based (see
    /// `LayoutStore.spendCapableProviders`), so a provider stays counted even when its own rows are
    /// hidden in Customize, and providers with merely similar-looking dollar rows never leak in.
    /// Turned-off providers are included too: they still recorded the usage being totalled, and are
    /// folded in from their retained history (see `dormantHistories`).
    private var providers: [Provider] {
        layout.spendCapableProviders + dormantProviders
    }

    /// Turned-off providers still counted from their saved history. Disabling a provider stops its
    /// refreshes and hides its menu bar metrics, so its recorded spend stays in the total while
    /// `showsDisabledProviderUsage` is on (the default). Removed providers' retained history keeps
    /// its own per-provider include/exclude and is always counted here when included.
    private var dormantProviders: [Provider] {
        ProviderUsageVisibility.dormantSpendProviders(
            turnedOff: layout.dormantSpendCapableProviders,
            retained: dataStore.includedRetainedHistory.map(\.provider),
            showsDisabledProviderUsage: layout.showsDisabledProviderUsage,
            excludedSavedUsageIDs: dataStore.excludedRetainedHistoryIDs,
            hasSavedHistory: { ProviderUsageVisibility.hasSavedDailyUsage(dataStore.snapshots[$0]?.usageHistory) }
        )
    }

    private func total(
        for candidate: TotalSpendPeriod, selection: SpendPeriodSettings.Selection, now: Date
    ) -> TotalSpend {
        aggregationCache.total(
            for: candidate, providers: providers, snapshots: dataStore.snapshots,
            dormantHistories: dataStore.dormantUsageHistories(for: dormantProviders.map(\.id)),
            now: now, selection: selection
        )
    }

    private func trend(selection: SpendPeriodSettings.Selection, now: Date) -> SpendTrend {
        let dormant = dataStore.dormantUsageHistories(for: dormantProviders.map(\.id))
        return trendCache.chart(
            providers.compactMap { dormant[$0.id] ?? dataStore.snapshots[$0.id]?.usageHistory }, now: now,
            selection: selection
        )
    }

    var body: some View {
        VisibilityGatedPeriodicTimeline(every: 30) { now in
            let slot = period
            let selection = dataStore.spendPeriods.selection(for: slot)
            card(total: total(for: slot, selection: selection, now: now),
                 trend: trend(selection: selection, now: now), focusedMetric: metric, selection: selection)
        }
    }

    // MARK: - Header

    /// Top row inside the card: the period control, the info mark and the share control.
    private func header(
        total: TotalSpend, focusedMetric: TotalSpendMetric, selection: SpendPeriodSettings.Selection
    ) -> some View {
        HStack(spacing: 8) {
            periodPicker
            Image(systemName: "info.circle")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .hoverTooltip { infoTooltip }
            shareButton(total: total, focusedMetric: focusedMetric, selection: selection)
        }
    }

    /// Names the providers actually feeding the ring — the enabled spend-capable set — instead of a
    /// hardcoded list, so disabling a provider (or a new spend provider shipping) can't make the
    /// tooltip lie about what the total reflects.
    private var infoTooltip: String {
        // Account-scoped cards (“Codex — alice@example.com”) stay nameable only as their family
        // while account names are blurred, matching everywhere else the names render.
        var seen = Set<String>()
        let turnedOffIDs = Set(layout.dormantSpendCapableProviders.map(\.id))
        let names = providers.map { candidate -> String in
            let name: String
            if AccountNamePrivacySetting.isBlurEnabled(),
               let split = AccountNameText.splitAccountSuffix(candidate.displayName) {
                name = split.family
            } else {
                name = candidate.displayName
            }
            return turnedOffIDs.contains(candidate.id) ? "\(name) (off)" : name
        }.filter { seen.insert($0).inserted }
        let coverageNote = "Dollar totals show known subtotals when cost data is incomplete; saturated token totals are lower bounds; active-session usage can still grow."
        return "Only includes \(names.formatted(.list(type: .and))). \(coverageNote)"
    }

    private func shareButton(
        total: TotalSpend, focusedMetric: TotalSpendMetric, selection: SpendPeriodSettings.Selection
    ) -> some View {
        CopyFeedbackButton(accessibilityLabel: "Copy \(focusedMetric.title) Screenshot") {
            ShareCardRenderer.shareTotalSpend(
                total: total,
                metric: focusedMetric,
                appearance: colorScheme,
                selection: selection,
                layout: layout
            )
        }
    }

    // MARK: - Card

    private func card(
        total: TotalSpend, trend: SpendTrend, focusedMetric: TotalSpendMetric,
        selection: SpendPeriodSettings.Selection
    ) -> some View {
        let pair = total.pair(focusing: focusedMetric)
        return VStack(alignment: .leading, spacing: 10) {
            header(total: total, focusedMetric: focusedMetric, selection: selection)
            if pair.isEmpty {
                emptyState
            } else {
                TotalSpendDashboardContent(pair: pair, trend: trend) {
                    metricRawValue = focusedMetric.other.rawValue
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .cardSurface()
        .animation(Motion.spring, value: periodRawValue)
        .animation(Motion.spring, value: metricRawValue)
        .contextMenu {
            Button("Share Screenshot") {
                ShareCardRenderer.shareTotalSpend(
                    total: total,
                    metric: focusedMetric,
                    appearance: colorScheme,
                    selection: selection,
                    layout: layout
                )
            }
        }
    }

    /// Three periods (Today, 7 Days, 30 Days at first). Pressing or dragging selects one; pressing the
    /// selected one, or holding any, changes what it shows.
    private var periodPicker: some View {
        PeriodSegmentedControl(
            periods: TotalSpendPeriod.allCases,
            selection: Binding(
                get: { period },
                set: { periodRawValue = $0.rawValue }
            ),
            onEdit: { editingPeriod = $0 }
        ) {
            dataStore.spendPeriods.selection(for: $0).shortTitle
        }
        .popover(item: $editingPeriod, arrowEdge: .top) { slot in
            PeriodPresetPopover(selection: Binding(
                get: { dataStore.spendPeriods.selection(for: slot) },
                set: {
                    dataStore.spendPeriods[keyPath: SpendPeriodSettings.slot(for: slot)] = $0
                    periodRawValue = slot.rawValue
                }
            ))
        }
    }

    /// A period with neither tokens nor dollars mirrors the spend tiles' "No data" rule — never a
    /// fabricated zero total.
    private var emptyState: some View {
        Text("No usage data for this period")
            .font(.system(size: density.supportingPointSize))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
    }
}
