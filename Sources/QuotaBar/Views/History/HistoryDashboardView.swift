import SwiftUI

/// Usage History: measured tokens and what they would cost at published API rates. Every dollar on
/// the screen is that API-equivalent estimate, so providers compare on one basis.
struct HistoryDashboardView: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(\.timeZone) private var timeZone
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var reports: [(request: Request, report: HistoryReport)] = []

    var body: some View {
        TimelineView(.everyMinute) { context in
            screen(now: context.date)
        }
        .onChange(of: layout.screen) { _, screen in
            if screen == .history { scrollPosition.scrollTo(edge: .top) }
        }
    }

    private func screen(now: Date) -> some View {
        var calendar = Calendar.current
        calendar.timeZone = timeZone
        let providers = ProviderUsageVisibility.historyProviderIDs(
            layout.presentedProviderIDs(),
            showsDisabledProviderUsage: layout.showsDisabledProviderUsage,
            excludedSavedUsageIDs: dataStore.excludedRetainedHistoryIDs,
            isProviderEnabled: layout.isProviderEnabled
        ).map { id in
            ProviderSelection(
                id: id,
                name: layout.provider(id: id)?.displayName ?? id,
                identity: dataStore.historyAccountIdentity(for: id),
                estimatedCost: dataStore.historyDescriptorsByProvider[id]?.estimatedCost ?? false
            )
        }
        let retained = dataStore.includedRetainedHistory
        let selections = providers + retained.map {
            ProviderSelection(id: $0.id, name: $0.provider.displayName, identity: $0.identityKey,
                              estimatedCost: $0.usesEstimatedCost)
        }
        let request = Request(
            scope: .init(providers: selections, calendar: calendar, day: calendar.startOfDay(for: now)),
            revision: dataStore.historyPresentationRevision
        )
        return PopoverScrollView {
            if let prepared = reports.first(where: { $0.request.scope == request.scope }) {
                HistoryDashboardContent(report: prepared.report, calendar: request.scope.calendar) {
                    scrollPosition.scrollTo(edge: .top)
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading Usage History")
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .scrollPosition($scrollPosition)
        .task(id: request) {
            guard !Task.isCancelled, !reports.contains(where: { $0.request == request }) else { return }
            let liveHistories = providers.compactMap { provider in
                dataStore.snapshots[provider.id]?.usageHistory.map { (provider.id, $0) }
            }
            let savedHistories = retained.map { ($0.id, $0.usage) }
            let input = HistoryDashboardAggregator.Input(
                enabledProviderIDs: selections.map(\.id),
                displayNameByProviderID: Dictionary(uniqueKeysWithValues: selections.map { ($0.id, $0.name) }),
                historyByProviderID: Dictionary(uniqueKeysWithValues: liveHistories + savedHistories),
                estimatedCostByProviderID: Dictionary(uniqueKeysWithValues: selections.map { ($0.id, $0.estimatedCost) })
            )
            guard let report = await HistoryDashboardAggregator.prepareReport(input, now: now, calendar: request.scope.calendar, range: .allTime),
                  !Task.isCancelled else { return }
            reports.removeAll { $0.request.scope == request.scope || $0.request.revision != request.revision }
            reports.insert((request, report), at: 0)
            if reports.count > 4 { reports.removeLast() }
        }
    }

    private struct ProviderSelection: Equatable {
        let id: String
        let name: String
        let identity: String?
        let estimatedCost: Bool
    }

    private struct Request: Equatable {
        struct Scope: Equatable {
            let providers: [ProviderSelection]
            let calendar: Calendar
            let day: Date
        }

        let scope: Scope
        let revision: UInt64
    }
}
