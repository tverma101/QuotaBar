import XCTest
@testable import QuotaBar

@MainActor
final class CodexAccountsCLITests: XCTestCase {
    private func makeScratchDefaults() -> UserDefaults {
        let suiteName = "QuotaBarTests.CodexAccountsCLI.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    /// Registration persists absolute paths only, so a relative home must be rejected up front.
    /// Before the fix it verified against the caller's working directory, then reported success
    /// while the store silently kept nothing.
    func testAddRejectsRelativeHomesWithoutRegistering() async throws {
        let defaults = makeScratchDefaults()
        for home in ["relative/codex", "./codex", "~other/codex"] {
            do {
                _ = try await CodexAccountsCLI.add(home: home, defaults: defaults)
                XCTFail("add accepted relative home \(home)")
            } catch let error as CodexAccountsCLI.Failure {
                XCTAssertEqual(error, .invalidPath, "home: \(home)")
            }
        }
        XCTAssertTrue(CodexAccountRegistrationStore(defaults: defaults).registeredHomes.isEmpty)
    }

    func testAddStillRequiresAReadableSignInForAbsoluteHomes() async throws {
        let defaults = makeScratchDefaults()
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarTests-CodexCLI-\(UUID().uuidString)/missing", isDirectory: true)
        do {
            _ = try await CodexAccountsCLI.add(home: missing.path, defaults: defaults)
            XCTFail("add accepted a home with no sign-in")
        } catch CodexAccountsCLI.Failure.notVerified {
            // Expected: the absolute path is well-formed, so verification is what stops it.
        }
        XCTAssertTrue(CodexAccountRegistrationStore(defaults: defaults).registeredHomes.isEmpty)
    }

    func testListReportsLinkStateWithoutPrintingIdentity() throws {
        let defaults = makeScratchDefaults()
        let identity = "private-account-identity"
        let accounts = ProviderAccountsStore(defaults: defaults)
        accounts.reconcile(with: [.init(family: "codex", identityKey: identity, label: nil, sources: [])])
        let policy = CodexAccountLinkPolicy(defaults: defaults)
        let date = Date().addingTimeInterval(-31 * 86_400)
        policy.observe(ProviderSnapshot(providerID: "codex", displayName: "Codex", plan: "Free",
                                        lines: [], refreshedAt: date), identity: identity, now: date)
        let output = String(decoding: try CodexAccountsCLI.list(defaults: defaults), as: UTF8.self)
        XCTAssertTrue(output.contains("\"state\":\"removed\""))
        XCTAssertTrue(output.contains("\"freeRetentionDays\":30"))
        XCTAssertFalse(output.contains(identity))
        XCTAssertThrowsError(try CodexAccountsCLI.setVisibility(accountID: "codex@missing", mode: "link-only", defaults: defaults))
    }
}
