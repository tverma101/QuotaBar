import CoreFoundation
import Foundation

/// Measures output throughput from Codex's local session rollouts.
///
/// Codex is event-sourced, so the timing is native rather than inferred:
/// - `event_msg:item_completed` carries `started_at_ms` / `completed_at_ms` for each item. Reasoning
///   and agent-message items are the model actually producing tokens; tool items are the shell/MCP
///   work between model calls.
/// - `token_usage_record` carries one response's output tokens; `event_msg:token_count` carries the
///   same measurement on rollouts written before that record existed.
/// - `event_msg:task_complete` carries the whole turn plus a native time-to-first-token.
///
/// A sample's duration is the sum of model-item spans, never the whole turn: a turn that reads twelve
/// files one by one spends almost all of its wall clock in tools, and dividing tokens by that time
/// would report a throughput collapse that did not happen. A turn with a response but no matching
/// span is skipped; attaching its tokens to another response's time would be worse than no reading.
///
/// The task-level fallback (no item spans on an older CLI) is used only for a single-response turn
/// with no tool items at all — the one shape where whole-turn duration is model-active time.
actor CodexThroughputScanner {
    static let shared = CodexThroughputScanner()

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

    private struct ParsedTail: Sendable {
        var samples: [ThroughputSample]
        var bytesRead: Int
        var lineCount: Int
    }

    private struct Turn: Sendable {
        var model: String?
        var startedAt: Date?
        var completedAt: Date?
        var timeToFirstToken: TimeInterval?
        var modelSpanSeconds: TimeInterval = 0
        var modelSpanCount = 0
        var earliestSpanStart: Date?
        var latestSpanEnd: Date?
        var hasToolItem = false
        var recordedTokens = 0
        var recordedResponses = 0
        var countedTokens = 0
        var countedResponses = 0
        var isSidechain = false
    }

    private let window: TimeInterval
    private let maximumFiles: Int
    private let maximumTailBytes: Int
    private var cache: [String: CachedFile] = [:]
    private var lastStatistics = Statistics()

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

    private static func parseTail(
        at url: URL,
        maximumBytes: Int,
        sessionKey: String
    ) -> ParsedTail? {
        var state = FileState(sessionKey: sessionKey)
        guard let read = ThroughputTailReader.forEachLine(
            at: url,
            maximumBytes: maximumBytes,
            { line in state.consume(line) }
        ) else { return nil }
        return ParsedTail(
            samples: state.samples(),
            bytesRead: read.bytesRead,
            lineCount: read.completeLineCount
        )
    }

    private struct FileState {
        let sessionKey: String
        var currentTurnID: String?
        var currentModel: String?
        var currentTurnSerial = 0
        var isSidechain = false
        var lastTokenCountSignature: String?
        /// A resumed or forked rollout can replay a response's usage record. `response_id` is the
        /// provider's own identity for that response; counting the same one twice doubles its tokens.
        var seenResponseIDs: Set<String> = []
        var turns: [String: Turn] = [:]

        init(sessionKey: String) {
            self.sessionKey = sessionKey
        }

        mutating func consume(_ line: Data.SubSequence) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
                return
            }
            let type = object["type"] as? String
            let payload = object["payload"] as? [String: Any]

            switch type {
            case "session_meta":
                guard let payload else { return }
                isSidechain = Self.isChildSession(payload)
            case "turn_context":
                guard let payload, let model = payload["model"] as? String else { return }
                currentModel = model
                if let currentTurnID, var turn = turns[currentTurnID], turn.model == nil {
                    turn.model = model
                    turns[currentTurnID] = turn
                }
            case "token_usage_record":
                guard let payload,
                      let usage = payload["usage"] as? [String: Any],
                      let output = Self.integer(usage["output_tokens"]),
                      output > 0
                else { return }
                if let responseID = payload["response_id"] as? String {
                    guard seenResponseIDs.insert(responseID).inserted else { return }
                }
                let turnID = payload["turn_id"] as? String ?? currentTurnID ?? "\(sessionKey)#all"
                var turn = state(for: turnID)
                turn.recordedTokens += output
                turn.recordedResponses += 1
                turns[turnID] = turn
            case "event_msg":
                guard let payload, let eventType = payload["type"] as? String else { return }
                consumeEvent(eventType: eventType, payload: payload)
            default:
                return
            }
        }

        private mutating func consumeEvent(eventType: String, payload: [String: Any]) {
            switch eventType {
            case "task_started":
                let turnID: String
                if let explicit = payload["turn_id"] as? String {
                    turnID = explicit
                } else {
                    currentTurnSerial += 1
                    turnID = "\(sessionKey)#\(currentTurnSerial)"
                }
                currentTurnID = turnID
                var turn = state(for: turnID)
                if let startedAt = Self.date(payload["started_at"]) {
                    turn.startedAt = turn.startedAt ?? startedAt
                }
                if let model = payload["model"] as? String {
                    currentModel = model
                    turn.model = turn.model ?? model
                }
                turns[turnID] = turn
            case "task_complete", "turn_aborted":
                let turnID = payload["turn_id"] as? String
                    ?? currentTurnID
                    ?? "\(sessionKey)#all"
                var turn = state(for: turnID)
                if let completedAt = Self.date(payload["completed_at"]) {
                    turn.completedAt = completedAt
                }
                if let startedAt = Self.date(payload["started_at"]) {
                    turn.startedAt = turn.startedAt ?? startedAt
                }
                if turn.completedAt == nil,
                   let duration = Self.milliseconds(payload["duration_ms"]),
                   let startedAt = turn.startedAt {
                    turn.completedAt = startedAt.addingTimeInterval(duration)
                }
                if let ttft = Self.milliseconds(payload["time_to_first_token_ms"]) {
                    turn.timeToFirstToken = ttft
                }
                turns[turnID] = turn
            case "item_completed":
                guard let itemType = Self.itemType(in: payload)?.lowercased() else { return }
                let turnID = payload["turn_id"] as? String
                    ?? currentTurnID
                    ?? "\(sessionKey)#all"
                var turn = state(for: turnID)
                if Self.isModelItem(itemType) {
                    if let start = Self.date(payload["started_at_ms"]),
                       let end = Self.date(payload["completed_at_ms"]),
                       end > start {
                        turn.modelSpanSeconds += end.timeIntervalSince(start)
                        turn.modelSpanCount += 1
                        turn.earliestSpanStart = min(turn.earliestSpanStart ?? start, start)
                        turn.latestSpanEnd = max(turn.latestSpanEnd ?? end, end)
                    }
                } else if Self.isToolItem(itemType) {
                    turn.hasToolItem = true
                }
                turns[turnID] = turn
            case "mcp_tool_call_end", "web_search_end", "image_generation_end", "patch_apply_end",
                 "exec_command_end", "apply_patch_end", "dynamic_tool_call_end", "context_compacted":
                // Legacy rollouts predate `item_completed` and record tools as their own events. A
                // turn that used one cannot fall back to whole-turn time.
                let turnID = payload["turn_id"] as? String
                    ?? currentTurnID
                    ?? "\(sessionKey)#all"
                var turn = state(for: turnID)
                turn.hasToolItem = true
                turns[turnID] = turn
            case "token_count":
                // Older rollouts have no `token_usage_record`. Each token_count is one response's
                // delta; an identical repeated snapshot is not a second response.
                guard let info = payload["info"] as? [String: Any],
                      let last = info["last_token_usage"] as? [String: Any]
                else { return }
                let signature = Self.tokenCountSignature(
                    last: last,
                    totals: info["total_token_usage"] as? [String: Any]
                )
                guard signature != lastTokenCountSignature else { return }
                lastTokenCountSignature = signature
                guard let output = Self.integer(last["output_tokens"]), output > 0 else { return }
                let turnID = currentTurnID ?? "\(sessionKey)#all"
                var turn = state(for: turnID)
                turn.countedTokens += output
                turn.countedResponses += 1
                turns[turnID] = turn
            default:
                return
            }
        }

        private mutating func state(for id: String) -> Turn {
            if let existing = turns[id] { return existing }
            return Turn(model: currentModel, isSidechain: isSidechain)
        }

        func samples() -> [ThroughputSample] {
            var samples: [ThroughputSample] = []
            samples.reserveCapacity(turns.count)
            for (id, turn) in turns {
                let usedRecorded = turn.recordedResponses > 0
                let outputTokens = usedRecorded ? turn.recordedTokens : turn.countedTokens
                let responses = usedRecorded ? turn.recordedResponses : turn.countedResponses
                guard responses > 0, outputTokens > 0 else { continue }
                let identity = "codex:\(id)"

                // Preferred: native model-item spans. Require a span per response so a response
                // without timing cannot borrow another response's window.
                if let start = turn.earliestSpanStart,
                   let end = turn.latestSpanEnd,
                   end > start,
                   turn.modelSpanSeconds > 0,
                   responses == 1 || turn.modelSpanCount >= responses {
                    samples.append(ThroughputSample(
                        identity: identity,
                        model: turn.model,
                        outputTokens: outputTokens,
                        startedAt: start,
                        endedAt: end,
                        measuredSeconds: turn.modelSpanSeconds,
                        timeToFirstToken: turn.timeToFirstToken,
                        timingSource: .native,
                        isSidechain: turn.isSidechain
                    ))
                    continue
                }

                // Fallback for rollouts without item spans: one response, no tools. Whole-turn time
                // is then model-active time; any tool item disqualifies it.
                guard responses == 1,
                      !turn.hasToolItem,
                      let start = turn.startedAt,
                      let end = turn.completedAt,
                      end > start
                else { continue }
                samples.append(ThroughputSample(
                    identity: identity,
                    model: turn.model,
                    outputTokens: outputTokens,
                    startedAt: start,
                    endedAt: end,
                    timeToFirstToken: turn.timeToFirstToken,
                    timingSource: .native,
                    isSidechain: turn.isSidechain
                ))
            }
            return samples
        }

        private static func isChildSession(_ payload: [String: Any]) -> Bool {
            if payload["forked_from_id"] is String { return true }
            if payload["parent_thread_id"] is String { return true }
            if let source = payload["source"] as? [String: Any],
               let subagent = source["subagent"] as? [String: Any],
               subagent["thread_spawn"] != nil {
                return true
            }
            return false
        }

        private static func itemType(in payload: [String: Any]) -> String? {
            if let item = payload["item"] as? [String: Any] {
                if let type = item["type"] as? String { return type }
                if let type = item["item_type"] as? String { return type }
                if let kind = item["kind"] as? String { return kind }
            }
            if let type = payload["item_type"] as? String { return type }
            if let kind = payload["kind"] as? String { return kind }
            return nil
        }

        private static func isModelItem(_ rawType: String) -> Bool {
            let normalized = rawType.replacingOccurrences(of: "_", with: "")
            return normalized == "reasoning"
                || normalized == "agentmessage"
                || normalized == "assistantmessage"
                || normalized == "assistant"
        }

        private static func isToolItem(_ rawType: String) -> Bool {
            let normalized = rawType.replacingOccurrences(of: "_", with: "")
            return normalized == "commandexecution"
                || normalized == "mcptoolcall"
                || normalized == "filechange"
                || normalized == "collabagenttoolcall"
                || normalized == "websearch"
                || normalized == "subagentactivity"
                || normalized == "contextcompaction"
                || normalized == "dynamictoolcall"
                || normalized == "functioncalloutput"
                || normalized == "extension"
                || normalized == "imagegeneration"
                || normalized == "toolcall"
        }

        private static func tokenCountSignature(
            last: [String: Any],
            totals: [String: Any]?
        ) -> String {
            let keys = ["input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens"]
            let lastPart = keys.map { integerString(last[$0]) }.joined(separator: ",")
            let totalPart = keys.map { integerString(totals?[$0]) }.joined(separator: ",")
            return "\(lastPart)|\(totalPart)"
        }

        private static func integerString(_ value: Any?) -> String {
            integer(value).map(String.init) ?? "-"
        }

        static func integer(_ value: Any?) -> Int? {
            guard let value, !(value is NSNull) else { return nil }
            guard let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID()
            else { return nil }
            let double = number.doubleValue
            guard double.isFinite,
                  double >= 0,
                  double <= 1e15,
                  double.rounded(.towardZero) == double
            else { return nil }
            return Int(double)
        }

        static func milliseconds(_ value: Any?) -> TimeInterval? {
            guard let number = ProviderParse.number(value), number.isFinite, number >= 0 else {
                return nil
            }
            return number / 1000
        }

        /// Accepts ISO-8601 text and epoch seconds or milliseconds. Codex's task records use epoch
        /// seconds while item records use explicit `_ms` fields; both spellings appear in the wild.
        static func date(_ value: Any?) -> Date? {
            guard let value, !(value is NSNull) else { return nil }
            if let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                if let date = OpenUsageISO8601.date(from: text) { return date }
                if let number = Double(text) { return epochDate(number) }
                return nil
            }
            guard let number = ProviderParse.number(value) else { return nil }
            return epochDate(number)
        }

        private static func epochDate(_ value: Double) -> Date? {
            guard value.isFinite, value > 0 else { return nil }
            let seconds = value > 1e11 ? value / 1000 : value
            guard seconds > 0, seconds < 1e11 else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }
    }
}
