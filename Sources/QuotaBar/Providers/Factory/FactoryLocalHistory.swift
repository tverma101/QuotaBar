import Foundation

/// Token usage from the sessions Factory Droid's CLI saves on this Mac (`~/.factory/sessions/**/*.jsonl`).
/// Each `agent_turn_figures` line records one turn's tokens per model. It carries no timestamp, so the
/// turn is dated by the last message written before it. QuotaBar keeps the counts it has already read,
/// without any chat content, so totals survive Droid clearing old sessions.
struct FactoryLocalHistory: Sendable {
    struct Receipt: Codable, Hashable, Sendable {
        let id: String
        let date: Date
        let model: String
        /// Uncached input.
        let input: Int
        let cacheRead: Int
        let cacheWrite: Int
        /// Includes thinking.
        let output: Int

        var usage: TokenBreakdown {
            TokenBreakdown(input: input, cacheWrite5m: cacheWrite, cacheRead: cacheRead, output: output)
        }
    }

    struct Scan: Sendable {
        var usage: LogUsageScan
        var isIncomplete: Bool
    }

    private struct Ledger: Codable {
        /// Version 1 also counted each sub-agent's tokens through its parent, as `turn|child|model`.
        static let currentVersion = 2
        var version = currentVersion
        /// Sizes and dates of the files already read, so only changed files are read again.
        var source: String?
        var receipts: [Receipt] = []
    }

    static let retainedDays = 366
    private static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

    var sessions: URL
    var ledger = support.appendingPathComponent("QuotaBar/factory-usage.json")
    var files: any TextFileAccessing = LocalTextFileAccessor()
    var calendar = Calendar.current

    /// Droid's sessions under `FACTORY_HOME`, or `~/.factory`.
    static func configured(environment: any EnvironmentReading = QuotaBarEnvironmentReader()) -> Self {
        let configured = environment.value(for: "FACTORY_HOME")?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "~/.factory"
        let root = URL(fileURLWithPath: NSString(string: configured).expandingTildeInPath, isDirectory: true)
        return Self(sessions: root.appendingPathComponent("sessions", isDirectory: true))
    }

    /// Whether Droid has saved a session, or QuotaBar kept counts from an earlier one.
    func hasLocalHistory() -> Bool {
        if files.exists(ledger.path) { return true }
        guard let found = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: nil) else { return false }
        return found.contains { ($0 as? URL)?.pathExtension == "jsonl" }
    }

    func scan(now: Date, pricing: ModelPricing) -> Scan {
        let (saved, isIncomplete) = update(now: now)
        let usage = JSONLAccountingWorkPacer.shared.perform { fold(saved, now: now, pricing: pricing) }
        return Scan(usage: usage, isIncomplete: isIncomplete)
    }

    // MARK: - Reading

    func receipts(now: Date) -> ([Receipt], isIncomplete: Bool) {
        let (saved, isIncomplete) = update(now: now)
        return (saved.receipts, isIncomplete)
    }

    private func update(now: Date) -> (Ledger, isIncomplete: Bool) {
        var saved = loadLedger()
        do {
            let sources = try sourceFiles()
            if sources.map(\.stamp).joined(separator: "\n") == saved.source { return (saved, false) }
            let alreadyRead = Set((saved.source ?? "").components(separatedBy: "\n"))
            var found: [String: Receipt] = [:]
            var unreadable: [String: String] = [:]
            for file in sources where !alreadyRead.contains(file.stamp) {
                guard let receipts = JSONLAccountingWorkPacer.shared.perform({ Self.receipts(in: file.url) }) else {
                    unreadable[file.stamp] = file.name
                    continue
                }
                for receipt in receipts { found[receipt.id] = receipt }
            }
            if !unreadable.isEmpty {
                AppLog.warn(LogTag.plugin("factory"),
                            "could not read \(unreadable.count) of \(sources.count) Factory session files "
                                + "(\(unreadable.values.sorted().prefix(3).joined(separator: ", ")))")
            }
            let cutoff = calendar.date(byAdding: .day, value: -Self.retainedDays, to: now) ?? .distantPast
            let merged = Dictionary(saved.receipts.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                .merging(found) { $1 }.values.filter { $0.date >= cutoff }
            saved = Ledger(
                source: sources.map(\.stamp).filter { unreadable[$0] == nil }.joined(separator: "\n"),
                receipts: merged.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
            )
            save(saved)
            return (saved, !unreadable.isEmpty)
        } catch {
            AppLog.warn(LogTag.plugin("factory"), "could not read Factory sessions: \(error.localizedDescription)")
            return (saved, true)
        }
    }

    private struct SourceFile {
        let url: URL
        let name: String
        let stamp: String
    }

    private func sourceFiles() throws -> [SourceFile] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard files.exists(sessions.path) else { return [] }
        guard let found = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: Array(keys)) else {
            throw CocoaError(.fileReadUnknown)
        }
        return found.compactMap { $0 as? URL }.compactMap { url in
            guard url.pathExtension == "jsonl",
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            // The folder names a project, so only the file's own name may reach the log.
            let relative = String(url.path.dropFirst(sessions.path.count))
            return SourceFile(url: url, name: url.lastPathComponent, stamp: "\(relative) \(values.fileSize ?? 0) \(modified)")
        }.sorted { $0.stamp < $1.stamp }
    }

    private struct Turn: Decodable {
        struct Tokens: Decodable {
            let inputTokens: Int?
            let outputTokens: Int?
            let cacheCreationTokens: Int?
            let cacheReadTokens: Int?
            let byModel: [String: Tokens]?
        }

        struct Figures: Decodable {
            let tokenUsage: Tokens?
        }

        let type: String
        let turnId: String
        let figures: Figures
    }

    private static let turnMarker = Data(#""agent_turn_figures""#.utf8)
    private static let timestampMarker = Data(#""timestamp":""#.utf8)

    /// One receipt per turn and model, or nil when the file could not be read in full. A parent's
    /// `childTokenUsage` is left out: every sub-agent saves its own session file with the same tokens.
    private static func receipts(in file: URL) -> [Receipt]? {
        var receipts: [Receipt] = []
        var lastMessage: Date?
        let decoder = JSONDecoder()
        let complete = JSONLFileReader.forEachLine(at: file) { line in
            if line.range(of: turnMarker) != nil,
               let turn = try? decoder.decode(Turn.self, from: Data(line)), turn.type == "agent_turn_figures" {
                guard let date = lastMessage else { return }
                receipts += Self.receipts(for: turn, date: date)
            } else if let marker = line.range(of: timestampMarker),
                      let end = line[marker.upperBound...].firstIndex(of: UInt8(ascii: "\"")),
                      let date = OpenUsageISO8601.date(from: String(decoding: line[marker.upperBound..<end], as: UTF8.self)) {
                lastMessage = date
            }
        }
        return complete ? receipts : nil
    }

    private static func receipts(for turn: Turn, date: Date) -> [Receipt] {
        func count(_ value: Int?) -> Int { min(max(value ?? 0, 0), 1_000_000_000_000) }
        guard let total = turn.figures.tokenUsage else { return [] }
        // Without a split by model the tokens still count, but have no price.
        let models = total.byModel.flatMap { $0.isEmpty ? nil : $0 } ?? ["Factory": total]
        return models.compactMap { model, tokens in
            let receipt = Receipt(
                id: "\(turn.turnId)|\(model)", date: date, model: model,
                input: count(tokens.inputTokens), cacheRead: count(tokens.cacheReadTokens),
                cacheWrite: count(tokens.cacheCreationTokens), output: count(tokens.outputTokens)
            )
            return receipt.usage.totalTokens > 0 ? receipt : nil
        }
    }

    // MARK: - Saved counts

    private func loadLedger() -> Ledger {
        do {
            guard let text = try files.readTextIfPresent(ledger.path) else { return Ledger() }
            var ledger = try JSONDecoder().decode(Ledger.self, from: Data(text.utf8))
            if ledger.version != Ledger.currentVersion {
                ledger.version = Ledger.currentVersion
                ledger.source = nil
                ledger.receipts.removeAll { $0.id.contains("|child|") }
            }
            return ledger
        } catch {
            AppLog.error(LogTag.plugin("factory"),
                         "saved Factory usage counts could not be read; rebuilding them: \(error.localizedDescription)")
            return Ledger()
        }
    }

    private func save(_ ledger: Ledger) {
        do {
            try files.writeText(self.ledger.path, String(decoding: JSONEncoder().encode(ledger), as: UTF8.self))
        } catch {
            AppLog.error(LogTag.plugin("factory"), "could not save Factory usage counts: \(error.localizedDescription)")
        }
    }

    // MARK: - Daily totals

    private func fold(_ saved: Ledger, now: Date, pricing: ModelPricing) -> LogUsageScan {
        let latest = JSONLScanning.maximumTimestamp(now: now)
        var days = DailyUsageAccumulator()
        var known: [String: ModelRates?] = [:]
        for receipt in saved.receipts where receipt.date <= latest {
            let price: ModelRates?
            if let found = known[receipt.model] { price = found } else {
                price = pricing.resolve(model: receipt.model)
                known[receipt.model] = .some(price)
            }
            let day = DailyUsageAccumulator.dayKey(from: receipt.date, calendar: calendar)
            let usage = receipt.usage
            let cost = price?.costDollars(for: usage, at: receipt.date)
            days.add(day: day, tokens: usage.totalTokens, cost: cost, model: receipt.model,
                     costIsComplete: cost != nil, at: receipt.date, calendar: calendar)
            days.recordApiEstimate(day: day, cost: cost, tokens: usage.totalTokens)
            if cost != nil { days.markEstimatedCost(day: day) } else { days.addUnknownModel(day: day, model: receipt.model) }
        }
        return days.build()
    }
}
