import Foundation

/// Measures end-to-end output throughput from Claude Code's local session transcripts.
///
/// Claude Code writes one JSONL line per streamed content block. A turn's blocks share a
/// `requestId`; usage is per request (thinking included), and the last block's timestamp is the end
/// of the stream. The start is not on the assistant line: it is the triggering user prompt or tool
/// result, reached by following `parentUuid` past the technical `attachment`/`system`/`progress`
/// records that are written while the answer is already arriving. Using the immediate parent as the
/// start is a real, observed bug: a `deferred_tools_record` written mid-stream once produced a
/// 12,000 tok/s reading.
///
/// Efficiency:
/// - Only the most recently written session logs are considered, and only their newest 1 MiB.
/// - A file whose identity and modification stamps are unchanged is served from an in-memory cache
///   with zero file I/O. The cache is bounded and least-recently-used, not cleared per scan, so
///   another account card's pass cannot evict this card's cache.
/// - The read is bounded by bytes, not by history, so a multi-gigabyte session costs the same as a
///   small one.
///
/// The scanner is an actor so the whole measurement runs off the main actor like every other log
/// scanner.
actor ClaudeThroughputScanner {
    static let shared = ClaudeThroughputScanner()

    struct Statistics: Equatable, Sendable {
        var filesConsidered = 0
        var filesParsed = 0
        var filesReused = 0
        var filesSkipped = 0
        var bytesRead = 0
        var linesRead = 0
        var samples = 0
    }

    private struct CachedFile: Sendable {
        var stamp: AppendOnlyFileStamp
        var samples: [ThroughputSample]
        var lastUsed: Date
    }

    private struct Record: Sendable {
        var type: String?
        var parentUuid: String?
        var timestamp: Date
    }

    private struct Group: Sendable {
        var firstTimestamp: Date
        var firstParentUuid: String?
        var lastTimestamp: Date
        var outputTokens: Int
        var model: String?
        var speed: String?
        var hasMainChain: Bool
    }

    private struct ParsedTail: Sendable {
        var samples: [ThroughputSample]
        var bytesRead: Int
        var lineCount: Int
    }

    private let window: TimeInterval
    private let maximumFiles: Int
    private let maximumTailBytes: Int
    private var cache: [String: CachedFile] = [:]
    private var lastStatistics = Statistics()

    /// `window` is the rolling measurement window. `maximumFiles` and `maximumTailBytes` bound the
    /// cold pass; the defaults cover a week of ordinary interactive use in roughly 24 MiB of reads.
    init(
        window: TimeInterval = 7 * 24 * 60 * 60,
        maximumFiles: Int = 24,
        maximumTailBytes: Int = 1_048_576
    ) {
        self.window = window
        self.maximumFiles = max(1, maximumFiles)
        self.maximumTailBytes = max(1, maximumTailBytes)
    }

    func statistics() -> Statistics {
        lastStatistics
    }

    /// Measure the recent turns in `files` (the same account-scoped files the Claude spend scanner
    /// discovered). A file that cannot be read is skipped: this metric never gates accounting.
    func scan(files: [JSONLScanning.DiscoveredFile], now: Date) -> ThroughputAnalysis {
        var statistics = Statistics()
        statistics.filesConsidered = files.count
        let cutoff = now.addingTimeInterval(-window)
        let eligible = files
            .filter { $0.mtime >= cutoff || $0.mtime > now }
            .sorted { lhs, rhs in
                if lhs.mtime == rhs.mtime { return lhs.path < rhs.path }
                return lhs.mtime > rhs.mtime
            }
            .prefix(maximumFiles)

        var samples: [ThroughputSample] = []
        for file in eligible {
            guard !Task.isCancelled else { return .empty }
            let url = URL(fileURLWithPath: file.path)
            guard let stamp = AppendOnlyFileProbe.stamp(at: url) else {
                statistics.filesSkipped += 1
                continue
            }
            if var cached = cache[file.path], cached.stamp == stamp {
                statistics.filesReused += 1
                cached.lastUsed = now
                cache[file.path] = cached
                samples.append(contentsOf: cached.samples)
                continue
            }
            guard let parsed = Self.parseTail(
                at: url,
                maximumBytes: maximumTailBytes,
                sessionKey: file.path
            ) else {
                statistics.filesSkipped += 1
                continue
            }
            statistics.filesParsed += 1
            statistics.bytesRead += parsed.bytesRead
            statistics.linesRead += parsed.lineCount
            cache[file.path] = CachedFile(stamp: stamp, samples: parsed.samples, lastUsed: now)
            samples.append(contentsOf: parsed.samples)
        }

        trimCache()
        statistics.samples = samples.count
        lastStatistics = statistics
        return ThroughputDetector.analyze(samples, now: now, window: window)
    }

    /// Keep a few scans' worth of files so alternating account cards still hit their own cache. The
    /// samples are tiny; the bound exists to keep a long-lived app from accumulating deleted files.
    private func trimCache() {
        let maximumCachedFiles = maximumFiles * 4
        guard cache.count > maximumCachedFiles else { return }
        let keep = cache.sorted { lhs, rhs in
            if lhs.value.lastUsed == rhs.value.lastUsed { return lhs.key < rhs.key }
            return lhs.value.lastUsed > rhs.value.lastUsed
        }
        .prefix(maximumCachedFiles)
        cache = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    // MARK: - Parsing

    private static let timestampMarker = Data(#""timestamp""#.utf8)

    private static func parseTail(
        at url: URL,
        maximumBytes: Int,
        sessionKey: String
    ) -> ParsedTail? {
        var records: [String: Record] = [:]
        var groups: [String: Group] = [:]
        guard let read = ThroughputTailReader.forEachLine(
            at: url,
            maximumBytes: maximumBytes,
            { line in
                parseLine(line, sessionKey: sessionKey, records: &records, groups: &groups)
            }
        ) else { return nil }

        var samples: [ThroughputSample] = []
        samples.reserveCapacity(groups.count)
        for (key, group) in groups {
            guard let startedAt = triggerTimestamp(
                startingAt: group.firstParentUuid,
                records: records
            ) else { continue }
            samples.append(ThroughputSample(
                identity: "claude:\(key)",
                model: group.model,
                outputTokens: group.outputTokens,
                startedAt: startedAt,
                endedAt: group.lastTimestamp,
                timingSource: .derived,
                isSidechain: !group.hasMainChain,
                speed: group.speed
            ))
        }
        return ParsedTail(
            samples: samples,
            bytesRead: read.bytesRead,
            lineCount: read.completeLineCount
        )
    }

    private static func parseLine(
        _ line: Data.SubSequence,
        sessionKey: String,
        records: inout [String: Record],
        groups: inout [String: Group]
    ) {
        guard line.range(of: timestampMarker) != nil else { return }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
            return
        }
        guard let rawTimestamp = (object["timestamp"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let timestamp = OpenUsageISO8601.date(from: rawTimestamp)
        else { return }

        let type = object["type"] as? String
        let uuid = object["uuid"] as? String
        let parentUuid = object["parentUuid"] as? String
        if let uuid {
            records[uuid] = Record(type: type, parentUuid: parentUuid, timestamp: timestamp)
        }

        guard type == "assistant",
              let message = object["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let outputTokens = tokenCount(usage["output_tokens"]),
              outputTokens > 0
        else { return }

        let requestID = object["requestId"] as? String
        let messageID = message["id"] as? String
        let key = requestID
            ?? messageID
            ?? uuid
            ?? "\(sessionKey)#\(timestamp.timeIntervalSince1970)"
        let rawModel = (message["model"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let model = rawModel == "<synthetic>" ? nil : rawModel
        let speed = (usage["speed"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSidechain = object["isSidechain"] as? Bool ?? false

        if var group = groups[key] {
            if timestamp < group.firstTimestamp {
                group.firstTimestamp = timestamp
                group.firstParentUuid = parentUuid
            }
            group.lastTimestamp = max(group.lastTimestamp, timestamp)
            // Claude Code repeats the request's final usage on each block. Taking the maximum is
            // robust to a version that writes a partial count on the first block.
            group.outputTokens = max(group.outputTokens, outputTokens)
            if group.model == nil { group.model = model }
            if group.speed == nil { group.speed = speed }
            group.hasMainChain = group.hasMainChain || !isSidechain
            groups[key] = group
        } else {
            groups[key] = Group(
                firstTimestamp: timestamp,
                firstParentUuid: parentUuid,
                lastTimestamp: timestamp,
                outputTokens: outputTokens,
                model: model,
                speed: speed,
                hasMainChain: !isSidechain
            )
        }
    }

    /// Walk from the first block's parent to the user record that triggered the request, skipping
    /// the attachment/system/progress records Claude writes while the answer streams. A parent that
    /// is missing (cut by the tail read), cyclic, or of any other type means the start is unknown and
    /// the turn is skipped rather than timed from a misleading boundary.
    private static func triggerTimestamp(
        startingAt parentUuid: String?,
        records: [String: Record]
    ) -> Date? {
        var key = parentUuid
        var visited: Set<String> = []
        var hops = 0
        while let current = key, hops < 128 {
            guard visited.insert(current).inserted else { return nil }
            guard let record = records[current] else { return nil }
            switch record.type {
            case "user":
                return record.timestamp
            case "attachment", "system", "progress":
                key = record.parentUuid
                hops += 1
            default:
                return nil
            }
        }
        return nil
    }

    private static func tokenCount(_ value: Any?) -> Int? {
        guard let value, !(value is NSNull) else { return nil }
        guard let number = ProviderParse.number(value), number.isFinite else { return nil }
        guard number >= 0, number <= 1e15, number.rounded(.towardZero) == number else { return nil }
        return Int(number)
    }
}
