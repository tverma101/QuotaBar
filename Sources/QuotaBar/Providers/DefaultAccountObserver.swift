import Foundation

/// Reads which account is signed in at a provider home. Identity keys only ever come from the
/// provider's own account metadata, so an account that cannot name itself is `unresolved`, never
/// guessed from a path, label, timestamp, or current selection.
struct DefaultAccountObserver: Sendable {
    enum Outcome: Equatable, Sendable {
        case resolved(identityKey: String, label: String?, anchor: String)
        case unresolved(reason: String)
        case absent
    }

    var environment: EnvironmentReading
    var files: TextFileAccessing
    var keychain: KeychainAccessing
    var homeDirectory: @Sendable () -> URL

    init(
        environment: EnvironmentReading = QuotaBarEnvironmentReader(),
        files: TextFileAccessing = LocalTextFileAccessor(),
        keychain: KeychainAccessing = SecurityKeychainAccessor(),
        homeDirectory: @escaping @Sendable () -> URL = { FileManager.default.homeDirectoryForCurrentUser }
    ) {
        self.environment = environment
        self.files = files
        self.keychain = keychain
        self.homeDirectory = homeDirectory
    }

    private func expandTilde(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        return homeDirectory().path + String(path.dropFirst(1))
    }

    // MARK: - Claude

    struct ClaudeStateFile: Codable {
        struct OAuthAccount: Codable {
            var accountUuid: String?
            var emailAddress: String?
            var organizationUuid: String?
            var organizationName: String?
        }

        var oauthAccount: OAuthAccount?
    }

    static func claudeIdentityKey(_ account: ClaudeStateFile.OAuthAccount) -> String? {
        guard let uuid = account.accountUuid?.nilIfEmpty?.lowercased() else { return nil }
        guard let org = account.organizationUuid?.nilIfEmpty?.lowercased() else { return uuid }
        return "\(uuid)|\(org)"
    }

    static func claudeIdentityLabel(_ account: ClaudeStateFile.OAuthAccount) -> String? {
        let email = account.emailAddress?.nilIfEmpty
        guard let org = account.organizationName?.nilIfEmpty else { return email }
        return email.map { "\($0) (\(org))" } ?? org
    }

    func observeClaude() -> Outcome {
        var configDir = "~/.claude"
        if let raw = environment.value(for: "CLAUDE_CONFIG_DIR")?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            guard !raw.contains(",") else {
                return .unresolved(reason: "CLAUDE_CONFIG_DIR is a comma-separated list")
            }
            configDir = raw
        }
        let anchor = expandTilde(configDir)
        let identityPath = anchor == expandTilde("~/.claude")
            ? expandTilde("~/.claude.json")
            : anchor + "/.claude.json"
        let outcome = observeClaudeIdentity(at: identityPath, anchor: anchor)
        if outcome == .absent, files.exists(anchor + "/.credentials.json") {
            return .unresolved(reason: "credentials present but no identity file")
        }
        return outcome
    }

    func observeClaudeHistory(at directory: String) -> Outcome {
        observeClaudeIdentity(at: directory + "/.claude.json", anchor: directory)
    }

    private func observeClaudeIdentity(at identityPath: String, anchor: String) -> Outcome {
        let text: String?
        do {
            text = try files.readTextIfPresent(identityPath)
        } catch {
            return .unresolved(reason: "identity file unreadable: \(error.localizedDescription)")
        }
        guard let text else { return .absent }
        guard let parsed = try? JSONDecoder().decode(ClaudeStateFile.self, from: Data(text.utf8)),
              let account = parsed.oauthAccount,
              let key = Self.claudeIdentityKey(account)
        else {
            return .unresolved(reason: "identity file present but names no account")
        }
        return .resolved(identityKey: key, label: Self.claudeIdentityLabel(account), anchor: anchor)
    }

    // MARK: - Codex

    /// Observe the default Codex credential source. Because the singleton provider can fall back to
    /// the global `Codex Auth` Keychain item, a present or unverifiable keychain item makes a file
    /// identity unsafe here; we refuse to stamp one account onto usage that might come from another.
    func observeCodex() -> Outcome {
        let homes: [String]
        if let raw = environment.value(for: "CODEX_HOME")?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            homes = [raw]
        } else {
            homes = ["~/.config/codex", "~/.codex"]
        }

        if keychain.genericPasswordExists(service: CodexAuthStore.keychainService) != false {
            return .unresolved(reason: "keychain credential present or unverifiable — identity unresolved this launch")
        }
        return observeCodex(homes: homes)
    }

    enum CodexHomeCredential: Sendable, Equatable {
        case verified(identityKey: String, label: String?)
        case missing, malformed, unreadable, keychainPermission, wrongAccount

        var recoveryMessage: String? {
            switch self {
            case .verified:
                return nil
            case .missing:
                return "Codex did not save a readable sign-in in this home."
            case .malformed:
                return "Codex saved sign-in data that QuotaBar could not read. Check this home's Codex configuration and sign in again."
            case .unreadable:
                return "QuotaBar couldn't read the Codex sign-in. Check the file permissions or unlock your login Keychain, then retry."
            case .keychainPermission:
                return "Allow QuotaBar to read this account's Codex item in Keychain, then retry."
            case .wrongAccount:
                return "Codex signed in with a different account. Choose the original ChatGPT account and sign in again."
            }
        }
    }

    /// Inspect one exact Codex home without considering any other profile's credential. File data
    /// wins when present; Keychain is consulted only for the exact account derived from this home.
    func inspectCodexHome(_ home: String, expectedIdentity: String? = nil, allowKeychain: Bool) -> CodexHomeCredential {
        let text: String?
        do {
            text = try files.readTextIfPresent(home + "/auth.json")
        } catch {
            return .unreadable
        }
        if let text {
            return Self.verifyCodexAuth(text, expectedIdentity: expectedIdentity)
        }
        guard allowKeychain, home.hasPrefix("/") else { return .missing }
        do {
            guard let value = try keychain.readGenericPasswordForRefresh(
                service: CodexAuthStore.keychainService,
                account: CodexAuthStore.keychainAccount(forCodexHome: home)
            ) else { return .missing }
            return Self.verifyCodexAuth(value, expectedIdentity: expectedIdentity)
        } catch KeychainError.interactionNotAllowed {
            return .keychainPermission
        } catch {
            return .unreadable
        }
    }

    private static func verifyCodexAuth(_ text: String, expectedIdentity: String?) -> CodexHomeCredential {
        guard let auth = CodexAuthStore.parseAuth(text),
              auth.tokens?.accessToken?.nilIfEmpty != nil,
              let identity = CodexAuthStore.accountIdentity(in: auth)
        else { return .malformed }
        if let expectedIdentity, identity.caseInsensitiveCompare(expectedIdentity) != .orderedSame {
            return .wrongAccount
        }
        let payload = auth.tokens?.idToken.flatMap { ProviderParse.jwtPayload($0) }
        return .verified(identityKey: identity, label: (payload?["email"] as? String)?.nilIfEmpty)
    }

    /// Observe one explicitly configured Codex home. Registered homes may use their exact scoped
    /// Keychain item; unregistered homes stay file-only so another profile is never borrowed.
    func observeCodex(home: String, allowScopedKeychain: Bool = false) -> Outcome {
        switch inspectCodexHome(home, allowKeychain: allowScopedKeychain) {
        case .verified(let identity, let label):
            return .resolved(identityKey: identity, label: label, anchor: home)
        case .missing:
            return .absent
        case let credential:
            return .unresolved(reason: credential.recoveryMessage ?? "credentials present but no account identity")
        }
    }

    private func observeCodex(homes: [String]) -> Outcome {
        var sawFootprint = false
        for home in homes {
            let anchor = expandTilde(home.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !anchor.isEmpty else { continue }
            switch inspectCodexHome(anchor, allowKeychain: false) {
            case .verified(let identity, let label):
                return .resolved(identityKey: identity, label: label, anchor: anchor)
            case .missing:
                continue
            case .malformed, .unreadable, .keychainPermission, .wrongAccount:
                sawFootprint = true
            }
        }
        return sawFootprint
            ? .unresolved(reason: "credentials present but no account identity")
            : .absent
    }

    static func chatGPTAccountID(inIDTokenPayload payload: [String: Any]?) -> String? {
        guard let payload else { return nil }
        let authClaim = payload["https://api.openai.com/auth"] as? [String: Any]
        let raw = (authClaim?["chatgpt_account_id"] ?? payload["chatgpt_account_id"]) as? String
        return raw?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}
