import XCTest
@testable import QuotaBar

/// Covers the resolved path suffix (mirrors the Tauri `builds_log_file_path_from_log_dir` test) and
/// the 10 MB single-archive rotation / launch-time trim. All file I/O is confined to a per-test temp
/// directory — never touches `~/Library/Logs`.
final class LogFileTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarTests.LogFile.\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempDir, FileManager.default.fileExists(atPath: tempDir.path) {
            try FileManager.default.removeItem(at: tempDir)
        }
    }

    func testProductionPathEndsWithExpectedSuffix() {
        XCTAssertTrue(
            LogFile.productionDirectory().path.hasSuffix("Logs/QuotaBar"),
            "unexpected production log dir: \(LogFile.productionDirectory().path)"
        )
    }

    /// A test run must never resolve to the production log. The app advertises that path at startup
    /// and in Settings, and users are told to send it with bug reports, so fixtures leaking into it
    /// corrupt exactly the artifact a maintainer reads when triaging a real report.
    func testTestRunsDoNotResolveToTheProductionLog() {
        XCTAssertTrue(LogFile.isRunningUnderTest, "this guard is meaningless if the detection is wrong")
        XCTAssertNotEqual(
            LogFile.defaultDirectory().lastPathComponent,
            "QuotaBar",
            "tests must not resolve to the production Logs/QuotaBar directory"
        )
        XCTAssertTrue(
            LogFile.defaultDirectory().path.hasPrefix(
                FileManager.default.temporaryDirectory.path
            ),
            "tests must log under the temporary directory, got \(LogFile.defaultDirectory().path)"
        )
    }

    func testAdvertisedURLMatchesSharedSinkPath() {
        // `LogFile.url` is what the app advertises (startup log, Settings copy/reveal); it must equal
        // where the shared sink actually writes so the two can never drift to different files.
        XCTAssertEqual(LogFile.url, LogFile.shared.fileURL)
    }

    func testAppendCreatesFileAndWritesLine() throws {
        let log = LogFile(directory: tempDir, fileName: "QuotaBar.log")
        log.open()
        log.append("2026-01-01T00:00:00Z [INFO] [config] hello")

        let fileURL = tempDir.appendingPathComponent("QuotaBar.log")
        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("[config] hello"), contents)
        XCTAssertTrue(contents.hasSuffix("\n"))
    }

    /// The production sink queues writes on a serial utility queue so a slow disk cannot stall the
    /// main actor. Ordering and rotation must be identical to the synchronous path.
    func testAsynchronousAppendFlushesInOrderAcrossRotation() throws {
        let cap = 250
        let log = LogFile(directory: tempDir, fileName: "QuotaBar.log", maxBytes: cap, asynchronous: true)
        log.open()
        for index in 0..<40 {
            log.append(String(format: "line-%02d", index) + "xxxx")
        }
        log.flush()

        let mainURL = tempDir.appendingPathComponent("QuotaBar.log")
        let archiveURL = tempDir.appendingPathComponent("QuotaBar.1.log")
        let archive = try String(contentsOf: archiveURL, encoding: .utf8)
        let main = try String(contentsOf: mainURL, encoding: .utf8)
        let lines = (archive + main).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, (0..<40).map { String(format: "line-%02d", $0) + "xxxx" })
    }

    /// A burst that fits under the cap is written in one batch. Every line must arrive once, in
    /// order, and a later burst must append after it.
    func testAsynchronousBurstKeepsEveryLineInOrder() throws {
        let log = LogFile(directory: tempDir, fileName: "QuotaBar.log", maxBytes: 10_000, asynchronous: true)
        log.open()
        let first = (0..<200).map { "burst-\($0)" }
        for line in first { log.append(line) }
        log.flush()
        let second = ["later-0", "later-1"]
        for line in second { log.append(line) }
        log.flush()

        let contents = try String(contentsOf: tempDir.appendingPathComponent("QuotaBar.log"), encoding: .utf8)
        XCTAssertEqual(contents.split(separator: "\n").map(String.init), first + second)
    }

    /// A burst that crosses the cap must rotate at the same line boundary as single appends.
    func testAsynchronousBurstThatCrossesCapRotatesLikeSingleAppends() throws {
        let cap = 100
        let log = LogFile(directory: tempDir, fileName: "QuotaBar.log", maxBytes: cap, asynchronous: true)
        log.open()
        let line = String(repeating: "c", count: 29) // 30 bytes with newline; three fit in 100
        for _ in 0..<4 { log.append(line) }
        log.flush()

        let archiveURL = tempDir.appendingPathComponent("QuotaBar.1.log")
        let mainURL = tempDir.appendingPathComponent("QuotaBar.log")
        let archiveSize = (try FileManager.default.attributesOfItem(atPath: archiveURL.path)[.size] as? Int) ?? -1
        let mainSize = (try FileManager.default.attributesOfItem(atPath: mainURL.path)[.size] as? Int) ?? -1
        XCTAssertEqual(archiveSize, 90, "archive holds the three pre-rotation lines")
        XCTAssertEqual(mainSize, 30, "fresh main file holds only the post-rotation line")
    }

    func testAsynchronousOpenCompletesOnFlush() throws {
        let log = LogFile(directory: tempDir, fileName: "QuotaBar.log", asynchronous: true)
        log.open()
        log.flush()
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: tempDir.appendingPathComponent("QuotaBar.log").path
        ))
    }

    func testRotationCreatesBackupWhenCapExceeded() throws {
        // Small cap so a few lines trip rotation.
        let cap = 200
        let log = LogFile(directory: tempDir, fileName: "QuotaBar.log", maxBytes: cap)
        log.open()
        let line = String(repeating: "a", count: 80) // 81 bytes with newline
        log.append(line) // 81
        log.append(line) // 162
        log.append(line) // would be 243 > 200 -> rotate first, then write to fresh file

        let mainURL = tempDir.appendingPathComponent("QuotaBar.log")
        let archiveURL = tempDir.appendingPathComponent("QuotaBar.1.log")
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path), "archive should exist after rotation")

        let archiveSize = (try FileManager.default.attributesOfItem(atPath: archiveURL.path)[.size] as? Int) ?? 0
        let mainSize = (try FileManager.default.attributesOfItem(atPath: mainURL.path)[.size] as? Int) ?? 0
        XCTAssertEqual(archiveSize, 162, "archive holds the two pre-rotation lines")
        XCTAssertEqual(mainSize, 81, "fresh main file holds only the post-rotation line")
    }

    func testRotationKeepsOnlyOneArchive() throws {
        let cap = 200
        let log = LogFile(directory: tempDir, fileName: "QuotaBar.log", maxBytes: cap)
        log.open()
        let line = String(repeating: "b", count: 80)
        // Enough lines to force two rotations; only one .1 archive should survive.
        for _ in 0..<10 { log.append(line) }

        let archiveURL = tempDir.appendingPathComponent("QuotaBar.1.log")
        let secondArchiveURL = tempDir.appendingPathComponent("QuotaBar.2.log")
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondArchiveURL.path), "only one archive is retained")
    }

    func testLaunchTrimRotatesOversizeFileOnOpen() throws {
        let cap = 100
        let mainURL = tempDir.appendingPathComponent("QuotaBar.log")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // Leftover oversize file from a long-dead session.
        try Data(repeating: 0x61, count: cap + 50).write(to: mainURL)

        let log = LogFile(directory: tempDir, fileName: "QuotaBar.log", maxBytes: cap)
        log.open()

        let archiveURL = tempDir.appendingPathComponent("QuotaBar.1.log")
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path), "oversize file should be rotated on open")
        let mainSize = (try FileManager.default.attributesOfItem(atPath: mainURL.path)[.size] as? Int) ?? -1
        XCTAssertEqual(mainSize, 0, "fresh main file starts empty after launch trim")
    }
}
