import Foundation

/// One report's derived chart data. Cards only ask for it once they are visible.
/// Keep at most the three period slots per source, even after editing presets.
@MainActor
final class GenerationSpeedAnalyticsCache {
    private struct Entry {
        let selection: SpendPeriodSettings.Selection
        let scannedAt: Date
        let calendar: Calendar
        let value: GenerationSpeedAnalytics
    }

    private var entries: [GenerationSpeedReport.Section.ID: [Entry]] = [:]
    private(set) var computationCount = 0

    func analytics(
        for id: GenerationSpeedReport.Section.ID,
        reading: GenerationSpeedReading,
        selection: SpendPeriodSettings.Selection,
        now: Date,
        calendar: Calendar = .current
    ) -> GenerationSpeedAnalytics {
        if let hit = entries[id]?.first(where: {
            $0.selection == selection && $0.scannedAt == now && $0.calendar == calendar
        }) {
            return hit.value
        }
        computationCount += 1
        let value = GenerationSpeedAnalytics(reading: reading, selection: selection, now: now, calendar: calendar)
        var recent = entries[id] ?? []
        if recent.count == GenerationSpeedPeriodSlot.allCases.count { recent.removeFirst() }
        recent.append(Entry(selection: selection, scannedAt: now, calendar: calendar, value: value))
        entries[id] = recent
        return value
    }

    func removeAll() { entries.removeAll() }
}
