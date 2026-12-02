import Foundation
import SQLite3
import XCTest
@testable import QuotaBar

final class FreebuffDesktopAccountingCacheTests: XCTestCase {
    private final class ObservedSQLite: SQLiteAccessing, @unchecked Sendable {
        var queries = 0
        var decodes = 0
        private let sqlite = NativeSQLiteAccessor(
            allowsReadWriteFallback: false, queryMemoryMapBytes: 2 * 1_024 * 1_024 * 1_024
        )

        func queryValue(path: String, sql: String) throws -> String? {
            queries += 1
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
        XCTAssertEqual(titleOnly.queries, 1)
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
        XCTAssertEqual(edited.queries, 1)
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
}
