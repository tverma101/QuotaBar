import XCTest
@testable import QuotaBarCLI

final class TriageCommandTests: XCTestCase {
    func testParsesOnlyKnownOptions() throws {
        XCTAssertFalse(try TriageCommand.parse([]).printsOnly)
        XCTAssertTrue(try TriageCommand.parse(["--print"]).printsOnly)
        XCTAssertThrowsError(try TriageCommand.parse(["--send"]))
    }

    func testContextNamesFoldersWithoutTheHomePath() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("Library/Logs/QuotaBar"), withIntermediateDirectories: true
        )
        let text = TriageCommand.context(
            app: AppBundleLocator(bundleIdentifier: "test", version: "1.2.3"), home: home.path, agents: ["codex"]
        )
        XCTAssertFalse(text.contains(home.path))
        XCTAssertTrue(text.contains("`quotabar` 1.2.3"))
        XCTAssertTrue(text.contains("Logs: `~/Library/Logs/QuotaBar`\n"))
        XCTAssertTrue(text.contains("App data: `~/Library/Application Support/QuotaBar` (not found)"))
        XCTAssertTrue(text.contains(TriageCommand.playbookURL))
    }
}
