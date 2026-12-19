import Foundation

/// Reuses resolved dashboard metrics across lazy card mounts and metadata-only refreshes.
/// Each provider slot owns at most one cached result per requested descriptor.
@MainActor
final class DashboardMetricCache {
    enum Source: Equatable {
        case line(String)
        case history
    }

    struct Window: Equatable {
        let calendar: Calendar
        let day: Date

        init(now: Date, calendar: Calendar = .current) {
            self.calendar = calendar
            day = calendar.startOfDay(for: now)
        }
    }

    struct Key: Equatable {
        let source: Source
        let selection: SpendPeriodSettings.Selection?
        let window: Window?
        let meterStyle: WidgetDisplayMode
        let resetDisplayMode: ResetDisplayMode
        let alwaysShowPacing: Bool
        /// A turned-off provider resolves its rows differently (no frozen spend tiles), so the
        /// cached value from its enabled era must not survive the toggle.
        let isProviderEnabled: Bool
    }

    private struct Entry {
        let key: Key
        let data: WidgetData
    }
    private var entries: [String: Entry] = [:]

    func data(for descriptorID: String, key: Key, resolve: () -> WidgetData) -> WidgetData {
        if let entry = entries[descriptorID], entry.key == key { return entry.data }
        let data = resolve()
        entries[descriptorID] = Entry(key: key, data: data)
        return data
    }

    func invalidateChangedInputs(from previous: ProviderSnapshot?, to next: ProviderSnapshot?) {
        guard !entries.isEmpty else { return }
        // History windows read the daily history and the Last 30 Days line's model source note.
        let sameHistory = !entries.values.contains { $0.key.source == .history }
            || (previous?.usageHistory == next?.usageHistory
                && previous?.line(label: "Last 30 Days") == next?.line(label: "Last 30 Days"))
        entries = entries.filter { _, entry in
            switch entry.key.source {
            case .line(let label): previous?.line(label: label) == next?.line(label: label)
            case .history: sameHistory
            }
        }
    }
}
