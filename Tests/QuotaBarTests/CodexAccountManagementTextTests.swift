import Foundation
import XCTest
@testable import QuotaBar

final class CodexAccountManagementTextTests: XCTestCase {
    func testMaskedHomesAreDistinguishableWithoutExposingPaths() {
        let firstPath = "/tmp/fixture-account-identity-a/codex"
        let secondPath = "/tmp/fixture-account-identity-b/codex"
        let first = CodexAccountManagementText.homeRow(home: firstPath, ordinal: 1, masked: true)
        let second = CodexAccountManagementText.homeRow(home: secondPath, ordinal: 2, masked: true)

        XCTAssertEqual(first.detail, "Account 1 — home path hidden")
        XCTAssertEqual(first.removeLabel, "Remove Codex home registration for account 1")
        XCTAssertEqual(second.detail, "Account 2 — home path hidden")
        XCTAssertEqual(second.removeLabel, "Remove Codex home registration for account 2")
        XCTAssertNotEqual(first, second)

        // Both the visible and accessibility labels are independent of the underlying identity.
        XCTAssertEqual(
            first,
            CodexAccountManagementText.homeRow(home: secondPath, ordinal: 1, masked: true)
        )
    }

    func testUnmaskedHomeRetainsPathForExplicitAccountManagement() {
        let home = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("fixture-codex-home").path
        let row = CodexAccountManagementText.homeRow(home: home, ordinal: 1, masked: false)
        let abbreviated = (home as NSString).abbreviatingWithTildeInPath
        XCTAssertEqual(row.detail, abbreviated)
        XCTAssertEqual(row.removeLabel, "Remove Codex home registration for \(abbreviated)")
    }

    func testExistingSignInAndRegistrationNoticesFollowCurrentMaskSetting() {
        let label = "fixture-account@example.invalid"
        let signIn = CodexAccountManagementText.Notice.signedIn(label)
        let registered = CodexAccountManagementText.Notice.registered(label)

        XCTAssertTrue(signIn.message(masked: false).contains(label))
        XCTAssertTrue(registered.message(masked: false).contains(label))
        // Re-render the same already-completed notices after the privacy preference changes.
        XCTAssertEqual(
            signIn.message(masked: true),
            CodexAccountManagementText.Notice.signedIn(nil).message(masked: false)
        )
        XCTAssertEqual(
            registered.message(masked: true),
            CodexAccountManagementText.Notice.registered(nil).message(masked: false)
        )
        XCTAssertFalse(signIn.message(masked: true).contains(label))
        XCTAssertFalse(registered.message(masked: true).contains(label))
    }

    func testNonidentifyingNoticesRetainActionFeedbackRegardlessOfMask() {
        let removed = CodexAccountManagementText.Notice.removed
        let started = CodexAccountManagementText.Notice.signInStarted
        XCTAssertEqual(removed.message(masked: true), removed.message(masked: false))
        XCTAssertEqual(started.message(masked: true), started.message(masked: false))
        XCTAssertTrue(removed.message(masked: true).contains("files were left untouched"))
    }
}
