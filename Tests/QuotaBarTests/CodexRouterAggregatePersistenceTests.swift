import Foundation
import XCTest
@testable import QuotaBar

final class CodexRouterAggregatePersistenceTests: XCTestCase {
    func testPruneRemovesOnlyStaleRecordsAndKeepsLock() throws {
        let directory = try makeDirectory("Prune")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cutoff = Date()
        let old = directory.appendingPathComponent("old.json")
        let previous = directory.appendingPathComponent("old-previous.json")
        let fresh = directory.appendingPathComponent("fresh.json")
        let lock = directory.appendingPathComponent("aggregate-write.lock")
        for url in [old, previous, fresh, lock] {
            try Data("{}".utf8).write(to: url)
        }
        let stale = cutoff.addingTimeInterval(-8 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: stale], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: stale], ofItemAtPath: previous.path)
        try FileManager.default.setAttributes(
            [.modificationDate: cutoff.addingTimeInterval(-86_400)],
            ofItemAtPath: fresh.path
        )

        CodexRouterAggregatePersistence.pruneStaleRecords(
            in: directory,
            before: cutoff.addingTimeInterval(-7 * 86_400)
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock.path))
    }

    func testWriteSchedulesPruneAndThrottlesPerDirectory() throws {
        let directory = try makeDirectory("WritePrune")
        let otherDirectory = try makeDirectory("WritePruneOther")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: otherDirectory)
        }
        let base = Date()
        let old = directory.appendingPathComponent("old.json")
        let fresh = directory.appendingPathComponent("fresh.json")
        try Data("{}".utf8).write(to: old)
        try Data("{}".utf8).write(to: fresh)
        try setModificationDate(base.addingTimeInterval(-9 * 86_400), of: old)
        try setModificationDate(base, of: fresh)

        var scheduled: [(directory: URL, cutoff: Date)] = []
        let scheduler: (URL, Date) -> Void = { directory, cutoff in
            scheduled.append((directory: directory, cutoff: cutoff))
            CodexRouterAggregatePersistence.pruneStaleRecords(in: directory, before: cutoff)
        }
        let record = makeRecord()
        try CodexRouterAggregatePersistence.write(
            record, id: "written", in: directory, now: base, schedulePrune: scheduler
        )
        XCTAssertEqual(scheduled.count, 1)
        XCTAssertEqual(scheduled.first?.directory.standardizedFileURL, directory.standardizedFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("written.json").path
        ))

        let secondOld = directory.appendingPathComponent("second-old.json")
        try Data("{}".utf8).write(to: secondOld)
        try setModificationDate(base.addingTimeInterval(-9 * 86_400), of: secondOld)
        try CodexRouterAggregatePersistence.write(
            record, id: "written", in: directory,
            now: base.addingTimeInterval(3_600), schedulePrune: scheduler
        )
        XCTAssertEqual(scheduled.count, 1, "writes within 24 hours must not schedule another prune")
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondOld.path))

        let otherOld = otherDirectory.appendingPathComponent("other-old.json")
        try Data("{}".utf8).write(to: otherOld)
        try setModificationDate(base.addingTimeInterval(-9 * 86_400), of: otherOld)
        try CodexRouterAggregatePersistence.write(
            record, id: "written", in: otherDirectory,
            now: base.addingTimeInterval(3_600), schedulePrune: scheduler
        )
        XCTAssertEqual(scheduled.count, 2, "another directory keeps its own prune throttle")
        XCTAssertFalse(FileManager.default.fileExists(atPath: otherOld.path))

        try CodexRouterAggregatePersistence.write(
            record, id: "written", in: directory,
            now: base.addingTimeInterval(25 * 3_600), schedulePrune: scheduler
        )
        XCTAssertEqual(scheduled.count, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondOld.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    private func makeDirectory(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-\(name.lowercased())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func setModificationDate(_ date: Date, of url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func makeRecord() -> CodexRouterAggregateIndex.Record {
        let key = CodexRouterAggregateIndex.Key(
            account: "",
            allowsUnscopedEvents: true,
            days: 30,
            since: 0,
            timeZoneIdentifier: TimeZone.current.identifier,
            aliases: [],
            pricingToken: "synthetic-token",
            sourcePaths: []
        )
        return CodexRouterAggregateIndex.Record(
            schema: CodexRouterAggregateIndex.schema,
            key: key,
            files: [],
            result: nil,
            nextFutureEventAt: nil,
            latestIncludedEventAt: nil,
            complete: true,
            pricingDependencies: nil,
            damagedLines: 0
        )
    }
}
