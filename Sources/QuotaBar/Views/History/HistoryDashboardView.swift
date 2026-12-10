import SwiftUI

/// Usage History: measured tokens and what they would cost at published API rates. Every dollar on
/// the screen is that API-equivalent estimate, so providers compare on one basis.
struct HistoryDashboardView: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(\.timeZone) private var timeZone

    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var range: HistoryDateRange = .recent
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
        let providers = layout.orderedProviderIDs().filter { layout.isProviderEnabled($0) }.map { id in
            ProviderSelection(
                id: id,
                name: layout.provider(id: id)?.displayName ?? id,
                identity: dataStore.historyAccountIdentity(for: id),
                estimatedCost: dataStore.historyDescriptorsByProvider[id]?.estimatedCost ?? false
            )
        }
        let request = Request(
            scope: .init(providers: providers, calendar: calendar, day: calendar.startOfDay(for: now), range: range),
            revision: dataStore.historyPresentationRevision
        )
        return PopoverScrollView {
            VStack(spacing: 0) {
                PeriodSegmentedControl(
                    periods: HistoryDateRange.allCases,
                    selection: $range,
                    accessibilityTitle: "History Range"
                ) { $0.rawValue }
                .padding(.horizontal, 14)
                .padding(.top, 12)

                if let prepared, prepared.request.scope == request.scope {
                    HistoryDashboardContent(report: prepared.report, calendar: request.scope.calendar)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Loading Usage History")
                        .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
        }
        .scrollPosition($scrollPosition)
        .onChange(of: range) { scrollPosition.scrollTo(edge: .top) }
        .task(id: request) {
            guard !Task.isCancelled, prepared?.request != request else { return }
            if prepared?.request.scope != request.scope { prepared = nil }
            let input = HistoryDashboardAggregator.Input(
                enabledProviderIDs: providers.map(\.id),
                displayNameByProviderID: Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0.name) }),
                historyByProviderID: Dictionary(uniqueKeysWithValues: providers.compactMap { provider in
                    dataStore.snapshots[provider.id]?.usageHistory.map { (provider.id, $0) }
                }),
                estimatedCostByProviderID: Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0.estimatedCost) })
            )
            guard let report = await HistoryDashboardAggregator.prepareReport(input, now: now, calendar: request.scope.calendar, range: request.scope.range),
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
            let range: HistoryDateRange
        }

        let scope: Scope
        let revision: UInt64
    }
}
