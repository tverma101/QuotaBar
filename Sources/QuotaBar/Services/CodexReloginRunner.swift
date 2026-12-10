import Foundation
import Observation

/// Re-runs Codex's official browser sign-in against an account's existing home after its grant
/// dies (token revoked, expired). Codex owns OAuth and the callback; this only launches the same
/// `codex login` the account-adding flow uses, pointed at the home that needs a fresh grant. The
/// written credentials belong to Codex alone — the next quota pass heals the meters on its own.
@MainActor
@Observable
final class CodexReloginRunner {
    static let shared = CodexReloginRunner()

    /// Homes with a login currently in flight — the notice row reads this to stay honest instead
    /// of inviting a second overlapping OAuth flow.
    private(set) var runningHomes: Set<String> = []

    /// Why the last attempt for a home failed, shown under its Sign In button until the next tap.
    private(set) var failures: [String: String] = [:]
    private(set) var checkingHomes: Set<String> = []
    private(set) var credentialProblems: [String: VerificationProblem] = [:]

    struct VerificationProblem: Equatable, Sendable {
        let message: String
        let retryWithoutBrowser: Bool
        var requiresCredentialCheck = false
    }

    private var cancelledHomes: Set<String> = []
    private var processes: [String: Process] = [:]
    private let effectivePath: @MainActor () -> String

    init(effectivePath: @escaping @MainActor () -> String = CodexAccountRegistrationService.effectivePath) {
        self.effectivePath = effectivePath
    }

    /// True when a re-login for this home can start — nothing else is running for it.
    func canBegin(home: String) -> Bool {
        !(runningHomes.contains(home) || checkingHomes.contains(home))
    }

    func failure(for home: String) -> String? {
        failures[home]
    }


    func checkCredentials(home: String, verify: @MainActor () async -> VerificationProblem?) async {
        guard canBegin(home: home) else { return }
        failures[home] = nil
        credentialProblems[home] = nil
        checkingHomes.insert(home)
        defer { checkingHomes.remove(home) }
        let problem = await verify()
        credentialProblems[home] = problem
        if problem != nil {
            AppLog.warn(.config, "Codex post-sign-in verification did not complete")
        }
    }

    func hasActivity(home: String) -> Bool {
        runningHomes.contains(home) || checkingHomes.contains(home)
            || credentialProblems[home] != nil || failures[home] != nil
    }

    static func verificationProblem(for credential: DefaultAccountObserver.CodexHomeCredential) -> VerificationProblem? {
        guard let message = credential.recoveryMessage else { return nil }
        switch credential {
        case .wrongAccount, .malformed:
            return VerificationProblem(message: message, retryWithoutBrowser: false)
        case .missing, .unreadable:
            return VerificationProblem(message: message, retryWithoutBrowser: true, requiresCredentialCheck: true)
        case .keychainPermission:
            return VerificationProblem(
                message: "Select Retry to let macOS ask for access to this account's Codex Keychain item.",
                retryWithoutBrowser: true,
                requiresCredentialCheck: true
            )
        case .verified:
            return nil
        }
    }

    func cancel(home: String) {
        guard let process = processes[home], process.isRunning else { return }
        cancelledHomes.insert(home)
        process.terminate()
    }

    /// Launch `codex login` with `CODEX_HOME` pointing at the account's existing home. The browser
    /// opens from Codex itself; stdin closes so a GUI-launched process can never wait on a hidden
    /// prompt. QuotaBar never edits the credentials Codex writes.
    func begin(home: String, verify: @escaping @MainActor () async -> VerificationProblem?) {
        guard canBegin(home: home) else { return }
        failures[home] = nil
        credentialProblems[home] = nil
        // Same PATH as the add-account flow: the user's login-shell PATH, so this runs the `codex`
        // their terminal runs. The GUI-inherited PATH can pick a stale install that rejects the
        // current config.toml and exits immediately.
        let spec = CodexAccountRegistrationService.loginLaunchSpec(
            homePath: home,
            path: effectivePath()
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: spec.executable)
        process.arguments = spec.arguments
        process.environment = ProcessInfo.processInfo.environment.merging(spec.environment) { _, new in new }
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let output = Pipe()
        let capture = ReloginOutputTail()
        capture.drain(output.fileHandleForReading)
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        process.terminationHandler = { [weak self] process in
            let code = process.terminationStatus
            // Let the reader reach EOF so a fast failure's message is captured. Bounded, because a
            // helper Codex spawned (the browser opener) can keep the pipe open after it exits.
            capture.waitForEnd(timeout: 1)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.processes.removeValue(forKey: home)
                self.runningHomes.remove(home)
                guard self.cancelledHomes.remove(home) == nil else { return }
                guard code != 0 else {
                    AppLog.info(.config, "Codex CLI reported browser sign-in complete; checking the saved credentials")
                    await self.checkCredentials(home: home, verify: verify)
                    return
                }
                let reason = code == 127
                    ? "Codex CLI was not found. Install Codex and try again."
                    : Self.reason(fromOutput: capture.text())
                self.failures[home] = reason.map { "Sign-in failed: \($0)" }
                    ?? "Sign-in failed (exit \(code)). Try again."
                AppLog.error(.config, "codex re-login exited \(code): \(reason ?? "unrecognized CLI output")")
            }
        }
        do {
            try process.run()
            processes[home] = process
            runningHomes.insert(home)
            AppLog.info(.config, "started Codex re-login for an existing account home")
        } catch {
            process.terminationHandler = nil
            failures[home] = "Sign-in could not start. Check that Codex is installed and try again."
            let nsError = error as NSError
            AppLog.error(.config, "codex re-login failed to start: \(nsError.domain) \(nsError.code)")
        }
    }


    /// Pure post-refresh recovery decision. A current live error outranks a stale auth warning in
    /// the retained snapshot, so a network failure remains retryable instead of reopening OAuth.
    nonisolated static func quotaVerificationProblem(
        refreshed: Bool,
        liveError: String?,
        snapshot: ProviderSnapshot?
    ) -> VerificationProblem? {
        let quotaProblem = liveError ?? snapshot?.warning
        if refreshed, quotaProblem == nil { return nil }
        let message = quotaProblem
            ?? "QuotaBar couldn't refresh Codex limits. Retry without signing in again."
        let needsBrowser = liveError == nil && needsSignIn(snapshot)
        return VerificationProblem(message: message, retryWithoutBrowser: !needsBrowser)
    }

    /// Classifies only the failure shapes QuotaBar understands. Raw subprocess output is never
    /// surfaced or logged: it can carry OAuth URLs, state parameters, or other sensitive text.
    nonisolated static func reason(fromOutput output: String) -> String? {
        let output = output.lowercased()
        if output.contains("error loading configuration") {
            return "Codex could not load its configuration. Check your Codex CLI version and config.toml."
        }
        if output.contains("address already in use") {
            return "The Codex sign-in port is busy. Close any other Codex sign-in and try again."
        }
        if output.contains("timed out") {
            return "Codex sign-in timed out. Try again and finish in your browser."
        }
        return nil
    }

    /// Whether this snapshot represents a missing/expired Codex grant that browser sign-in can
    /// repair. Network, Keychain, and malformed-credential failures deliberately do not qualify:
    /// re-authenticating cannot fix them and would be a bogus prompt.
    nonisolated static func needsSignIn(_ snapshot: ProviderSnapshot?) -> Bool {
        if let category = snapshot?.errorCategory {
            return category == .notLoggedIn || category == .authExpired
        }
        guard let warning = snapshot?.warning else { return false }
        return warning.hasSuffix("Run `codex` to log in again.") || warning.hasSuffix("Run `codex` to authenticate.")
    }
}

/// Keeps a bounded tail of the login process's combined output so a failure can say why.
private final class ReloginOutputTail: @unchecked Sendable {
    private let lock = NSLock()
    private var tail = Data()
    private let limit = 8 * 1024
    private let ended = DispatchSemaphore(value: 0)

    func drain(_ handle: FileHandle) {
        DispatchQueue.global(qos: .utility).async { [self] in
            while true {
                let data = handle.readData(ofLength: 4096)
                guard !data.isEmpty else { break }
                append(data)
            }
            ended.signal()
        }
    }

    func waitForEnd(timeout: TimeInterval) {
        _ = ended.wait(timeout: .now() + timeout)
    }

    func text() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: tail, as: UTF8.self)
    }

    private func append(_ data: Data) {
        lock.lock()
        tail.append(data)
        if tail.count > limit {
            tail.removeFirst(tail.count - limit)
        }
        lock.unlock()
    }
}
