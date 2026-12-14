import CryptoKit
import Foundation

/// Incremental reader for the history shared by Cloud and Desktop's On This Device mode.
/// Metrics are cumulative snapshots: replace a run's receipt, never sum its event rows.
actor FreebuffHostedUsageScanner {
    private struct Page<Item: Decodable>: Decodable {
        var items: [Item]
        var nextCursor: String?
        var endCursor: String?

        private enum CodingKeys: String, CodingKey { case items, nextCursor, endCursor }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard container.contains(.nextCursor) else { throw FreebuffUsageError.invalidResponse }
            items = try container.decode([Item].self, forKey: .items)
            nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
            endCursor = try container.decodeIfPresent(String.self, forKey: .endCursor)
        }
    }
    private struct Chat: Decodable {
        var id: String
        var updatedAt: String
        var latestRun: Run?
    }
    private struct Run: Codable, Equatable, Sendable {
        var id: String
        var chatId: String
        var status: String
        var model: String?
        var agent: String?
        var createdAt: String
        var finishedAt: String?

        var isActive: Bool { ["queued", "running"].contains(status) }
        var isFreebuff: Bool { (agent == nil || agent == "codebuff") && model?.hasPrefix("byok:") != true }
    }
    private struct Event: Decodable {
        var kind: String
        var metricsJSON: String?

        private enum CodingKeys: String, CodingKey { case kind, payload }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            kind = try container.decode(String.self, forKey: .kind)
            // Non-metric payloads include conversation content; don't even decode them.
            guard kind == "metrics" else { return }
            let metrics = try container.decode(Metrics.self, forKey: .payload)
            if let usage = metrics.usage {
                let total = usage.inputTokens.addingReportingOverflow(usage.outputTokens)
                guard usage.inputTokens >= 0, usage.outputTokens >= 0, !total.overflow,
                      usage.cachedInputTokens.map({ $0 >= 0 && $0 <= usage.inputTokens }) ?? true,
                      usage.reasoningOutputTokens.map({ $0 >= 0 && $0 <= usage.outputTokens }) ?? true,
                      usage.totalTokens.map({ $0 == total.partialValue }) ?? true else {
                    throw FreebuffUsageError.invalidResponse
                }
            }
            metricsJSON = String(decoding: try JSONEncoder().encode(metrics), as: UTF8.self)
        }
    }
    private struct Metrics: Codable {
        struct Usage: Codable {
            /// A route recorded with the counters, distinct from the run's selected model.
            var model: String?
            var inputTokens: Int
            var outputTokens: Int
            var cachedInputTokens: Int?
            var reasoningOutputTokens: Int?
            var totalTokens: Int?
        }
        var usage: Usage?
        var usageIncomplete: Bool?

        /// Metrics can arrive as patches (for example a late context or interruption update).
        /// Missing fields are unknown, not instructions to erase a previously measured count.
        func merging(over previous: Metrics?) -> Metrics {
            Metrics(usage: usage ?? previous?.usage,
                    usageIncomplete: usageIncomplete ?? previous?.usageIncomplete)
        }
    }
    private struct CachedRun: Codable, Equatable, Sendable {
        var run: Run
        var cursor: String?
        var receipt: FreebuffUsageReceipt?
        /// Replay older cached streams once: those versions could discard usage on a sparse patch.
        var metricsVersion: Int?
        var retryAfter: Date?

        func needsReceiptRefresh(now: Date) -> Bool {
            metricsVersion != FreebuffHostedUsageScanner.metricsVersion || retryAfter.map { now >= $0 } == true
        }
    }
    private struct Cache: Codable, Equatable, Sendable {
        var accountKey: String
        var windowVersion: Int?
        var chats: [String: String] = [:]
        var runs: [String: CachedRun] = [:]
    }
    /// Everything measured in one pass. A failure still carries the chats that were read, so the
    /// next refresh resumes instead of downloading them again.
    private struct Fetched: Sendable {
        var cache: Cache
        var failure: (any Error)?
    }
    private struct ChatWork: Sendable {
        var chat: Chat
        /// A finished run whose receipt is due again. It resumes from its cursor without listing
        /// the chat's runs, because a finished run's details only change with the chat. Nil reads
        /// the whole chat.
        var dueRun: CachedRun?
    }
    private struct ChatUpdate: Sendable {
        var chat: Chat
        var runs: [CachedRun] = []
        var excludedRunIDs: [String] = []
        var failure: (any Error)?
    }
    private struct Pending {
        var id: UUID
        var initial: Cache
        var fileStamp: String?
        var task: Task<Fetched, Error>
    }

    private static let metricsVersion = 3
    static let minimumReceiptRetryInterval: TimeInterval = 300
    static let maximumReceiptRetryInterval: TimeInterval = 7 * 24 * 60 * 60
    static let maximumConcurrentReads = 6
    static let maximumRuns = 10_000
    static let maximumCacheBytes = 8 * 1_024 * 1_024
    private let cacheURL: URL?
    private var cache: Cache?
    private var pending: Pending?
    /// Identity of the on-disk cache this instance last read or wrote. The app and `quotabar-cli`
    /// share this file; without the stamp, each process kept its launch-time mirror forever and a
    /// later write could silently overwrite receipts the other process had appended.
    private var cacheFileStamp: String?

    init(cacheURL: URL? = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/QuotaBar/freebuff-hosted-usage-v1.json")) {
        self.cacheURL = cacheURL
        cacheFileStamp = Self.fileStamp(cacheURL)
        do { cache = try Self.loadCache(cacheURL) }
        catch { Self.logCacheReadFailure() }
    }

    private static func fileStamp(_ url: URL?) -> String? {
        guard let url,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return "\(inode)|\(size)|\(modified)"
    }

    /// Pick up a write from another process before merging or publishing receipts.
    private func reloadIfChangedOnDisk() {
        let stamp = Self.fileStamp(cacheURL)
        guard stamp != cacheFileStamp || (stamp != nil && cache == nil) else { return }
        cacheFileStamp = stamp
        guard let url = cacheURL, FileManager.default.fileExists(atPath: url.path) else {
            cache = nil
            return
        }
        do { cache = try Self.loadCache(url) }
        catch { Self.logCacheReadFailure() }
    }

    private static func loadCache(_ url: URL?) throws -> Cache? {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard data.count <= maximumCacheBytes else { throw FreebuffUsageError.invalidResponse }
        return try autoreleasepool {
            try JSONDecoder().decode(Cache.self, from: data)
        }
    }

    private static func logCacheReadFailure() {
        AppLog.warn(LogTag.auth("freebuff"), "saved hosted token receipts could not be read; history will be fetched again")
    }

    func scan(auth: FreebuffAuth, client: FreebuffUsageClient, now: Date) async throws -> [FreebuffUsageReceipt] {
        let key = Self.accountKey(auth)
        reloadIfChangedOnDisk()
        let work: Pending
        if let pending, pending.initial.accountKey == key {
            work = pending
        } else {
            pending?.task.cancel()
            let initial = cache?.accountKey == key ? cache! : Cache(accountKey: key)
            work = Pending(id: UUID(), initial: initial, fileStamp: cacheFileStamp, task: Task {
                try await Self.fetch(auth: auth, client: client, now: now, initial: initial)
            })
            pending = work
        }
        do {
            let fetched = try await withTaskCancellationHandler {
                try await work.task.value
            } onCancel: { work.task.cancel() }
            try Task.checkCancellation()
            // An older account's in-flight request must never overwrite the new account's cache.
            guard pending?.id == work.id else {
                guard let cache, cache.accountKey == key, pending == nil else { throw CancellationError() }
                if let failure = fetched.failure { throw failure }
                return Self.receipts(cache)
            }
            let replacement = try commit(fetched.cache, work: work)
            cache = replacement
            pending = nil
            if let failure = fetched.failure { throw failure }
            return Self.receipts(replacement)
        } catch {
            if pending?.id == work.id { pending = nil }
            throw error
        }
    }

    private func commit(_ fetched: Cache, work: Pending) throws -> Cache {
        guard let cacheURL else { return fetched }
        var result: Result<Cache, any Error>?
        guard PersistentStoreLock.withLock({
            result = Result {
                let stamp = Self.fileStamp(cacheURL)
                let latest = stamp == cacheFileStamp ? cache : try Self.loadCache(cacheURL)
                var replacement = fetched
                if stamp != work.fileStamp, let latest {
                    guard latest.accountKey == fetched.accountKey else { throw CancellationError() }
                    replacement = Self.merging(fetched, from: work.initial, into: latest)
                }
                if replacement != latest {
                    guard replacement.runs.count <= Self.maximumRuns else { throw FreebuffUsageError.invalidResponse }
                    let data = try JSONEncoder().encode(replacement)
                    guard data.count <= Self.maximumCacheBytes else { throw FreebuffUsageError.invalidResponse }
                    try FileManager.default.createDirectory(
                        at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    // Scheduled refreshes must be able to reopen the owner-only receipt file while locked.
                    try data.write(to: cacheURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path)
                }
                cacheFileStamp = Self.fileStamp(cacheURL)
                return replacement
            }
        }), let result else { throw FreebuffUsageError.hostedCacheUnavailable }
        return try result.get()
    }

    /// Apply only this fetch's changes to rows the other writer hasn't changed.
    private static func merging(_ fetched: Cache, from initial: Cache, into latest: Cache) -> Cache {
        var merged = latest
        if latest.windowVersion == initial.windowVersion { merged.windowVersion = fetched.windowVersion }
        for id in Set(initial.chats.keys).union(fetched.chats.keys)
        where fetched.chats[id] != initial.chats[id] && latest.chats[id] == initial.chats[id] {
            merged.chats[id] = fetched.chats[id]
        }
        for id in Set(initial.runs.keys).union(fetched.runs.keys) where fetched.runs[id] != initial.runs[id] {
            if latest.runs[id] == initial.runs[id] {
                merged.runs[id] = fetched.runs[id]
            } else if latest.runs[id] != fetched.runs[id],
                      let chatID = latest.runs[id]?.run.chatId ?? fetched.runs[id]?.run.chatId {
                // Keep the saved receipt and resolve competing changes from the next chat fetch.
                merged.chats.removeValue(forKey: chatID)
            }
        }
        return merged
    }

    func cachedReceipts(auth: FreebuffAuth) throws -> [FreebuffUsageReceipt] {
        // Memory pressure drops the decoded mirror, not the persisted accounting evidence.
        // An offline/local fold must restore it before publishing totals without hosted usage.
        // A corrupt cache file must not poison the local fold — the offline path only ever
        // needs the receipts it can actually decode.
        reloadIfChangedOnDisk()
        guard let cache, cache.accountKey == Self.accountKey(auth) else { return [] }
        return Self.receipts(cache)
    }

    func unloadCachesForMemoryPressure() {
        pending?.task.cancel()
        pending = nil
        cache = nil
    }

    private static func accountKey(_ auth: FreebuffAuth) -> String {
        SHA256.hash(data: Data(auth.token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func receipts(_ cache: Cache) -> [FreebuffUsageReceipt] {
        cache.runs.values.compactMap { cached in
            cached.receipt.map { receipt in
                var receipt = receipt
                receipt.model = cached.run.model
                receipt.runStatus = cached.run.status
                return receipt
            }
        }.sorted { $0.id < $1.id }
    }

    private static func fetch(auth: FreebuffAuth, client: FreebuffUsageClient, now: Date, initial: Cache) async throws -> Fetched {
        var result = initial
        // Recheck chat lists once so the wider history window can discover older measured receipts.
        if result.windowVersion != 2 {
            result.chats = [:]
            result.windowVersion = 2
        }
        let calendar = Calendar.current
        let lifetimeDays = UsageHistoryWindow.lifetimeDays(through: now, calendar: calendar)
        let cutoff = calendar.date(byAdding: .day, value: 1 - lifetimeDays, to: calendar.startOfDay(for: now))!
        result.runs = result.runs.filter {
            $0.value.run.isActive || OpenUsageISO8601.date(from: $0.value.run.finishedAt ?? $0.value.run.createdAt).map { $0 >= cutoff } ?? false
        }
        let chats: [Chat] = try await pages(path: "chats", auth: auth, client: client)
        let chatIDs = Set(chats.map(\.id))
        result.chats = result.chats.filter { chatIDs.contains($0.key) }
        let runsByChat = Dictionary(grouping: result.runs.values, by: \.run.chatId)
        let work = chats.flatMap { chat -> [ChatWork] in
            let cached = runsByChat[chat.id] ?? []
            let listsRuns = result.chats[chat.id] != chat.updatedAt || chat.latestRun?.isActive == true
                || cached.contains { $0.run.isActive }
            if listsRuns { return [ChatWork(chat: chat)] }
            return cached.filter { $0.needsReceiptRefresh(now: now) }.map { ChatWork(chat: chat, dueRun: $0) }
        }

        let known = result.runs
        var failure: (any Error)?
        try await withThrowingTaskGroup(of: ChatUpdate.self) { group in
            var remaining = work.makeIterator()
            var serviceFailed = false
            func startNext() {
                guard !serviceFailed, let next = remaining.next() else { return }
                group.addTask {
                    try await readChat(next, known: known, cutoff: cutoff, auth: auth, client: client, now: now)
                }
            }
            for _ in 0..<maximumConcurrentReads { startNext() }
            while let update = try await group.next() {
                // A hidden/deleted chat or run cannot undo already measured consumption. Keep
                // accounting-only receipts until the window expires, independently of list visibility.
                for id in update.excludedRunIDs { result.runs.removeValue(forKey: id) }
                for run in update.runs { result.runs[run.run.id] = run }
                guard result.runs.count <= maximumRuns else { throw FreebuffUsageError.invalidResponse }
                if let error = update.failure {
                    failure = failure ?? error
                    // One unreadable chat must not hold back the others, but an unreachable or
                    // overloaded service gets no further requests from this pass.
                    if !isLimitedToOneChat(error) { serviceFailed = true }
                } else {
                    result.chats[update.chat.id] = update.chat.updatedAt
                }
                startNext()
            }
        }
        return Fetched(cache: result, failure: failure)
    }

    private static func isLimitedToOneChat(_ error: any Error) -> Bool {
        switch error {
        case FreebuffUsageError.invalidResponse, FreebuffUsageError.requestFailed(404), is DecodingError: true
        default: false
        }
    }

    /// Reads one chat's new receipts, or the one run that is due. Runs read before a failure are kept; the chat's revision is
    /// recorded only when every run succeeded, so the rest are read on the next pass.
    private static func readChat(
        _ work: ChatWork, known: [String: CachedRun], cutoff: Date,
        auth: FreebuffAuth, client: FreebuffUsageClient, now: Date
    ) async throws -> ChatUpdate {
        var update = ChatUpdate(chat: work.chat)
        do {
            if let due = work.dueRun {
                update.runs = [try await readRun(due.run, previous: due, auth: auth, client: client, now: now)]
                return update
            }
            let runs: [Run] = try await pages(path: "chats/\(work.chat.id.urlFormEncoded)/runs", auth: auth, client: client)
            update.excludedRunIDs = runs.filter { !$0.isFreebuff }.map(\.id)
            for run in runs where run.isFreebuff {
                guard let timestamp = OpenUsageISO8601.date(from: run.finishedAt ?? run.createdAt) else {
                    throw FreebuffUsageError.invalidResponse
                }
                guard run.isActive || timestamp >= cutoff else { continue }
                let previous = known[run.id]
                guard previous?.run != run || run.isActive || previous?.needsReceiptRefresh(now: now) == true else { continue }
                update.runs.append(try await readRun(run, previous: previous, auth: auth, client: client, now: now))
            }
        } catch {
            try ProviderCancellation.rethrowIfCancellation(error)
            update.failure = error
        }
        return update
    }

    /// Waits about as long as the run has already gone without a complete receipt. New runs settle
    /// quickly, while failed runs that never reported usage fall back to a weekly check.
    private static func receiptRetryInterval(run: Run, date: Date, now: Date) -> TimeInterval {
        guard !run.isActive else { return minimumReceiptRetryInterval }
        return min(max(now.timeIntervalSince(date), minimumReceiptRetryInterval), maximumReceiptRetryInterval)
    }

    private static func readRun(_ run: Run, previous: CachedRun?, auth: FreebuffAuth,
                                client: FreebuffUsageClient, now: Date) async throws -> CachedRun {
        var result = previous ?? CachedRun(run: run)
        result.run = run
        if previous?.metricsVersion != metricsVersion {
            // Replay events without dropping saved usage if the server only returns sparse updates.
            result.cursor = nil
        }
        var cursor = result.cursor
        var seen: Set<String> = []
        for _ in 0..<1_000 {
            try Task.checkCancellation()
            let page: Page<Event> = try await page(path: "runs/\(run.id.urlFormEncoded)/events", cursor: cursor, auth: auth, client: client)
            for event in page.items {
                guard let metrics = event.metricsJSON else { continue }
                guard let date = OpenUsageISO8601.date(from: run.finishedAt ?? run.createdAt) else {
                    throw FreebuffUsageError.invalidResponse
                }
                try autoreleasepool {
                    let patch = try JSONDecoder().decode(Metrics.self, from: Data(metrics.utf8))
                    let prior = try result.receipt.map { try JSONDecoder().decode(Metrics.self, from: Data($0.metricsJSON.utf8)) }
                    let merged = String(decoding: try JSONEncoder().encode(patch.merging(over: prior)), as: UTF8.self)
                    result.receipt = FreebuffUsageReceipt(id: "cloud:" + run.id, timestampMs: date.timeIntervalSince1970 * 1_000,
                                                         metricsJSON: merged, model: run.model)
                }
            }
            // endCursor advances across non-metric events as well, so an idle run downloads nothing twice.
            result.cursor = page.endCursor ?? page.nextCursor ?? cursor
            guard let next = page.nextCursor else {
                guard let date = OpenUsageISO8601.date(from: run.finishedAt ?? run.createdAt) else {
                    throw FreebuffUsageError.invalidResponse
                }
                // A run that supplied no metrics still has a coverage gap; never make it vanish
                // from the accounting pass or manufacture a measured zero.
                if result.receipt == nil {
                    result.receipt = FreebuffUsageReceipt(
                        id: "cloud:" + run.id, timestampMs: date.timeIntervalSince1970 * 1_000,
                        metricsJSON: "{}", model: run.model
                    )
                }
                result.receipt?.timestampMs = date.timeIntervalSince1970 * 1_000
                result.receipt?.model = run.model
                result.metricsVersion = metricsVersion
                let metrics = try JSONDecoder().decode(Metrics.self, from: Data(result.receipt!.metricsJSON.utf8))
                result.retryAfter = metrics.usage == nil || metrics.usageIncomplete == true
                    ? now.addingTimeInterval(receiptRetryInterval(run: run, date: date, now: now)) : nil
                return result
            }
            guard seen.insert(next).inserted else { throw FreebuffUsageError.invalidResponse }
            cursor = next
        }
        throw FreebuffUsageError.invalidResponse
    }

    private static func pages<Item: Decodable>(path: String, auth: FreebuffAuth, client: FreebuffUsageClient) async throws -> [Item] {
        var items: [Item] = []
        var cursor: String?
        var seen: Set<String> = []
        for _ in 0..<100 {
            let page: Page<Item> = try await page(path: path, cursor: cursor, auth: auth, client: client)
            items += page.items
            guard let next = page.nextCursor else { return items }
            guard seen.insert(next).inserted else { throw FreebuffUsageError.invalidResponse }
            cursor = next
        }
        throw FreebuffUsageError.invalidResponse
    }

    private static func page<Item: Decodable>(path: String, cursor: String?, auth: FreebuffAuth,
                                              client: FreebuffUsageClient) async throws -> Page<Item> {
        try Task.checkCancellation()
        let response = try await client.fetchHistory(path: path, cursor: cursor, auth: auth)
        if response.statusCode == 401 { throw FreebuffAuthError.tokenInvalid }
        guard (200..<300).contains(response.statusCode) else { throw FreebuffUsageError.requestFailed(response.statusCode) }
        return try JSONDecoder().decode(Page<Item>.self, from: response.body)
    }
}
