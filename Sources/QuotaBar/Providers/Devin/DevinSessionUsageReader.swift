import Foundation
import SQLite3

/// Reads per-call token usage from the Devin CLI's local session database
/// (`~/.local/share/devin/cli/sessions.db`). Each metered assistant `message_nodes` row carries
/// `metadata.metrics` token counters; the CLI writes a fresh assistant row as a response streams,
/// so rows are deduplicated by `metadata.request_id` keeping the newest copy. Reads stay read-only
/// and never touch prompt or tool content.
///
/// The database holds every prompt and tool output, so it grows to gigabytes; re-extracting every
/// row on each pass cost seconds of CPU. `message_nodes.row_id` is `AUTOINCREMENT`, so a row
/// written later always has a larger id. The reader keeps a checkpoint (see
/// `DevinSessionUsageCheckpoint`) and reads only rows above its `maxRowID`. Before trusting the
/// checkpoint it checks that no older row was deleted: inside one read transaction the table's row
/// count must equal the checkpoint's count plus the new rows. A changed database file, a changed
/// schema, a table without `AUTOINCREMENT`, or a checkpoint older than a day all fall back to a
/// complete read.
struct DevinSessionUsageReader {
    typealias Entry = DevinTranscriptUsageScanner.Entry
    typealias FileStamp = DevinSessionUsageCheckpoint.FileStamp

    /// A complete re-read at least this often catches rewrites the append-only check cannot see.
    static let fullReadInterval: TimeInterval = 24 * 60 * 60

    private let store: DevinSessionUsageCheckpointStore?
    private let now: @Sendable () -> Date
    private var checkpoint: DevinSessionUsageCheckpoint?
    private var loadedPersistedCheckpoint = false
    private var cachedEntries: (checkpoint: DevinSessionUsageCheckpoint, entries: [Entry])?

    init(store: DevinSessionUsageCheckpointStore? = nil, now: @escaping @Sendable () -> Date = Date.init) {
        self.store = store
        self.now = now
    }

    /// One row per metered assistant call above `?1`: `request_id` partitions the streamed copies
    /// and `copy_rank = 1` keeps the newest `row_id`. Token counters arrive as JSON values, so each
    /// count column is paired with a `json_type` column four positions later.
    ///
    /// `fields` pulls every needed path out of `chat_message` in ONE parse (a multi-path
    /// `json_extract` yields a JSON array whose missing paths come back as `null` elements), then
    /// the metered CTE unpacks them from that small array — instead of re-parsing the whole
    /// document once per column and once per WHERE clause. The `row_id > ?1` bound is a range on
    /// the table's primary key, so an incremental read touches only the new rows.
    static let query = """
    WITH extracted AS MATERIALIZED (
        SELECT row_id, created_at,
               json_extract(chat_message,
                   '$.role', '$.metadata.request_id', '$.metadata.created_at',
                   '$.metadata.generation_model', '$.metadata.metrics') AS fields
        FROM message_nodes
        WHERE row_id > ?1
    ), metered AS MATERIALIZED (
        SELECT row_id, created_at,
               json_extract(fields, '$[1]') AS request_id,
               json_extract(fields, '$[2]') AS generated_at,
               json_extract(fields, '$[3]') AS model,
               json_extract(fields, '$[4]') AS metrics
        FROM extracted
        WHERE json_extract(fields, '$[0]') = 'assistant'
          AND json_type(fields, '$[4]') = 'object'
          AND (json_type(fields, '$[4].input_tokens') IS NOT NULL
            OR json_type(fields, '$[4].output_tokens') IS NOT NULL)
    ), unique_calls AS (
        SELECT *, row_number() OVER (PARTITION BY request_id,
            CASE WHEN request_id IS NULL OR request_id = '' THEN row_id ELSE 0 END ORDER BY row_id DESC) AS copy_rank
        FROM metered
    )
    SELECT created_at, generated_at, model, json_extract(metrics, '$.input_tokens'),
           json_extract(metrics, '$.output_tokens'), json_extract(metrics, '$.cache_read_tokens'),
           json_extract(metrics, '$.cache_creation_tokens'), json_type(metrics, '$.input_tokens'),
           json_type(metrics, '$.output_tokens'), json_type(metrics, '$.cache_read_tokens'),
           json_type(metrics, '$.cache_creation_tokens'), row_id, request_id
    FROM unique_calls WHERE copy_rank = 1
    """

    /// The metered entries for the database at `url`. Unchanged database and WAL stamps reuse the
    /// checkpoint without opening SQLite; otherwise only rows added since the checkpoint are read.
    /// A missing database is a complete empty result; a failed read throws so the caller keeps its
    /// last-good history, and the checkpoint stays where it was.
    mutating func entries(at url: URL) throws -> [Entry] {
        guard let before = try Self.revision(at: url) else {
            checkpoint = nil
            cachedEntries = nil
            return []
        }
        if !loadedPersistedCheckpoint {
            loadedPersistedCheckpoint = true
            if checkpoint == nil { checkpoint = store?.load() }
        }
        let currentTime = now()
        if let checkpoint, checkpoint.revision == before, !checkpoint.needsFullRead(at: currentTime) {
            return entries(for: checkpoint)
        }
        var (next, immutable) = try Self.read(
            url.path, from: checkpoint, databaseInode: before[0]?.inode, now: currentTime
        )
        // The read is one consistent snapshot. Claim the file stamps only when nothing moved during
        // it, so a write that landed mid-read is picked up incrementally next time.
        let after = try Self.revision(at: url)
        // An immutable read takes no locks, so it is only a snapshot if the main file stayed put (a
        // writer that reopened the database writes to a new `-wal` first, which is fine).
        if immutable, after?.first != before.first {
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
        next.revision = after == before ? before : []
        if next != checkpoint {
            checkpoint = next
            store?.save(next)
        }
        return entries(for: next)
    }

    private mutating func entries(for checkpoint: DevinSessionUsageCheckpoint) -> [Entry] {
        if let cachedEntries, cachedEntries.checkpoint.calls == checkpoint.calls {
            return cachedEntries.entries
        }
        let entries = checkpoint.meteredEntries
        cachedEntries = (checkpoint, entries)
        return entries
    }

    /// `[database, wal]` stamps; nil overall only when the database itself is absent. A missing WAL
    /// file is a nil stamp, not an error — the log simply has not been created yet.
    static func revision(at url: URL) throws -> [FileStamp?]? {
        let path = url.path
        guard let database = try fileStamp(atPath: path) else { return nil }
        return [database, try fileStamp(atPath: path + "-wal")]
    }

    private static func fileStamp(atPath path: String) throws -> FileStamp? {
        var info = stat()
        guard stat(path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
        return FileStamp(
            inode: UInt64(info.st_ino),
            modifiedNanoseconds: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec),
            size: Int64(info.st_size)
        )
    }

    /// Reads the database in one transaction. With a usable `prior` checkpoint only rows above its
    /// `maxRowID` are extracted and merged; otherwise every row is read. `immutable` reports that
    /// the database was opened without locks (see `openSnapshot`).
    private static func read(
        _ path: String,
        from prior: DevinSessionUsageCheckpoint?,
        databaseInode: UInt64?,
        now: Date
    ) throws -> (checkpoint: DevinSessionUsageCheckpoint, immutable: Bool) {
        // One read transaction: the count check and the row read see the same snapshot.
        let (database, immutable) = try openSnapshot(path)
        defer { sqlite3_close(database) }
        defer { sqlite3_exec(database, "COMMIT", nil, nil, nil) }

        let schemaVersion = try int64(database, "PRAGMA schema_version")
        let appendOnly = try usesAutoincrement(database)
        let rowCount = try int64(database, "SELECT count(*) FROM message_nodes")
        let maxRowID = try int64(database, "SELECT coalesce(max(row_id), 0) FROM message_nodes")

        var base: DevinSessionUsageCheckpoint?
        if appendOnly, let prior, let databaseInode,
           prior.databaseInode == databaseInode,
           prior.schemaVersion == schemaVersion,
           !prior.needsFullRead(at: now),
           maxRowID >= prior.maxRowID {
            let added = try int64(
                database, "SELECT count(*) FROM message_nodes WHERE row_id > ?1", bind: prior.maxRowID
            )
            // Rows at or below the checkpoint only ever disappear (AUTOINCREMENT never reuses an
            // id), so an unchanged older count proves the checkpoint still describes them.
            if rowCount - added == prior.rowCount { base = prior }
        }

        var calls = base?.calls ?? [:]
        let lowerBound = base?.maxRowID ?? Int64.min
        if base == nil || maxRowID > lowerBound {
            try readCalls(database, above: lowerBound, into: &calls)
        }
        let checkpoint = DevinSessionUsageCheckpoint(
            revision: [],
            databaseInode: appendOnly ? (databaseInode ?? 0) : 0,
            schemaVersion: appendOnly ? schemaVersion : -1,
            maxRowID: maxRowID,
            rowCount: rowCount,
            fullReadAt: base?.fullReadAt ?? now,
            calls: calls
        )
        return (checkpoint, immutable)
    }

    /// Opens `path` read-only with a read transaction already started.
    ///
    /// The CLI keeps the database in WAL mode and removes `-wal` and `-shm` when it closes it. A
    /// read-only connection cannot create the `-shm` index, so it cannot open a closed database at
    /// all (SQLITE_CANTOPEN) and history failed whenever Devin was not running. With no `-wal`, the
    /// main file holds every committed row, so that one case opens it `immutable`: no locks, and no
    /// files created beside Devin's database. The caller rejects the read if the main file moved.
    private static func openSnapshot(_ path: String) throws -> (database: OpaquePointer, immutable: Bool) {
        if let database = try open(path, immutable: false) { return (database, false) }
        let manager = FileManager.default
        guard !manager.fileExists(atPath: path + "-wal"),
              !manager.fileExists(atPath: path + "-shm"),
              let database = try open(path, immutable: true)
        else {
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
        return (database, true)
    }

    /// Nil when SQLite reports SQLITE_CANTOPEN; a missing WAL index only surfaces at the first read.
    private static func open(_ path: String, immutable: Bool) throws -> OpaquePointer? {
        var database: OpaquePointer?
        let name = immutable ? URL(fileURLWithPath: path).absoluteString + "?immutable=1" : path
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | (immutable ? SQLITE_OPEN_URI : 0)
        let opened = sqlite3_open_v2(name, &database, flags, nil)
        guard opened == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
        sqlite3_busy_timeout(database, 250)
        guard sqlite3_exec(database, "BEGIN", nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(database, "SELECT 1 FROM sqlite_master LIMIT 1", nil, nil, nil) == SQLITE_OK
        else {
            let code = sqlite3_errcode(database) & 0xFF
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            sqlite3_close(database)
            if code == SQLITE_CANTOPEN { return nil }
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
        return database
    }

    private static func readCalls(
        _ database: OpaquePointer,
        above lowerBound: Int64,
        into calls: inout [String: DevinSessionUsageCheckpoint.Call]
    ) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK,
              let statement
        else {
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
        sqlite3_bind_int64(statement, 1, lowerBound)
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw SQLiteError.queryFailed("Could not read Devin session usage")
            }
            try Task.checkCancellation()
            let timestamp = text(statement, 1).flatMap(OpenUsageISO8601.date(from:))
                ?? Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 0)))
            let model = text(statement, 2)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let tokens = TokenBreakdown(
                input: try count(statement, 3),
                cacheWrite5m: try count(statement, 6),
                cacheRead: try count(statement, 5),
                output: try count(statement, 4)
            )
            // The newest copy of a call replaces any older one, including a newer copy that
            // carries no tokens: it stays as a zero entry so the older copy cannot reappear.
            calls[callKey(statement)] = DevinSessionUsageCheckpoint.Call(entry: Entry(
                timestamp: timestamp,
                model: model.isEmpty ? ModelUsageEntry.unattributedModelName : model,
                tokens: tokens
            ))
        }
    }

    /// The dedup key, matching the query's partition: a non-empty `request_id` groups streamed
    /// copies (prefixed by its SQL type, since SQL keeps text and numbers apart); a missing or empty
    /// one leaves each row its own call.
    private static func callKey(_ statement: OpaquePointer) -> String {
        let rowID = sqlite3_column_int64(statement, 11)
        switch sqlite3_column_type(statement, 12) {
        case SQLITE_TEXT:
            guard let value = text(statement, 12), !value.isEmpty else { return "r:\(rowID)" }
            return "t:" + value
        case SQLITE_INTEGER:
            return "i:\(sqlite3_column_int64(statement, 12))"
        case SQLITE_FLOAT:
            return "f:\(sqlite3_column_double(statement, 12).bitPattern)"
        default:
            return "r:\(rowID)"
        }
    }

    /// True when `message_nodes` is declared `AUTOINCREMENT`, the guarantee incremental reads need.
    private static func usesAutoincrement(_ database: OpaquePointer) throws -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(
            database,
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'message_nodes'",
            -1, &statement, nil
        ) == SQLITE_OK, let statement else {
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return text(statement, 0)?.uppercased().contains("AUTOINCREMENT") ?? false
        case SQLITE_DONE:
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        default:
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
    }

    private static func int64(_ database: OpaquePointer, _ sql: String, bind value: Int64? = nil) throws -> Int64 {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
        if let value { sqlite3_bind_int64(statement, 1, value) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
        return sqlite3_column_int64(statement, 0)
    }

    /// Column text only when SQLite reports a TEXT value; numbers, JSON nulls, and SQL NULLs read nil.
    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
              let bytes = sqlite3_column_text(statement, column)
        else { return nil }
        return String(cString: bytes)
    }

    /// One token counter. The paired `json_type` column (four positions later in the SELECT) must
    /// be missing or JSON null — both read as zero — or "integer"; any other JSON type means the
    /// stored metrics are damaged and the whole read fails so the caller keeps last-good history.
    /// The integer itself must be a plausible non-negative count.
    private static func count(_ statement: OpaquePointer, _ column: Int32) throws -> Int {
        guard let type = text(statement, column + 4), type != "null" else { return 0 }
        guard type == "integer" else {
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
        let value = sqlite3_column_int64(statement, column)
        guard value >= 0, value <= 1_000_000_000_000_000 else {
            throw SQLiteError.queryFailed("Could not read Devin session usage")
        }
        return Int(value)
    }
}
