import Foundation
import XCTest
@testable import QuotaBar

final class DevinHistoryRefreshScheduleTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    func testWALWritesQueueHistoryAfterCooldownAndWaitForTheNextWrite() throws {
        let database = try makeDatabasePath()
        let wal = URL(fileURLWithPath: database.path + "-wal")
        try writeFile(database, modifiedAt: start)
        try writeFile(wal, modifiedAt: start.addingTimeInterval(60))
        var schedule = DevinHistoryRefreshSchedule(database: database)

        XCTAssertFalse(schedule.requestIfChanged(
            historyRefreshedAt: start, now: start.addingTimeInterval(899), uptime: 899
        ))
        XCTAssertTrue(schedule.requestIfChanged(
            historyRefreshedAt: start, now: start.addingTimeInterval(900), uptime: 900
        ))
        try writeFile(wal, modifiedAt: start.addingTimeInterval(920))
        XCTAssertFalse(schedule.requestIfChanged(
            historyRefreshedAt: start.addingTimeInterval(900), now: start.addingTimeInterval(1_799), uptime: 1_799
        ))
        XCTAssertTrue(schedule.requestIfChanged(
            historyRefreshedAt: start.addingTimeInterval(900), now: start.addingTimeInterval(1_800), uptime: 1_800
        ))
        XCTAssertFalse(schedule.requestIfChanged(
            historyRefreshedAt: start.addingTimeInterval(1_800), now: start.addingTimeInterval(9_000), uptime: 9_000
        ))
    }

    func testMissingDatabaseStaysIdleAndFirstWriteOrFailedFoldCanQueueAgain() throws {
        let database = try makeDatabasePath()
        var schedule = DevinHistoryRefreshSchedule(database: database)

        XCTAssertFalse(schedule.requestIfChanged(historyRefreshedAt: nil, now: start, uptime: 0))
        try writeFile(database, modifiedAt: start)
        XCTAssertTrue(schedule.requestIfChanged(historyRefreshedAt: nil, now: start, uptime: 0))
        XCTAssertFalse(schedule.requestIfChanged(historyRefreshedAt: nil, now: start, uptime: 899))
        XCTAssertTrue(schedule.requestIfChanged(
            historyRefreshedAt: nil, now: start.addingTimeInterval(900), uptime: 900
        ))
    }

    func testLogOnlySessionChangesQueueHistoryWithoutADatabase() throws {
        let database = try makeDatabasePath()
        let sessions = database.deletingLastPathComponent().appendingPathComponent("sessions")
        let activeLog = sessions.appendingPathComponent("session-a").appendingPathComponent("log.jsonl")
        try FileManager.default.createDirectory(
            at: activeLog.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try writeFile(activeLog, modifiedAt: start.addingTimeInterval(60))
        var schedule = DevinHistoryRefreshSchedule(database: database)

        XCTAssertFalse(schedule.requestIfChanged(
            historyRefreshedAt: start, now: start.addingTimeInterval(899), uptime: 899
        ))
        XCTAssertTrue(schedule.requestIfChanged(
            historyRefreshedAt: start, now: start.addingTimeInterval(900), uptime: 900
        ))

        try writeFile(activeLog, modifiedAt: start.addingTimeInterval(960))
        XCTAssertFalse(schedule.requestIfChanged(
            historyRefreshedAt: start.addingTimeInterval(900), now: start.addingTimeInterval(1_799), uptime: 1_799
        ))
        XCTAssertTrue(schedule.requestIfChanged(
            historyRefreshedAt: start.addingTimeInterval(900), now: start.addingTimeInterval(1_800), uptime: 1_800
        ))

        let newLog = sessions.appendingPathComponent("session-b").appendingPathComponent("log.jsonl")
        try FileManager.default.createDirectory(
            at: newLog.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try writeFile(newLog, modifiedAt: start.addingTimeInterval(1_860))
        XCTAssertFalse(schedule.requestIfChanged(
            historyRefreshedAt: start.addingTimeInterval(1_800), now: start.addingTimeInterval(2_699), uptime: 2_699
        ))
        XCTAssertTrue(schedule.requestIfChanged(
            historyRefreshedAt: start.addingTimeInterval(1_800), now: start.addingTimeInterval(2_700), uptime: 2_700
        ))
        XCTAssertFalse(schedule.requestIfChanged(
            historyRefreshedAt: start.addingTimeInterval(2_700), now: start.addingTimeInterval(9_000), uptime: 9_000
        ))
    }

    func testProbeActorKeepsScheduleStateAcrossCalls() async throws {
        let database = try makeDatabasePath()
        let wal = URL(fileURLWithPath: database.path + "-wal")
        try writeFile(database, modifiedAt: start)
        try writeFile(wal, modifiedAt: start.addingTimeInterval(60))
        let probe = DevinHistoryRefreshProbe(schedule: DevinHistoryRefreshSchedule(database: database))

        let early = await probe.requestIfChanged(
            historyRefreshedAt: start, now: start.addingTimeInterval(899), uptime: 899
        )
        XCTAssertFalse(early)
        let due = await probe.requestIfChanged(
            historyRefreshedAt: start, now: start.addingTimeInterval(900), uptime: 900
        )
        XCTAssertTrue(due)
        let cooling = await probe.requestIfChanged(
            historyRefreshedAt: start.addingTimeInterval(900), now: start.addingTimeInterval(1_799), uptime: 1_799
        )
        XCTAssertFalse(cooling, "the actor must keep the schedule's last-request uptime")
    }

    private func makeDatabasePath() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("sessions.db")
    }

    private func writeFile(_ url: URL, modifiedAt: Date) throws {
        try Data().write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
    }
}
