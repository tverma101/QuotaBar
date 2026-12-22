import Foundation
import XCTest
@testable import QuotaBarCLI

final class ScanCommandTests: XCTestCase {
    func testRetryIDErrorPointsToStatus() {
        XCTAssertThrowsError(try ScanCommand.parse(["retry", "unparseable"])) { error in
            XCTAssertEqual(error as? CLIError, .usage("Enter a scan request ID from 'quotabar scan status'."))
        }
    }

    func testModesAndStatus() throws {
        XCTAssertEqual(try ScanCommand.parse(["mode"]), .mode(nil))
        XCTAssertEqual(try ScanCommand.parse(["mode", "automatic"]), .mode(.automatic))
        XCTAssertEqual(try ScanCommand.parse(["mode", "on-demand"]), .mode(.onDemand))
        XCTAssertEqual(try ScanCommand.parse(["status"]), .status)
        XCTAssertThrowsError(try ScanCommand.parse(["mode", "every-minute"]))
    }

    func testFutureProviderIDsAndRetryIDs() throws {
        let id = UUID()
        XCTAssertEqual(try ScanCommand.parse(["enqueue"]), .enqueue(nil))
        XCTAssertEqual(try ScanCommand.parse(["enqueue", "Future-account"]), .enqueue("future-account"))
        XCTAssertEqual(try ScanCommand.parse(["retry", id.uuidString]), .retry(id))
        for input in [["enqueue", "--force"], ["enqueue", "two providers"], ["retry", "unparseable"]] {
            XCTAssertThrowsError(try ScanCommand.parse(input))
        }
    }

    func testClaudeHistoryFolderCommands() throws {
        XCTAssertEqual(try ScanCommand.parse(["claude-folders"]), .claudeFolders(nil))
        XCTAssertEqual(try ScanCommand.parse(["claude-folders", "set"]), .claudeFolders([]))
        XCTAssertEqual(try ScanCommand.parse(["claude-folders", "set", "/profile/projects"]),
                       .claudeFolders(["/profile/projects"]))
        XCTAssertThrowsError(try ScanCommand.parse(["claude-folders", "unknown"]))
    }

    func testMuseHistoryFolderCommands() throws {
        XCTAssertEqual(try ScanCommand.parse(["muse-folders"]), .museFolders(nil))
        XCTAssertEqual(try ScanCommand.parse(["muse-folders", "set"]), .museFolders([]))
        XCTAssertEqual(try ScanCommand.parse(["muse-folders", "set", "/archive/muse/sessions with spaces"]),
                       .museFolders(["/archive/muse/sessions with spaces"]))
        XCTAssertThrowsError(try ScanCommand.parse(["muse-folders", "unknown"]))
    }

    func testOpenCodeProviderCommands() throws {
        XCTAssertEqual(try ScanCommand.parse(["opencode-providers"]), .opencodeProviders(nil))
        XCTAssertEqual(try ScanCommand.parse(["opencode-providers", "set"]), .opencodeProviders([]))
        XCTAssertEqual(try ScanCommand.parse(["opencode-providers", "set", "subq", "acme:v2"]),
                       .opencodeProviders(["subq", "acme:v2"]))
        XCTAssertThrowsError(try ScanCommand.parse(["opencode-providers", "unknown"]))
    }
}
