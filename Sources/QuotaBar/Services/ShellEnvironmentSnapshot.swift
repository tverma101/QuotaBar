import Foundation

/// The login-shell facts identity resolution depends on (provider home overrides and OAuth endpoint
/// switches), persisted after every successful shell capture. Shell exports change ~never between
/// launches, so `ProcessEnvironmentReader` PINS these keys to the persisted facts for the whole
/// session: every reader sees the same values no matter when the async login-shell capture lands,
/// and a slow shell can't make an exported override read as "not set". A changed export applies
/// from the next launch. Only a genuinely first launch (no snapshot yet) has nothing to pin.
struct ShellEnvironmentSnapshot: Codable, Equatable, Sendable {
    /// Keys persisted in original v1 snapshots written before local-history path overrides were
    /// added. A decoded snapshot lacking `capturedKeyList` only pins these keys so newly added
    /// path overrides fall back to the live capture until the next refresh persists them.
    private static let legacyV1CapturedKeys: Set<String> = [
        "CLAUDE_CONFIG_DIR", "CODEX_HOME", "FREEBUFF_CONFIG_DIR", "NEXT_PUBLIC_CB_ENVIRONMENT",
        "ORCA_CODEX_HOME", "ORCA_USER_DATA_PATH", "OPENUSAGE_CODEX_HOMES", "XDG_CONFIG_HOME",
        "USER_TYPE", "USE_LOCAL_OAUTH", "USE_STAGING_OAUTH",
        "CLAUDE_LOCAL_OAUTH_API_BASE", "CLAUDE_CODE_CUSTOM_OAUTH_URL",
    ]

    /// Identity-relevant and local-history path configuration variables (non-secret). Secrets
    /// (API keys, tokens) must never be added here — the snapshot lives in UserDefaults as plain
    /// text. Pinning local-history path variables here also keeps short-lived scan workers from
    /// spawning a login shell on every pass just to confirm they are unset.
    static let capturedKeys = [
        "CLAUDE_CONFIG_DIR", "CODEX_HOME", "FREEBUFF_CONFIG_DIR", "NEXT_PUBLIC_CB_ENVIRONMENT",
        "ORCA_CODEX_HOME", "ORCA_USER_DATA_PATH", "OPENUSAGE_CODEX_HOMES", "XDG_CONFIG_HOME",
        "USER_TYPE", "USE_LOCAL_OAUTH", "USE_STAGING_OAUTH",
        "CLAUDE_LOCAL_OAUTH_API_BASE", "CLAUDE_CODE_CUSTOM_OAUTH_URL",
        "XDG_DATA_HOME", "OPENCODE_DATA_DIR", "QUOTABAR_OPENCODE_HISTORY_DIRS",
        "HERMES_HOME", "CODEX_ROUTER_STATE_DIR", "MODEL_ROUTER_STATE_DIR",
        "OPENUSAGE_CODEX_ROUTER_USAGE_EVENTS", "MODEL_ROUTER_CHATGPT_ACCOUNT_POOL",
        "MODEL_ROUTER_CHATGPT_ACCOUNT_HOMES", "QUOTABAR_OPENCODE_MUSE_SESSIONS",
        "MUSE_AUTH_PATH", "PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR",
        "OPENUSAGE_CODEX_PROXY_USAGE_DB", "FCC_USAGE_DB", "FACTORY_HOME", "GROK_HOME",
    ]

    /// Captured values. A key absent here was verifiably NOT exported at capture time — that absence
    /// is a cached fact too: the reader stops here, so an absent key reads as "no override".
    var values: [String: String]
    var capturedAt: Date
    /// Keys covered when this snapshot was captured (`nil` only for pre-upgrade v1 blobs).
    var capturedKeyList: [String]?

    init(values: [String: String], capturedAt: Date, capturedKeyList: [String]? = Self.capturedKeys) {
        self.values = values
        self.capturedAt = capturedAt
        self.capturedKeyList = capturedKeyList
    }

    func covers(_ key: String) -> Bool {
        if let capturedKeyList {
            return capturedKeyList.contains(key)
        }
        return Self.legacyV1CapturedKeys.contains(key)
    }

    /// Values for every captured key as the (warm) login-shell layer reports them, or `nil` when the
    /// capture failed — a real login shell always exports PATH/HOME, so an empty capture means the
    /// spawn or parse failed and its "facts" must not be persisted.
    static func current(
        shellEnvironment: LoginShellEnvironment = .shared,
        capturedAt: Date = Date()
    ) -> ShellEnvironmentSnapshot? {
        guard shellEnvironment.capturedSuccessfully else { return nil }
        var values: [String: String] = [:]
        for key in capturedKeys {
            if let value = shellEnvironment.value(for: key) { values[key] = value }
        }
        return ShellEnvironmentSnapshot(values: values, capturedAt: capturedAt)
    }
}

/// UserDefaults persistence for the snapshot (`openusage.shellEnvSnapshot.v1`). A class so the
/// post-launch refresh task can carry it across actors; UserDefaults itself is thread-safe.
final class ShellEnvironmentSnapshotStore: @unchecked Sendable {
    static let storageKey = "openusage.shellEnvSnapshot.v1"

    /// The snapshot as it existed at process start, decoded once and memoized (a `static let` is
    /// thread-safe lazy). `ProcessEnvironmentReader` consults this on every identity-key read, so it
    /// must not re-hit UserDefaults each time. Deliberately frozen for the process lifetime — that
    /// freeze IS the session pin; the refresh task's newer facts apply from the next launch.
    static let launchSnapshot: ShellEnvironmentSnapshot? =
        ShellEnvironmentSnapshotStore(defaults: .standard).load()

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load() -> ShellEnvironmentSnapshot? {
        guard let data = defaults.data(forKey: Self.storageKey) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(ShellEnvironmentSnapshot.self, from: data) else {
            AppLog.warn(.config, "shell-environment snapshot was undecodable; discarding it")
            defaults.removeObject(forKey: Self.storageKey)
            return nil
        }
        return snapshot
    }

    func save(_ snapshot: ShellEnvironmentSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else {
            AppLog.error(.config, "failed to encode shell-environment snapshot; keeping the previous one")
            return
        }
        defaults.set(data, forKey: Self.storageKey)
    }

    /// Wait (off-main, bounded by the capture's own subprocess timeout) for the login-shell capture
    /// kicked off by `prewarm()`, then persist a fresh snapshot of its facts. A failed capture
    /// persists nothing — the previous snapshot's facts stay in place. Callers retain the task and
    /// cancel it on teardown.
    func startRefreshTask(shellEnvironment: LoginShellEnvironment = .shared) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [self] in
            guard shellEnvironment.ensureCaptured(),
                  let snapshot = ShellEnvironmentSnapshot.current(shellEnvironment: shellEnvironment)
            else {
                AppLog.warn(.config, "login-shell capture failed; keeping the previous shell-environment snapshot")
                return
            }
            let previous = load()
            save(snapshot)
            if let previous, previous.values != snapshot.values {
                AppLog.info(.config, "login-shell environment snapshot changed since the last capture; launch-time readers pick it up next launch")
            }
        }
    }
}
