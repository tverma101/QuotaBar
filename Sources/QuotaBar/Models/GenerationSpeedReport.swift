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
    case capy = "Capy"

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
        case .capy: "Timed from request start to the finished reply, including reading its prompt."
        }
    }

    /// Whether the recorded time also covers waiting for the first token, so a speed taken from it
    /// reads low next to tools that time only the writing.
    var timesWaiting: Bool {
        switch self {
        case .claude, .freebuff, .capy, .muse, .pi: true
        case .codex, .antigravity, .opencode, .zcode: false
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
        case .capy: "capy"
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
        case .capy: "capy"
        }
    }

    init?(dashboardProviderID: String) {
        guard let source = Self.allCases.first(where: { $0.dashboardProviderID == dashboardProviderID }) else {
            return nil
        }
        self = source
    }
}

/// The fixed today/yesterday/week buckets the Rust scan reports. The Speed screen's three
/// segments are configurable (`GenerationSpeedPeriodSettings`); this enum names the buckets a
/// selection can reuse exactly.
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

    var averageSeconds: Double? { samples > 0 ? seconds / Double(samples) : nil }

    mutating func add(_ other: Self) {
        tokens += other.tokens
        seconds += other.seconds
        samples += other.samples
    }
}

struct GenerationSpeedReading: Sendable {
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

    /// How one model's replies split into waiting and writing, for sources that only time whole
    /// replies. See `generation_speed_streaming.rs`.
    struct WritingEstimate: Sendable, Codable, Equatable {
        let tokensPerSecond: Double
        let startSeconds: Double
        let calls: Int
    }

    /// One timed response. A month holds six figures of them, so each one has a 32-byte stride.
    struct Point: Sendable, Equatable, Decodable {
        let finishedMs: Int64
        let outputTokens: Int64
        private let duration: UInt32
        private let modelIndex: UInt32
        private let writingDuration: UInt32

        var durationMs: Int64 { Int64(duration) }
        var model: Int { Int(modelIndex) }
        /// The part of the duration spent writing: all of it unless the wait was estimated.
        var writingMs: Int64 { Int64(writingDuration) }

        init(finishedMs: Int64, durationMs: Int64, outputTokens: Int64, model: Int, writingMs: Int64? = nil) {
            self.finishedMs = finishedMs
            self.outputTokens = outputTokens
            duration = UInt32(clamping: durationMs)
            modelIndex = UInt32(clamping: model)
            writingDuration = UInt32(clamping: writingMs ?? durationMs)
        }

        /// Legacy array form, retained for engine replies without packedPoints.
        init(from decoder: any Decoder) throws {
            var fields = try decoder.unkeyedContainer()
            finishedMs = try fields.decode(Int64.self)
            duration = try fields.decode(UInt32.self)
            outputTokens = try fields.decode(Int64.self)
            modelIndex = try fields.decode(UInt32.self)
            writingDuration = try fields.decode(UInt32.self)
            guard fields.isAtEnd else {
                throw DecodingError.dataCorruptedError(in: fields, debugDescription: "Expected five point fields")
            }
        }

        /// Reads the engine's packed form: 28 little-endian bytes per point, in array order:
        /// finish (i64), duration (u32), output tokens (i64), model index (u32), writing time (u32).
        /// Nil when the bytes are not whole points.
        static func unpack(_ data: Data) -> [Point]? {
            let size = 28
            guard data.count.isMultiple(of: size) else { return nil }
            return data.withUnsafeBytes { bytes in
                func field(_ offset: Int) -> Int64 {
                    Int64(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                }
                // `map` over a range reserves exactly the needed room, unlike growing by appending.
                return (0..<data.count / size).map { index in
                    let start = index * size
                    return Point(
                        finishedMs: Int64(littleEndian: bytes.loadUnaligned(fromByteOffset: start, as: Int64.self)),
                        durationMs: field(start + 8),
                        outputTokens: Int64(littleEndian: bytes.loadUnaligned(
                            fromByteOffset: start + 12, as: Int64.self
                        )),
                        model: Int(field(start + 20)),
                        writingMs: field(start + 24)
                    )
                }
            }
        }

        var finishedAt: Date { Date(timeIntervalSince1970: Double(finishedMs) / 1000) }
        var totals: GenerationSpeedTotals {
            .init(tokens: Double(outputTokens), seconds: Double(durationMs) / 1000, samples: 1)
        }
        /// The same reply timed over its writing alone.
        var writing: GenerationSpeedTotals {
            .init(tokens: Double(outputTokens), seconds: Double(writingMs) / 1000, samples: 1)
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
    /// Models whose wait was estimated and left out of their points' writing time.
    var writing: [String: WritingEstimate]?
    var points: [Point]?
    var pointModels: [String]?
    var modelDisplayNames: [String: String]?

    func totals(for period: GenerationSpeedPeriod) -> GenerationSpeedTotals {
        switch period {
        case .today: today
        case .yesterday: yesterday
        case .week: week
        }
    }

    /// Drop the bulky per-response chart data while keeping the small totals and model rows.
    mutating func removeChartPoints() {
        points = nil
        pointModels = nil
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
        let ids = Set(models.today.keys)
            .union(models.yesterday.keys)
            .union(models.week.keys)
            // Longer ranges fold points outside the fixed buckets, so their models need names too.
            .union(pointModels ?? [])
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

    /// Whether the source ever recorded timed responses in the fixed buckets or the retained
    /// history. Distinguishes a quiet period from a tool that has never produced timing at all.
    var hasAnySamples: Bool {
        today.samples > 0 || yesterday.samples > 0 || week.samples > 0 || points?.isEmpty == false
    }
}

extension GenerationSpeedReading: Decodable {
    private enum CodingKeys: String, CodingKey {
        case today, yesterday, week, issue, files, databases, models, writing, points, packedPoints, pointModels, modelDisplayNames
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        today = try fields.decode(GenerationSpeedTotals.self, forKey: .today)
        yesterday = try fields.decode(GenerationSpeedTotals.self, forKey: .yesterday)
        week = try fields.decode(GenerationSpeedTotals.self, forKey: .week)
        issue = try fields.decodeIfPresent(Issue.self, forKey: .issue)
        files = try fields.decodeIfPresent(TranscriptFiles.self, forKey: .files)
        databases = try fields.decodeIfPresent(DatabaseFiles.self, forKey: .databases)
        models = try fields.decode(ModelPeriods.self, forKey: .models)
        writing = try fields.decodeIfPresent([String: WritingEstimate].self, forKey: .writing)
        pointModels = try fields.decodeIfPresent([String].self, forKey: .pointModels)
        modelDisplayNames = try fields.decodeIfPresent([String: String].self, forKey: .modelDisplayNames)
        if let packed = try fields.decodeIfPresent(Data.self, forKey: .packedPoints) {
            // A packed reply must not also carry nonempty legacy points. Check the container without
            // building another large decoded array.
            if fields.contains(.points), try fields.decodeNil(forKey: .points) == false {
                let legacy = try fields.nestedUnkeyedContainer(forKey: .points)
                guard legacy.isAtEnd else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .points, in: fields, debugDescription: "Reply mixes packed and legacy points"
                    )
                }
            }
            guard let unpacked = Point.unpack(packed) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .packedPoints, in: fields, debugDescription: "Packed points are cut short"
                )
            }
            points = unpacked
        } else {
            // Totals-only replies carry an empty array; older engines may carry full legacy arrays.
            points = try fields.decodeIfPresent([Point].self, forKey: .points)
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
        var reading: GenerationSpeedReading
        var subscriptionReadings: [String: GenerationSpeedReading]

        mutating func removeChartPoints() {
            reading.removeChartPoints()
            for key in subscriptionReadings.keys {
                subscriptionReadings[key]?.removeChartPoints()
            }
        }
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
        case customProviders, customUnavailable, claude, codex, antigravity, freebuff, muse, opencode, pi, zcode, capy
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
    var capy = GenerationSpeedReading()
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

    /// Standard source keys to scan for the enabled providers. Pi has no provider card, so its
    /// key only matters for a persisted/legacy enablement; it also requires local session data.
    static func enabledSourceKeys(for enabledProviderIDs: Set<String>, includePi: Bool) -> [String] {
        let enabledFamilies = Set(enabledProviderIDs.map(ProviderAccountID.family(of:)))
        return GenerationSpeedSource.allCases.compactMap { source in
            if let providerID = source.dashboardProviderID {
                return enabledFamilies.contains(providerID) ? source.scanKey : nil
            }
            return includePi && enabledFamilies.contains("pi") ? source.scanKey : nil
        }
    }

    /// Sections for enabled providers that have local timing data (in the selected period or
    /// older) or a read problem, ordered to match the dashboard/Customize order. Standalone tools
    /// with no provider card (such as Pi) also need their own enablement key.
    static func visibleSections(
        for report: Self?,
        enabledProviderIDs: Set<String>,
        orderedProviderIDs: [String],
        selection: SpendPeriodSettings.Selection? = nil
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
            if let providerID = source.dashboardProviderID {
                guard enabledFamilies.contains(providerID) else { return nil }
            } else {
                // A standalone tool has no provider card, so it needs its own enablement key.
                guard enabledFamilies.contains("pi") else { return nil }
            }
            guard let reading = report?[source] else { return nil }
            // Being enabled is not enough: only list a source the scan found on this Mac, with
            // timing in the selected period, older timing, or a real read problem. Otherwise
            // every enabled provider adds a random "No Timed Responses" row.
            let hasSamples = selection.map { $0.hasSamples(in: reading) } ?? (reading.week.samples > 0)
            guard hasSamples || reading.hasAnySamples || reading.issue != nil else { return nil }
            let rank = source.dashboardProviderID.flatMap { familyOrder[$0] }
                ?? (familyOrder.count + (GenerationSpeedSource.allCases.firstIndex(of: source) ?? 0))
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
        case .capy: capy
        }
    }

    var hasChartPoints: Bool {
        GenerationSpeedSource.allCases.contains { self[$0].points != nil }
            || customProviders.contains { entry in
                entry.reading.points != nil || entry.subscriptionReadings.values.contains { $0.points != nil }
            }
    }

    /// Drop per-response chart data from every reading, standard and custom, while keeping totals
    /// and model rows so the screen can still show its summary at once.
    mutating func removeChartPoints() {
        claude.removeChartPoints()
        codex.removeChartPoints()
        antigravity.removeChartPoints()
        freebuff.removeChartPoints()
        muse.removeChartPoints()
        opencode.removeChartPoints()
        pi.removeChartPoints()
        zcode.removeChartPoints()
        capy.removeChartPoints()
        for index in customProviders.indices {
            customProviders[index].removeChartPoints()
        }
    }
}
