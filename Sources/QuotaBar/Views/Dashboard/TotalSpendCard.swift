import AppKit
import SwiftUI

/// The dashboard's cross-provider Total Spend card: a mono title menu (Cost / Cost/MTok / Tokens) on
/// top, then the combined figure set large, the period control, a segmented share bar (each provider's
/// share of the selected metric), and a ranked one-column legend (`TotalSpendHeroContent`). Data comes
/// from `TotalSpendAggregator` over
/// the same snapshots the provider cards render. Shown whenever any enabled provider tracks spend
/// (`LayoutStore.hasSpendCapableProvider`) and the toggle at the top of Settings is on; a period
/// (or metric) with nothing to show uses a quiet empty state instead of hiding the card.
struct TotalSpendCard: View {

    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(\.colorScheme) private var colorScheme

    /// The selected period survives popover closes and relaunches, like the meter-style toggles.
    @AppStorage(TotalSpendSetting.periodKey) private var periodRawValue = TotalSpendPeriod.today.rawValue
    /// The selected metric (Cost / Cost/MTok / Tokens) survives the same way.
    @AppStorage(TotalSpendSetting.metricKey) private var metricRawValue = TotalSpendMetric.cost.rawValue
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @State private var aggregationCache = TotalSpendAggregationCache()
    @State private var editingPeriod: TotalSpendPeriod?

    private var period: TotalSpendPeriod {
        TotalSpendPeriod(rawValue: periodRawValue) ?? .today
    }

    private var metric: TotalSpendMetric {
        TotalSpendMetric(rawValue: metricRawValue) ?? .cost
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
            hasSavedHistory: { ProviderUsageVisibility.hasSavedDailyUsage(dataStore.snapshots[$0]?.usageHistory) }
        )
    }

    private var total: TotalSpend { total(for: period) }

    private func total(for candidate: TotalSpendPeriod) -> TotalSpend {
        aggregationCache.total(
            for: candidate, providers: providers, snapshots: dataStore.snapshots,
            dormantHistories: dataStore.dormantUsageHistories(for: dormantProviders.map(\.id)),
            selection: dataStore.spendPeriods.selection(for: candidate)
        )
    }

    var body: some View {
        card(projection: total.dashboardProjection(for: metric))
    }

    // MARK: - Header

    /// Top row inside the card: the metric menu as a mono label and the info mark on the left, the
    /// share control on the right. The period control sits under the figure, on its own row.
    private var header: some View {
        HStack(spacing: 6) {
            metricMenu
            Image(systemName: "info.circle")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .hoverTooltip { infoTooltip }
                .accessibilityLabel("Total spend coverage")
                .accessibilityValue(infoTooltip)
            Spacer(minLength: 6)
            shareButton
        }
    }

    /// Title that is itself the metric switch — a plain pull-down with zero extra chrome. Picking a
    /// metric only changes the ring; Token Speed is its own named item so it never opens by surprise.
    private var metricMenu: some View {
        Menu {
            ForEach(TotalSpendMetric.allCases) { option in
                Button {
                    MenuHostSafeNavigation.afterMenuDismiss { metricRawValue = option.rawValue }
                } label: {
                    if option == metric {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(metric.title)
                    .microLabel()
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: density.disclosureTargetHeight)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Total Spend Metric")
        .accessibilityValue(metric.title)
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
        let coverageNote: String
        switch metric {
        case .cost:
            coverageNote = "Dollar totals show known subtotals when cost data is incomplete; active-session usage can still grow."
        case .costPerMtok:
            coverageNote = "Providers with incomplete cost or saturated token totals are excluded from the rate."
        case .tokens:
            coverageNote = "Saturated token totals are lower bounds; active-session usage can still grow."
        }
        guard !names.isEmpty else { return "No spend sources are available. \(coverageNote)" }
        return "Only includes \(names.formatted(.list(type: .and))). \(coverageNote)"
    }

    private var shareButton: some View {
        CopyFeedbackButton(accessibilityLabel: "Copy \(metric.title) Screenshot") {
            ShareCardRenderer.shareTotalSpend(
                total: total,
                metric: metric,
                appearance: colorScheme,
                layout: layout
            )
        }
    }

    // MARK: - Card

    private func card(projection: TotalSpendProjection) -> some View {
        VStack(alignment: .leading, spacing: density == .compact ? 7 : 10) {
            header
            if projection.isEmpty {
                periodPicker
                emptyState(projection: projection)
            } else {
                TotalSpendHeroContent(projection: projection) { periodPicker }
            }
        }
        .padding(.horizontal, WidgetRowView.horizontalInset)
        .padding(.vertical, density == .compact ? 10 : 14)
        .frame(maxWidth: .infinity)
        .cardSurface()
        .animation(Motion.spring, value: periodRawValue)
        .animation(Motion.spring, value: metricRawValue)
        .contextMenu {
            Button("Share Screenshot") {
                ShareCardRenderer.shareTotalSpend(
                    total: total,
                    metric: metric,
                    appearance: colorScheme,
                    layout: layout
                )
            }
        }
    }

    /// Full-width segmented control (Today · Yesterday · 30 days); pressing, dragging, and releasing
    /// selects a period, while holding one edits its date range.
    private var periodPicker: some View {
        PeriodSegmentedControl(
            periods: TotalSpendPeriod.allCases,
            selection: Binding(
                get: { period },
                set: { periodRawValue = $0.rawValue }
            ),
            onHold: { editingPeriod = $0 }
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

    /// A metric/period combination with nothing to show mirrors the spend tiles' "No data" rule —
    /// never a fabricated zero total.
    private func emptyState(projection: TotalSpendProjection) -> some View {
        let message: String
        if projection.hasIncompleteCost {
            switch metric {
            case .cost: message = "No priced usage for this period"
            case .costPerMtok: message = "No complete cost-per-token data for this period"
            case .tokens: message = metric.emptyMessage
            }
        } else {
            message = metric.emptyMessage
        }
        return Text(message)
            .font(.system(size: density.supportingPointSize))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, density == .compact ? 8 : 12)
    }
}
