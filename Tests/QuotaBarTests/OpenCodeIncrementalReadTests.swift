import XCTest
@testable import QuotaBar

/// The incremental OpenCode 2 read must always produce exactly what the whole-table data query and
/// anchor query produce. These tests run both against REAL SQLite databases through a sequence of
/// writes, and check that the incremental read falls back to a whole-table read whenever its
/// checkpoint can no longer be trusted.
final class OpenCodeIncrementalReadTests: XCTestCase {
    typealias Row = OpenCodeUsageScanner.Row

    private let now = OpenUsageISO8601.date(from: "2026-07-12T12:00:00.000Z")!
    private let sqlite = SQLiteCLIAccessor()
    private var directory: URL!
    private var store: OpenCodeSQLiteCheckpointStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode-incremental-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = OpenCodeSQLiteCheckpointStore(directory: directory.appendingPathComponent("checkpoints"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func epochMs(_ iso: String) -> Int {
        Int(OpenUsageISO8601.date(from: iso)!.timeIntervalSince1970 * 1000)
    }

    // MARK: - Fixtures

    private let v2TableSQL = """
        CREATE TABLE session_message (
          id text PRIMARY KEY,
          session_id text NOT NULL,
          type text NOT NULL,
          seq integer NOT NULL,
          time_created integer NOT NULL,
          time_updated integer NOT NULL,
          data text NOT NULL
        );
        CREATE INDEX session_message_time_created_idx ON session_message (time_created);
        """

    private let legacyTableSQL = """
        CREATE TABLE message (
          id text PRIMARY KEY,
          session_id text NOT NULL,
          time_created integer NOT NULL,
          time_updated integer NOT NULL,
          data text NOT NULL
        );
        """

    private func v2Row(
        _ id: String,
        at iso: String,
        updated: String? = nil,
        type: String = "assistant",
        provider: String = "opencode-go",
        model: String = "glm-5",
        cost: String = "0.25",
        tokens: String = #"{"input":100,"output":40}"#
    ) -> String {
        """
        INSERT INTO session_message (id,session_id,type,seq,time_created,time_updated,data)
        VALUES ('\(id)','ses_1','\(type)',1,\(epochMs(iso)),\(epochMs(updated ?? iso)),
        '{"model":{"id":"\(model)","providerID":"\(provider)"},"cost":\(cost),"tokens":\(tokens)}');
        """
    }

    private func legacyRow(_ id: String, at iso: String, provider: String = "opencode", cost: String = "0.5") -> String {
        """
        INSERT INTO message (id,session_id,time_created,time_updated,data)
        VALUES ('\(id)','ses_1',\(epochMs(iso)),\(epochMs(iso)),
        '{"role":"assistant","modelID":"kimi-k2","providerID":"\(provider)","cost":\(cost),"tokens":{"input":10,"output":5}}');
        """
    }

    private func makeDatabase(_ statements: String) throws -> String {
        let path = directory.appendingPathComponent("opencode-\(UUID().uuidString).db").path
        try sqlite.execute(path: path, sql: statements)
        return path
    }

    private var baseRows: String {
        v2TableSQL
            + v2Row("msg_go_old", at: "2026-05-20T09:00:00.000Z")
            + v2Row("msg_zen", at: "2026-07-01T10:00:00.000Z", provider: "opencode", model: "kimi-k2", cost: "1.5")
            + v2Row("msg_go_new", at: "2026-07-11T08:00:00.000Z", cost: "0.75")
            + v2Row("msg_byo", at: "2026-07-11T09:00:00.000Z", provider: "anthropic", model: "claude", cost: "0")
            + v2Row("msg_user", at: "2026-07-11T09:30:00.000Z", type: "user")
            + v2Row("msg_zero", at: "2026-07-11T10:00:00.000Z", cost: "0", tokens: #"{"input":0,"output":0}"#)
    }

    // MARK: - Reads

    private var defaultCutoffMs: Int { epochMs("2026-06-12T00:00:00.000Z") }

    private func maximumTimestampMs(_ at: Date) -> Double {
        (at.timeIntervalSince1970 + 5 * 60) * 1000
    }

    private func incremental(
        _ path: String,
        schema: OpenCodeDatabaseSchema = .v2,
        at: Date? = nil,
        cutoffMs: Int? = nil
    ) throws -> OpenCodeSQLiteIncrementalRead.Result {
        let at = at ?? now
        return try OpenCodeSQLiteIncrementalRead.read(
            sqlite: sqlite,
            path: path,
            schema: schema,
            cutoffMs: cutoffMs ?? defaultCutoffMs,
            maximumTimestampMs: maximumTimestampMs(at),
            now: at,
            store: store
        )
    }

    /// The whole-table data query and anchor query: the reference the incremental read must match.
    private func reference(
        _ path: String,
        schema: OpenCodeDatabaseSchema = .v2,
        at: Date? = nil,
        cutoffMs: Int? = nil
    ) throws -> (rows: [Row]?, anchorMs: Double?) {
        let at = at ?? now
        let json = try XCTUnwrap(sqlite.queryValue(
            path: path,
            sql: OpenCodeDatabaseSQL.dataSQL(cutoffMs: cutoffMs ?? defaultCutoffMs, schema: schema)
        ))
        let rows = OpenCodeUsageScanner.parseRows(json, maximumTimestampMs: maximumTimestampMs(at))
        let anchor = try sqlite.queryValue(path: path, sql: OpenCodeDatabaseSQL.anchorSQL(schema: schema))
            .flatMap { Double($0) }
        return (rows, anchor)
    }

    @discardableResult
    private func assertMatchesReference(
        _ path: String,
        schema: OpenCodeDatabaseSchema = .v2,
        at: Date? = nil,
        cutoffMs: Int? = nil,
        wholeTable: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> OpenCodeSQLiteIncrementalRead.Result {
        let result = try incremental(path, schema: schema, at: at, cutoffMs: cutoffMs)
        let expected = try reference(path, schema: schema, at: at, cutoffMs: cutoffMs)
        XCTAssertEqual(result.rows, expected.rows, "rows", file: file, line: line)
        XCTAssertEqual(result.anchorMs, expected.anchorMs, "anchor", file: file, line: line)
        XCTAssertEqual(result.readWholeTable, wholeTable, "read the whole table", file: file, line: line)
        return result
    }

    // MARK: - Tests

    func testFirstReadIsWholeTableAndAnUnchangedDatabaseReadsIncrementally() throws {
        let path = try makeDatabase(baseRows)
        let first = try assertMatchesReference(path, wholeTable: true)
        XCTAssertEqual(first.rows?.map(\.model), ["kimi-k2", "glm-5"], "the zero-usage, user, BYO, and pre-window rows stay out")
        XCTAssertEqual(first.anchorMs, Double(epochMs("2026-05-20T09:00:00.000Z")))
        try assertMatchesReference(path, wholeTable: false)
    }

    func testNewAndUpdatedRowsAreReadIncrementally() throws {
        let path = try makeDatabase(baseRows)
        try assertMatchesReference(path, wholeTable: true)
        try sqlite.execute(path: path, sql: v2Row("msg_go_live", at: "2026-07-12T11:50:00.000Z", cost: "2"))
        try sqlite.execute(path: path, sql: """
            UPDATE session_message
            SET data = json_set(data, '$.cost', 3.5), time_updated = \(epochMs("2026-07-12T11:55:00.000Z"))
            WHERE id = 'msg_go_new';
            """)
        let result = try assertMatchesReference(path, wholeTable: false)
        XCTAssertEqual(result.rows?.compactMap(\.cost), [1.5, 3.5, 2])
    }

    func testAStreamingRowThatTurnsIntoUsageIsPickedUp() throws {
        let path = try makeDatabase(baseRows + v2Row(
            "msg_streaming", at: "2026-07-12T11:58:00.000Z", cost: "0", tokens: #"{"input":0,"output":0}"#
        ))
        try assertMatchesReference(path, wholeTable: true)
        try sqlite.execute(path: path, sql: """
            UPDATE session_message
            SET data = json_set(data, '$.cost', 0.4, '$.tokens.output', 900),
                time_updated = \(epochMs("2026-07-12T11:59:00.000Z"))
            WHERE id = 'msg_streaming';
            """)
        let result = try assertMatchesReference(path, wholeTable: false)
        XCTAssertEqual(result.rows?.last?.cost, 0.4)
    }

    func testADeletedRowForcesAWholeTableRead() throws {
        let path = try makeDatabase(baseRows)
        try assertMatchesReference(path, wholeTable: true)
        try sqlite.execute(path: path, sql: "DELETE FROM session_message WHERE id = 'msg_zen';")
        let result = try assertMatchesReference(path, wholeTable: true)
        XCTAssertEqual(result.rows?.map(\.model), ["glm-5"])
    }

    func testARowInsertedWithAnOldStampForcesAWholeTableRead() throws {
        let path = try makeDatabase(baseRows)
        try assertMatchesReference(path, wholeTable: true)
        // An imported or migrated session keeps its original stamps, far behind the watermark.
        try sqlite.execute(path: path, sql: v2Row("msg_imported", at: "2026-06-20T10:00:00.000Z", cost: "4"))
        let result = try assertMatchesReference(path, wholeTable: true)
        XCTAssertTrue(result.rows?.contains { $0.cost == 4 } == true)
    }

    func testARowReinsertedWithItsOldStampForcesAWholeTableRead() throws {
        let path = try makeDatabase(baseRows)
        try assertMatchesReference(path, wholeTable: true)
        // Same count and same stamps: only the new rowid gives the rewrite away.
        try sqlite.execute(path: path, sql: """
            DELETE FROM session_message WHERE id = 'msg_zen';
            \(v2Row("msg_zen", at: "2026-07-01T10:00:00.000Z", provider: "opencode", model: "kimi-k2", cost: "9"))
            """)
        let result = try assertMatchesReference(path, wholeTable: true)
        XCTAssertEqual(result.rows?.first?.cost, 9)
    }

    func testASchemaChangeForcesAWholeTableRead() throws {
        let path = try makeDatabase(baseRows)
        try assertMatchesReference(path, wholeTable: true)
        try sqlite.execute(path: path, sql: "CREATE INDEX extra_idx ON session_message (session_id);")
        try assertMatchesReference(path, wholeTable: true)
        try assertMatchesReference(path, wholeTable: false)
    }

    func testTheCheckpointIsRebuiltDailyAndWhenTheClockMovesBack() throws {
        let path = try makeDatabase(baseRows)
        try assertMatchesReference(path, wholeTable: true)
        try assertMatchesReference(path, at: now.addingTimeInterval(23 * 3600), wholeTable: false)
        try assertMatchesReference(path, at: now.addingTimeInterval(25 * 3600), wholeTable: true)
        try assertMatchesReference(path, at: now.addingTimeInterval(25 * 3600 + 60), wholeTable: false)
        // A clock that moved back before the last whole-table read cannot trust the checkpoint.
        try assertMatchesReference(path, at: now.addingTimeInterval(-24 * 3600), wholeTable: true)
    }

    func testTheWindowCutoffAppliesWhenRowsAreServedNotWhenTheyAreStored() throws {
        let path = try makeDatabase(baseRows)
        try assertMatchesReference(path, wholeTable: true)
        let lifetime = try assertMatchesReference(path, cutoffMs: epochMs("2016-07-12T00:00:00.000Z"), wholeTable: false)
        XCTAssertEqual(lifetime.rows?.count, 3, "the May row comes back for a longer window")
    }

    func testMalformedAccountingRejectsTheReadUntilTheRowIsFixed() throws {
        let path = try makeDatabase(baseRows)
        try assertMatchesReference(path, wholeTable: true)
        try sqlite.execute(path: path, sql: v2Row(
            "msg_bad", at: "2026-07-12T11:40:00.000Z", tokens: #"{"input":"lots","output":1}"#
        ))
        let rejected = try assertMatchesReference(path, wholeTable: false)
        XCTAssertNil(rejected.rows)
        try sqlite.execute(path: path, sql: """
            UPDATE session_message
            SET data = json_set(data, '$.tokens.input', 7), time_updated = \(epochMs("2026-07-12T11:45:00.000Z"))
            WHERE id = 'msg_bad';
            """)
        let fixed = try assertMatchesReference(path, wholeTable: false)
        XCTAssertEqual(fixed.rows?.count, 3)
    }

    func testAFutureRowRejectsTheRead() throws {
        let path = try makeDatabase(baseRows + v2Row("msg_future", at: "2026-07-13T12:00:00.000Z"))
        let result = try assertMatchesReference(path, wholeTable: true)
        XCTAssertNil(result.rows)
    }

    func testTheAnchorMovesWhenTheEarliestGoRowIsDeleted() throws {
        let path = try makeDatabase(baseRows)
        try assertMatchesReference(path, wholeTable: true)
        try sqlite.execute(path: path, sql: "DELETE FROM session_message WHERE id = 'msg_go_old';")
        let result = try assertMatchesReference(path, wholeTable: true)
        XCTAssertEqual(result.anchorMs, Double(epochMs("2026-07-11T08:00:00.000Z")))
    }

    /// Regression: the anchor flag was `provider = go AND cost is numeric`, which SQLite evaluates
    /// to NULL (not 0) for a Go turn with no recorded cost, so every real database failed to parse.
    func testAGoTurnWithoutARecordedCostReadsAndDoesNotAnchor() throws {
        let path = try makeDatabase(baseRows + v2Row("msg_go_nocost", at: "2026-04-01T10:00:00.000Z", cost: "null"))
        let result = try assertMatchesReference(path, cutoffMs: epochMs("2016-07-12T00:00:00.000Z"), wholeTable: true)
        XCTAssertEqual(result.anchorMs, Double(epochMs("2026-05-20T09:00:00.000Z")))
        XCTAssertEqual(result.rows?.first?.cost, nil, "the April turn keeps its tokens with no cost")
        try assertMatchesReference(path, cutoffMs: epochMs("2016-07-12T00:00:00.000Z"), wholeTable: false)
    }

    func testMixedLayoutRereadsTheLegacyRowsOnEveryPass() throws {
        let path = try makeDatabase(
            baseRows + legacyTableSQL
                // Migrated: the v2 copy wins.
                + legacyRow("msg_zen", at: "2026-07-01T10:00:00.000Z")
                // Not migrated yet: only the v1 copy exists.
                + legacyRow("msg_legacy_only", at: "2026-07-02T10:00:00.000Z", cost: "0.6")
                + legacyRow("msg_legacy_go", at: "2026-04-02T10:00:00.000Z", provider: "opencode-go")
        )
        let first = try assertMatchesReference(path, schema: .mixed, wholeTable: true)
        XCTAssertEqual(first.anchorMs, Double(epochMs("2026-04-02T10:00:00.000Z")), "the v1 table can hold the anchor")
        try sqlite.execute(path: path, sql: legacyRow("msg_legacy_late", at: "2026-07-03T10:00:00.000Z", cost: "0.7"))
        let second = try assertMatchesReference(path, schema: .mixed, wholeTable: false)
        XCTAssertTrue(second.rows?.contains { $0.cost == 0.7 } == true)
        // The migration copies a v1 turn into v2 under the same id, with its old stamps.
        try sqlite.execute(path: path, sql: v2Row(
            "msg_legacy_only", at: "2026-07-02T10:00:00.000Z", provider: "opencode", model: "kimi-k2", cost: "0.6"
        ))
        try assertMatchesReference(path, schema: .mixed, wholeTable: true)
        // The checkpoint belongs to one layout; reading the same file as another starts over.
        try assertMatchesReference(path, schema: .v2, wholeTable: true)
    }

    /// Regression: with no v1 Go turn the legacy anchor part is empty. As the last line of the
    /// output it was trimmed away, so every pass failed to parse and fell back to the full query.
    func testMixedLayoutWithoutALegacyGoTurnStaysIncremental() throws {
        let path = try makeDatabase(
            baseRows + legacyTableSQL + legacyRow("msg_legacy_only", at: "2026-07-02T10:00:00.000Z", cost: "0.6")
        )
        let first = try assertMatchesReference(path, schema: .mixed, wholeTable: true)
        XCTAssertEqual(first.anchorMs, Double(epochMs("2026-05-20T09:00:00.000Z")), "the anchor comes from v2 alone")
        try assertMatchesReference(path, schema: .mixed, wholeTable: false)

        let emptyLegacy = try makeDatabase(v2TableSQL + legacyTableSQL)
        let empty = try assertMatchesReference(emptyLegacy, schema: .mixed, wholeTable: true)
        XCTAssertEqual(empty.rows, [])
        XCTAssertNil(empty.anchorMs)
        try assertMatchesReference(emptyLegacy, schema: .mixed, wholeTable: false)
    }

    func testAnEmptyTableReadsAndStaysIncremental() throws {
        let path = try makeDatabase(v2TableSQL)
        let first = try assertMatchesReference(path, wholeTable: true)
        XCTAssertEqual(first.rows, [])
        try assertMatchesReference(path, wholeTable: false)
        try sqlite.execute(path: path, sql: v2Row("msg_first", at: "2026-07-12T11:00:00.000Z"))
        try assertMatchesReference(path, wholeTable: false)
    }

    func testAnUnreadableCheckpointStartsOver() throws {
        let path = try makeDatabase(baseRows)
        try assertMatchesReference(path, wholeTable: true)
        let url = store.url(for: path)
        var bytes = try Data(contentsOf: url)
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: url)
        try assertMatchesReference(path, wholeTable: true)
        try assertMatchesReference(path, wholeTable: false)
    }

    func testCheckpointCodecRoundTripsAndRejectsDamage() throws {
        let checkpoint = OpenCodeSQLiteCheckpoint(
            path: "/tmp/opencode.db",
            layout: .mixed,
            databaseSchemaVersion: 116,
            fullReadAt: now,
            watermarkMs: 1_795_735_634_910,
            rows: [
                -3: .init(updatedMs: 5, hosted: nil),
                7: .init(updatedMs: 1_795_735_634_910, hosted: .init(createdMs: 1.0e12, anchorsGo: true, parsed: .noUsage)),
                8: .init(updatedMs: 9, hosted: .init(createdMs: nil, anchorsGo: false, parsed: .malformed)),
                70_000: .init(updatedMs: 12, hosted: .init(
                    createdMs: 1.5e12,
                    anchorsGo: true,
                    parsed: .usage(.init(
                        ms: 1.5e12, cost: 0.125, tokens: 1_000_000_000_000_000,
                        tokenCountSaturated: true, model: "glm-5 ✨", providerID: "opencode-go"
                    ))
                )),
                70_001: .init(updatedMs: 13, hosted: .init(
                    createdMs: 1.6e12,
                    anchorsGo: false,
                    parsed: .usage(.init(
                        ms: 1.6e12, cost: nil, tokens: 3,
                        tokenCountSaturated: false, model: "glm-5 ✨", providerID: "opencode"
                    ))
                )),
            ]
        )
        let data = OpenCodeSQLiteCheckpointStore.encode(checkpoint)
        XCTAssertEqual(OpenCodeSQLiteCheckpointStore.decode(data), checkpoint)
        for index in [0, 5, data.count / 2, data.count - 1] {
            var damaged = data
            damaged[index] ^= 0x01
            XCTAssertNil(OpenCodeSQLiteCheckpointStore.decode(damaged), "byte \(index)")
        }
        XCTAssertNil(OpenCodeSQLiteCheckpointStore.decode(data.prefix(data.count - 3)))
    }

    // MARK: - Scanner

    private func copyDatabase(_ path: String) throws -> String {
        let copy = directory.appendingPathComponent("copy-\(UUID().uuidString).db").path
        try FileManager.default.copyItem(atPath: path, toPath: copy)
        return copy
    }

    func testScannerWithCheckpointsMatchesTheWholeTableScanner() async throws {
        let path = try makeDatabase(baseRows)
        let copy = try copyDatabase(path)
        let plain = OpenCodeUsageScanner(sqlite: sqlite, databasePaths: { [path] })
        let checkpointed = OpenCodeUsageScanner(sqlite: sqlite, databasePaths: { [copy] }, sqliteCheckpoints: store)
        for pass in 0..<3 {
            if pass == 1 {
                for target in [path, copy] {
                    try sqlite.execute(path: target, sql: v2Row("msg_pass1", at: "2026-07-12T11:30:00.000Z", cost: "1.25"))
                }
            }
            let expectedScan = try await plain.scan(now: now, gatewaySources: [])
            let actualScan = try await checkpointed.scan(now: now, gatewaySources: [])
            let expected = try XCTUnwrap(expectedScan)
            let actual = try XCTUnwrap(actualScan)
            XCTAssertEqual(actual.logScan.series.daily, expected.logScan.series.daily, "pass \(pass)")
            XCTAssertEqual(actual.goWindows, expected.goWindows, "pass \(pass)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.url(for: copy).path))
    }

    /// Regression: when the rows memo answered, the scan skipped the anchor stage entirely, so a
    /// second scan of an unchanged database fell back to the calendar month for the Go window.
    func testRepeatedScanOfAnUnchangedDatabaseKeepsTheGoAnchor() async throws {
        let path = try makeDatabase(baseRows)
        let scanner = OpenCodeUsageScanner(sqlite: sqlite, databasePaths: { [path] })
        let firstScan = try await scanner.scan(now: now, gatewaySources: [])
        let secondScan = try await scanner.scan(now: now, gatewaySources: [])
        let first = try XCTUnwrap(firstScan)
        let second = try XCTUnwrap(secondScan)
        XCTAssertEqual(first.goWindows?.monthlyResetsAt, OpenUsageISO8601.date(from: "2026-07-20T09:00:00.000Z"))
        XCTAssertEqual(second.goWindows, first.goWindows)
    }
}
