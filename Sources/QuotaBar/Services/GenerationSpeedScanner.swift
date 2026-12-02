import Foundation

struct GenerationSpeedEngineCalendar: Encodable {
    struct Day: Encodable {
        let key: String
        let startMs: Int64
        let endMs: Int64
    }

    struct Window: Encodable {
        let id: String
        let startMs: Int64
        let endMs: Int64?
    }

    let days: [Day]
    let windows: [Window]

    static func make(now: Date, calendar: Calendar) -> GenerationSpeedEngineCalendar {
        let today = calendar.startOfDay(for: now)
        var days: [Day] = []
        days.reserveCapacity(14)
        for index in 0..<14 {
            let offset = index - 13
            let nominal = calendar.date(byAdding: .day, value: offset, to: today) ?? today
            let start = calendar.startOfDay(for: nominal)
            let end = calendar.date(byAdding: .day, value: 1, to: start)
                ?? start.addingTimeInterval(86_400)
            days.append(Day(
                key: DailyUsageAccumulator.dayKey(from: start, calendar: calendar),
                startMs: milliseconds(start),
                endMs: milliseconds(end)
            ))
        }
        let windows = GenerationSpeedWindow.allCases.map { window in
            Window(
                id: window.engineID,
                startMs: milliseconds(window.start(now: now, calendar: calendar)),
                endMs: window == .yesterday ? milliseconds(today) : nil
            )
        }
        return GenerationSpeedEngineCalendar(days: days, windows: windows)
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1000)
    }
}

/// Local-only Generation Speed scanner. Both source scans, filtering, deduplication, bucketing,
/// and report aggregation run in the Rust engine; Foundation supplies the user's calendar/DST day
/// boundaries as explicit input so the visible windows remain exactly the platform calendar's.
struct GenerationSpeedScanner: Sendable {
    var zcodePath: String = ZAIProvider.zcodeSqlitePath
    var antigravityHome: URL = FileManager.default.homeDirectoryForCurrentUser

    func scan(now: Date = Date(), calendar: Calendar = .current) async throws -> GenerationSpeedReport {
        try await RustEngine.generationSpeedScan(
            zcodePath: zcodePath,
            antigravityHome: antigravityHome,
            now: now,
            calendar: GenerationSpeedEngineCalendar.make(now: now, calendar: calendar)
        )
    }
}
