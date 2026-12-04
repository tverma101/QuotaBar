import Foundation

enum GenerationSpeedSource: String, CaseIterable, Identifiable, Sendable {
    case claude = "Claude"
    case codex = "Codex"
    case antigravity = "Antigravity"
    case zcode = "ZCode"

    var id: Self { self }
}

enum GenerationSpeedPeriod: String, CaseIterable, Sendable {
    case today = "Today"
    case yesterday = "Yesterday"
    case week = "7 Days"
}

struct GenerationSpeedTotals: Equatable, Sendable, Decodable {
    var tokens: Double = 0
    var seconds: Double = 0
    var samples: Int = 0

    var rate: Double? {
        guard samples > 0, tokens > 0, seconds > 0 else { return nil }
        let rate = tokens / seconds
        return rate.isFinite ? rate : nil
    }
}

struct GenerationSpeedReading: Sendable, Decodable {
    enum Issue: String, Sendable, Codable {
        case unavailable
        case unsupported
    }

    struct TranscriptFiles: Sendable, Codable {
        let eligible: Int
        let parsed: Int
        let cacheHits: Int
        let unreadable: Int
    }

    struct DatabaseFiles: Sendable, Codable {
        let parsed: Int
        let cacheHits: Int
    }

    struct Model: Identifiable, Sendable {
        let id: String
        let totals: GenerationSpeedTotals

        var isRequested: Bool { id.hasPrefix("\t") }
        var reportedName: String? {
            if id.isEmpty { return nil }
            return isRequested ? String(id.dropFirst()) : id
        }

        var name: String { reportedName ?? "Unattributed" }
    }

    struct ModelPeriods: Sendable, Decodable {
        var today: [String: GenerationSpeedTotals] = [:]
        var yesterday: [String: GenerationSpeedTotals] = [:]
        var week: [String: GenerationSpeedTotals] = [:]
    }

    var today = GenerationSpeedTotals()
    var yesterday = GenerationSpeedTotals()
    var week = GenerationSpeedTotals()
    var issue: Issue?
    var files: TranscriptFiles?
    var databases: DatabaseFiles?
    var models = ModelPeriods()

    func totals(for period: GenerationSpeedPeriod) -> GenerationSpeedTotals {
        switch period {
        case .today: today
        case .yesterday: yesterday
        case .week: week
        }
    }

    private func modelTotals(for period: GenerationSpeedPeriod) -> [String: GenerationSpeedTotals] {
        switch period {
        case .today: models.today
        case .yesterday: models.yesterday
        case .week: models.week
        }
    }

    func hasModels(for period: GenerationSpeedPeriod) -> Bool {
        !modelTotals(for: period).isEmpty
    }

    func hasAttributedModels(for period: GenerationSpeedPeriod) -> Bool {
        let totals = modelTotals(for: period)
        return totals.count > (totals[""] == nil ? 0 : 1)
    }

    func models(for period: GenerationSpeedPeriod) -> [Model] {
        modelTotals(for: period).map { Model(id: $0.key, totals: $0.value) }.sorted { left, right in
            if left.id.isEmpty != right.id.isEmpty { return right.id.isEmpty }
            if left.totals.samples != right.totals.samples { return left.totals.samples > right.totals.samples }
            return left.id < right.id
        }
    }
}

struct GenerationSpeedReport: Sendable, Decodable {
    struct CustomProvider: Sendable, Decodable {
        struct Registration: Sendable, Decodable {
            let id: String
            let name: String
            let subscriptions: [String]
        }

        let provider: Registration
        let reading: GenerationSpeedReading
        let subscriptionReadings: [String: GenerationSpeedReading]
    }

    struct Section: Identifiable {
        enum ID: Hashable {
            case standard(GenerationSpeedSource)
            case custom(String)
        }

        let id: ID
        let title: String
        let reading: GenerationSpeedReading?
    }

    var customProviders: [CustomProvider] = []
    var customUnavailable = false

    var claude = GenerationSpeedReading()
    var codex = GenerationSpeedReading()
    var antigravity = GenerationSpeedReading()
    var zcode = GenerationSpeedReading()

    static func sections(for report: Self?) -> [Section] {
        let standard = GenerationSpeedSource.allCases.map {
            Section(id: .standard($0), title: $0.rawValue, reading: report?[$0])
        }
        let custom = report?.customProviders.map {
            Section(id: .custom($0.provider.id), title: $0.provider.name, reading: $0.reading)
        } ?? []
        return standard + custom
    }

    subscript(source: GenerationSpeedSource) -> GenerationSpeedReading {
        switch source {
        case .claude: claude
        case .codex: codex
        case .antigravity: antigravity
        case .zcode: zcode
        }
    }
}
