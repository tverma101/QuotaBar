import XCTest
@testable import QuotaBar

@MainActor
final class CodexReloginRunnerTests: XCTestCase {
    private let codexProvider = CodexProvider.makeProvider()

    /// Regression: a stale `codex` on the GUI PATH rejected config.toml and exited 1 in ~200ms,
    /// and the panel only said "exit 1". The failure must classify that shape without carrying
    /// the CLI's config path or parse details into the UI.
    func testReasonSurfacesCodexConfigError() {
        let output = "Error loading configuration: /Users/x/.codex/config.toml:14:1: invalid type: integer `6`, expected struct AgentRoleToml\n"
        XCTAssertEqual(
            CodexReloginRunner.reason(fromOutput: output),
            "Codex could not load its configuration. Check your Codex CLI version and config.toml."
        )
    }

    func testReasonNeverReturnsOAuthOrErrorDetails() {
        let output = """
        Starting local login server on http://localhost:1455.
        If your browser did not open, navigate to this URL to authenticate:

        https://auth.openai.com/oauth/authorize?state=secret
        error_description: synthetic-secret

        """
        XCTAssertNil(CodexReloginRunner.reason(fromOutput: output))
    }

    func testReasonClassifiesBusySignInPortWithoutRawOutput() {
        let output = "failed to bind localhost:1455: address already in use; state=synthetic-secret"
        let reason = CodexReloginRunner.reason(fromOutput: output)
        XCTAssertEqual(reason, "The Codex sign-in port is busy. Close any other Codex sign-in and try again.")
        XCTAssertFalse(reason?.contains("synthetic-secret") ?? true)
    }

    func testReasonIsNilWithoutOutput() {
        XCTAssertNil(CodexReloginRunner.reason(fromOutput: "\n  \n"))
    }

    func testOnlyMissingOrExpiredCodexGrantsAskForSignIn() {
        let revokedWarning = ProviderSnapshot.make(
            provider: codexProvider,
            plan: nil,
            lines: [],
            refreshedAt: Date(),
            warning: "Live Codex limits unavailable: Token revoked. Run `codex` to log in again."
        )
        XCTAssertTrue(CodexReloginRunner.needsSignIn(revokedWarning))
        XCTAssertTrue(CodexReloginRunner.needsSignIn(.error(
            provider: codexProvider,
            message: "expired",
            category: .authExpired
        )))
        XCTAssertTrue(CodexReloginRunner.needsSignIn(.error(
            provider: codexProvider,
            message: "not logged in",
            category: .notLoggedIn
        )))

        let networkWarning = ProviderSnapshot.make(
            provider: codexProvider,
            plan: nil,
            lines: [],
            refreshedAt: Date(),
            warning: "Network unavailable while reading Codex auth. Run `codex` when back online."
        )
        XCTAssertFalse(CodexReloginRunner.needsSignIn(networkWarning))
        let keychainWarning = ProviderSnapshot.make(
            provider: codexProvider,
            plan: nil,
            lines: [],
            refreshedAt: Date(),
            warning: "macOS Keychain denied access to Codex Auth; re-authenticating will not help."
        )
        XCTAssertFalse(CodexReloginRunner.needsSignIn(keychainWarning))
        XCTAssertFalse(CodexReloginRunner.needsSignIn(.error(
            provider: codexProvider,
            message: "keychain denied",
            category: .credentialAccess
        )))
    }

    /// The relogin subprocess is synthetic: a `/bin/sh` executable named `codex` on the injected
    /// PATH checks the official command shape and creates only the initially missing selected home.
    func testSuccessfulReloginCreatesOnlyTheSelectedHomeAndClearsRunningState() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-relogin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let script = bin.appendingPathComponent("codex")
        try """
        #!/bin/sh
        test "$#" = 1 && test "$1" = login && test ! -e "$CODEX_HOME" && /bin/mkdir "$CODEX_HOME"
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let selectedHome = root.appendingPathComponent("missing-selected-home", isDirectory: true)
        let untouchedHome = root.appendingPathComponent("fallback-home", isDirectory: true)
        let runner = CodexReloginRunner(effectivePath: { bin.path })
        let completed = XCTestExpectation(description: "synthetic codex login completed")
        runner.begin(home: selectedHome.path) {
            completed.fulfill()
            return nil
        }
        XCTAssertTrue(runner.runningHomes.contains(selectedHome.path))

        await fulfillment(of: [completed], timeout: TestLimit.hang)
        XCTAssertTrue(FileManager.default.fileExists(atPath: selectedHome.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: untouchedHome.path))
        XCTAssertFalse(runner.runningHomes.contains(selectedHome.path))
        XCTAssertFalse(runner.checkingHomes.contains(selectedHome.path))
        XCTAssertNil(runner.failure(for: selectedHome.path))
    }

    func testCredentialCheckPersistsProblemThenSuccessfulRetryClearsIt() async {
        let runner = CodexReloginRunner(effectivePath: { "/usr/bin:/bin" })
        let home = "/synthetic/codex-home"
        await runner.checkCredentials(home: home) {
            CodexReloginRunner.VerificationProblem(
                message: DefaultAccountObserver.CodexHomeCredential.missing.recoveryMessage!,
                retryWithoutBrowser: true
            )
        }
        XCTAssertEqual(runner.credentialProblems[home]?.retryWithoutBrowser, true)
        XCTAssertFalse(runner.checkingHomes.contains(home))

        await runner.checkCredentials(home: home) { nil }
        XCTAssertNil(runner.credentialProblems[home])
        XCTAssertFalse(runner.checkingHomes.contains(home))
    }

    func testCredentialCheckKeepsWrongAccountAsBrowserRepair() async {
        let runner = CodexReloginRunner(effectivePath: { "/usr/bin:/bin" })
        let home = "/synthetic/codex-home"
        await runner.checkCredentials(home: home) {
            CodexReloginRunner.verificationProblem(for: .wrongAccount)
        }
        XCTAssertEqual(
            runner.credentialProblems[home],
            CodexReloginRunner.VerificationProblem(
                message: DefaultAccountObserver.CodexHomeCredential.wrongAccount.recoveryMessage!,
                retryWithoutBrowser: false
            )
        )
    }

    func testInspectCodexHomeUsesOnlySelectedAuthFileAndVerifiesExpectedIdentity() {
        let files = FakeFiles([
            "/selected/auth.json": #"{"tokens":{"access_token":"token","account_id":"ACCOUNT-A"}}"#,
            "/other/auth.json": #"{"tokens":{"access_token":"token","account_id":"ACCOUNT-B"}}"#,
            "/malformed/auth.json": "not-json",
        ])
        let observer = DefaultAccountObserver(
            environment: FakeEnvironment([:]),
            files: files,
            keychain: FakeKeychain(nil),
            homeDirectory: { URL(fileURLWithPath: "/Users/dev") }
        )

        XCTAssertEqual(
            observer.inspectCodexHome("/selected", allowKeychain: false),
            .verified(identityKey: "account-a", label: nil)
        )
        XCTAssertEqual(observer.inspectCodexHome("/missing", allowKeychain: false), .missing)
        XCTAssertEqual(observer.inspectCodexHome("/malformed", allowKeychain: false), .malformed)
        XCTAssertEqual(
            observer.inspectCodexHome("/selected", expectedIdentity: "account-b", allowKeychain: false),
            .wrongAccount
        )
    }

    func testFakeExitZeroWrongAndMissingCredentialsStayVisibleForRecovery() async throws {
        for credential in [DefaultAccountObserver.CodexHomeCredential.missing, .wrongAccount] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("codex-relogin-exit-zero-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            let bin = root.appendingPathComponent("bin", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let script = bin.appendingPathComponent("codex")
            try "#!/bin/sh\nexit 0\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

            let home = root.appendingPathComponent("home", isDirectory: true).path
            let runner = CodexReloginRunner(effectivePath: { bin.path })
            let completed = XCTestExpectation(description: "synthetic exit-zero verification completed")
            runner.begin(home: home) {
                defer { completed.fulfill() }
                return CodexReloginRunner.verificationProblem(for: credential)
            }
            await fulfillment(of: [completed], timeout: TestLimit.hang)
            XCTAssertEqual(
                runner.credentialProblems[home],
                CodexReloginRunner.verificationProblem(for: credential)
            )
            XCTAssertFalse(runner.runningHomes.contains(home))
            XCTAssertFalse(runner.checkingHomes.contains(home))
        }
    }


    func testNetworkFailureOutranksStaleRevokedSnapshotDuringRecovery() {
        let revokedSnapshot = ProviderSnapshot.make(
            provider: codexProvider,
            plan: nil,
            lines: [],
            refreshedAt: Date(),
            warning: "Live Codex limits unavailable: Token revoked. Run `codex` to log in again."
        )
        let networkProblem = CodexReloginRunner.quotaVerificationProblem(
            refreshed: false,
            liveError: "Could not connect to Codex usage service. Check your network connection.",
            snapshot: revokedSnapshot
        )
        XCTAssertEqual(networkProblem?.retryWithoutBrowser, true)
        XCTAssertEqual(networkProblem?.requiresCredentialCheck, false)

        let staleAuthProblem = CodexReloginRunner.quotaVerificationProblem(
            refreshed: false,
            liveError: nil,
            snapshot: revokedSnapshot
        )
        XCTAssertEqual(staleAuthProblem?.retryWithoutBrowser, false)
        XCTAssertNil(CodexReloginRunner.quotaVerificationProblem(
            refreshed: true,
            liveError: nil,
            snapshot: ProviderSnapshot.make(provider: codexProvider, plan: nil, lines: [], refreshedAt: Date())
        ))
    }

    func testLocalCredentialProblemsRequireCredentialRecheck() {
        for credential in [
            DefaultAccountObserver.CodexHomeCredential.missing,
            .unreadable,
            .keychainPermission
        ] {
            let problem = CodexReloginRunner.verificationProblem(for: credential)
            XCTAssertEqual(problem?.retryWithoutBrowser, true)
            XCTAssertEqual(problem?.requiresCredentialCheck, true)
        }
        XCTAssertEqual(
            CodexReloginRunner.verificationProblem(for: .wrongAccount)?.requiresCredentialCheck,
            false
        )
    }

}
