import Foundation
import SQLite3
import XCTest
@testable import QuotaBar

final class FreebuffDesktopAccountingCacheTests: XCTestCase {
    private final class ObservedSQLite: SQLiteAccessing, @unchecked Sendable {
        var queries = 0
        var probeQueries = 0
        var fullQueries = 0
        var decodes = 0
        private let sqlite = NativeSQLiteAccessor(
            allowsReadWriteFallback: false, queryMemoryMapBytes: 2 * 1_024 * 1_024 * 1_024
        )

        func queryValue(path: String, sql: String) throws -> String? {
            queries += 1
            if sql.contains("sha3_agg(") { probeQueries += 1 }
            if sql.contains("json_group_array(") { fullQueries += 1 }
            return try sqlite.queryValue(path: path, sql: sql)
        }

        func execute(path: String, sql: String) throws { XCTFail("Accounting must be read-only") }

        func scanner(path: String, cache: URL?) -> FreebuffDesktopUsageScanner {
            FreebuffDesktopUsageScanner(
                sqlite: self, databasePaths: { [path] }, parseMetrics: { [self] text in
                    decodes += 1
                    return ProviderParse.jsonObject(Data(text.utf8))
                }, accountingCacheDirectory: cache
            )
        }
    }

    func testFingerprintsAcrossWorkersTrackWALCommitsEditsDeletesAndReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("desktop-v2.db").path
        let cache = root.appendingPathComponent("cache")
        let now = TestLocalInstant.date(2026, 11, 10, 9)
        let stamp = Int64(now.timeIntervalSince1970 * 1000)
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        func write(_ sql: String) throws {
            guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else {
                throw SQLiteError.queryFailed(String(cString: sqlite3_errmsg(writer)))
            }
        }
        try write("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE threads(id TEXT PRIMARY KEY, harness_id TEXT, model TEXT, world_snapshot TEXT, title TEXT);
            CREATE TABLE messages(seq INTEGER PRIMARY KEY, thread_id TEXT, request_id TEXT, role TEXT, ts INTEGER,
                                  metrics_json TEXT);
            CREATE TABLE auto_run_decision_receipts(id TEXT, thread_id TEXT, created_at INTEGER, manager_json TEXT);
            INSERT INTO threads VALUES ('t', 'codebuff', 'vendor/model', '{}', 'Before');
            INSERT INTO messages VALUES
                (1, 't', NULL, 'assistant', \(stamp), '{"usage":{"inputTokens":10,"outputTokens":1}}'),
                (2, 't', NULL, 'assistant', \(stamp + 5000), '{"usage":{"inputTokens":20,"outputTokens":2}}');
            """)
        let first = ObservedSQLite()
        let initial = try await first.scanner(path: path, cache: cache).scan(now: now)
        XCTAssertEqual(first.queries, 1)
        XCTAssertEqual(first.decodes, 2)
        XCTAssertEqual(initial?.usage.series.daily.first?.totalTokens, 11)

        let unchanged = ObservedSQLite()
        let warm = try await unchanged.scanner(path: path, cache: cache).scan(now: now)
        XCTAssertEqual(warm, initial)
        XCTAssertEqual(unchanged.queries, 0)
        XCTAssertEqual(unchanged.decodes, 0)

        try write("UPDATE threads SET title = 'A title does not affect receipts'")
        let titleOnly = ObservedSQLite()
        let afterTitle = try await titleOnly.scanner(path: path, cache: cache).scan(now: now)
        XCTAssertEqual(afterTitle, initial)
        XCTAssertEqual(titleOnly.queries, 2, "the first changed-source scan probes, rereads to verify the projection, and stores the fingerprint")
        XCTAssertEqual(titleOnly.decodes, 0)

        let later = now.addingTimeInterval(6)
        let future = ObservedSQLite()
        let afterTime = try await future.scanner(path: path, cache: cache).scan(now: later)
        XCTAssertEqual(future.queries, 0)
        XCTAssertEqual(future.decodes, 0)
        XCTAssertEqual(afterTime?.usage.series.daily.first?.totalTokens, 33)

        try write("""
            UPDATE messages SET metrics_json='{"usage":{"inputTokens":99,"outputTokens":2}}' WHERE seq=1;
            """)
        let edited = ObservedSQLite()
        let afterEdit = try await edited.scanner(path: path, cache: cache).scan(now: later)
        XCTAssertEqual(edited.queries, 2, "the fingerprint probe detects the same-length edit, then one full reread follows")
        XCTAssertEqual(edited.decodes, 1)
        XCTAssertEqual(afterEdit?.usage.series.daily.first?.totalTokens, 123)

        try write("DELETE FROM messages WHERE seq=2")
        let deleted = ObservedSQLite()
        let afterDelete = try await deleted.scanner(path: path, cache: cache).scan(now: later)
        XCTAssertEqual(deleted.decodes, 0)
        XCTAssertEqual(afterDelete?.usage.series.daily.first?.totalTokens, 101)
        let cold = try await ObservedSQLite().scanner(path: path, cache: nil).scan(now: later)
        XCTAssertEqual(afterDelete, cold)

        let original = try XCTUnwrap(FreebuffDesktopUsageScanner.Revision.read(path: path))
        let copy = root.appendingPathComponent("replacement.db")
        try FileManager.default.copyItem(atPath: path, toPath: copy.path)
        let replacement = try XCTUnwrap(FreebuffDesktopUsageScanner.Revision.read(path: copy.path))
        XCTAssertEqual(original.size, replacement.size)
        XCTAssertNotEqual(original.inode, replacement.inode)
    }

    /// A large project's ordinary WAL traffic (title edits, user messages, snapshot churn from
    /// each turn) must not re-read its whole receipt history: the in-SQLite fingerprint proves
    /// the accounting rows unchanged and reuses the derived turns. A same-length metrics edit
    /// and a delete still land exactly, with only the edited receipt re-decoded.
    func testUnrelatedWALWritesReuseDerivedTurnsViaFingerprintProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("desktop-v2.db").path
        let cache = root.appendingPathComponent("cache")
        let now = TestLocalInstant.date(2026, 11, 10, 9)
        let stamp = Int64(now.timeIntervalSince1970 * 1000)
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        func write(_ sql: String) throws {
            guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else {
                throw SQLiteError.queryFailed(String(cString: sqlite3_errmsg(writer)))
            }
        }
        var seed = """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE threads(id TEXT PRIMARY KEY, harness_id TEXT, model TEXT, world_snapshot TEXT, title TEXT);
            CREATE TABLE messages(seq INTEGER PRIMARY KEY, thread_id TEXT, request_id TEXT, role TEXT, ts INTEGER,
                                  metrics_json TEXT);
            CREATE TABLE auto_run_decision_receipts(id INTEGER, thread_id TEXT, created_at INTEGER, manager_json TEXT, updated_at INTEGER);
            INSERT INTO threads VALUES ('t', 'codebuff', 'vendor/model', '{"turn":0}', 'Before');
            BEGIN;
            """
        // 2,000 assistant turns at 11 tokens and 200 manager receipts at 6 tokens.
        for seq in 1...2_000 {
            seed += "INSERT INTO messages VALUES (\(seq), 't', NULL, 'assistant', \(stamp + Int64(seq) * 1000), '{\"usage\":{\"inputTokens\":10,\"outputTokens\":1}}');\n"
        }
        for id in 1_000..<1_200 {
            seed += "INSERT INTO auto_run_decision_receipts VALUES (\(id), 't', \(stamp), '{\"harnessId\":\"codebuff\",\"startedAt\":\(stamp),\"model\":\"vendor/model\",\"usage\":{\"inputTokens\":5,\"outputTokens\":1}}', \(stamp));\n"
        }
        seed += "COMMIT;"
        try write(seed)
        // Every seeded timestamp is at or before this scan instant (and on the same day).
        let scanNow = now.addingTimeInterval(3_600)
        func totalTokens(_ scan: FreebuffDesktopUsageScanner.Scan?) -> Int {
            scan?.usage.series.daily.reduce(0) { $0 + $1.totalTokens } ?? -1
        }

        let initialSQLite = ObservedSQLite()
        let initial = try await initialSQLite.scanner(path: path, cache: cache).scan(now: scanNow)
        XCTAssertEqual(initialSQLite.fullQueries, 1)
        XCTAssertEqual(initialSQLite.probeQueries, 0)
        XCTAssertEqual(initialSQLite.decodes, 2_200)
        XCTAssertEqual(totalTokens(initial), 23_200)

        // The first changed-source scan stores the fingerprint (probe + projection-verifying
        // reread); after that, unrelated WAL writes cost the probe alone.
        try write("UPDATE threads SET title = 'Renamed during chat'")
        let renamedSQLite = ObservedSQLite()
        let renamed = try await renamedSQLite.scanner(path: path, cache: cache).scan(now: scanNow)
        XCTAssertEqual(renamed, initial)
        XCTAssertEqual(renamedSQLite.decodes, 0)

        try write("""
            INSERT INTO messages VALUES (2001, 't', NULL, 'user', \(stamp + 3_000_000), 'chat text');
            INSERT INTO threads VALUES ('t2', 'codebuff', 'vendor/model', '{}', 'New thread');
            UPDATE threads SET world_snapshot = '{"turn":41}' WHERE id = 't';
            """)
        let unrelatedSQLite = ObservedSQLite()
        let unrelated = try await unrelatedSQLite.scanner(path: path, cache: cache).scan(now: scanNow)
        XCTAssertEqual(unrelated, initial)
        XCTAssertEqual(unrelatedSQLite.probeQueries, 1, "one fingerprint probe decides the changed source")
        XCTAssertEqual(unrelatedSQLite.fullQueries, 0, "the whole receipt history is not reread for unrelated WAL writes")
        XCTAssertEqual(unrelatedSQLite.decodes, 0)

        try write("UPDATE messages SET metrics_json='{\"usage\":{\"inputTokens\":19,\"outputTokens\":1}}' WHERE seq=1")
        let editedSQLite = ObservedSQLite()
        let edited = try await editedSQLite.scanner(path: path, cache: cache).scan(now: scanNow)
        XCTAssertEqual(editedSQLite.probeQueries, 1)
        XCTAssertEqual(editedSQLite.fullQueries, 1, "a detected edit rereads the projection once")
        XCTAssertEqual(editedSQLite.decodes, 1, "only the edited receipt is decoded again")
        XCTAssertEqual(totalTokens(edited), 23_209)

        try write("DELETE FROM messages WHERE seq=2000")
        let deletedSQLite = ObservedSQLite()
        let deleted = try await deletedSQLite.scanner(path: path, cache: cache).scan(now: scanNow)
        XCTAssertEqual(deletedSQLite.probeQueries, 1)
        XCTAssertEqual(deletedSQLite.fullQueries, 1)
        XCTAssertEqual(deletedSQLite.decodes, 0, "a delete needs no receipt decoding")
        XCTAssertEqual(totalTokens(deleted), 23_198)
    }

    /// One malformed `manager_json` makes SQLite's JSON functions error out the whole projection
    /// query, and one malformed `metrics_json` used to throw out of the Swift derivation — either
    /// way a single corrupt receipt removed the entire measured history. Both must degrade to a
    /// skipped row (the manager row drops out of the projection; the metrics row is counted as
    /// unreadable), on the full read and on the fingerprint probe alike.
    func testMalformedManagerAndMetricsJSONDoNotFailWholeHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("desktop-v2.db").path
        let cache = root.appendingPathComponent("cache")
        let now = TestLocalInstant.date(2026, 11, 10, 9)
        let stamp = Int64(now.timeIntervalSince1970 * 1000)
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        func write(_ sql: String) throws {
            guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else {
                throw SQLiteError.queryFailed(String(cString: sqlite3_errmsg(writer)))
            }
        }
        try write("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE threads(id TEXT PRIMARY KEY, harness_id TEXT, model TEXT, world_snapshot TEXT, title TEXT);
            CREATE TABLE messages(seq INTEGER PRIMARY KEY, thread_id TEXT, request_id TEXT, role TEXT, ts INTEGER,
                                  metrics_json TEXT);
            CREATE TABLE auto_run_decision_receipts(id INTEGER, thread_id TEXT, created_at INTEGER, manager_json TEXT, updated_at INTEGER);
            INSERT INTO threads VALUES ('t', 'codebuff', 'vendor/model', '{}', 'Before');
            INSERT INTO messages VALUES
                (1, 't', NULL, 'assistant', \(stamp), '{"usage":{"inputTokens":10,"outputTokens":1}}'),
                (2, 't', NULL, 'assistant', \(stamp + 1000), '{"usage":{"inputTokens":');
            INSERT INTO auto_run_decision_receipts VALUES
                (1, 't', \(stamp), '{"harnessId":"codebuff","startedAt":\(stamp),"model":"vendor/model","usage":{"inputTokens":5,"outputTokens":1}}', \(stamp)),
                (2, 't', \(stamp), 'not json{', \(stamp));
            """)
        func totalTokens(_ scan: FreebuffDesktopUsageScanner.Scan?) -> Int {
            scan?.usage.series.daily.reduce(0) { $0 + $1.totalTokens } ?? -1
        }

        let initial = try await FreebuffDesktopUsageScanner(
            databasePaths: { [path] }, accountingCacheDirectory: cache
        ).scan(now: now)
        XCTAssertEqual(totalTokens(initial), 17, "the good message (11) and good manager receipt (6) still count")

        // An unrelated WAL write forces the fingerprint probe on the next warm scan; the probe
        // wraps the same rows, so it must survive the malformed manager receipt too.
        try write("UPDATE threads SET title = 'Renamed during chat'")
        let probed = try await FreebuffDesktopUsageScanner(
            databasePaths: { [path] }, accountingCacheDirectory: cache
        ).scan(now: now)
        XCTAssertEqual(totalTokens(probed), 17)
        XCTAssertEqual(probed, initial)
    }
}
