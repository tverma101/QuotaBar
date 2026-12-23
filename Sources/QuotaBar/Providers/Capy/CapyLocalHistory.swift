import Foundation

/// Token usage from the chats the Capy app has saved on this Mac. Capy clears older chats from its own
/// cache, so QuotaBar keeps the counts it has already read, without any chat content.
struct CapyLocalHistory: Sendable {
    struct Receipt: Codable, Hashable, Sendable {
        let id: String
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
        static let currentVersion = 2
        var version = currentVersion
        /// Sizes and dates of the files last read, so an idle Capy costs one directory listing.
        var source: String?
        var receipts: [Receipt] = []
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

    func hasLocalHistory() -> Bool {
        files.exists(storage.appendingPathComponent(Self.databaseFolder).path) || files.exists(ledger.path)
    }

    func scan(now: Date, pricing: ModelPricing) -> Scan {
        let (receipts, isIncomplete) = receipts(now: now)
        return Scan(usage: fold(receipts, now: now, pricing: pricing), isIncomplete: isIncomplete)
    }

    // MARK: - Reading

    func receipts(now: Date) -> ([Receipt], isIncomplete: Bool) {
        var saved = loadLedger()
        var isIncomplete = false
        for attempt in 0..<3 {
            do {
                let sources = try sourceFiles()
                let source = sources.map(\.stamp).joined(separator: "\n")
                if source == saved.source { return (saved.receipts, false) }
                var found: [String: Receipt] = [:]
                var unreadable = 0
                for file in sources {
                    do {
                        for receipt in try Self.receipts(in: file.url) { found[receipt.id] = receipt }
                    } catch ChromiumStorageReader.ReadError.fileVanished {
                        throw ChromiumStorageReader.ReadError.fileVanished
                    } catch {
                        unreadable += 1
                    }
                }
                isIncomplete = unreadable > 0
                if isIncomplete { AppLog.warn(LogTag.plugin("capy"), "could not read \(unreadable) of \(sources.count) saved chat files") }
                let cutoff = calendar.date(byAdding: .day, value: -Self.retainedDays, to: now) ?? .distantPast
                let merged = Dictionary(saved.receipts.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                    .merging(found) { $1 }.values.filter { $0.date >= cutoff }
                saved = Ledger(source: isIncomplete ? nil : source,
                               receipts: merged.sorted { ($0.date, $0.id) < ($1.date, $1.id) })
                save(saved)
                return (saved.receipts, isIncomplete)
            } catch ChromiumStorageReader.ReadError.fileVanished where attempt < 2 {
                continue
            } catch {
                AppLog.warn(LogTag.plugin("capy"), "could not read saved chats: \(error)")
                isIncomplete = true
                break
            }
        }
        return (saved.receipts, isIncomplete)
    }

    private struct SourceFile {
        let url: URL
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
                return SourceFile(url: url, stamp: "\(url.lastPathComponent) \(values.fileSize ?? 0) \(modified)")
            }
        }.sorted { $0.stamp < $1.stamp }
    }

    static func receipts(in file: URL) throws -> [Receipt] {
        guard ["log", "ldb"].contains(file.pathExtension) else {
            return try receipts(inStored: ChromiumStorageReader.read(file)[...])
        }
        return try ChromiumStorageReader.values(in: file).flatMap { value -> [Receipt] in
            // IndexedDB puts its own version number before each value. Other rows hold keys and indexes.
            var cursor = ByteCursor(value)
            guard (try? cursor.varint()) != nil, cursor.peek == 0xFF else { return [] }
            return try receipts(inStored: cursor.rest)
        }
    }

    private static let marker = Array("inputTokens".utf8)

    private static func receipts(inStored value: ArraySlice<UInt8>) throws -> [Receipt] {
        guard let payload = try V8Value.payload(of: value), payload.firstRange(of: marker) != nil else { return [] }
        return try V8Value.decode(payload).elements.compactMap(receipt)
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
        return Receipt(id: id, date: date, model: model, input: input - cacheRead - cacheWrite,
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
                // Version 1 had no reply times. Read the saved chats again to add them.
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

    private func fold(_ receipts: [Receipt], now: Date, pricing: ModelPricing) -> LogUsageScan {
        let latest = JSONLScanning.maximumTimestamp(now: now)
        var days = DailyUsageAccumulator()
        for receipt in receipts where receipt.date <= latest {
            let day = DailyUsageAccumulator.dayKey(from: receipt.date, calendar: calendar)
            let model = Self.publicName(receipt.model, pricing: pricing)
            let cost = pricing.resolve(model: model)?.costDollars(for: receipt.usage, at: receipt.date)
            let tokens = receipt.usage.totalTokens
            days.add(day: day, tokens: tokens, cost: cost, model: model, costIsComplete: cost != nil)
            days.recordApiEstimate(day: day, cost: cost, tokens: tokens)
            if cost != nil { days.markEstimatedCost(day: day) } else { days.addUnknownModel(day: day, model: model) }
        }
        return days.build()
    }
}
