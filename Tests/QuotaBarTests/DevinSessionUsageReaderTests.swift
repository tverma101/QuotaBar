import Foundation
import XCTest
@testable import QuotaBar

final class DevinSessionUsageReaderTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_780_000_000)
    }

    private var directory: URL!
    private var database: URL { directory.appendingPathComponent("sessions.db") }
    private var store: DevinSessionUsageCheckpointStore {
        .located(in: directory.appendingPathComponent("cache", isDirectory: true), for: database)
    }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("devin-reader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private let day = Date(timeIntervalSince1970: 1_779_900_000)

    private func row(_ requestID: String, output: Int, input: Int = 0, padding: Int = 4_096) -> DevinSessionDatabaseFixture.Row {
        var row = DevinSessionDatabaseFixture.assistantRow(
            requestID: requestID,
            timestamp: day,
            metrics: ["input_tokens": input, "output_tokens": output]
        )
        // Real rows carry content; the payload also makes every append move the file stamps.
        row.message["content"] = [["type": "text", "text": String(repeating: "x", count: padding)]]
        return row
    }

    private func signature(_ entries: [DevinTranscriptUsageScanner.Entry]) -> [String] {
        entries.map { "\($0.model)|\($0.timestamp.timeIntervalSince1970)|\($0.tokens.input)|\($0.tokens.output)" }.sorted()
    }

    /// A reader with no checkpoint: the reference result every incremental read must match.
    private func fullRead() throws -> [String] {
        var reader = DevinSessionUsageReader()
        return signature(try reader.entries(at: database))
    }

    func testAppendedRowsAreReadIncrementallyAndMatchAFullRead() throws {
        try DevinSessionDatabaseFixture.create(
            at: database,
            rows: [row("req-a", output: 5), row("req-a", output: 6), row("req-b", output: 7)],
            autoincrement: true
        )
        let clock = Clock()
        var reader = DevinSessionUsageReader(store: store, now: { clock.now })
        XCTAssertEqual(signature(try reader.entries(at: database)), try fullRead())
        let first = try XCTUnwrap(store.load())
        XCTAssertEqual(first.maxRowID, 3)
        XCTAssertEqual(first.rowCount, 3)

        // A newer streamed copy of req-b replaces the older one; req-c is a new call.
        try DevinSessionDatabaseFixture.append(at: database, rows: [row("req-b", output: 9), row("req-c", output: 11)])
        clock.now = clock.now.addingTimeInterval(600)
        let entries = signature(try reader.entries(at: database))

        XCTAssertEqual(entries, try fullRead())
        XCTAssertEqual(entries.count, 3)
        let second = try XCTUnwrap(store.load())
        XCTAssertEqual(second.maxRowID, 5)
        XCTAssertEqual(second.rowCount, 5)
        XCTAssertEqual(second.fullReadAt, first.fullReadAt, "an append must not trigger a complete re-read")
    }

    /// What the Devin CLI leaves behind when it closes: everything checkpointed into the main file,
    /// and no `-wal` or `-shm` beside it.
    private func closeWAL() throws {
        try DevinSessionDatabaseFixture.execute(at: database, "PRAGMA wal_checkpoint(TRUNCATE);")
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: database.path + suffix)
        }
    }

    /// Regression: a read-only connection cannot recreate a closed WAL database's `-shm` index, so
    /// every read failed (keeping last-good history) whenever the Devin CLI was not running.
    func testAClosedWALDatabaseIsReadWithoutWritingBesideIt() throws {
        try DevinSessionDatabaseFixture.create(at: database, rows: [row("req-a", output: 5)], autoincrement: true)
        try DevinSessionDatabaseFixture.execute(at: database, "PRAGMA journal_mode=WAL;")
        try DevinSessionDatabaseFixture.append(at: database, rows: [row("req-b", output: 7)])
        try closeWAL()

        let clock = Clock()
        var reader = DevinSessionUsageReader(store: store, now: { clock.now })
        XCTAssertEqual(signature(try reader.entries(at: database)).count, 2)
        for suffix in ["-wal", "-shm"] {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: database.path + suffix),
                "the read must not create \(suffix) beside Devin's database"
            )
        }

        // Devin runs again, appends, and closes: the next read picks the append up incrementally.
        let saved = try XCTUnwrap(store.load())
        try DevinSessionDatabaseFixture.append(at: database, rows: [row("req-c", output: 9)])
        try closeWAL()
        clock.now = clock.now.addingTimeInterval(600)
        XCTAssertEqual(signature(try reader.entries(at: database)), try fullRead())
        XCTAssertEqual(try XCTUnwrap(store.load()).fullReadAt, saved.fullReadAt)
        XCTAssertEqual(try fullRead().count, 3)
    }

    func testPersistedCheckpointResumesInAFreshReader() throws {
        try DevinSessionDatabaseFixture.create(
            at: database, rows: [row("req-a", output: 5), row("req-b", output: 7)], autoincrement: true
        )
        let clock = Clock()
        var firstProcess = DevinSessionUsageReader(store: store, now: { clock.now })
        _ = try firstProcess.entries(at: database)
        let saved = try XCTUnwrap(store.load())
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600, "the checkpoint holds usage history, so only its owner may read it")

        try DevinSessionDatabaseFixture.append(at: database, rows: [row("req-a", output: 8)])
        clock.now = clock.now.addingTimeInterval(900)
        var secondProcess = DevinSessionUsageReader(store: store, now: { clock.now })
        XCTAssertEqual(signature(try secondProcess.entries(at: database)), try fullRead())
        let resumed = try XCTUnwrap(store.load())
        XCTAssertEqual(resumed.fullReadAt, saved.fullReadAt)
        XCTAssertEqual(resumed.maxRowID, 3)
    }

    func testDeletedRowsForceACompleteRead() throws {
        try DevinSessionDatabaseFixture.create(
            at: database,
            rows: [row("req-a", output: 5), row("req-b", output: 7), row("req-c", output: 9)],
            autoincrement: true
        )
        let clock = Clock()
        var reader = DevinSessionUsageReader(store: store, now: { clock.now })
        XCTAssertEqual(try reader.entries(at: database).count, 3)

        try DevinSessionDatabaseFixture.execute(at: database, "DELETE FROM message_nodes WHERE row_id = 2")
        try DevinSessionDatabaseFixture.append(at: database, rows: [row("req-d", output: 13)])
        clock.now = clock.now.addingTimeInterval(60)
        let entries = signature(try reader.entries(at: database))

        XCTAssertEqual(entries, try fullRead())
        XCTAssertFalse(entries.contains { $0.contains("|7") }, "the deleted call must not survive in the checkpoint")
        XCTAssertEqual(try XCTUnwrap(store.load()).fullReadAt, clock.now)
    }

    func testNewerUnmeteredCopyKeepsAnOlderCopyFromReturning() throws {
        try DevinSessionDatabaseFixture.create(at: database, rows: [row("req-a", output: 5)], autoincrement: true)
        let clock = Clock()
        var reader = DevinSessionUsageReader(store: store, now: { clock.now })
        XCTAssertEqual(try reader.entries(at: database).count, 1)

        try DevinSessionDatabaseFixture.append(at: database, rows: [row("req-a", output: 0)])
        clock.now = clock.now.addingTimeInterval(60)
        XCTAssertEqual(try reader.entries(at: database).count, 0)
        XCTAssertEqual(try fullRead().count, 0)
    }

    func testCheckpointOlderThanADayIsRebuilt() throws {
        try DevinSessionDatabaseFixture.create(at: database, rows: [row("req-a", output: 5)], autoincrement: true)
        let clock = Clock()
        var reader = DevinSessionUsageReader(store: store, now: { clock.now })
        _ = try reader.entries(at: database)

        clock.now = clock.now.addingTimeInterval(DevinSessionUsageReader.fullReadInterval + 1)
        _ = try reader.entries(at: database)
        XCTAssertEqual(try XCTUnwrap(store.load()).fullReadAt, clock.now)
    }

    func testTableWithoutAutoincrementIsReadCompletelyEachTime() throws {
        try DevinSessionDatabaseFixture.create(at: database, rows: [row("req-a", output: 5), row("req-b", output: 7)])
        let clock = Clock()
        var reader = DevinSessionUsageReader(store: store, now: { clock.now })
        _ = try reader.entries(at: database)

        // Without AUTOINCREMENT a deleted top row's id can be reused, so no prefix is trusted.
        try DevinSessionDatabaseFixture.execute(at: database, "DELETE FROM message_nodes WHERE row_id = 2")
        try DevinSessionDatabaseFixture.append(at: database, rows: [row("req-c", output: 9, padding: 8_192)])
        clock.now = clock.now.addingTimeInterval(60)
        XCTAssertEqual(signature(try reader.entries(at: database)), try fullRead())
        XCTAssertEqual(try XCTUnwrap(store.load()).fullReadAt, clock.now)
    }

    func testCheckpointCodecRoundTripsAndRejectsDamage() throws {
        let checkpoint = DevinSessionUsageCheckpoint(
            revision: [.init(inode: 7, modifiedNanoseconds: 1_234_567_890, size: 4_096), nil],
            databaseInode: 7,
            schemaVersion: 12,
            maxRowID: 99,
            rowCount: 97,
            fullReadAt: Date(timeIntervalSinceReferenceDate: 812_345_678.25),
            calls: [
                "t:req-a": .init(entry: .init(
                    timestamp: day, model: "swe-2-max",
                    tokens: TokenBreakdown(input: 1, cacheWrite5m: 2, cacheWrite1h: 3, cacheRead: 4, output: 5, isFast: true)
                )),
                "r:42": .init(entry: .init(timestamp: day, model: "", tokens: TokenBreakdown())),
            ]
        )
        let data = DevinSessionUsageCheckpointStore.encode(checkpoint)
        XCTAssertEqual(DevinSessionUsageCheckpointStore.decode(data), checkpoint)

        var damaged = data
        damaged[damaged.count / 2] ^= 0xFF
        XCTAssertNil(DevinSessionUsageCheckpointStore.decode(damaged))
        XCTAssertNil(DevinSessionUsageCheckpointStore.decode(data.prefix(data.count - 1)))
    }

    func testUnreadableCheckpointFileStartsOver() throws {
        try DevinSessionDatabaseFixture.create(at: database, rows: [row("req-a", output: 5)], autoincrement: true)
        try FileManager.default.createDirectory(
            at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("not a checkpoint".utf8).write(to: store.url)
        var reader = DevinSessionUsageReader(store: store)
        XCTAssertEqual(signature(try reader.entries(at: database)), try fullRead())
        XCTAssertNotNil(store.load())
    }
}
