import Darwin
import Foundation
import os

/// Local history reads just two non-secret shell paths. A Muse-only child inherits their resolved
/// values from the app, including known absences, so it needn't launch another login shell.
struct MuseHistoryEnvironment: EnvironmentReading {
    private static let prefix = "QUOTABAR_WORKER_MUSE_"
    private static let dataHome = "XDG_DATA_HOME"
    private static let bridge = "QUOTABAR_OPENCODE_MUSE_SESSIONS"
    private static let keys = [dataHome, bridge]

    private let values: [String: String]

    init?(workerEnvironment: [String: String]) {
        var values: [String: String] = [:]
        for key in Self.keys {
            guard let value = workerEnvironment[Self.prefix + key] else { return nil }
            values[key] = value
        }
        self.values = values
    }

    func value(for name: String) -> String? { values[name]?.nilIfEmpty }

    static func workerOverrides(from environment: any EnvironmentReading) -> [String: String] {
        Dictionary(uniqueKeysWithValues: keys.map { key in
            (prefix + key, environment.value(for: key) ?? "")
        })
    }
}

/// Native Muse usage is distinct from the optional OpenCode Go bridge.
struct MuseLocalHistory: Sendable {
    var environment: any EnvironmentReading = QuotaBarEnvironmentReader()
    var home = FileManager.default.homeDirectoryForCurrentUser
    var tailCacheDirectory = JSONLScanCachePaths.defaultDirectory

    private struct Receipt: Codable, Sendable {
        enum ID: Codable, Hashable, Sendable {
            case completion(String)
            case attribution(String)
        }

        let id: ID
        let timestamp: Date
        let model: String
        /// Uncached input, including cache writes: Meta publishes no separate write price.
        let input: Int
        let cacheRead: Int
        let output: Int

        var usage: TokenBreakdown { TokenBreakdown(input: input, cacheRead: cacheRead, output: output) }
    }

    private struct TailCheckpoint: Codable, Sendable {
        let stamp: AppendOnlyFileStamp
        let anchor: Data
        let completeLineOffset: UInt64
        let rows: [Receipt]
    }

    /// Fast lookups for both chronological and interleaved session files. Only the first receipt
    /// on a local day needs the shared day formatter. Use real calendar intervals across DST.
    private struct DayLookup {
        let calendar: Calendar
        var intervals: [(bounds: DateInterval, key: String)] = []

        mutating func key(for date: Date) -> String {
            if let index = intervals.firstIndex(where: { date >= $0.bounds.start && date < $0.bounds.end }) {
                if index != 0 { intervals.swapAt(index, 0) }
                return intervals[0].key
            }
            let key = DailyUsageAccumulator.dayKey(from: date, calendar: calendar)
            if let day = calendar.dateInterval(of: .day, for: date) {
                intervals.insert((day, key), at: 0)
            }
            return key
        }
    }

    private struct TokenTotal {
        var tokens = 0
        var saturated = false
        var cost = 0.0

        mutating func add(_ usage: TokenBreakdown, cost: Double?) {
            let (sum, overflow) = tokens.addingReportingOverflow(usage.totalTokens)
            tokens = overflow ? Int.max : sum
            saturated = saturated || overflow
            self.cost += cost ?? 0
        }
    }

    private static let scanner = IncrementalJSONLScanner<Receipt>(
        retainResidentItems: false, logTag: LogTag.plugin("muse"),
        persistence: JSONLScanCachePersistence(namespace: "muse-native", schemaVersion: 3)
    )

    /// Files at or above this size always keep a durable append checkpoint. Smaller files are
    /// promoted only while hot (see `hotTailPaths`), so a one-off parse of a finished session
    /// never pays for a checkpoint that no later append will read.
    private static let durableTailThreshold: UInt64 = 8 * 1_024 * 1_024
    private static let hotTailThreshold = 1_024 * 1_024
    private static let hotTailRecency: TimeInterval = 3_600
    private static let hotTailLimit = 8

    /// Sub-threshold files modified within the last hour, most recent first. An active session
    /// crosses 1 MiB mid-run and then appends for hours, so each refresh would otherwise re-read
    /// the whole 1-8 MiB prefix. Capping the set bounds checkpoint writes per scan; the shared
    /// 16-slot tail cache bounds them on disk across one-shot workers.
    private static func hotTailPaths(in files: [JSONLScanning.DiscoveredFile], now: Date) -> Set<String> {
        let cutoff = now.addingTimeInterval(-hotTailRecency)
        let candidates = files.filter {
            $0.mtime >= cutoff && $0.size >= hotTailThreshold && $0.size < Int(durableTailThreshold)
        }.sorted { lhs, rhs in
            lhs.mtime != rhs.mtime ? lhs.mtime > rhs.mtime : lhs.path < rhs.path
        }
        return Set(candidates.prefix(hotTailLimit).map(\.path))
    }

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

    var watchSources: LocalHistoryWatcher.Sources {
        let configured = (try? additionalRoots()) ?? []
        return .init(roots: [nativeRoot] + t3Roots() + configured,
                     configurationFiles: [t3HomeCache, Self.canonical(MuseHistorySources(home: home).file)],
                     excludedRoot: Self.bridgeRoot(environment: environment))
    }

    /// Cheap presence check for the Customize setup probe: true when any root `scan()` would read
    /// (native, T3 fallback, configured extras — never the OpenCode bridge fold) holds a session
    /// log. Local history is a refresh source even without a CLI sign-in, so the probe must see it.
    func hasLocalHistory() -> Bool {
        let bridge = Self.bridgeRoot(environment: environment)
        let roots = [nativeRoot] + t3Roots() + ((try? additionalRoots()) ?? [])
        for root in roots {
            if let bridge, Self.contains(bridge.path, root.path) { continue }
            if Self.hasSessionFile(under: root) { return true }
        }
        return false
    }

    private static func hasSessionFile(under root: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return false }
        // Bound the walk: the probe runs when Customize opens and a sessions tree can be large.
        var visited = 0
        for case let file as URL in enumerator {
            visited += 1
            if visited > 5_000 { break }
            if file.lastPathComponent == "session.jsonl" { return true }
        }
        return false
    }

    private func additionalRoots() throws -> [URL] {
        try MuseHistorySources(home: home).directories().map {
            Self.canonical(URL(fileURLWithPath: $0, isDirectory: true))
        }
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

    func scan(now: Date, pricing: ModelPricing) async -> LogUsageScan? {
        let since = JSONLScanning.sinceDate(daysBack: 33, now: now)
        let maximum = JSONLScanning.maximumTimestamp(now: now)
        let bridge = Self.bridgeRoot(environment: environment)
        let additional: [URL]
        do {
            additional = try additionalRoots()
            DiagnosticGate.clearFailure("muse.history-sources")
        } catch {
            DiagnosticGate.logOnce(for: "muse.history-sources") {
                AppLog.warn(LogTag.plugin("muse"), "Could not read Muse Code's local history settings")
            }
            return nil
        }
        let nativeRoots = [nativeRoot]
        let calendar = Calendar.current
        let pricingToken = pricing.aggregateCacheToken
        let bridgePath = bridge?.path ?? ""
        let nativeRootPaths = Self.allowedRootPaths(nativeRoots, excluding: bridge).map(\.path)
        let candidateExtraRoots = additional.filter { root in
            !nativeRoots.contains { Self.contains($0.path, root.path) }
        }
        let extraRootPaths = Self.allowedRootPaths(candidateExtraRoots, excluding: bridge).map(\.path)
        let cacheIdentity = (nativeRootPaths + ["|", bridgePath, "|"] + extraRootPaths).joined(separator: "\n")
        let foldCache = MuseLocalHistoryFoldCache.cache(directory: tailCacheDirectory, identity: cacheIdentity)

        guard var nativeFiles = Self.discoverFiles(under: nativeRoots, excluding: bridge, since: since) else {
            return nil
        }
        let cachedFold = foldCache.read()
        // If native files are present and the saved fold did not fall back to T3 roots, verify
        // against native + extra files without discovering fallback roots or decoding any plist.
        if !nativeFiles.isEmpty, let cachedFold, !cachedFold.usedFallback {
            if let extraFiles = Self.discoverFiles(under: candidateExtraRoots, excluding: bridge, since: since) {
                let inputs = MuseLocalHistoryFoldCache.Inputs(
                    since: since, calendar: calendar, pricingToken: pricingToken, bridgePath: bridgePath,
                    nativeRoots: nativeRootPaths, extraRoots: extraRootPaths, fallbackRoots: []
                )
                let digest = MuseLocalHistoryFoldCache.filesDigest(
                    native: nativeFiles, fallback: [], extras: extraFiles
                )
                if cachedFold.matches(inputs: inputs, filesDigest: digest, now: now, maximum: maximum),
                   JSONLScanning.filesStillMatch(nativeFiles),
                   JSONLScanning.filesStillMatch(extraFiles) {
                    return cachedFold.result
                }
            }
        }

        // Cache miss: re-discover with discovery-time append witnesses so an active log appended
        // before the fold starts is tolerated instead of aborting the entire Muse fold.
        guard let nativeFilesForFold = Self.discoverFiles(
            under: nativeRoots, excluding: bridge, since: since, withAppendWitnesses: true
        ) else { return nil }
        nativeFiles = nativeFilesForFold
        guard let native = await receipts(from: nativeFiles, roots: nativeRoots, excluding: bridge, since: since, now: now)
        else { return nil }
        let inWindow = native.filter { $0.timestamp >= since && $0.timestamp <= maximum }
        var nextFutureTimestamp = native.lazy.map(\.timestamp).filter { $0 > maximum }.min()
        let usedFallback = inWindow.isEmpty
        let baselineRoots: [URL]
        let fallbackFiles: [JSONLScanning.DiscoveredFile]
        var rows: [Receipt]
        if usedFallback {
            baselineRoots = t3Roots()
            guard let discoveredFallback = Self.discoverFiles(
                under: baselineRoots, excluding: bridge, since: since, withAppendWitnesses: true
            ) else {
                return nil
            }
            fallbackFiles = discoveredFallback
            guard let fallback = await receipts(from: fallbackFiles, roots: baselineRoots, excluding: bridge, since: since, now: now) else {
                return nil
            }
            if let fallbackFuture = fallback.lazy.map(\.timestamp).filter({ $0 > maximum }).min() {
                nextFutureTimestamp = nextFutureTimestamp.map { min($0, fallbackFuture) } ?? fallbackFuture
            }
            rows = fallback.filter { $0.timestamp >= since && $0.timestamp <= maximum }
        } else {
            baselineRoots = nativeRoots
            fallbackFiles = []
            rows = inWindow
        }
        let extraRoots = additional.filter { root in
            !baselineRoots.contains { Self.contains($0.path, root.path) }
        }
        guard let extraFiles = Self.discoverFiles(
            under: extraRoots, excluding: bridge, since: since, withAppendWitnesses: true
        ) else {
            return nil
        }
        let fallbackRootPaths = usedFallback
            ? Self.allowedRootPaths(baselineRoots, excluding: bridge).map(\.path)
            : []
        let resolvedExtraRootPaths = Self.allowedRootPaths(extraRoots, excluding: bridge).map(\.path)
        let foldInputs = MuseLocalHistoryFoldCache.Inputs(
            since: since, calendar: calendar, pricingToken: pricingToken, bridgePath: bridgePath,
            nativeRoots: nativeRootPaths, extraRoots: resolvedExtraRootPaths, fallbackRoots: fallbackRootPaths
        )
        let foldDigest = MuseLocalHistoryFoldCache.filesDigest(
            native: nativeFiles, fallback: fallbackFiles, extras: extraFiles
        )
        if let cachedFold, cachedFold.matches(inputs: foldInputs, filesDigest: foldDigest, now: now, maximum: maximum),
           JSONLScanning.filesStillMatch(nativeFiles),
           JSONLScanning.filesStillMatch(fallbackFiles),
           JSONLScanning.filesStillMatch(extraFiles) {
            return cachedFold.result
        }
        guard let extras = await receipts(from: extraFiles, roots: extraRoots, excluding: bridge, since: since, now: now)
        else { return nil }
        if let extraFuture = extras.lazy.map(\.timestamp).filter({ $0 > maximum }).min() {
            nextFutureTimestamp = nextFutureTimestamp.map { min($0, extraFuture) } ?? extraFuture
        }
        rows.append(contentsOf: extras.filter { $0.timestamp >= since && $0.timestamp <= maximum })
        var counted = Set<Receipt.ID>()
        var days = DayLookup(calendar: calendar)
        var totals: [String: [String: TokenTotal]] = [:]
        var result = DailyUsageAccumulator()
        // One lookup per model. Each request is still priced on its own prompt size and time.
        var rates: [String: ModelRates?] = [:]
        guard JSONLAccountingWorkPacer.shared.forEach(rows, { row in
            if counted.insert(row.id).inserted {
                let day = days.key(for: row.timestamp)
                let modelRates = rates[row.model] ?? {
                    let resolved = row.model == ModelUsageEntry.unattributedModelName
                        ? nil : pricing.resolve(model: row.model)
                    rates[row.model] = .some(resolved)
                    return resolved
                }()
                let usage = row.usage
                let cost = modelRates?.costDollars(for: usage, at: row.timestamp)
                totals[day, default: [:]][row.model, default: TokenTotal()].add(usage, cost: cost)
                result.addHour(at: row.timestamp, tokens: usage.totalTokens, cost: cost, calendar: calendar)
            }
        }) else { return nil }
        for (day, models) in totals {
            for (model, total) in models {
                let cost = rates[model].flatMap { $0 } == nil ? nil : total.cost
                result.add(day: day, tokens: total.tokens, cost: cost, model: model,
                           costIsComplete: cost != nil, tokenCountSaturated: total.saturated)
                result.recordApiEstimate(day: day, cost: cost, tokens: total.tokens)
                if cost != nil {
                    result.markEstimatedCost(day: day)
                } else if model == ModelUsageEntry.unattributedModelName {
                    // Muse names no model for reminders and compaction, so the gap is explained.
                    result.addNamedUnpricedModel(day: day, model: model)
                } else {
                    result.addUnknownModel(day: day, model: model)
                }
            }
        }
        let scan = result.build()
        if !Task.isCancelled,
           JSONLScanning.filesStillMatch(nativeFiles),
           JSONLScanning.filesStillMatch(fallbackFiles),
           JSONLScanning.filesStillMatch(extraFiles) {
            foldCache.write(MuseLocalHistoryFoldCache.Record(
                inputs: foldInputs,
                filesDigest: foldDigest,
                usedFallback: usedFallback,
                computedAt: now,
                nextFutureTimestamp: nextFutureTimestamp,
                result: scan
            ))
        }
        return scan
    }

    private static func allowedRootPaths(_ roots: [URL], excluding bridge: URL?) -> [URL] {
        Set(roots.filter { root in bridge.map { !Self.contains($0.path, root.path) } ?? true })
            .sorted { $0.path < $1.path }
    }

    private static func discoverFiles(
        under roots: [URL], excluding bridge: URL?, since: Date, withAppendWitnesses: Bool = false
    ) -> [JSONLScanning.DiscoveredFile]? {
        let allowedRoots = allowedRootPaths(roots, excluding: bridge)
        guard !allowedRoots.isEmpty else { return [] }
        guard let found = MuseUsageScanner.usageFilesIfComplete(
            under: allowedRoots, appendWitnessesSince: withAppendWitnesses ? since : nil
        ) else { return nil }
        var seen = Set<String>()
        return found.filter { file in
            let path = fastCanonicalPath(file.path, allowedRoots: allowedRoots)
            return allowedRoots.contains { Self.contains($0.path, path) }
                && !(bridge.map { Self.contains($0.path, path) } ?? false) && seen.insert(path).inserted
        }
    }

    /// Avoid calling `resolvingSymlinksInPath()` on every file in a 1,000+ session tree when
    /// `allowedRoots` are already canonical and `lstat` confirms the entry itself is not a symlink.
    private static func fastCanonicalPath(_ rawPath: String, allowedRoots: [URL]) -> String {
        var info = stat()
        if lstat(rawPath, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK,
           allowedRoots.contains(where: { Self.contains($0.path, rawPath) }),
           !rawPath.contains("/../"), !rawPath.contains("/./") {
            return rawPath
        }
        return Self.canonical(URL(fileURLWithPath: rawPath)).path
    }

    private func receipts(
        from files: [JSONLScanning.DiscoveredFile], roots: [URL], excluding bridge: URL?, since: Date, now: Date
    ) async -> [Receipt]? {
        guard !files.isEmpty else { return [] }
        let allowedRoots = Self.allowedRootPaths(roots, excluding: bridge)
        let rows = OSAllocatedUnfairLock(initialState: [Receipt]())
        // Native and fallback source sets can both be visited in one pass. Separate their
        // checkpoints so rechecking an idle native directory cannot evict the fallback's history.
        let cacheIdentity = (allowedRoots.map(\.absoluteString).sorted() + [bridge?.absoluteString ?? ""])
            .joined(separator: "\n")
        let hotPaths = Self.hotTailPaths(in: files, now: now)
        let complete = await Self.scanner.foldItems(
            from: files, since: since, cacheIdentity: cacheIdentity,
            parseFile: { [tailCacheDirectory] in
                Self.read($0, tailCacheDirectory: tailCacheDirectory, hotPaths: hotPaths)
            },
            visit: { row in rows.withLock { $0.append(row) } },
            toleratesGatewayAppends: true
        )
        return complete && !Task.isCancelled ? rows.withLock { $0 } : nil
    }

    private static func canonical(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }

    private static func contains(_ root: String, _ path: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    private static func read(_ url: URL, tailCacheDirectory: URL, hotPaths: Set<String>) -> [Receipt]? {
        guard let stamp = AppendOnlyFileProbe.stamp(at: url) else { return nil }
        // Small changed files are cheap to re-read. Use a fixed number of disk slots for large
        // ones and for hot sub-threshold ones so short-lived workers can resume active logs
        // without accumulating stale files.
        let cache = stamp.revision.size >= durableTailThreshold || hotPaths.contains(url.path)
            ? tailCache(for: url, in: tailCacheDirectory) : nil
        let anchor = cache == nil ? nil : AppendOnlyFileProbe.anchor(at: url, endingAt: stamp.revision.size)
        let checkpoint = cache?.read().flatMap { saved -> TailCheckpoint? in
            let prior = saved.stamp.revision
            guard prior.device == stamp.revision.device, prior.inode == stamp.revision.inode,
                  saved.completeLineOffset <= prior.size, stamp.revision.size > prior.size,
                  AppendOnlyFileProbe.anchor(at: url, endingAt: prior.size) == saved.anchor
            else { return nil }
            return saved
        }
        let offset = checkpoint?.completeLineOffset ?? 0
        var rows = checkpoint?.rows ?? []
        var malformed = false
        // Read to the captured EOF. Start before any prior unfinished line, which becomes eligible
        // only when Muse writes the newline. A busy session can keep appending while we read.
        let read = JSONLFileReader.readLines(at: url, chunkSize: 128 * 1024, startOffset: offset,
                                             endOffset: stamp.revision.size, deliverFinalPartial: false) { line in
            guard isReceiptCandidate(line) else { return }
            do {
                if let row = try parse(line) { rows.append(row) }
            } catch {
                malformed = true
            }
        }
        guard read.isComplete, !malformed, !Task.isCancelled,
              let after = AppendOnlyFileProbe.stamp(at: url),
              after.revision.device == stamp.revision.device,
              after.revision.inode == stamp.revision.inode else { return nil }
        if after != stamp {
            guard after.revision.size > stamp.revision.size else { return nil }
            if let anchor, AppendOnlyFileProbe.anchor(at: url, endingAt: stamp.revision.size) != anchor {
                return nil
            }
        }
        if let cache, let anchor {
            cache.write(TailCheckpoint(stamp: stamp, anchor: anchor,
                                       completeLineOffset: stamp.revision.size - UInt64(read.finalPartial.count),
                                       rows: rows))
        }
        return rows
    }

    private static func tailCache(for url: URL, in directory: URL) -> CompletedUsageCache<TailCheckpoint> {
        CompletedUsageCache(
            directory: directory,
            namespace: "muse-native-tails-v2",
            identity: String(JSONLScanCachePaths.stableFingerprint(url.path).suffix(1)),
            validationKey: url.path
        )
    }

    private static func isReceiptCandidate(_ line: Data) -> Bool {
        line.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return false }
            func contains(_ marker: StaticString) -> Bool {
                memmem(base, bytes.count, marker.utf8Start, marker.utf8CodeUnitCount) != nil
            }
            return contains("\"model_completed\"") || contains("\"automated_review_completed\"")
                || (contains("\"goal_usage_attribution\"") && (contains("\"reminder_child\"") || contains("\"compaction\"")))
        }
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
                let cached_tokens: Int?
                let cache_read_tokens: Int?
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

    private struct AttributionEnvelope: Decodable {
        struct AttributionPayload: Decodable {
            struct Event: Decodable {
                struct Record: Decodable {
                    struct Owner: Decodable { let owner_type: String }
                    struct Quantity: Decodable {
                        let reported: Bool
                        let unit: String
                        let input_tokens: Int?
                        let output_tokens: Int?
                    }
                    let schema_version: Int
                    let usage_id: String
                    let usage_family: String
                    let owner: Owner?
                    let quantity: Quantity
                }
                let record: Record
            }
            let event: Event
        }
        let payload: AttributionPayload
    }

    /// Decode the envelope and selected detail through one decoder, sharing its parsed input.
    /// Invalid JSON and non-receipt envelopes are skipped, as before; a known receipt with
    /// malformed usage details still makes the source incomplete.
    private struct ParsedReceipt: Decodable {
        let result: Result<Receipt?, any Error>

        init(from decoder: Decoder) {
            result = Result { try MuseLocalHistory.parseReceipt(from: decoder) }
        }
    }

    private static func parse(_ data: Data) throws -> Receipt? {
        guard let parsed = try? JSONDecoder().decode(ParsedReceipt.self, from: data) else { return nil }
        return try parsed.result.get()
    }

    private static func parseReceipt(from decoder: Decoder) throws -> Receipt? {
        // The byte filter can also find markers in copied text or in a run-stream record.
        guard let envelope = try? Envelope(from: decoder),
              envelope.schema_version == 1, envelope.record_type == "event",
              envelope.payload_type == "runtime.session", [1, 3].contains(envelope.payload_schema_version),
              envelope.stream.kind == "session",
              envelope.recorded_at > 0, envelope.recorded_at <= 9_007_199_254_740_991 else { return nil }
        let timestamp = Date(timeIntervalSince1970: Double(envelope.recorded_at) / 1_000_000)
        switch envelope.payload.event.kind {
        case "model_completed", "automated_review_completed":
            let payload = try Detail(from: decoder).payload
            let id = payload.source_run_record_id ?? envelope.id
            guard !id.isEmpty, !payload.event.model.isEmpty,
                  let tokens = measuredTokens(input: payload.event.usage.input_tokens,
                                              output: payload.event.usage.output_tokens) else { return nil }
            let usage = payload.event.usage
            // Cached tokens are a part of input, billed at their own rate.
            let cached = min(max(usage.cached_tokens ?? usage.cache_read_tokens ?? 0, 0), tokens.input)
            return Receipt(id: .completion(id), timestamp: timestamp, model: payload.event.model,
                           input: tokens.input - cached, cacheRead: cached, output: tokens.output)
        case "goal_usage_attribution":
            let record = try AttributionEnvelope(from: decoder).payload.event.record
            // Ordinary model calls, including native child calls, also emit attributions.
            // Reminder and compaction usage is recorded only in separate attribution receipts.
            let isAuxiliary = record.usage_family == "compaction"
                || (record.usage_family == "provider" && record.owner?.owner_type == "reminder_child")
            guard isAuxiliary, record.schema_version == 1, !record.usage_id.isEmpty,
                  record.quantity.reported, record.quantity.unit == "tokens",
                  let tokens = measuredTokens(input: record.quantity.input_tokens,
                                              output: record.quantity.output_tokens) else { return nil }
            return Receipt(id: .attribution(record.usage_id), timestamp: timestamp,
                           model: ModelUsageEntry.unattributedModelName,
                           input: tokens.input, cacheRead: 0, output: tokens.output)
        default:
            return nil
        }
    }

    private static func measuredTokens(input: Int?, output: Int?) -> (input: Int, output: Int)? {
        let input = input ?? 0
        let output = output ?? 0
        // Cache tokens are already included in input; reasoning is already included in output.
        guard input >= 0, output >= 0, input > 0 || output > 0 else { return nil }
        return (input, output)
    }
}
