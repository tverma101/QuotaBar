import CryptoKit
import Foundation

/// Incremental reader for the history shared by Cloud and Desktop's On This Device mode.
/// Metrics are cumulative snapshots: replace a run's receipt, never sum its event rows.
///
/// Receipts persist in the app-owned SQLite store (`FreebuffHostedReceiptStore`), keyed by
/// (account, run) and persisted incrementally as each chat finishes reading. There is no retained-run or
/// encoded-size ceiling any more: the old JSON cache threw once either cap was crossed, and
/// because the throw discarded the whole pass, every later refresh refetched and rethrew — new
/// accounting froze permanently behind the last-good totals. Each pass allocates a monotonic
/// scan generation before any network fetch and stamps its writes with it, so a stale overlapping
/// pass cannot overwrite a newer pass's copy of the same run while disjoint runs commute, and a
/// durable per-account tombstone stops a stale pass resurrecting a run a newer pass excluded or
/// pruned after deleting its row. The legacy JSON file is migrated once, atomically, on first use
/// of the store, and remains the last-good fallback when the store cannot be opened.
///
/// Honest limit: `scan`/`cachedReceipts` still return every receipt for the account, and the
/// Desktop fold holds them in memory, so downstream memory — not this store — bounds how much
/// hosted history a refresh can fold at once. Store queries are paged to keep each query's
/// transient result small; the returned array is the caller's to budget (see `docs/providers/freebuff.md`).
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
        var latestRun: FreebuffHostedRun?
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
    private struct ChatWork: Sendable {
        var chat: Chat
        /// A finished run whose receipt is due again. It resumes from its cursor without listing
        /// the chat's runs, because a finished run's details only change with the chat. Nil reads
        /// the whole chat.
        var dueRun: FreebuffHostedCachedRun?
    }
    private struct ChatUpdate: Sendable {
        var chat: Chat
        var runs: [FreebuffHostedCachedRun] = []
        var excludedRunIDs: [String] = []
        var failure: (any Error)?
    }
    private struct Pending {
        var id: UUID
        var key: String
        var generation: Int64
        var task: Task<(any Error)?, Error>
    }

    private static let metricsVersion = 3
    static let minimumReceiptRetryInterval: TimeInterval = 300
    static let maximumReceiptRetryInterval: TimeInterval = 7 * 24 * 60 * 60
    static let maximumConcurrentReads = 6
    /// Legacy JSON location. The SQLite store lives beside it with a `.sqlite` extension; the
    /// JSON file is only read (migration + last-good fallback), never written by this scanner.
    private let legacyCacheURL: URL?
    private let store: FreebuffHostedReceiptStore
    /// Temp directory backing a nil cache URL (tests): one throwaway store file per instance,
    /// removed at deinit. Production and file-backed callers pass a real path instead.
    private let temporaryDirectory: URL?
    private var pending: Pending?
    private var migrationSettled = false
    private var migrationFailed = false

    init(cacheURL: URL? = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/QuotaBar/freebuff-hosted-usage-v1.json"),
         store injectedStore: FreebuffHostedReceiptStore? = nil) {
        legacyCacheURL = cacheURL
        if let injectedStore {
            temporaryDirectory = nil
            store = injectedStore
        } else if let cacheURL {
            temporaryDirectory = nil
            let storeURL = cacheURL.deletingPathExtension().appendingPathExtension("sqlite")
            store = FreebuffHostedReceiptStore(path: storeURL.path)
        } else {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("QuotaBarHostedReceipts-\(UUID().uuidString)", isDirectory: true)
            temporaryDirectory = directory
            store = FreebuffHostedReceiptStore(path: directory.appendingPathComponent("store.sqlite").path)
        }
    }

    deinit {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    /// Opens the store and runs the one-time legacy migration. Returns false when the store itself
    /// is unusable (e.g. a corrupt file): `scan` then fails before touching the network and
    /// `cachedReceipts` serves the legacy JSON last-good instead. A failed *migration* alone does
    /// not block the store — the database is simply empty and the next pass refetches, exactly as
    /// a corrupt legacy cache used to — but it is retried until it either succeeds or is proven
    /// unnecessary, because one transient SQLite lock must not strand legacy-only runs for the
    /// lifetime of this process.
    private func ensureStore() -> Bool {
        do {
            try store.ensureOpen()
        } catch {
            AppLog.warn(LogTag.auth("freebuff"), "hosted receipt store could not be opened; saved hosted token receipts remain available from the legacy cache")
            return false
        }
        if !migrationSettled {
            do {
                _ = try store.migrateIfNeeded(legacyURL: legacyCacheURL)
                migrationSettled = true
                migrationFailed = false
            } catch is SQLiteError {
                // Store contention is transient. Leave migration unsettled so a later refresh
                // imports legacy-only runs instead of stranding them until relaunch.
                migrationFailed = true
                AppLog.warn(LogTag.auth("freebuff"), "legacy hosted receipt cache migration was interrupted; migration will be retried")
            } catch {
                // A corrupt or unreadable JSON file is settled input, not a reason to decode it on
                // every refresh. The empty healthy store refetches server-visible history.
                migrationSettled = true
                migrationFailed = true
                AppLog.warn(LogTag.auth("freebuff"), "legacy hosted receipt cache could not be migrated; history will be fetched again")
            }
        }
        return true
    }

    func scan(auth: FreebuffAuth, client: FreebuffUsageClient, now: Date) async throws -> [FreebuffUsageReceipt] {
        let key = Self.accountKey(auth)
        guard ensureStore() else { throw FreebuffUsageError.invalidResponse }
        let work: Pending
        if let pending, pending.key == key {
            work = pending
        } else {
            pending?.task.cancel()
            // Allocate the generation before any network fetch: every write of this pass is
            // fenced by it, so a pass that finishes late cannot overwrite a newer pass.
            let generation: Int64
            do { generation = try store.allocateGeneration(account: key) }
            catch {
                AppLog.warn(LogTag.auth("freebuff"), "hosted receipt scan generation could not be allocated; history was not fetched")
                throw FreebuffUsageError.invalidResponse
            }
            let store = store
            work = Pending(id: UUID(), key: key, generation: generation, task: Task {
                try await Self.fetch(auth: auth, client: client, now: now, store: store,
                                     accountKey: key, generation: generation)
            })
            pending = work
        }
        do {
            let failure = try await withTaskCancellationHandler {
                try await work.task.value
            } onCancel: { work.task.cancel() }
            try Task.checkCancellation()
            if pending?.id == work.id { pending = nil }
            if let failure { throw failure }
            // Writes already landed incrementally (fenced by generation), including when this
            // pass was superseded by another account's scan — disjoint accounts commute, so
            // this account's receipts are exactly what the store holds for it now.
            return try store.receipts(account: key)
        } catch {
            if pending?.id == work.id { pending = nil }
            throw error
        }
    }

    func cachedReceipts(auth: FreebuffAuth) throws -> [FreebuffUsageReceipt] {
        // The store is read fresh from disk on every call (no in-memory mirror), so receipts
        // written by the app or `quotabar-cli` are always current, and memory pressure has no
        // decoded cache of ours to drop. A store failure — or an empty store after a failed
        // migration — falls back to the legacy JSON last-good rather than reporting no history:
        // a corrupt cache file must not poison the offline/local fold.
        let key = Self.accountKey(auth)
        if ensureStore() {
            do {
                let receipts = try store.receipts(account: key)
                if !receipts.isEmpty || !migrationFailed { return receipts }
            } catch FreebuffHostedReceiptStore.ReadError.changingReceipts {
                throw FreebuffHostedReceiptStore.ReadError.changingReceipts
            } catch {
                AppLog.warn(LogTag.auth("freebuff"), "saved hosted token receipts could not be read from the store; falling back to the legacy cache")
            }
        }
        return FreebuffHostedReceiptStore.legacyReceipts(url: legacyCacheURL, account: key)
    }

    func unloadCachesForMemoryPressure() {
        // The store keeps no decoded mirror (one connection per operation), so there is nothing
        // to drop; cancelling the in-flight pass is the whole job. Its already-written runs stay
        // committed — a cancelled pass resumes from cursors, never from a lost buffer.
        pending?.task.cancel()
        pending = nil
    }

    private static func accountKey(_ auth: FreebuffAuth) -> String {
        SHA256.hash(data: Data(auth.token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func fetch(auth: FreebuffAuth, client: FreebuffUsageClient, now: Date,
                              store: FreebuffHostedReceiptStore, accountKey: String,
                              generation: Int64) async throws -> (any Error)? {
        // Recheck chat lists once so the wider history window can discover older measured receipts.
        if try store.windowVersion(account: accountKey) != 2 {
            try store.advanceWindow(account: accountKey, generation: generation)
        }
        let calendar = Calendar.current
        let lifetimeDays = UsageHistoryWindow.lifetimeDays(through: now, calendar: calendar)
        let cutoff = calendar.date(byAdding: .day, value: 1 - lifetimeDays, to: calendar.startOfDay(for: now))!
        try store.pruneExpiredRuns(account: accountKey,
                                   cutoffMs: Int64((cutoff.timeIntervalSince1970 * 1_000).rounded()),
                                   generation: generation)
        let chats: [Chat] = try await pages(path: "chats", auth: auth, client: client)
        let chatIDs = Set(chats.map(\.id))
        var revisions = try store.chatRevisions(account: accountKey)
        let staleChatIDs = revisions.keys.filter { !chatIDs.contains($0) }
        if !staleChatIDs.isEmpty {
            try store.deleteChats(account: accountKey, chatIDs: staleChatIDs, generation: generation)
            for id in staleChatIDs { revisions.removeValue(forKey: id) }
        }
        let activeChatIDs = try store.activeChatIDs(account: accountKey)
        let dueByChat = Dictionary(grouping: try store.dueRuns(
            account: accountKey,
            nowMs: Int64((now.timeIntervalSince1970 * 1_000).rounded()),
            metricsVersion: metricsVersion), by: \.run.chatId)
        let work = chats.flatMap { chat -> [ChatWork] in
            let listsRuns = revisions[chat.id] != chat.updatedAt || chat.latestRun?.isActive == true
                || activeChatIDs.contains(chat.id)
            if listsRuns { return [ChatWork(chat: chat)] }
            return (dueByChat[chat.id] ?? []).map { ChatWork(chat: chat, dueRun: $0) }
        }

        var failure: (any Error)?
        try await withThrowingTaskGroup(of: ChatUpdate.self) { group in
            var remaining = work.makeIterator()
            var serviceFailed = false
            func startNext() {
                guard !serviceFailed, let next = remaining.next() else { return }
                group.addTask {
                    try await readChat(next, store: store, accountKey: accountKey, cutoff: cutoff,
                                       auth: auth, client: client, now: now)
                }
            }
            for _ in 0..<maximumConcurrentReads { startNext() }
            while let update = try await group.next() {
                // Persist each finished chat immediately: runs read before a later failure stay
                // measured, and no transaction ever spans a network read. The chat revision only
                // advances when every run succeeded, so the rest are read again next pass.
                try store.apply(
                    account: accountKey, generation: generation,
                    excludedRunIDs: update.excludedRunIDs, runs: update.runs,
                    advanceChat: update.failure == nil ? (update.chat.id, update.chat.updatedAt) : nil)
                if let error = update.failure {
                    failure = failure ?? error
                    // One unreadable chat must not hold back the others, but an unreachable or
                    // overloaded service gets no further requests from this pass.
                    if !isLimitedToOneChat(error) { serviceFailed = true }
                }
                startNext()
            }
        }
        return failure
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
        _ work: ChatWork, store: FreebuffHostedReceiptStore, accountKey: String, cutoff: Date,
        auth: FreebuffAuth, client: FreebuffUsageClient, now: Date
    ) async throws -> ChatUpdate {
        var update = ChatUpdate(chat: work.chat)
        do {
            if let due = work.dueRun {
                update.runs = [try await readRun(due.run, previous: due, auth: auth, client: client, now: now)]
                return update
            }
            let runs: [FreebuffHostedRun] = try await pages(path: "chats/\(work.chat.id.urlFormEncoded)/runs", auth: auth, client: client)
            update.excludedRunIDs = runs.filter { !$0.isFreebuff }.map(\.id)
            var candidates: [FreebuffHostedRun] = []
            for run in runs where run.isFreebuff {
                guard let timestamp = OpenUsageISO8601.date(from: run.finishedAt ?? run.createdAt) else {
                    throw FreebuffUsageError.invalidResponse
                }
                guard run.isActive || timestamp >= cutoff else { continue }
                candidates.append(run)
            }
            // One indexed batched read per 500 candidates replaces one store open per run;
            // generation fencing at write time still protects these snapshots if a fresher
            // pass commits the same run meanwhile.
            let previousByID = try store.runs(account: accountKey, runIDs: candidates.map(\.id))
            for run in candidates {
                let previous = previousByID[run.id]
                guard previous?.run != run || run.isActive || previous?.needsReceiptRefresh(now: now, metricsVersion: metricsVersion) == true else { continue }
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
    private static func receiptRetryInterval(run: FreebuffHostedRun, date: Date, now: Date) -> TimeInterval {
        guard !run.isActive else { return minimumReceiptRetryInterval }
        return min(max(now.timeIntervalSince(date), minimumReceiptRetryInterval), maximumReceiptRetryInterval)
    }

    private static func readRun(_ run: FreebuffHostedRun, previous: FreebuffHostedCachedRun?, auth: FreebuffAuth,
                                client: FreebuffUsageClient, now: Date) async throws -> FreebuffHostedCachedRun {
        var result = previous ?? FreebuffHostedCachedRun(run: run)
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
