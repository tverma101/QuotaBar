import Foundation

/// Token usage from the chats the Capy app has saved on this Mac, and the subtasks they started. Capy clears older chats from its own
/// cache, so QuotaBar keeps the counts it has already read, without any chat content.
struct CapyLocalHistory: Sendable {
    struct Receipt: Codable, Hashable, Sendable {
        let id: String
        /// Nil when Capy cleared the chat before QuotaBar kept this.
        var chat: String?
        let date: Date
        let model: String
        /// Uncached input.
        let input: Int
        let cacheRead: Int
        let cacheWrite: Int
        /// Includes reasoning.
        let output: Int
        /// From the request to the finished reply. Nil when Capy cleared the chat before QuotaBar read timing.
        var durationMs: Int?

        var usage: TokenBreakdown {
            TokenBreakdown(input: input, cacheWrite5m: cacheWrite, cacheRead: cacheRead, output: output)
        }
    }

    struct Scan: Sendable {
        var usage: LogUsageScan
        var isIncomplete: Bool
    }

    private struct Ledger: Codable {
        static let currentVersion = 4
        var version = currentVersion
        /// Sizes and dates of the files already read, so only changed files are read again.
        var source: String?
        var receipts: [Receipt] = []
        var subtasks: CapySubtasks?
    }

    static let retainedDays = 366
    private static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

    var storage = support.appendingPathComponent("Capy/IndexedDB", isDirectory: true)
    static let databaseFolder = "capy_app_0.indexeddb.leveldb"
    var ledger = support.appendingPathComponent("QuotaBar/capy-usage.json")
    var files: any TextFileAccessing = LocalTextFileAccessor()
    var calendar = Calendar.current

    /// Capy's files under another home folder.
    static func inside(home: URL) -> Self {
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return Self(storage: support.appendingPathComponent("Capy/IndexedDB", isDirectory: true),
                    ledger: support.appendingPathComponent("QuotaBar/capy-usage.json"))
    }

    /// Every Capy write touches its database log, including those for values kept in separate files.
    var watchSources: LocalHistoryWatcher.Sources {
        .init(roots: [storage.appendingPathComponent(Self.databaseFolder).resolvingSymlinksInPath()], configurationFiles: [],
              excludedRoot: nil, isHistoryFile: { $0.hasSuffix(".log") || $0.hasSuffix(".ldb") })
    }

    func hasLocalHistory() -> Bool {
        files.exists(storage.appendingPathComponent(Self.databaseFolder).path) || files.exists(ledger.path)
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
        var isIncomplete = false
        for attempt in 0..<3 {
            do {
                let sources = try sourceFiles()
                let source = sources.map(\.stamp).joined(separator: "\n")
                if source == saved.source { return (saved, false) }
                let alreadyRead = Set((saved.source ?? "").components(separatedBy: "\n"))
                var found: [String: Receipt] = [:]
                var subtasks = CapySubtasks()
                var unreadable: [String: String] = [:]
                for file in sources where !alreadyRead.contains(file.stamp) {
                    do {
                        // This runs inside the app, so it pauses after each file to stay within the shared CPU limit.
                        try JSONLAccountingWorkPacer.shared.perform {
                            for event in try Self.events(in: file.url) {
                                if let receipt = Self.receipt(event) { found[receipt.id] = receipt }
                                subtasks.read(event)
                            }
                        }
                    } catch ChromiumStorageReader.ReadError.fileVanished {
                        throw ChromiumStorageReader.ReadError.fileVanished
                    } catch {
                        let reason = (error as? ChromiumStorageReader.ReadError).map { "\($0)" } ?? error.localizedDescription
                        unreadable[file.stamp] = "\(file.name): \(reason)"
                    }
                }
                isIncomplete = !unreadable.isEmpty
                if isIncomplete {
                    let examples = unreadable.values.sorted().prefix(3).joined(separator: ", ")
                    AppLog.warn(LogTag.plugin("capy"),
                                "could not read \(unreadable.count) of \(sources.count) saved chat files (\(examples))")
                }
                let cutoff = calendar.date(byAdding: .day, value: -Self.retainedDays, to: now) ?? .distantPast
                let merged = Dictionary(saved.receipts.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                    .merging(found) { $1 }.values.filter { $0.date >= cutoff }
                var allSubtasks = saved.subtasks ?? CapySubtasks()
                allSubtasks.merge(subtasks, since: cutoff, calendar: calendar)
                // Leaving out a file that couldn't be read makes the next refresh try it again.
                saved = Ledger(source: sources.map(\.stamp).filter { unreadable[$0] == nil }.joined(separator: "\n"),
                               receipts: merged.sorted { ($0.date, $0.id) < ($1.date, $1.id) }, subtasks: allSubtasks)
                save(saved)
                return (saved, isIncomplete)
            } catch ChromiumStorageReader.ReadError.fileVanished where attempt < 2 {
                continue
            } catch {
                AppLog.warn(LogTag.plugin("capy"), "could not read saved chats: \(error)")
                isIncomplete = true
                break
            }
        }
        return (saved, isIncomplete)
    }

    private struct SourceFile {
        let url: URL
        /// The path inside Capy's storage folder.
        let name: String
        let stamp: String
    }

    /// Database files, plus the separate files Chromium uses for large values.
    private func sourceFiles() throws -> [SourceFile] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        return try [Self.databaseFolder, "capy_app_0.indexeddb.blob"].flatMap { name -> [SourceFile] in
            let folder = storage.appendingPathComponent(name, isDirectory: true)
            guard files.exists(folder.path) else { return [] }
            guard let found = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else {
                throw CocoaError(.fileReadUnknown)
            }
            let isDatabase = name.hasSuffix("leveldb")
            return found.compactMap { $0 as? URL }.compactMap { url in
                guard !isDatabase || ["log", "ldb"].contains(url.pathExtension),
                      let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
                let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
                let relative = String(url.path.dropFirst(storage.path.count))
                return SourceFile(url: url, name: relative, stamp: "\(relative) \(values.fileSize ?? 0) \(modified)")
            }
        }.sorted { $0.stamp < $1.stamp }
    }

    static func events(in file: URL) throws -> [V8Value] {
        guard ["log", "ldb"].contains(file.pathExtension) else {
            let bytes = try ChromiumStorageReader.read(file)
            return isAttachment(bytes) ? [] : try events(inStored: bytes[...])
        }
        return try ChromiumStorageReader.values(in: file).flatMap { value -> [V8Value] in
            // IndexedDB puts its own version number before each value.
            var cursor = ByteCursor(value)
            guard (try? cursor.varint()) != nil, cursor.peek == 0xFF else { return [] }
            return try events(inStored: cursor.rest)
        }
    }

    /// Capy keeps images beside its chats. A saved chat starts with 0xFF and a small version number; a JPEG also
    /// starts with 0xFF, but a larger number follows. An empty or zero-filled file may be an unfinished chat.
    private static func isAttachment(_ bytes: [UInt8]) -> Bool {
        guard let first = bytes.first else { return false }
        if first == 0xFF { return bytes.count > 1 && bytes[1] >= 0x80 }
        return bytes.contains { $0 != 0 }
    }

    private static let markers = [Array("inputTokens".utf8)] + CapySubtasks.markers

    private static func events(inStored value: ArraySlice<UInt8>) throws -> [V8Value] {
        guard let payload = try V8Value.payload(of: value),
              markers.contains(where: { holds($0, in: payload) }) else { return [] }
        let decoded = try V8Value.decode(payload)
        if decoded["key"]?.string?.hasPrefix(CapyThreadSummary.prefix) == true { return [decoded] }
        return decoded.elements
    }

    private static func holds(_ marker: [UInt8], in payload: [UInt8]) -> Bool {
        payload.withUnsafeBytes { payload in
            marker.withUnsafeBytes { memmem(payload.baseAddress, payload.count, $0.baseAddress, $0.count) != nil }
        }
    }

    /// One finished model reply. `inputTokens` includes cache reads and writes.
    private static func receipt(_ event: V8Value) -> Receipt? {
        guard event["kind"]?.string == "assistant", event["state"]?.string == "committed",
              let id = event["id"]?.string, let payload = event["payload"], let usage = payload["usage"],
              let model = payload["model"]?["modelId"]?.string, !model.isEmpty,
              let date = (payload["startedAt"]?.string ?? event["createdAt"]?.string).flatMap(OpenUsageISO8601.date(from:))
        else { return nil }
        // Imported Claude Code and Codex replies name no provider. Their own cards already count them.
        let route = payload["route"]
        if route?["source"]?.string == "oauth", route?["providerId"] == nil { return nil }
        func count(_ field: String) -> Int {
            min(max(usage[field]?.number.flatMap { Int(exactly: $0.rounded()) } ?? 0, 0), 1_000_000_000_000)
        }
        let input = count("inputTokens"), output = count("outputTokens")
        guard input > 0 || output > 0 else { return nil }
        let cacheRead = min(count("cacheReadTokens"), input)
        let cacheWrite = min(count("cacheWriteTokens"), input - cacheRead)
        return Receipt(id: id, chat: event["jamId"]?.string, date: date, model: model, input: input - cacheRead - cacheWrite,
                       cacheRead: cacheRead, cacheWrite: cacheWrite, output: output,
                       durationMs: duration(of: event))
    }

    /// Capy saves a reply when it finishes.
    private static func duration(of event: V8Value) -> Int? {
        guard let start = event["payload"]?["startedAt"]?.string.flatMap(OpenUsageISO8601.date(from:)),
              let end = event["createdAt"]?.string.flatMap(OpenUsageISO8601.date(from:)), end > start else { return nil }
        return Int((end.timeIntervalSince(start) * 1000).rounded())
    }

    // MARK: - Ledger

    private func loadLedger() -> Ledger {
        do {
            guard let text = try files.readTextIfPresent(ledger.path) else { return Ledger() }
            var ledger = try JSONDecoder().decode(Ledger.self, from: Data(text.utf8))
            if ledger.version != Ledger.currentVersion {
                // Version 1 had no reply times, version 2 no subtasks and version 3 no model split. Read the saved chats again to add them.
                ledger.version = Ledger.currentVersion
                ledger.source = nil
            }
            return ledger
        } catch {
            AppLog.error(LogTag.plugin("capy"), "saved usage counts could not be read; rebuilding them: \(error.localizedDescription)")
            return Ledger()
        }
    }

    private func save(_ ledger: Ledger) {
        do {
            try files.writeText(self.ledger.path, String(decoding: JSONEncoder().encode(ledger), as: UTF8.self))
        } catch {
            AppLog.error(LogTag.plugin("capy"), "could not save usage counts: \(error.localizedDescription)")
        }
    }

    // MARK: - Daily totals

    /// Capy marks its free models with "-ads" and can add a month-and-day release, as in
    /// "deepseek-v4.1-flash-1214-ads". Price lists may know the model only without that release.
    static func publicName(_ model: String, pricing: ModelPricing) -> String {
        let name = nameWithoutAds(model)
        guard let release = name.firstMatch(of: /-(0[1-9]|1[0-2])[0-3][0-9]$/),
              pricing.resolve(model: name) == nil else { return name }
        let undated = String(name[..<release.range.lowerBound])
        return pricing.resolve(model: undated) == nil ? name : undated
    }

    static func nameWithoutAds(_ model: String) -> String {
        model.hasSuffix("-ads") ? String(model.dropLast(4)) : model
    }

    /// The model alone, as in "deepseek-v4.1-flash-1214". Capy puts the vendor in front.
    static func displayName(_ model: String) -> String {
        let name = nameWithoutAds(model)
        return name.split(separator: "/").last.map(String.init) ?? name
    }

    private func fold(_ saved: Ledger, now: Date, pricing: ModelPricing) -> LogUsageScan {
        let latest = JSONLScanning.maximumTimestamp(now: now)
        var days = DailyUsageAccumulator()
        // Thousands of replies share a few models, and finding a price searches the whole price list.
        var known: [String: (name: String, price: ModelRates?)] = [:]
        func rates(_ model: String) -> (name: String, price: ModelRates?) {
            if let found = known[model] { return found }
            let publicName = Self.publicName(model, pricing: pricing)
            let found = (name: Self.displayName(publicName), price: pricing.resolve(model: publicName))
            known[model] = found
            return found
        }
        func add(_ date: Date, model: String, tokens: Int, usage: TokenBreakdown?) {
            guard date <= latest else { return }
            let day = DailyUsageAccumulator.dayKey(from: date, calendar: calendar)
            let (model, price) = rates(model)
            let cost = usage.flatMap { price?.costDollars(for: $0, at: date) }
            days.add(day: day, tokens: tokens, cost: cost, model: model, costIsComplete: cost != nil,
                     at: date, calendar: calendar)
            days.recordApiEstimate(day: day, cost: cost, tokens: tokens)
            if cost != nil { days.markEstimatedCost(day: day) }
            if price == nil { days.addUnknownModel(day: day, model: model) }
        }
        var replies: [String: Int] = [:]
        var replyModels: [String: [String: Int]] = [:]
        for receipt in saved.receipts {
            if let chat = receipt.chat {
                replies[chat, default: 0] += receipt.usage.totalTokens
                replyModels[chat, default: [:]][receipt.model, default: 0] += receipt.usage.totalTokens
            }
            add(receipt.date, model: receipt.model, tokens: receipt.usage.totalTokens, usage: receipt.usage)
        }
        if let (usage, unfinished) = saved.subtasks?.missingUsage(replies: replies, replyModels: replyModels) {
            for item in usage {
                add(item.date, model: item.model ?? "Capy subtask", tokens: item.tokens, usage: item.usage)
            }
            for date in unfinished where date <= latest {
                days.markUnmeasuredUsage(day: DailyUsageAccumulator.dayKey(from: date, calendar: calendar))
            }
        }
        return days.build()
    }
}
