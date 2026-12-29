import Foundation

/// Usage of the subtasks a Capy chat starts. Each subtask is a chat of its own, and Capy saves that chat
/// on this Mac only once it is opened. The starting chat still records the totals its subtasks reported,
/// so those stand in for the replies that aren't here.
struct CapySubtasks: Codable, Equatable, Sendable {
    /// A subtask's running total at one moment. It includes any subtasks of its own.
    struct Report: Codable, Equatable, Sendable {
        let date: Date
        let tokens: Int
        /// Missing when Capy recorded only the total.
        var usage: TokenBreakdown?
    }

    struct Subtask: Codable, Equatable, Sendable {
        let chat: String
        let index: Int
        var model: String?
        /// The subtask's own chat, known once it finishes.
        var child: String?
        var finishedAt: Date?
        var reports: [Report] = []

        var total: Int { reports.map(\.tokens).max() ?? 0 }
        var latestUsage: TokenBreakdown? {
            reports.filter { $0.usage != nil }.max { $0.tokens < $1.tokens }?.usage
        }
        var latestDate: Date? { [reports.map(\.date).max(), finishedAt].compactMap(\.self).max() }
        /// Whether the largest total was read after the subtask finished.
        var isFinal: Bool {
            guard let finishedAt, let last = reports.map(\.date).max() else { return false }
            return last >= finishedAt
        }
    }

    /// A chat's first message. A subtask's comes from the chat that started it.
    private struct Origin: Codable, Equatable, Sendable {
        let date: Date
        let sender: String?
    }

    private(set) var subtasks: [String: Subtask] = [:]
    private(set) var summaries: [String: [CapyThreadSummary]] = [:]
    private var origins: [String: Origin] = [:]

    // MARK: - Reading

    /// Text that marks a stored value worth decoding.
    static let markers = ["subagent_", "childJamId", CapyThreadSummary.prefix].map { Array($0.utf8) }

    mutating func read(_ event: V8Value) {
        if let summary = CapyThreadSummary(event) {
            summaries[summary.chat, default: []].append(summary)
            return
        }
        guard let chat = event["jamId"]?.string, let payload = event["payload"],
              let date = event["createdAt"]?.string.flatMap(OpenUsageISO8601.date(from:)) else { return }
        switch event["kind"]?.string {
        case "message":
            guard origins[chat].map({ date < $0.date }) ?? true else { return }
            let sender = payload["actor"]?["type"]?.string == "agent" ? payload["actor"]?["jamId"]?.string : nil
            origins[chat] = Origin(date: date, sender: sender)
        case "task_completion":
            guard let child = payload["childJamId"]?.string,
                  let index = payload["localIndex"]?.number.flatMap({ Int(exactly: $0) }) else { return }
            update(chat, index) {
                $0.child = child
                $0.finishedAt = max($0.finishedAt ?? date, date)
            }
        case "tool_result":
            let calls = payload["data"]?["calls"]?.elements.filter {
                ["subagent_list", "subagent_get"].contains($0["tool"]?.string)
            } ?? []
            guard !calls.isEmpty else { return }
            for call in calls {
                for row in Self.rows(inPreview: call["preview"]?["text"]?.string ?? "") { add(row, chat: chat, date: date) }
            }
            // Capy shortens long lists. The rows its agent kept can hold the ones that were cut.
            if let value = payload["data"]?["value"] {
                for row in Self.rows(in: value, depth: 0) { add(row, chat: chat, date: date) }
            }
        default: return
        }
    }

    private struct Row {
        var index: Int
        var tokens: Int?
        var model: String?
        var parts: [String: Int] = [:]

        var usage: TokenBreakdown? {
            guard let input = parts["uncached_input"], let read = parts["cache_read"],
                  let write = parts["cache_write"], let output = parts["output"] else { return nil }
            let usage = TokenBreakdown(input: input, cacheWrite5m: write, cacheRead: read, output: output)
            return usage.totalTokens == tokens ? usage : nil
        }
    }

    /// Capy's tool output is indented JSON, cut off after a few thousand characters, so it is read line by
    /// line. Line breaks inside chat text are escaped and can't look like a field.
    private static func rows(inPreview text: String) -> [Row] {
        var rows: [Row] = []
        for line in text.utf8.split(separator: UInt8(ascii: "\n")) {
            guard let (name, value) = field(in: line) else { continue }
            if name == "path", case .text(let path) = value, let index = Int(path) {
                rows.append(Row(index: index))
            } else if !rows.isEmpty {
                let last = rows.count - 1
                // Later repeats are the per-model and own-work copies of the same numbers.
                if name == "model", rows[last].model == nil { rows[last].model = value.text }
                guard case .number(let number) = value else { continue }
                if name == "tokens" { rows[last].tokens = rows[last].tokens ?? number }
                else if rows[last].parts[name] == nil { rows[last].parts[name] = number }
            }
        }
        return rows
    }

    private enum FieldValue {
        case text(String), number(Int)

        var text: String? { if case .text(let text) = self { text } else { nil } }
    }

    /// Reads `"name": "text",` or `"name": 123,`. Chats hold many of these lines, so this
    /// compares bytes instead of running a regular expression on each.
    private static func field(in line: Substring.UTF8View) -> (name: String, value: FieldValue)? {
        let quote = UInt8(ascii: "\"")
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
        var rest = line.drop(while: isSpace)
        while let last = rest.last, isSpace(last) { rest.removeLast() }
        if rest.last == UInt8(ascii: ",") { rest.removeLast() }
        guard rest.first == quote else { return nil }
        rest.removeFirst()
        let name = rest.prefix { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) || $0 == UInt8(ascii: "_") }
        rest = rest.dropFirst(name.count)
        guard !name.isEmpty, rest.starts(with: "\": ".utf8) else { return nil }
        rest = rest.dropFirst(3)
        if rest.first == quote {
            let text = rest.dropFirst().dropLast()
            guard rest.count >= 2, rest.last == quote, !text.contains(where: { $0 == quote || $0 == UInt8(ascii: "\\") })
            else { return nil }
            return (String(Substring(name)), .text(String(Substring(text))))
        }
        guard (1...15).contains(rest.count), rest.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
              let number = Int(Substring(rest)) else { return nil }
        return (String(Substring(name)), .number(number))
    }

    private static func rows(in value: V8Value, depth: Int) -> [Row] {
        guard depth < 4 else { return [] }
        if let index = value["path"]?.string.flatMap({ Int($0) }), value["status"]?.string != nil {
            let cost = value["cost"]
            func count(_ field: V8Value?) -> Int? {
                field?.number.flatMap { Int(exactly: $0) }.flatMap { (0...1_000_000_000_000_000).contains($0) ? $0 : nil }
            }
            guard let tokens = count(cost?["tokens"] ?? value["tokens"]) else { return [] }
            var row = Row(index: index, tokens: tokens, model: value["model"]?.string)
            for name in ["uncached_input", "cache_read", "cache_write", "output"] {
                row.parts[name] = count(cost?["token_kinds"]?[name])
            }
            return [row]
        }
        return value.elements.flatMap { rows(in: $0, depth: depth + 1) }
    }

    private mutating func add(_ row: Row, chat: String, date: Date) {
        guard row.index > 0, let tokens = row.tokens, tokens > 0 else { return }
        update(chat, row.index) {
            $0.model = row.model ?? $0.model
            $0.reports.append(Report(date: date, tokens: tokens, usage: row.usage))
        }
    }

    private mutating func update(_ chat: String, _ index: Int, _ change: (inout Subtask) -> Void) {
        change(&subtasks["\(chat)/\(index)", default: Subtask(chat: chat, index: index)])
    }

    mutating func merge(_ other: Self, since cutoff: Date, calendar: Calendar) {
        for subtask in other.subtasks.values {
            update(subtask.chat, subtask.index) {
                $0.model = subtask.model ?? $0.model
                $0.child = subtask.child ?? $0.child
                $0.finishedAt = [$0.finishedAt, subtask.finishedAt].compactMap(\.self).max()
                $0.reports += subtask.reports
            }
        }
        summaries.merge(other.summaries, uniquingKeysWith: +)
        summaries = summaries.compactMapValues { records in
            let days = Dictionary(grouping: records.filter { $0.date >= cutoff }) { calendar.startOfDay(for: $0.date) }
            guard !days.isEmpty else { return nil }
            return days.values.compactMap { day in
                day.max {
                    ($0.usage.totalTokens, $0.models?.count ?? 0, $0.date)
                        < ($1.usage.totalTokens, $1.models?.count ?? 0, $1.date)
                }
            }.sorted { $0.date < $1.date }
        }
        origins.merge(other.origins) { $0.date <= $1.date ? $0 : $1 }
        subtasks = subtasks.filter { ($0.value.latestDate ?? .distantPast) >= cutoff }.mapValues { subtask in
            var subtask = subtask
            // A day needs only its largest total, and the largest one that says what the tokens were.
            subtask.reports = Dictionary(grouping: subtask.reports) { calendar.startOfDay(for: $0.date) }.values
                .flatMap { day -> [Report] in
                    let order: (Report, Report) -> Bool = {
                        ($0.tokens, $0.date, $0.usage == nil ? 0 : 1) < ($1.tokens, $1.date, $1.usage == nil ? 0 : 1)
                    }
                    let largest = day.max(by: order), detailed = day.filter { $0.usage != nil }.max(by: order)
                    return [detailed == largest ? nil : detailed, largest].compactMap(\.self)
                }
                .sorted { ($0.date, $0.tokens) < ($1.date, $1.tokens) }
            return subtask
        }
        origins = origins.filter { $0.value.date >= cutoff }
    }

    // MARK: - Usage

    /// Tokens the saved replies don't already cover.
    struct Usage: Equatable, Sendable {
        let date: Date
        let model: String?
        let tokens: Int
        let usage: TokenBreakdown?
    }

    /// `replies` holds the tokens counted from each chat saved on this Mac.
    func missingUsage(replies: [String: Int], replyModels: [String: [String: Int]] = [:]) -> (usage: [Usage], unfinished: [Date]) {
        let byChat = Dictionary(grouping: subtasks.values.sorted { ($0.chat, $0.index) < ($1.chat, $1.index) }, by: \.chat)
        let finished = Set(subtasks.values.compactMap(\.child))
        // Opened subtasks that are still running name the chat that started them, but not their number.
        var running: [String: [String]] = [:]
        for (chat, origin) in origins {
            guard let sender = origin.sender, replies[chat] != nil, !finished.contains(chat),
                  !(byChat[sender] ?? []).isEmpty, byChat[chat]?.contains(where: { $0.child == sender }) != true else { continue }
            running[sender, default: []].append(chat)
        }
        func coveredTokens(_ chat: String, above: Set<String>) -> Int {
            let ancestors = above.union([chat])
            var covered = replies[chat] ?? 0
            var pending = 0
            for task in byChat[chat] ?? [] {
                if let child = task.child {
                    covered += max(task.total, total(of: child, above: ancestors))
                } else {
                    pending += task.total
                }
            }
            let opened = (running[chat] ?? []).reduce(0) { $0 + total(of: $1, above: ancestors) }
            return covered + max(pending, opened)
        }
        func total(of chat: String, above: Set<String>) -> Int {
            guard !above.contains(chat) else { return 0 }
            return max(coveredTokens(chat, above: above), summaries[chat]?.map { $0.usage.totalTokens }.max() ?? 0)
        }

        var usage: [Usage] = [], unfinished: [Date] = []
        for (chat, siblings) in byChat {
            var openedElsewhere = (running[chat] ?? []).reduce(0) { $0 + total(of: $1, above: [chat]) }
            let shared = siblings.compactMap(\.latestUsage).reduce(nil as TokenBreakdown?) { sum, next in
                sum.map { Self.adding($0, next) } ?? next
            }
            let sharedModel = siblings.compactMap(\.model).first
            for subtask in siblings {
                let opened = subtask.child.map { total(of: $0, above: [chat]) } ?? 0
                var missing = max(0, subtask.total - opened)
                if subtask.child == nil {
                    let covered = min(missing, openedElsewhere)
                    missing -= covered
                    openedElsewhere -= covered
                }
                if !subtask.isFinal, opened == 0 || missing > 0, let date = subtask.latestDate { unfinished.append(date) }
                // Give each day what the total grew by, newest first so saved replies cover the earliest.
                var grown: [(date: Date, tokens: Int)] = [], highest = 0
                for report in subtask.reports where report.tokens > highest {
                    grown.append((report.date, report.tokens - highest))
                    highest = report.tokens
                }
                for (date, tokens) in grown.reversed() where missing > 0 {
                    let amount = min(tokens, missing)
                    missing -= amount
                    let mix = subtask.latestUsage ?? shared
                    usage.append(Usage(date: date, model: subtask.model ?? sharedModel, tokens: amount,
                                       usage: mix.flatMap { Self.scaled($0, to: amount) }))
                }
            }
        }
        // A summary covers the entire thread. Only fill the gap above replies and
        // subtask totals, including the replies of a child that was opened separately.
        for (chat, records) in summaries {
            var covered = coveredTokens(chat, above: [])
            var counted = replyModels[chat] ?? [:]
            for task in byChat[chat] ?? [] {
                if let model = task.model { counted[model, default: 0] += task.total }
            }
            for record in records where record.usage.totalTokens > covered {
                var delta = record.usage.totalTokens - covered
                // Keep small secondary models (such as title generation) distinct.
                // Stop at the thread gap even if older reports lacked a model ID.
                for (model, parts) in (record.models ?? [:]).sorted(by: { $0.key < $1.key })
                    where model != record.model && delta > 0 {
                    let amount = min(delta, parts.totalTokens - counted[model, default: 0])
                    guard amount > 0 else { continue }
                    usage.append(Usage(date: record.date, model: model, tokens: amount,
                                       usage: Self.scaled(parts, to: amount)))
                    counted[model, default: 0] += amount
                    delta -= amount
                }
                if delta > 0 {
                    usage.append(Usage(date: record.date, model: record.model, tokens: delta,
                                       usage: Self.scaled(record.usage, to: delta)))
                    if let model = record.model { counted[model, default: 0] += delta }
                }
                covered = record.usage.totalTokens
            }
        }
        return (usage, unfinished)
    }

    private static func adding(_ a: TokenBreakdown, _ b: TokenBreakdown) -> TokenBreakdown {
        TokenBreakdown(input: a.input + b.input, cacheWrite5m: a.cacheWrite5m + b.cacheWrite5m,
                       cacheRead: a.cacheRead + b.cacheRead, output: a.output + b.output)
    }

    /// The same mix of cached, new, and written tokens, for part of the total.
    private static func scaled(_ usage: TokenBreakdown, to tokens: Int) -> TokenBreakdown? {
        guard usage.totalTokens > 0 else { return nil }
        let share = Double(tokens) / Double(usage.totalTokens)
        let read = Int(Double(usage.cacheRead) * share), write = Int(Double(usage.cacheWrite5m) * share)
        let output = Int(Double(usage.output) * share)
        return TokenBreakdown(input: tokens - read - write - output, cacheWrite5m: write, cacheRead: read, output: output)
    }
}
