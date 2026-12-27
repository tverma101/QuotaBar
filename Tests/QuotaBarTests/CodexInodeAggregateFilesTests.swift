import Foundation
import XCTest
@testable import QuotaBar

final class CodexInodeAggregateFilesTests: XCTestCase {
    func testDailyPruneRemovesOnlyExpiredCodexIndexes() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }

        let now = Date()
        let expired = now.addingTimeInterval(-36 * 86_400)
        let data = Data("fixture".utf8)
        let old = CodexInodeAggregateFiles.fileURL(identity: "old", in: directory)
        let retained = CodexInodeAggregateFiles.fileURL(identity: "retained", in: directory)
        let unknown = directory.appendingPathComponent("codex-sessions-backup.json")
        let link = CodexInodeAggregateFiles.fileURL(identity: "link", in: directory)
        for file in [old, unknown] {
            try data.write(to: file)
            try manager.setAttributes([.modificationDate: expired], ofItemAtPath: file.path)
        }
        try data.write(to: retained)
        try manager.createSymbolicLink(at: link, withDestinationURL: unknown)

        try CodexInodeAggregateFiles.write(data, identity: "current", in: directory, now: now)
        XCTAssertFalse(manager.fileExists(atPath: old.path))
        XCTAssertTrue(manager.fileExists(atPath: retained.path))
        XCTAssertTrue(manager.fileExists(atPath: unknown.path))
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: link.path), unknown.path)

        try manager.setAttributes([.modificationDate: expired], ofItemAtPath: retained.path)
        try CodexInodeAggregateFiles.write(data, identity: "current", in: directory, now: now.addingTimeInterval(60))
        XCTAssertTrue(manager.fileExists(atPath: retained.path))
        try CodexInodeAggregateFiles.write(data, identity: "current", in: directory, now: now.addingTimeInterval(86_400))
        XCTAssertFalse(manager.fileExists(atPath: retained.path))
    }
}
