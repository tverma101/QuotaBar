import Foundation

/// App-owned SQLite store for hosted Freebuff receipts, replacing the single JSON cache file whose
/// 10,000-run / 8 MiB ceilings froze every later pass once crossed.
///
/// Rows are keyed by `(account_key, run_id)`, so accounts never overwrite each other and a run id
/// reused across accounts stays two independent receipts. Writes are per run (one short transaction
/// per chat update, never spanning network reads) and carry the scan generation allocated before
/// the pass fetched anything: an upsert only lands when its generation is at least the stored
/// one, so a stale overlapping pass cannot overwrite a newer pass's copy of the same run, while
/// disjoint runs from any generation commute.
///
/// Row fencing alone cannot stop one resurrection: when a fresh pass explicitly excludes a run
/// (or prunes it as expired) it physically deletes the row, and a late older pass writing the
/// same run then finds no conflicting row. Explicit exclusions and prunes therefore also leave a
/// durable per-account tombstone (`fb_tombstones`) at their generation, and an upsert only lands
/// when no tombstone newer than its own generation exists for that `(account, run)`. A later
/// fresh pass that legitimately re-includes the run supersedes and clears the tombstone.
/// Tombstones are garbage-collected once they fall more than `retainedGenerations` allocations
/// behind the newest generation — the same horizon as the generation ledger — which bounds the
/// table. Each write also verifies its generation is still registered before changing any rows.
///
/// Receipt reads are keyset-paged so no single query materializes the whole history as one text
/// blob; because each page is a separate connection, paging is wrapped in a consistent-revision
/// check: every `fb_runs` write transaction bumps a per-account revision in the same commit, the
/// reader brackets its pages with revision reads, and a mismatch discards the torn snapshot and
/// retries. If every attempt races a writer, the read throws as temporarily unavailable rather
/// than publishing a known-torn snapshot; the provider merge retains its previously published history.
/// The scanner still returns every receipt to its caller, so downstream
/// memory (the Desktop fold) remains the honest bound — see `docs/providers/freebuff.md`.
///
/// All access goes through the existing `SQLiteAccessing` (the in-process Rust engine): reads are
/// single `json_group_array`/`json_object` projections through `queryValue`, writes are batches
/// through `execute`. SQL values are literals escaped by doubling single quotes, the pattern the
/// other scanners use; no user text reaches SQL unescaped.
final class FreebuffHostedReceiptStore: @unchecked Sendable {
    enum ReadError: Error, Equatable {
        case changingReceipts
    }

    /// Legacy JSON files were capped at 8 MiB when written; refuse anything far larger so a corrupt
    /// or hostile file cannot exhaust memory during migration or fallback reads.
    static let maximumLegacyCacheBytes = 64 * 1024 * 1024
    /// Rows per page for receipt/due/revision queries. Each page becomes one JSON text value, so
    /// this bounds transient memory per query rather than the (unavoidable) full result array.
    static let queryPageSize = 500
    private static let upsertsPerTransaction = 100
    private static let idsPerDelete = 500
    /// Generation ledger rows kept for allocation read-back; older rows are pruned at allocation.
    /// The same retention horizon applies to tombstones. Expired generations cannot write.
    private static let retainedGenerations = 1_000
    /// Attempts for a receipt read whose revision changed mid-paging (see `receipts(account:)`).
    static let receiptConsistencyAttempts = 4

    let path: String
    private let sqlite: any SQLiteAccessing
    private let retryBackoffScale: TimeInterval
    private let lock = NSLock()
    private var opened = false

    init(
        path: String,
        sqlite: any SQLiteAccessing = NativeSQLiteAccessor(queryTimeout: 15),
        retryBackoffScale: TimeInterval = 1.0
    ) {
        self.path = path
        self.sqlite = sqlite
        self.retryBackoffScale = retryBackoffScale
    }

    // MARK: - Schema

    /// Creates the store directory and tables on first use. Idempotent and safe to race across
    /// processes: every statement is `IF NOT EXISTS` or an idempotent pragma.
    func ensureOpen() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !opened else { return }
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        // journal_mode is persistent in the database header; setting it on every open is a no-op
        // once the file is in WAL mode, which is what lets the app and quotabar-cli share the store.
        try execute("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;\n" + Self.schemaSQL)
        opened = true
    }

    private static let schemaSQL = """
        CREATE TABLE IF NOT EXISTS fb_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS fb_accounts(
          account_key TEXT PRIMARY KEY, window_version INTEGER, generation INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS fb_chats(
          account_key TEXT NOT NULL, chat_id TEXT NOT NULL, updated_at TEXT NOT NULL,
          generation INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(account_key, chat_id));
        CREATE TABLE IF NOT EXISTS fb_runs(
          account_key TEXT NOT NULL, run_id TEXT NOT NULL, chat_id TEXT NOT NULL, status TEXT NOT NULL,
          model TEXT, agent TEXT, created_at TEXT NOT NULL, finished_at TEXT, event_ms INTEGER,
          cursor TEXT, metrics_version INTEGER, retry_after_ms REAL, receipt_metrics TEXT,
          receipt_ts_ms REAL, generation INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(account_key, run_id));
        CREATE TABLE IF NOT EXISTS fb_generations(
          generation INTEGER PRIMARY KEY AUTOINCREMENT, scan_id TEXT NOT NULL UNIQUE,
          account_key TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS fb_tombstones(
          account_key TEXT NOT NULL, run_id TEXT NOT NULL, generation INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(account_key, run_id));
        CREATE INDEX IF NOT EXISTS fb_tombstones_generation ON fb_tombstones(generation);
        CREATE INDEX IF NOT EXISTS fb_runs_chat ON fb_runs(account_key, chat_id);
        CREATE INDEX IF NOT EXISTS fb_runs_event ON fb_runs(account_key, event_ms);
        CREATE INDEX IF NOT EXISTS fb_runs_retry ON fb_runs(account_key, retry_after_ms)
          WHERE retry_after_ms IS NOT NULL;
        INSERT OR IGNORE INTO fb_meta(key, value) VALUES('schema_version', '1');
        """

    // MARK: - Generations

    /// Allocates the next monotonic scan generation for `account` and returns it. The AUTOINCREMENT
    /// row is inserted under our own scan UUID, so the read-back by UUID returns *our* generation
    /// even if another process allocates concurrently — SQLite serializes the inserts, and the
    /// counter never hands the same value to two scans. Callers allocate before any network fetch
    /// and stamp every write of the pass with the result.
    func allocateGeneration(account: String) throws -> Int64 {
        try ensureOpen()
        let scanID = UUID().uuidString
        try execute("""
            INSERT INTO fb_generations(scan_id, account_key) VALUES(\(sqlLiteral(scanID)), \(sqlLiteral(account)));
            DELETE FROM fb_generations WHERE generation < (SELECT COALESCE(MAX(generation), 0) - \(Self.retainedGenerations) FROM fb_generations);
            DELETE FROM fb_tombstones WHERE generation < (SELECT COALESCE(MAX(generation), 0) FROM fb_generations) - \(Self.retainedGenerations);
            """)
        guard let text = try query( """
            SELECT generation FROM fb_generations WHERE scan_id = \(sqlLiteral(scanID));
            """), let generation = Int64(text) else {
            throw SQLiteError.queryFailed("Freebuff hosted scan generation could not be allocated.")
        }
        return generation
    }

    /// Validate the scan allocation under the same SQLite lock as the write. The temporary
    /// table belongs to this batch's connection and a failed check aborts the transaction.
    private func beginWrite(account: String, generation: Int64) -> String {
        """
        PRAGMA synchronous=NORMAL;
        BEGIN IMMEDIATE;
        CREATE TEMP TABLE fb_write_fence(registered INTEGER CHECK(registered = 1));
        INSERT INTO fb_write_fence VALUES (EXISTS (
          SELECT 1 FROM fb_generations WHERE generation = \(generation) AND account_key = \(sqlLiteral(account))));
        """
    }

    // MARK: - Account window

    func windowVersion(account: String) throws -> Int? {
        try ensureOpen()
        guard let text = try query( """
            SELECT window_version FROM fb_accounts WHERE account_key = \(sqlLiteral(account));
            """) else { return nil }
        return Int(text)
    }

    /// Records the current history-window version and forgets every chat revision for the account,
    /// exactly as the old `windowVersion != 2` reset cleared the chats dictionary: the next pass
    /// re-lists every chat's runs once to discover older receipts.
    func advanceWindow(account: String, generation: Int64) throws {
        try ensureOpen()
        try execute("""
            \(beginWrite(account: account, generation: generation))
            DELETE FROM fb_chats WHERE account_key = \(sqlLiteral(account)) AND generation <= \(generation);
            INSERT INTO fb_accounts(account_key, window_version, generation) VALUES(\(sqlLiteral(account)), 2, \(generation))
              ON CONFLICT(account_key) DO UPDATE SET window_version = 2, generation = excluded.generation
              WHERE excluded.generation >= fb_accounts.generation;
            COMMIT;
            """)
    }

    // MARK: - Pruning

    /// Deletes finished runs whose receipt period is older than the cutoff, mirroring the old
    /// filter (active runs always kept; unparseable timestamps dropped). Fenced by generation so
    /// a stale pass cannot prune rows a newer pass just refreshed. Each pruned run also leaves a
    /// tombstone at `generation` in the same transaction, so a late older pass that still holds
    /// the run as due cannot resurrect it once the row is gone.
    func pruneExpiredRuns(account: String, cutoffMs: Int64, generation: Int64) throws {
        try ensureOpen()
        let predicate = """
            account_key = \(sqlLiteral(account)) AND generation <= \(generation)
              AND status NOT IN ('queued', 'running') AND (event_ms IS NULL OR event_ms < \(cutoffMs))
            """
        // Most scans have nothing to prune. Check with a short indexed read first so they do not
        // take an account-wide write lock or churn the receipt revision. A race only means the
        // newly expired row waits for the next scan; pruning remains correct because the write
        // transaction rechecks the same predicate.
        guard try query("""
            SELECT 1 FROM fb_runs WHERE \(predicate) LIMIT 1;
            """) != nil else { return }
        try execute("""
            \(beginWrite(account: account, generation: generation))
            INSERT INTO fb_tombstones(account_key, run_id, generation)
              SELECT account_key, run_id, \(generation) FROM fb_runs WHERE \(predicate)
              ON CONFLICT(account_key, run_id) DO UPDATE SET generation = excluded.generation
              WHERE excluded.generation > fb_tombstones.generation;
            DELETE FROM fb_runs WHERE \(predicate);
            \(revisionBumpSQL(account: account))
            COMMIT;
            """)
    }

    // MARK: - Run revision (consistent receipt paging)

    /// Per-account revision counter in `fb_meta`, bumped inside every transaction that mutates
    /// `fb_runs`. A reader brackets its keyset pages with two reads of this counter: equal values
    /// prove no writer committed in between (each page query is its own connection, so paging
    /// alone could otherwise mix pre- and post-commit rows).
    private func revisionKey(_ account: String) -> String { "run_revision:" + account }

    private func runRevision(account: String) throws -> Int64 {
        guard let text = try query("""
            SELECT value FROM fb_meta WHERE key = \(sqlLiteral(revisionKey(account)));
            """) else { return 0 }
        return Int64(text) ?? 0
    }

    private func revisionBumpSQL(account: String) -> String {
        """
        INSERT INTO fb_meta(key, value) VALUES(\(sqlLiteral(revisionKey(account))), '1')
          ON CONFLICT(key) DO UPDATE SET value = CAST(CAST(fb_meta.value AS INTEGER) + 1 AS TEXT);
        """
    }

    /// Deletes chat revisions for chats the server no longer lists. Runs are never deleted here:
    /// a hidden or deleted chat cannot undo already measured consumption (the old cache kept its
    /// runs until the window expired, independently of list visibility).
    func deleteChats(account: String, chatIDs: [String], generation: Int64) throws {
        guard !chatIDs.isEmpty else { return }
        try ensureOpen()
        for chunk in chatIDs.chunked(into: Self.idsPerDelete) {
            let ids = chunk.map(sqlLiteral).joined(separator: ", ")
            try execute("""
                \(beginWrite(account: account, generation: generation))
                DELETE FROM fb_chats WHERE account_key = \(sqlLiteral(account)) AND generation <= \(generation)
                  AND chat_id IN (\(ids));
                COMMIT;
                """)
        }
    }

    // MARK: - Indexed reads for fetch planning

    /// Every stored chat revision for the account, keyset-paged by chat id.
    func chatRevisions(account: String) throws -> [String: String] {
        try ensureOpen()
        var result: [String: String] = [:]
        var last = ""
        while true {
            let rows: [RevisionRow] = try pageQuery("""
                SELECT chat_id, updated_at FROM fb_chats
                WHERE account_key = \(sqlLiteral(account)) AND chat_id > \(sqlLiteral(last))
                ORDER BY chat_id LIMIT \(Self.queryPageSize)
                """, fields: "'chat_id', chat_id, 'updated_at', updated_at", as: RevisionRow.self)
            if rows.isEmpty { break }
            for row in rows { result[row.chatId] = row.updatedAt }
            guard let next = rows.last?.chatId, rows.count == Self.queryPageSize else { break }
            last = next
        }
        return result
    }

    /// Chats holding at least one active run (queued/running), so a pass re-lists their runs
    /// even when the chat revision is unchanged. Keyset-paged rather than gathered into one
    /// unbounded JSON array when many runs are active at once.
    func activeChatIDs(account: String) throws -> Set<String> {
        try ensureOpen()
        var result: Set<String> = []
        var last = ""
        while true {
            let rows: [ChatIDRow] = try pageQuery("""
                SELECT chat_id FROM fb_runs
                WHERE account_key = \(sqlLiteral(account)) AND status IN ('queued', 'running')
                  AND chat_id > \(sqlLiteral(last))
                GROUP BY chat_id
                ORDER BY chat_id LIMIT \(Self.queryPageSize)
                """, fields: "'chat_id', chat_id", as: ChatIDRow.self)
            if rows.isEmpty { break }
            result.formUnion(rows.map(\.chatId))
            guard let next = rows.last?.chatId, rows.count == Self.queryPageSize else { break }
            last = next
        }
        return result
    }

    /// Finished runs whose receipt is due again (retry time reached, or a pre-replay
    /// `metricsVersion`), across every chat. The retry index serves the time predicate; the
    /// version predicate is checked per account row. Keyset-paged by run id.
    func dueRuns(account: String, nowMs: Int64, metricsVersion: Int) throws -> [FreebuffHostedCachedRun] {
        try ensureOpen()
        var result: [FreebuffHostedCachedRun] = []
        var last = ""
        while true {
            let rows: [RunRow] = try pageQuery("""
                SELECT \(Self.runColumns) FROM fb_runs
                WHERE account_key = \(sqlLiteral(account)) AND run_id > \(sqlLiteral(last))
                  AND ((retry_after_ms IS NOT NULL AND retry_after_ms <= \(nowMs))
                       OR metrics_version IS NULL OR metrics_version != \(metricsVersion))
                ORDER BY run_id LIMIT \(Self.queryPageSize)
                """, fields: Self.runObjectFields, as: RunRow.self)
            if rows.isEmpty { break }
            result.append(contentsOf: rows.map { $0.cachedRun })
            guard let next = rows.last?.runId, rows.count == Self.queryPageSize else { break }
            last = next
        }
        return result
    }

    /// Previous copies of the given runs for one account, in one indexed query per
    /// `queryPageSize`-id chunk (`run_id IN (...)` against the primary key) — one store open
    /// per chunk instead of one per run when a changed chat lists many candidate runs.
    func runs(account: String, runIDs: [String]) throws -> [String: FreebuffHostedCachedRun] {
        guard !runIDs.isEmpty else { return [:] }
        try ensureOpen()
        var result: [String: FreebuffHostedCachedRun] = [:]
        for chunk in runIDs.chunked(into: Self.queryPageSize) {
            let ids = chunk.map(sqlLiteral).joined(separator: ", ")
            let rows: [RunRow] = try pageQuery("""
                SELECT \(Self.runColumns) FROM fb_runs
                WHERE account_key = \(sqlLiteral(account)) AND run_id IN (\(ids))
                ORDER BY run_id
                """, fields: Self.runObjectFields, as: RunRow.self)
            for row in rows { result[row.runId] = row.cachedRun }
        }
        return result
    }

    // MARK: - Receipts

    /// Every receipt stored for the account, in run-id order (the old cache sorted by receipt id,
    /// which is `"cloud:" + run_id`, so the order is identical). Keyset-paged: each query returns
    /// at most `queryPageSize` rows as one JSON value. Pages are separate connections, so the
    /// paging is bracketed by per-account revision reads: if a writer committed between pages
    /// the snapshot is discarded and re-read, up to `receiptConsistencyAttempts` attempts.
    func receipts(account: String) throws -> [FreebuffUsageReceipt] {
        try ensureOpen()
        for attempt in 0..<Self.receiptConsistencyAttempts {
            let revisionBefore = try runRevision(account: account)
            var result: [FreebuffUsageReceipt] = []
            var last = ""
            while true {
                let rows: [RunRow] = try pageQuery("""
                    SELECT \(Self.runColumns) FROM fb_runs
                    WHERE account_key = \(sqlLiteral(account)) AND run_id > \(sqlLiteral(last))
                      AND receipt_metrics IS NOT NULL
                    ORDER BY run_id LIMIT \(Self.queryPageSize)
                    """, fields: Self.runObjectFields, as: RunRow.self)
                if rows.isEmpty { break }
                result.append(contentsOf: rows.compactMap { $0.receipt })
                guard let next = rows.last?.runId, rows.count == Self.queryPageSize else { break }
                last = next
            }
            if try runRevision(account: account) == revisionBefore { return result }
            if attempt + 1 < Self.receiptConsistencyAttempts {
                let backoff = 0.025 * Double(attempt + 1) * Double(attempt + 1) * retryBackoffScale
                if backoff > 0 { Thread.sleep(forTimeInterval: backoff) }
            }
        }
        AppLog.warn(LogTag.auth("freebuff"), "hosted receipts changed during every paging attempt; treating the read as temporarily unavailable")
        throw ReadError.changingReceipts
    }

    // MARK: - Incremental writes

    /// Applies one chat update: deletes excluded runs, upserts freshly read runs, and — only when
    /// the chat read fully succeeded — advances its stored revision. Chunked into short
    /// `BEGIN IMMEDIATE` transactions of at most `upsertsPerTransaction` runs; a failure mid-apply
    /// leaves earlier chunks committed and the revision unadvanced, so the next pass re-reads the
    /// chat and converges. Excluded-run tombstones and deletes and the revision mark land in the
    /// last chunk's transaction. Chunks that mutate `fb_runs` also bump the account run revision
    /// in their own commit, so a concurrent `receipts(account:)` reader can detect the change
    /// (see there); a chat-revision-only write does not needlessly invalidate receipt readers.
    /// No network happens inside these transactions: the caller hands over runs it has already
    /// fetched.
    func apply(account: String, generation: Int64, excludedRunIDs: [String],
               runs: [FreebuffHostedCachedRun], advanceChat: (chatID: String, updatedAt: String)?) throws {
        guard !excludedRunIDs.isEmpty || !runs.isEmpty || advanceChat != nil else { return }
        try ensureOpen()
        let chunks = runs.chunked(into: Self.upsertsPerTransaction)
        let batches = chunks.isEmpty ? [[]] : chunks
        for (index, chunk) in batches.enumerated() {
            let isLast = index == batches.count - 1
            var statements = [beginWrite(account: account, generation: generation)]
            if isLast {
                for deleteChunk in excludedRunIDs.chunked(into: Self.idsPerDelete) {
                    let ids = deleteChunk.map(sqlLiteral).joined(separator: ", ")
                    let tombstones = deleteChunk.map { runID in
                        "(\(sqlLiteral(account)), \(sqlLiteral(runID)), \(generation))"
                    }.joined(separator: ",\n")
                    statements.append("""
                        INSERT INTO fb_tombstones(account_key, run_id, generation) VALUES \(tombstones)
                          ON CONFLICT(account_key, run_id) DO UPDATE SET generation = excluded.generation
                          WHERE excluded.generation >= fb_tombstones.generation;
                        DELETE FROM fb_runs WHERE account_key = \(sqlLiteral(account)) AND generation <= \(generation)
                          AND run_id IN (\(ids));
                        """)
                }
            }
            if !chunk.isEmpty {
                statements.append(Self.upsertRunsSQL(account: account, generation: generation, runs: chunk))
                let ids = chunk.map { sqlLiteral($0.run.id) }.joined(separator: ", ")
                statements.append("""
                    DELETE FROM fb_tombstones WHERE account_key = \(sqlLiteral(account))
                      AND generation <= \(generation) AND run_id IN (\(ids));
                    """)
            }
            if isLast, let advanceChat {
                statements.append("""
                    INSERT INTO fb_chats(account_key, chat_id, updated_at, generation)
                    VALUES(\(sqlLiteral(account)), \(sqlLiteral(advanceChat.chatID)), \(sqlLiteral(advanceChat.updatedAt)), \(generation))
                    ON CONFLICT(account_key, chat_id) DO UPDATE
                      SET updated_at = excluded.updated_at, generation = excluded.generation
                      WHERE excluded.generation >= fb_chats.generation;
                    """)
            }
            if !chunk.isEmpty || (isLast && !excludedRunIDs.isEmpty) {
                statements.append(revisionBumpSQL(account: account))
            }
            statements.append("COMMIT;")
            try execute(statements.joined(separator: "\n"))
        }
    }

    /// One fenced multi-row upsert. Each row is a `SELECT ... WHERE NOT EXISTS` arm so a run
    /// with a newer tombstone for this account is skipped inside the same `BEGIN IMMEDIATE`
    /// transaction that writes the others — checking in Swift first would race another writer.
    /// Rows that do land clear their (now superseded) tombstones in `apply`.
    private static func upsertRunsSQL(account: String, generation: Int64,
                                      runs: [FreebuffHostedCachedRun]) -> String {
        func lit(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
        }
        let selects = runs.map { run in
            let tuple = run.valuesSQL(account: account, generation: generation)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let inner = String(tuple.dropFirst().dropLast())
            return """
                SELECT \(inner) WHERE NOT EXISTS (
                  SELECT 1 FROM fb_tombstones
                  WHERE account_key = \(lit(account)) AND run_id = \(lit(run.run.id)) AND generation > \(generation))
                """
        }.joined(separator: "\nUNION ALL\n")
        return """
            INSERT INTO fb_runs(account_key, run_id, chat_id, status, model, agent, created_at, finished_at,
              event_ms, cursor, metrics_version, retry_after_ms, receipt_metrics, receipt_ts_ms, generation)
            \(selects)
            ON CONFLICT(account_key, run_id) DO UPDATE SET
              chat_id = excluded.chat_id, status = excluded.status, model = excluded.model, agent = excluded.agent,
              created_at = excluded.created_at, finished_at = excluded.finished_at, event_ms = excluded.event_ms,
              cursor = excluded.cursor, metrics_version = excluded.metrics_version,
              retry_after_ms = excluded.retry_after_ms, receipt_metrics = excluded.receipt_metrics,
              receipt_ts_ms = excluded.receipt_ts_ms, generation = excluded.generation
            WHERE excluded.generation >= fb_runs.generation;
            """
    }

    // MARK: - Legacy JSON migration and fallback

    /// Imports the legacy JSON cache in one transaction, at most once per store (`fb_meta` flag).
    /// Rows keep generation 0, so the first real scan's writes (generation >= 1) always win over
    /// migrated copies. `INSERT OR IGNORE` makes a concurrent migrator in another process converge
    /// on the same rows instead of failing. Returns true when this call performed the migration.
    /// On any failure the transaction rolls back and the JSON file is untouched, so the caller can
    /// keep serving last-good receipts from it.
    @discardableResult
    func migrateIfNeeded(legacyURL: URL?) throws -> Bool {
        try ensureOpen()
        lock.lock()
        let alreadyMigrated = (try? query( """
            SELECT value FROM fb_meta WHERE key = 'legacy_migrated_v1';
            """)) != nil
        lock.unlock()
        guard !alreadyMigrated else { return false }
        guard let legacyURL, FileManager.default.fileExists(atPath: legacyURL.path) else { return false }
        let legacy = try Self.decodeLegacy(url: legacyURL)
        var statements = ["PRAGMA synchronous=NORMAL;\nBEGIN IMMEDIATE;"]
        statements.append("""
            INSERT OR IGNORE INTO fb_accounts(account_key, window_version, generation)
            VALUES(\(sqlLiteral(legacy.accountKey)), \(legacy.windowVersion.map(String.init) ?? "NULL"), 0);
            """)
        if !legacy.chats.isEmpty {
            let values = legacy.chats.map { chatID, updatedAt in
                "(\(sqlLiteral(legacy.accountKey)), \(sqlLiteral(chatID)), \(sqlLiteral(updatedAt)), 0)"
            }.joined(separator: ",\n")
            statements.append("INSERT OR IGNORE INTO fb_chats(account_key, chat_id, updated_at, generation) VALUES \(values);")
        }
        if !legacy.runs.isEmpty {
            let values = legacy.runs.values.map { $0.valuesSQL(account: legacy.accountKey, generation: 0) }
                .joined(separator: ",\n")
            statements.append("""
                INSERT OR IGNORE INTO fb_runs(account_key, run_id, chat_id, status, model, agent, created_at, finished_at,
                  event_ms, cursor, metrics_version, retry_after_ms, receipt_metrics, receipt_ts_ms, generation)
                VALUES \(values);
                """)
        }
        // A tombstone left by a scan that ran after an earlier failed migration outranks the
        // generation-0 migrated copies; drop any migrated row it fences, in the same transaction.
        statements.append("""
            DELETE FROM fb_runs WHERE account_key = \(sqlLiteral(legacy.accountKey)) AND generation = 0
              AND EXISTS (SELECT 1 FROM fb_tombstones t
                WHERE t.account_key = fb_runs.account_key AND t.run_id = fb_runs.run_id AND t.generation > 0);
            """)
        statements.append(revisionBumpSQL(account: legacy.accountKey))
        statements.append("INSERT OR IGNORE INTO fb_meta(key, value) VALUES('legacy_migrated_v1', '1');")
        statements.append("COMMIT;")
        try execute(statements.joined(separator: "\n"))
        return true
    }

    static func decodeLegacy(url: URL) throws -> FreebuffHostedLegacyCache {
        let data = try Data(contentsOf: url)
        guard data.count <= maximumLegacyCacheBytes else { throw FreebuffUsageError.invalidResponse }
        return try autoreleasepool { try JSONDecoder().decode(FreebuffHostedLegacyCache.self, from: data) }
    }

    /// Receipts decoded straight from the legacy JSON file — the last-good fallback used only when
    /// the SQLite store cannot be opened or migration failed. Bounded by the legacy file size cap.
    static func legacyReceipts(url: URL?, account: String) -> [FreebuffUsageReceipt] {
        guard let url, let legacy = try? decodeLegacy(url: url), legacy.accountKey == account else { return [] }
        return legacy.runs.values.compactMap(\.receipt).sorted { $0.id < $1.id }
    }

    // MARK: - Query plumbing

    private struct RevisionRow: Decodable {
        var chatId: String
        var updatedAt: String
        private enum CodingKeys: String, CodingKey { case chatId = "chat_id", updatedAt = "updated_at" }
    }

    private struct ChatIDRow: Decodable {
        var chatId: String
        private enum CodingKeys: String, CodingKey { case chatId = "chat_id" }
    }

    private struct RunRow: Decodable {
        var runId: String
        var chatId: String
        var status: String
        var model: String?
        var agent: String?
        var createdAt: String
        var finishedAt: String?
        var cursor: String?
        var metricsVersion: Int?
        var retryAfterMs: Double?
        var receiptMetrics: String?
        var receiptTsMs: Double?

        private enum CodingKeys: String, CodingKey {
            case runId = "run_id", chatId = "chat_id", status, model, agent
            case createdAt = "created_at", finishedAt = "finished_at", cursor
            case metricsVersion = "metrics_version", retryAfterMs = "retry_after_ms"
            case receiptMetrics = "receipt_metrics", receiptTsMs = "receipt_ts_ms"
        }

        var cachedRun: FreebuffHostedCachedRun {
            FreebuffHostedCachedRun(
                run: FreebuffHostedRun(id: runId, chatId: chatId, status: status, model: model,
                                       agent: agent, createdAt: createdAt, finishedAt: finishedAt),
                cursor: cursor,
                receipt: receipt,
                metricsVersion: metricsVersion,
                retryAfter: retryAfterMs.map { Date(timeIntervalSince1970: $0 / 1_000) }
            )
        }

        /// The receipt with the run's current model and status stamped on, matching the old
        /// cache's `receipts(_:)` projection exactly.
        var receipt: FreebuffUsageReceipt? {
            guard let receiptMetrics, let receiptTsMs, receiptTsMs.isFinite else { return nil }
            return FreebuffUsageReceipt(
                id: "cloud:" + runId, timestampMs: receiptTsMs, metricsJSON: receiptMetrics,
                model: model, runStatus: status)
        }
    }

    private static let runColumns = """
        run_id, chat_id, status, model, agent, created_at, finished_at, cursor,
        metrics_version, retry_after_ms, receipt_metrics, receipt_ts_ms
        """

    private static let runObjectFields = """
        'run_id', run_id, 'chat_id', chat_id, 'status', status, 'model', model, 'agent', agent,
        'created_at', created_at, 'finished_at', finished_at, 'cursor', cursor,
        'metrics_version', metrics_version, 'retry_after_ms', retry_after_ms,
        'receipt_metrics', receipt_metrics, 'receipt_ts_ms', receipt_ts_ms
        """

    /// One keyset page as a `json_group_array` value. The outer aggregate collects the page the
    /// ordered subquery selected; page membership is defined by the subquery's ORDER BY + LIMIT,
    /// so aggregate row order cannot skip or repeat rows across pages.
    private func pageQuery<T: Decodable>(_ select: String, fields: String, as type: T.Type) throws -> [T] {
        guard let text = try query( """
            SELECT COALESCE(json_group_array(json_object(\(fields))), '[]')
            FROM (\(select));
            """) else { return [] }
        return try JSONDecoder().decode([T].self, from: Data(text.utf8))
    }

    // MARK: - Execution with busy retry

    /// Runs one read query, retrying only transient open/lock races. The engine opens this WAL
    /// database read-only per query; if a writer in another (or the same) process creates or
    /// checkpoints the `-wal` file mid-open, the open fails with "database is locked" or the
    /// engine's "SQLite source changed while opening" guard instead of seeing a snapshot.
    /// Re-opening after a short pause lands once the writer settles, and reads are idempotent,
    /// so retrying the whole query is safe. Every other failure surfaces immediately.
    private func query(_ sql: String) throws -> String? {
        var lastError: Error?
        for attempt in 0..<5 {
            do {
                return try sqlite.queryValue(path: path, sql: sql)
            } catch let error as SQLiteError {
                lastError = error
                guard case .queryFailed(let message) = error, Self.isTransient(message), attempt < 4 else { break }
                let backoff = 0.025 * Double(attempt + 1) * retryBackoffScale
                if backoff > 0 { Thread.sleep(forTimeInterval: backoff) }
            } catch {
                throw error
            }
        }
        if let lastError { throw lastError }
        return nil
    }

    private static func isTransient(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("locked") || lowered.contains("busy")
            || lowered.contains("changed while opening")
    }

    /// Executes one batch, retrying only lock/busy contention (the app and `quotabar-cli` share
    /// this file; the engine's per-open busy timeout is short). The batches are idempotent, and a
    /// failed transaction rolls back when its short-lived connection closes, so retrying the whole
    /// batch cannot duplicate rows. Every other failure surfaces immediately.
    private func execute(_ sql: String) throws {
        var lastError: Error?
        for attempt in 0..<5 {
            do {
                try sqlite.execute(path: path, sql: sql)
                return
            } catch let error as SQLiteError {
                lastError = error
                guard case .queryFailed(let message) = error,
                      Self.isTransient(message),
                      attempt < 4 else { break }
                let backoff = 0.05 * Double(attempt + 1) * retryBackoffScale
                if backoff > 0 { Thread.sleep(forTimeInterval: backoff) }
            } catch {
                throw error
            }
        }
        if let lastError { throw lastError }
    }

    // MARK: - SQL literals

    private func sqlLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    private func sqlLiteral(_ value: String?) -> String {
        value.map(sqlLiteral) ?? "NULL"
    }
}
