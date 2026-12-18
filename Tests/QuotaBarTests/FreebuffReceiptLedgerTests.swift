import Foundation
import XCTest
@testable import QuotaBar

final class FreebuffReceiptLedgerTests: XCTestCase {
    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    private func trash(_ directory: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/trash")
        process.arguments = ["-v", directory.path]
        try? process.run()
        process.waitUntilExit()
    }

    /// A ledger with the production schema, seeded with `(responseID, subscription, outputTokens)` rows.
    private func makeLedger(
        at url: URL, rows: [(id: String, subscription: String, tokens: Int)]
    ) throws -> FreebuffReceiptLedger {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sqlite = NativeSQLiteAccessor()
        try sqlite.execute(path: url.path, sql: """
            CREATE TABLE receipts(
                provider_id TEXT NOT NULL, subscription_id TEXT NOT NULL, response_id TEXT NOT NULL,
                model TEXT, first_output_ms INTEGER NOT NULL, finished_ms INTEGER NOT NULL,
                output_tokens INTEGER NOT NULL,
                PRIMARY KEY(provider_id, subscription_id, response_id)
            ) WITHOUT ROWID;
            """)
        let values = rows.map {
            "('freebuff-box3', '\($0.subscription)', '\($0.id)', 'vendor/model', 1, 2, \($0.tokens))"
        }.joined(separator: ", ")
        try sqlite.execute(path: url.path, sql: """
            INSERT INTO receipts(provider_id, subscription_id, response_id, model, first_output_ms,
                                 finished_ms, output_tokens) VALUES \(values);
            """)
        return FreebuffReceiptLedger(sqlite: sqlite, path: url.path)
    }

    private func receipt(_ id: String, metrics: String, runStatus: String? = "running") -> FreebuffUsageReceipt {
        FreebuffUsageReceipt(id: id, timestampMs: 1_000, metricsJSON: metrics,
                             model: "vendor/model", runStatus: runStatus)
    }

    private func usage(_ receipt: FreebuffUsageReceipt) -> [String: Any]? {
        ProviderParse.jsonObject(Data(receipt.metricsJSON.utf8))?["usage"] as? [String: Any]
    }

    func testSumsStepsPerRunAndKeepsTheLargerMeasurement() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        let ledger = try makeLedger(at: directory.appendingPathComponent("provider-usage.sqlite3"), rows: [
            (id: "run-a:1", subscription: "hosted", tokens: 100),
            (id: "run-a:2", subscription: "hosted", tokens: 50),
            (id: "run-b:1", subscription: "hosted", tokens: 10),
        ])
        let receipts = [
            receipt("cloud:run-a", metrics: "{\"usage\":{\"inputTokens\":100,\"outputTokens\":120,\"totalTokens\":220}}"),
            receipt("cloud:run-b", metrics: "{\"usage\":{\"inputTokens\":100,\"outputTokens\":50,\"totalTokens\":150}}"),
            receipt("cloud:unknown-run", metrics: "{\"usage\":{\"inputTokens\":100,\"outputTokens\":1,\"totalTokens\":101}}"),
        ]

        let extended = try ledger.extending(receipts)
        let a = try XCTUnwrap(usage(extended[0]))
        XCTAssertEqual(a["outputTokens"] as? Int, 150, "steps of one run are summed")
        XCTAssertEqual(a["inputTokens"] as? Int, 100, "input stays the hosted measurement")
        XCTAssertEqual(a["totalTokens"] as? Int, 250, "a reported total follows the new output")
        XCTAssertEqual(extended[1], receipts[1], "a smaller ledger count never lowers the hosted receipt")
        XCTAssertEqual(extended[2], receipts[2], "runs the hosted store does not know stay untouched")
    }

    func testLeavesNoUsageAndWouldBeInvalidReceiptsAlone() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        let ledger = try makeLedger(at: directory.appendingPathComponent("provider-usage.sqlite3"), rows: [
            (id: "run-d:1", subscription: "hosted", tokens: 50),
            (id: "run-e:1", subscription: "hosted", tokens: 130),
        ])
        let receipts = [
            receipt("cloud:run-d", metrics: "{\"usageIncomplete\":true}"),
            receipt("cloud:run-e",
                    metrics: "{\"usage\":{\"inputTokens\":10,\"outputTokens\":100,\"reasoningOutputTokens\":200}}"),
        ]
        XCTAssertEqual(try ledger.extending(receipts), receipts,
                       "no usage object to extend, and reasoning may not exceed output")
    }

    func testMissingLedgerIsANoOp() throws {
        let ledger = FreebuffReceiptLedger(path: "/nonexistent/\(UUID().uuidString).sqlite3")
        let receipts = [receipt("cloud:run-a", metrics: "{\"usage\":{\"inputTokens\":1,\"outputTokens\":1}}")]
        XCTAssertEqual(try ledger.extending(receipts), receipts)
    }

    func testFinishedRunIsNeverRaisedByTheLedger() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        let ledger = try makeLedger(at: directory.appendingPathComponent("provider-usage.sqlite3"), rows: [
            (id: "run-a:1", subscription: "hosted", tokens: 500),
        ])
        let metrics = "{\"usage\":{\"inputTokens\":100,\"outputTokens\":50,\"totalTokens\":150}}"
        let terminal = [
            receipt("cloud:run-a", metrics: metrics, runStatus: "completed"),
            receipt("cloud:run-a", metrics: metrics, runStatus: "failed"),
            receipt("cloud:run-a", metrics: metrics, runStatus: nil),
        ]
        XCTAssertEqual(try ledger.extending(terminal), terminal,
                       "a finished run's hosted receipt is the authoritative final measurement")
    }

    func testSharedResponseIDAcrossSubscriptionsCountsOnce() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        let ledger = try makeLedger(at: directory.appendingPathComponent("provider-usage.sqlite3"), rows: [
            (id: "run-a:1", subscription: "hosted", tokens: 100),
            (id: "run-a:1", subscription: "team", tokens: 100),
        ])
        let receipts = [
            receipt("cloud:run-a", metrics: "{\"usage\":{\"inputTokens\":0,\"outputTokens\":50}}"),
        ]
        let extended = try ledger.extending(receipts)
        XCTAssertEqual(usage(extended[0])?["outputTokens"] as? Int, 100,
                       "one step recorded under two subscriptions must not count twice")
    }

    func testRunIDWithoutStepStillMatches() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        let ledger = try makeLedger(at: directory.appendingPathComponent("provider-usage.sqlite3"), rows: [
            (id: "run-a", subscription: "hosted", tokens: 30),
        ])
        let receipts = [
            receipt("cloud:run-a", metrics: "{\"usage\":{\"inputTokens\":0,\"outputTokens\":10}}"),
        ]
        XCTAssertEqual(usage(try ledger.extending(receipts)[0])?["outputTokens"] as? Int, 30)
    }

    func testAbsentTotalIsNotAdded() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        let ledger = try makeLedger(at: directory.appendingPathComponent("provider-usage.sqlite3"), rows: [
            (id: "run-a:1", subscription: "hosted", tokens: 80),
        ])
        let receipts = [
            receipt("cloud:run-a", metrics: "{\"usage\":{\"inputTokens\":100,\"outputTokens\":50}}"),
        ]
        let extended = try XCTUnwrap(usage(try ledger.extending(receipts)[0]))
        XCTAssertEqual(extended["outputTokens"] as? Int, 80)
        XCTAssertNil(extended["totalTokens"], "only a total the receipt already reported is rewritten")
    }

    func testOverflowingTotalLeavesTheReceiptAlone() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        let ledger = try makeLedger(at: directory.appendingPathComponent("provider-usage.sqlite3"), rows: [
            (id: "run-a:1", subscription: "hosted", tokens: 100),
            (id: "run-b:1", subscription: "hosted", tokens: 100),
        ])
        let receipts = [
            receipt("cloud:run-a",
                    metrics: "{\"usage\":{\"inputTokens\":9223372036854775807,\"outputTokens\":50,\"totalTokens\":9223372036854775807}}"),
            // No reported total: the fold still adds input + output, so the guard must run too.
            receipt("cloud:run-b",
                    metrics: "{\"usage\":{\"inputTokens\":9223372036854775797,\"outputTokens\":5}}"),
        ]
        XCTAssertEqual(try ledger.extending(receipts), receipts,
                       "an input plus measured output that overflows leaves the receipt untouched")
    }

    func testFinishedRunsNeverTouchTheLedger() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("provider-usage.sqlite3")
        try Data().write(to: path)
        // A read failure proves the whole-ledger scan is skipped when no run is in flight.
        let ledger = FreebuffReceiptLedger(sqlite: FailingSQLite(), path: path.path)
        let receipts = [
            receipt("cloud:run-a", metrics: "{\"usage\":{\"inputTokens\":0,\"outputTokens\":10}}",
                    runStatus: "completed"),
        ]
        XCTAssertEqual(try ledger.extending(receipts), receipts)
    }

    func testQueuedRunIsExtendedLikeARunningOne() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        let ledger = try makeLedger(at: directory.appendingPathComponent("provider-usage.sqlite3"), rows: [
            (id: "run-a:1", subscription: "hosted", tokens: 60),
        ])
        let receipts = [
            receipt("cloud:run-a", metrics: "{\"usage\":{\"inputTokens\":0,\"outputTokens\":10}}",
                    runStatus: "queued"),
        ]
        XCTAssertEqual(usage(try ledger.extending(receipts)[0])?["outputTokens"] as? Int, 60,
                       "queued receipts are in flight too")
    }

    func testMissingReceiptsTableIsANoOp() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("provider-usage.sqlite3").path
        try NativeSQLiteAccessor().execute(path: path, sql: "CREATE TABLE other(value TEXT);")
        let ledger = FreebuffReceiptLedger(path: path)
        let receipts = [receipt("cloud:run-a", metrics: "{\"usage\":{\"inputTokens\":0,\"outputTokens\":10}}")]
        XCTAssertEqual(try ledger.extending(receipts), receipts,
                       "a fresh ledger without a receipts table has nothing to add")
    }

    func testLedgerReadFailureIsSurfaced() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("provider-usage.sqlite3")
        try Data().write(to: path)
        let ledger = FreebuffReceiptLedger(sqlite: FailingSQLite(), path: path.path)
        let receipts = [receipt("cloud:run-a", metrics: "{\"usage\":{\"inputTokens\":0,\"outputTokens\":10}}")]
        XCTAssertThrowsError(try ledger.extending(receipts),
                             "a real read failure must not be mistaken for an empty ledger")
    }

    func testRunSeenUnderTwoProvidersIsLeftAlone() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        let ledger = try makeLedger(at: directory.appendingPathComponent("provider-usage.sqlite3"), rows: [
            (id: "run-a:1", subscription: "hosted", tokens: 100),
        ])
        try ledger.sqlite.execute(path: ledger.path, sql: """
            INSERT INTO receipts VALUES('other-provider', 'hosted', 'run-a:1', 'm', 1, 2, 500);
            """)
        let receipts = [receipt("cloud:run-a", metrics: "{\"usage\":{\"inputTokens\":0,\"outputTokens\":10}}")]
        XCTAssertEqual(try ledger.extending(receipts), receipts,
                       "a run id claimed by two providers is ambiguous and never attributed")
    }

    func testOutOfRangeLedgerRowsAreIgnored() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        let ledger = try makeLedger(at: directory.appendingPathComponent("provider-usage.sqlite3"), rows: [
            (id: "run-a:1", subscription: "hosted", tokens: 100),
        ])
        try ledger.sqlite.execute(path: ledger.path,
                                  sql: "UPDATE receipts SET output_tokens = 9223372036854775807;")
        let receipts = [receipt("cloud:run-a", metrics: "{\"usage\":{\"inputTokens\":0,\"outputTokens\":10}}")]
        XCTAssertEqual(try ledger.extending(receipts), receipts,
                       "the writer accepts 1...10 million, so anything else is corrupt data")
    }
}

private struct FailingSQLite: SQLiteAccessing {
    func queryValue(path: String, sql: String) throws -> String? {
        throw SQLiteError.queryFailed("disk I/O error")
    }

    func execute(path: String, sql: String) throws {
        throw SQLiteError.queryFailed("disk I/O error")
    }
}
