import XCTest
@testable import QuotaBarCLI

final class AccountsCommandTests: XCTestCase {
    func testParsesListAddRemoveAndHelp() throws {
        XCTAssertEqual(try AccountsCommand.parse([]), .help)
        XCTAssertEqual(try AccountsCommand.parse(["--help"]), .help)
        XCTAssertEqual(try AccountsCommand.parse(["list"]), .list)
        XCTAssertEqual(try AccountsCommand.parse(["add", "codex", "~/.codex-work"]), .add(home: "~/.codex-work"))
        XCTAssertEqual(try AccountsCommand.parse(["remove", "codex", "/tmp/codex"]), .remove(home: "/tmp/codex"))
    }

    func testRejectsUnknownFamiliesAndMissingPaths() {
        XCTAssertThrowsError(try AccountsCommand.parse(["add", "claude", "/tmp/claude"]))
        XCTAssertThrowsError(try AccountsCommand.parse(["add", "codex"]))
        XCTAssertThrowsError(try AccountsCommand.parse(["list", "extra"]))
    }
}
