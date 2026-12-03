import Foundation

enum GenerationSpeedSource: String, CaseIterable, Identifiable, Sendable, Codable {
    case zcode = "ZCode"
    case antigravity = "Antigravity"

    var id: Self { self }
    var timing: String {
        switch self {
        case .zcode: "First token to completion"
        case .antigravity: "Response creation to end of generation"
        }
    }
}

enum GenerationSpeedWindow: String, CaseIterable, Identifiable, Sendable {
    case today = "Today"
    case yesterday = "Yesterday"
    case week = "7 Days"
    case fortnight = "14 Days"

    var id: Self { self }
    var engineID: String {
        switch self {
        case .today: "today"
        case .yesterday: "yesterday"
        case .week: "week"
        case .fortnight: "fortnight"
        }
    }

    func start(now: Date, calendar: Calendar) -> Date {
        let earlierDays = switch self {
        case .today: 0
        case .yesterday: 1
        case .week: 6
        case .fortnight: 13
        }
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -earlierDays, to: today) ?? today
    }
}

/// Test/bridge input row. Production rows are produced inside the Rust engine; this small value
/// type remains so tests can ask the engine's pure aggregation method for a fixture report.
struct GenerationSpeedSample: Sendable {
    let finishedAt: Date
    let seconds: Double
    let outputTokens: Int64
    let model: String?
}

struct GenerationSpeedTotals: Equatable, Sendable, Decodable {
    private(set) var tokens: Double = 0
    private(set) var seconds: Double = 0
    private(set) var samples: Int = 0

    func rate(minimumSamples: Int) -> Double? {
        guard samples >= minimumSamples, seconds > 0 else { return nil }
        let rate = tokens / seconds
        return rate.isFinite ? rate : nil
    }
}

/// Decoded engine report. The scan, validation, local-day bucketing, source separation, model
/// ordering, and totals are all Rust; Swift keeps only this presentation model and the dashboard.
struct GenerationSpeedReport: Sendable, Decodable {
    struct Model: Identifiable, Sendable, Decodable {
        let id: String
        let totals: GenerationSpeedTotals
    }

    struct Row: Identifiable, Sendable, Decodable {
        let id: GenerationSpeedSource
        let totals: GenerationSpeedTotals
        let models: [Model]
    }

    private let rowsByWindow: [String: [Row]]
    private(set) var unavailable: Set<GenerationSpeedSource> = []
    private(set) var unsupported: Set<GenerationSpeedSource> = []

    func rows(window: GenerationSpeedWindow) -> [Row] {
        rowsByWindow[window.engineID] ?? []
    }
}
