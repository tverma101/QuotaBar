import Foundation

enum GenerationSpeedSource: String, CaseIterable, Identifiable, Sendable {
    case claude = "Claude"
    case codex = "Codex"
    case antigravity = "Antigravity"
    case freebuff = "Freebuff"
    case muse = "Muse Code"
    case opencode = "OpenCode"
    case pi = "Pi"
    case zcode = "ZCode"

    var id: Self { self }
    /// What each tool's recorded interval covers. Only rates from the same tool compare directly.
    var timing: String {
        switch self {
        case .claude: "Timed from request start to the last streamed line."
        case .codex: "Timed from Codex’s recorded reasoning and message spans, through the usage record when a response ends in a tool call."
        case .antigravity: "Timed from step creation to the end of generation."
        case .freebuff: "Timed from start to finish of each auto-run manager call, including reading its prompt. Chat turns record no timing."
        case .muse: "Timed using Muse Code's recorded model-call duration, not just the streamed output."
        case .opencode: "Timed from first token to the end of the stream, counting reasoning tokens. Prompt reading and tool time are excluded."
        case .pi: "Timed from request start to the finished reply."
        case .zcode: "Timed from first token to completion, so waiting time is excluded."
        }
    }

    /// The dashboard provider whose card menu opens this source, if it has one.
    var dashboardProviderID: String? {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .antigravity: "antigravity"
        case .freebuff: "freebuff"
        case .muse: "muse"
        case .opencode: "opencode"
        case .zcode: "zai"
        case .pi: nil
        }
    }

    /// Key used by Rust's `generationSpeedScan` `enabledSources` filter.
    var scanKey: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .antigravity: "antigravity"
        case .freebuff: "freebuff"
        case .muse: "muse"
        case .opencode: "opencode"
        case .pi: "pi"
        case .zcode: "zcode"
        }
    }

    init?(dashboardProviderID: String) {
        guard let source = Self.allCases.first(where: { $0.dashboardProviderID == dashboardProviderID }) else {
            return nil
        }
        self = source
    }
}

enum GenerationSpeedPeriod: String, CaseIterable, Sendable {
    case today = "Today"
    case yesterday = "Yesterday"
    case week = "7 Days"

    static let storageKey = "quotabar.tps.period"

    /// The period the change badge compares against. The 7-day scan holds no earlier week.
    var previousLabel: String? {
        switch self {
        case .today: "Yesterday"
        case .yesterday: "Day Before"
        case .week: nil
        }
    }

    var next: Self { Self.allCases[min(Self.allCases.count - 1, (Self.allCases.firstIndex(of: self) ?? 0) + 1)] }
    var previous: Self { Self.allCases[max(0, (Self.allCases.firstIndex(of: self) ?? 0) - 1)] }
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

    var averageSeconds: Double? { samples > 0 ? seconds / Double(samples) : nil }

    mutating func add(_ other: Self) {
        tokens += other.tokens
        seconds += other.seconds
        samples += other.samples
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
        let displayName: String?

        var isRequested: Bool { id.hasPrefix("\t") }
        var reportedName: String? {
            if id.isEmpty { return nil }
            return displayName ?? Self.shortened(isRequested ? String(id.dropFirst()) : id)
        }

        /// Drops routing/vendor prefixes before the model name (`openrouter/deepseek-v4-flash`,
        /// `deepseek/deepseek-v4-flash`, `anthropic/opencode_go/deepseek-v4-flash` →
        /// `deepseek-v4-flash`), since the card header already identifies the provider.
        static func shortened(_ id: String) -> String {
            guard let slash = id.lastIndex(of: "/"), slash > id.startIndex else { return id }
            let model = id[id.index(after: slash)...]
            guard !model.isEmpty else { return id }
            return String(model)
        }

        var name: String { reportedName ?? "Unattributed" }
    }

    /// Estimated writing speed with start-up and prompt reading separated out, for sources that
    /// only time whole calls (Freebuff). See `generation_speed_streaming.rs`.
    struct StreamingEstimate: Sendable, Codable, Equatable {
        let tokensPerSecond: Double
        let startSeconds: Double
        let calls: Int
    }

    struct StreamingPeriods: Sendable, Codable, Equatable {
        var today: StreamingEstimate?
        var yesterday: StreamingEstimate?
        var week: StreamingEstimate?
    }

    /// One timed response, compactly encoded as [finish, duration, output tokens, model index].
    struct Point: Sendable, Decodable, Equatable {
        let finishedMs: Int64
        let durationMs: Int64
        let outputTokens: Int64
        let model: Int

        init(finishedMs: Int64, durationMs: Int64, outputTokens: Int64, model: Int) {
            self.finishedMs = finishedMs
            self.durationMs = durationMs
            self.outputTokens = outputTokens
            self.model = model
        }

        init(from decoder: any Decoder) throws {
            var fields = try decoder.unkeyedContainer()
            finishedMs = try fields.decode(Int64.self)
            durationMs = try fields.decode(Int64.self)
            outputTokens = try fields.decode(Int64.self)
            model = try fields.decode(Int.self)
        }

        var finishedAt: Date { Date(timeIntervalSince1970: Double(finishedMs) / 1000) }
        var totals: GenerationSpeedTotals {
            .init(tokens: Double(outputTokens), seconds: Double(durationMs) / 1000, samples: 1)
        }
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
    var streaming: StreamingPeriods?
    var points: [Point]?
    var pointModels: [String]?
    var modelDisplayNames: [String: String]?

    func streaming(for period: GenerationSpeedPeriod) -> StreamingEstimate? {
        switch period {
        case .today: streaming?.today
        case .yesterday: streaming?.yesterday
        case .week: streaming?.week
        }
    }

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

    /// Assign a presentation label while keeping the model key used for period comparisons.
    func withModelDisplayNames(_ name: (String) -> String?) -> Self {
        var copy = self
        let ids = Set(models.today.keys).union(models.yesterday.keys).union(models.week.keys)
        copy.modelDisplayNames = ids.reduce(into: [:]) { result, id in
            guard !id.isEmpty else { return }
            let raw = id.hasPrefix("\t") ? String(id.dropFirst()) : id
            if let display = name(raw), !display.isEmpty { result[id] = display }
        }
        return copy
    }

    func models(for period: GenerationSpeedPeriod) -> [Model] {
        modelTotals(for: period).map { Model(id: $0.key, totals: $0.value, displayName: modelDisplayNames?[$0.key]) }.sorted { left, right in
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

    private enum CodingKeys: String, CodingKey {
        case customProviders, customUnavailable, claude, codex, antigravity, freebuff, muse, opencode, pi, zcode
    }

    var customProviders: [CustomProvider] = []
    var customUnavailable = false

    var claude = GenerationSpeedReading()
    var codex = GenerationSpeedReading()
    var antigravity = GenerationSpeedReading()
    var freebuff = GenerationSpeedReading()
    var muse = GenerationSpeedReading()
    var opencode = GenerationSpeedReading()
    var pi = GenerationSpeedReading()
    var zcode = GenerationSpeedReading()
    /// When the scan ran, so a reopened screen can tell whether the kept report is still fresh.
    var scannedAt = Date()

    static func sections(for report: Self?) -> [Section] {
        let standard = GenerationSpeedSource.allCases.map {
            Section(id: .standard($0), title: $0.rawValue, reading: report?[$0])
        }
        let custom = report?.customProviders.map {
            Section(id: .custom($0.provider.id), title: $0.provider.name, reading: $0.reading)
        } ?? []
        return standard + custom
    }

    /// Standard source keys to scan for the enabled providers (and Pi only when its local directory exists).
    static func enabledSourceKeys(for enabledProviderIDs: Set<String>, includePi: Bool) -> [String] {
        let enabledFamilies = Set(enabledProviderIDs.map(ProviderAccountID.family(of:)))
        return GenerationSpeedSource.allCases.compactMap { source in
            if let providerID = source.dashboardProviderID {
                return enabledFamilies.contains(providerID) ? source.scanKey : nil
            }
            return includePi ? source.scanKey : nil
        }
    }

    /// Sections synced with enabled providers and ordered to match the dashboard/Customize order.
    /// Standalone tools with no provider card (such as Pi) appear only when they have timed responses
    /// in the selected period or a read failure.
    static func visibleSections(
        for report: Self?,
        enabledProviderIDs: Set<String>,
        orderedProviderIDs: [String],
        period: GenerationSpeedPeriod? = nil
    ) -> [Section] {
        let enabledFamilies = Set(enabledProviderIDs.map(ProviderAccountID.family(of:)))
        var familyOrder: [String: Int] = [:]
        for id in orderedProviderIDs {
            let family = ProviderAccountID.family(of: id)
            if familyOrder[family] == nil {
                familyOrder[family] = familyOrder.count
            }
        }
        let standard = GenerationSpeedSource.allCases.compactMap { source -> (Int, Section)? in
            let reading = report?[source]
            if let providerID = source.dashboardProviderID {
                guard enabledFamilies.contains(providerID) else { return nil }
                let rank = familyOrder[providerID] ?? (familyOrder.count + (GenerationSpeedSource.allCases.firstIndex(of: source) ?? 0))
                return (rank, Section(id: .standard(source), title: source.rawValue, reading: reading))
            }
            guard let reading else { return nil }
            let hasSamples = period.map { reading.totals(for: $0).samples > 0 } ?? (reading.week.samples > 0)
            guard hasSamples || reading.issue == .unavailable else { return nil }
            let rank = familyOrder.count + (GenerationSpeedSource.allCases.firstIndex(of: source) ?? 0)
            return (rank, Section(id: .standard(source), title: source.rawValue, reading: reading))
        }
        .sorted { $0.0 < $1.0 }
        .map(\.1)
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
        case .freebuff: freebuff
        case .muse: muse
        case .opencode: opencode
        case .pi: pi
        case .zcode: zcode
        }
    }
}
