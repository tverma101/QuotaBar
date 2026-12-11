import Foundation
import os

/// Native Muse completions are distinct from the optional OpenCode Go bridge.
struct MuseLocalHistory: Sendable {
    var environment: any EnvironmentReading = QuotaBarEnvironmentReader()
    var home = FileManager.default.homeDirectoryForCurrentUser

    struct Completion: Codable, Sendable {
        let id: String
        let timestamp: Date
        let model: String
        let tokens: Int
    }

    private static let completionMarkers = [
        Data("\"model_completed\"".utf8),
        Data("\"automated_review_completed\"".utf8)
    ]
    private static let scanner = IncrementalJSONLScanner<Completion>(
        retainResidentItems: false, logTag: LogTag.plugin("muse"),
        persistence: JSONLScanCachePersistence(namespace: "muse-native", schemaVersion: 1)
    )

    static func flushPersistentCacheWrites() async { await scanner.flushPendingWrites() }

    static func bridgeRoot(environment: any EnvironmentReading) -> URL? {
        guard let path = environment.value(for: "QUOTABAR_OPENCODE_MUSE_SESSIONS"), path.hasPrefix("/") else { return nil }
        return canonical(URL(fileURLWithPath: path))
    }

    private var nativeRoot: URL {
        if let path = environment.value(for: "XDG_DATA_HOME"), path.hasPrefix("/") {
            return Self.canonical(URL(fileURLWithPath: path).appendingPathComponent("muse/sessions"))
        }
        return Self.canonical(MusePaths.sessionsDirectory(homeDirectory: home))
    }

    private var t3HomeCache: URL {
        Self.canonical(home.appendingPathComponent(".t3/userdata/usage-muse-home-cache-v1.json"))
    }

    var watchSources: MuseHistoryWatcher.Sources {
        .init(roots: [nativeRoot] + t3Roots(), configuration: t3HomeCache,
              excludedRoot: Self.bridgeRoot(environment: environment))
    }

    func t3Roots() -> [URL] {
        struct Cache: Decodable {
            let version: Int
            let entries: [String: String]
        }
        let cache = t3HomeCache
        guard let file = try? FileHandle(forReadingFrom: cache) else { return [] }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 65_537), data.count <= 65_536,
              let decoded = try? JSONDecoder().decode(Cache.self, from: data), decoded.version == 1
        else { return [] }
        return Set(decoded.entries.values.compactMap { path -> URL? in
            guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
            return Self.canonical(URL(fileURLWithPath: path).appendingPathComponent("sessions"))
        }).subtracting([nativeRoot]).sorted { $0.path < $1.path }
    }

    func scan(now: Date) async -> LogUsageScan? {
        let since = JSONLScanning.sinceDate(daysBack: 33, now: now)
        let maximum = JSONLScanning.maximumTimestamp(now: now)
        let bridge = Self.bridgeRoot(environment: environment)
        var result = DailyUsageAccumulator()
        guard let native = await completions(under: [nativeRoot], excluding: bridge, since: since) else { return nil }
        let inWindow = native.filter { $0.timestamp >= since && $0.timestamp <= maximum }
        let rows: [Completion]
        if inWindow.isEmpty {
            guard let fallback = await completions(under: t3Roots(), excluding: bridge, since: since) else { return nil }
            rows = fallback.filter { $0.timestamp >= since && $0.timestamp <= maximum }
        } else {
            rows = inWindow
        }
        var counted = Set<String>()
        for row in rows where counted.insert(row.id).inserted {
            result.add(day: DailyUsageAccumulator.dayKey(from: row.timestamp), tokens: row.tokens,
                       cost: nil, model: row.model, costIsComplete: false)
        }
        return result.build()
    }

    private func completions(under roots: [URL], excluding bridge: URL?, since: Date) async -> [Completion]? {
        let allowedRoots = roots.filter { root in bridge.map { !Self.contains($0.path, root.path) } ?? true }
        guard let found = MuseUsageScanner.usageFilesIfComplete(
            under: allowedRoots, appendWitnessesSince: since
        ) else { return nil }
        var seen = Set<String>()
        let files = found.filter { file in
            let path = Self.canonical(URL(fileURLWithPath: file.path)).path
            return allowedRoots.contains { Self.contains($0.path, path) }
                && !(bridge.map { Self.contains($0.path, path) } ?? false) && seen.insert(path).inserted
        }
        guard !files.isEmpty else { return [] }
        let rows = OSAllocatedUnfairLock(initialState: [Completion]())
        // Native and fallback source sets can both be visited in one pass. Separate their
        // checkpoints so rechecking an idle native directory cannot evict the fallback's history.
        let cacheIdentity = (allowedRoots.map(\.absoluteString).sorted() + [bridge?.absoluteString ?? ""])
            .joined(separator: "\n")
        let complete = await Self.scanner.foldItems(
            from: files, since: since, cacheIdentity: cacheIdentity, parseFile: Self.read,
            visit: { row in rows.withLock { $0.append(row) } },
            toleratesGatewayAppends: true
        )
        return complete && !Task.isCancelled ? rows.withLock { $0 } : nil
    }

    private static func canonical(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }

    private static func contains(_ root: String, _ path: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    private static func read(_ url: URL) -> [Completion]? {
        var rows: [Completion] = []
        var malformed = false
        // The last unterminated line may be a write in progress; count it after Muse adds the newline.
        let read = JSONLFileReader.readLines(at: url, chunkSize: 128 * 1024, deliverFinalPartial: false) { line in
            guard completionMarkers.contains(where: { line.range(of: $0) != nil }) else { return }
            do {
                if let row = try parse(line) { rows.append(row) }
            } catch {
                malformed = true
            }
        }
        return read.isComplete && !malformed ? rows : nil
    }

    private struct Envelope: Decodable {
        struct Payload: Decodable {
            struct Event: Decodable {
                let kind: String
            }
            let event: Event
        }
        struct Stream: Decodable {
            let kind: String
        }
        let schema_version: Int
        let record_type: String
        let payload_type: String
        let payload_schema_version: Int
        let id: String
        let recorded_at: Int64
        let stream: Stream
        let payload: Payload
    }

    private struct Payload: Decodable {
        struct Event: Decodable {
            struct Model: Decodable { let model_id: String }
            struct Usage: Decodable {
                let input_tokens: Int?
                let output_tokens: Int?
            }
            let model: String
            let usage: Usage

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                if let name = try? fields.decode(String.self, forKey: .model) {
                    model = name
                } else {
                    model = try fields.decode(Model.self, forKey: .model).model_id
                }
                usage = try fields.decode(Usage.self, forKey: .usage)
            }

            enum CodingKeys: String, CodingKey { case model, usage }
        }
        let source_run_record_id: String?
        let event: Event
    }

    private struct Detail: Decodable { let payload: Payload }

    private static func parse(_ data: Data) throws -> Completion? {
        let decoder = JSONDecoder()
        // The prefilter can also find a completion marker in copied text or in a run-stream record.
        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              envelope.schema_version == 1, envelope.record_type == "event",
              envelope.payload_type == "runtime.session", [1, 3].contains(envelope.payload_schema_version),
              envelope.stream.kind == "session",
              ["model_completed", "automated_review_completed"].contains(envelope.payload.event.kind),
              envelope.recorded_at > 0, envelope.recorded_at <= 9_007_199_254_740_991 else { return nil }
        let payload = try decoder.decode(Detail.self, from: data).payload
        let id = payload.source_run_record_id ?? envelope.id
        let model = payload.event.model
        let input = payload.event.usage.input_tokens ?? 0
        let output = payload.event.usage.output_tokens ?? 0
        // Cache tokens are already included in input; reasoning is already included in output.
        guard !id.isEmpty, !model.isEmpty, input >= 0, output >= 0, input > 0 || output > 0 else { return nil }
        return Completion(id: id, timestamp: Date(timeIntervalSince1970: Double(envelope.recorded_at) / 1_000_000),
                          model: model, tokens: ProviderParse.addingSaturating(input, output))
    }
}
