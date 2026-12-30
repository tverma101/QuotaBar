import XCTest
@testable import QuotaBarCLI

final class AccountsCommandTests: XCTestCase {
    func testParsesListAddRemoveAndHelp() throws {
        XCTAssertEqual(try AccountsCommand.parse([]), .help)
        XCTAssertEqual(try AccountsCommand.parse(["--help"]), .help)
        XCTAssertEqual(try AccountsCommand.parse(["list"]), .list)
        XCTAssertEqual(try AccountsCommand.parse(["add", "codex", "~/.codex-work"]), .add(home: "~/.codex-work"))
        XCTAssertEqual(try AccountsCommand.parse(["remove", "codex", "/tmp/codex"]), .remove(home: "/tmp/codex"))
        XCTAssertEqual(try AccountsCommand.parse(["visibility", "codex", "codex@1234", "link-only"]),
                       .visibility(id: "codex@1234", mode: "link-only"))
        XCTAssertEqual(try AccountsCommand.parse(["restore", "codex", "codex@1234"]), .restore(id: "codex@1234"))
    }

    func testRejectsUnknownFamiliesAndMissingPaths() {
        XCTAssertThrowsError(try AccountsCommand.parse(["add", "claude", "/tmp/claude"]))
        XCTAssertThrowsError(try AccountsCommand.parse(["add", "codex"]))
        XCTAssertThrowsError(try AccountsCommand.parse(["list", "extra"]))
        XCTAssertThrowsError(try AccountsCommand.parse(["visibility", "codex", "codex"]))
    }
}
