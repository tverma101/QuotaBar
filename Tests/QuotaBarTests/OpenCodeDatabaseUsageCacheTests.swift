import Foundation
import SQLite3
import XCTest
import os
@testable import QuotaBar

final class OpenCodeDatabaseUsageCacheTests: XCTestCase {
    func testFreshWorkerReusesRowsAndAnchorThenSeesWALWritesAndDeletions() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: directory, resultingItemURL: nil) }
        let path = directory.appendingPathComponent("opencode.db").path
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &writer), SQLITE_OK)
        let db = try XCTUnwrap(writer)
        defer { sqlite3_close(db) }
        try execute("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE message(id TEXT PRIMARY KEY, time_created INTEGER, data TEXT);
            """, db: db)

        let now = TestLocalInstant.date(2026, 11, 20, 12)
        let timestamp = Int(now.timeIntervalSince1970 * 1_000) - 1_000
        let message = #"{"role":"assistant","providerID":"opencode-go","modelID":"fixture","tokens":{"input":1,"output":2},"cost":0.30}"#
        try execute("INSERT INTO message VALUES ('first', \(timestamp), '\(message)');", db: db)
        func makeScanner(_ sqlite: CountingSQLite) -> OpenCodeUsageScanner {
            OpenCodeUsageScanner(sqlite: sqlite, databasePaths: { [path] }, databaseCacheDirectory: directory)
        }

        let coldSQL = CountingSQLite()
        let cold = try await makeScanner(coldSQL).scan(now: now, gatewaySources: [])
        XCTAssertGreaterThanOrEqual(coldSQL.queryCount, 2)
        XCTAssertEqual(cold?.logScan.series.daily.first?.totalTokens, 3)
        XCTAssertEqual(cold?.goWindows?.monthlySpend, 0.30)

        let warmSQL = CountingSQLite()
        let warm = try await makeScanner(warmSQL).scan(now: now, gatewaySources: [])
        XCTAssertEqual(warmSQL.queryCount, 0)
        XCTAssertEqual(warm?.logScan.series, cold?.logScan.series)
        XCTAssertEqual(warm?.goWindows, cold?.goWindows)

        let originalMain = try Data(contentsOf: URL(fileURLWithPath: path))
        try execute("INSERT INTO message VALUES ('second', \(timestamp + 1), '\(message)');", db: db)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), originalMain, "commit stayed in the WAL")
        let changedSQL = CountingSQLite()
        let changed = try await makeScanner(changedSQL).scan(now: now, gatewaySources: [])
        XCTAssertGreaterThanOrEqual(changedSQL.queryCount, 2)
        XCTAssertEqual(changed?.logScan.series.daily.first?.totalTokens, 6)
        XCTAssertEqual(changed?.goWindows?.monthlySpend, 0.60)

        try execute("DELETE FROM message WHERE id = 'first';", db: db)
        let deleted = try await makeScanner(CountingSQLite()).scan(now: now, gatewaySources: [])
        XCTAssertEqual(deleted?.logScan.series.daily.first?.totalTokens, 3)
        XCTAssertEqual(deleted?.goWindows?.monthlySpend, 0.30)

        do {
            _ = try await makeScanner(CountingSQLite()).scan(now: now.addingTimeInterval(-600), gatewaySources: [])
            XCTFail("a cached row that is now too far in the future must be rejected")
        } catch OpenCodeUsageError.databaseUnreadable {
            // Same day and revision, but the wall clock moved backward.
        }

        let cacheDirectory = directory.appendingPathComponent("completed-usage")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: cacheDirectory, includingPropertiesForKeys: nil
        ).first)
        try Data("invalid plist".utf8).write(to: file, options: .atomic)
        let recoverySQL = CountingSQLite()
        let recovered = try await makeScanner(recoverySQL).scan(now: now, gatewaySources: [])
        XCTAssertGreaterThanOrEqual(recoverySQL.queryCount, 2)
        XCTAssertEqual(recovered?.logScan.series, deleted?.logScan.series)
    }

    private func execute(_ sql: String, db: OpaquePointer) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "OpenCodeDatabaseUsageCacheTests", code: Int(sqlite3_errcode(db)),
                          userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }
}

private final class CountingSQLite: SQLiteAccessing {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    private let sqlite = SQLiteCLIAccessor(allowsReadWriteFallback: false)

    var queryCount: Int { count.withLock { $0 } }

    func queryValue(path: String, sql: String) throws -> String? {
        count.withLock { $0 += 1 }
        return try sqlite.queryValue(path: path, sql: sql)
    }

    func execute(path: String, sql: String) throws {
        try sqlite.execute(path: path, sql: sql)
    }
}
