import SwiftUI

/// Usage History: measured tokens and what they would cost at published API rates. Every dollar on
/// the screen is that API-equivalent estimate, so providers compare on one basis.
struct HistoryDashboardView: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(\.timeZone) private var timeZone

    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var prepared: (request: Request, report: HistoryReport)?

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
            layout.orderedProviderIDs(),
            showsDisabledProviderUsage: layout.showsDisabledProviderUsage,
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
        let offProviderIDs = Set(
            providers.map(\.id).filter { !layout.isProviderEnabled($0) }
                + retained.map(\.id)
        )
        return PopoverScrollView {
            if let prepared, prepared.request.scope == request.scope {
                HistoryDashboardContent(
                    report: prepared.report,
                    calendar: request.scope.calendar,
                    offProviderIDs: offProviderIDs,
                    onRemoveProvider: { providerID in
                        dataStore.removeSavedUsage(for: providerID)
                    }
                )
            } else {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading Usage History")
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .scrollPosition($scrollPosition)
        .task(id: request) {
            guard !Task.isCancelled, prepared?.request != request else { return }
            if prepared?.request.scope != request.scope { prepared = nil }
            let liveHistories = providers.compactMap { provider in
                dataStore.snapshots[provider.id]?.usageHistory.map { (provider.id, $0) }
            }
            let input = HistoryDashboardAggregator.Input(
                enabledProviderIDs: selections.map(\.id),
                displayNameByProviderID: Dictionary(uniqueKeysWithValues: selections.map { ($0.id, $0.name) }),
                historyByProviderID: Dictionary(uniqueKeysWithValues: liveHistories + retained.map { ($0.id, $0.usage) }),
                estimatedCostByProviderID: Dictionary(uniqueKeysWithValues: selections.map { ($0.id, $0.estimatedCost) })
            )
            guard let report = await HistoryDashboardAggregator.prepareReport(input, now: now, calendar: request.scope.calendar, range: .allTime),
                  !Task.isCancelled else { return }
            prepared = (request, report)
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
