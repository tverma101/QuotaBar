import Foundation

/// Backs `quotabar accounts`: lets scripts and agents register extra Codex homes without opening
/// Settings. It writes the same path-only registration list Settings uses, verifies each home with
/// Codex's own saved sign-in (never the Keychain from the CLI), and asks a running app to reload its
/// account cards. Nothing here reads or prints credential material.
public enum CodexAccountsCLI {
    /// Posted after the registration list changes so a running app rebuilds its Codex cards.
    public static let changedNotification = Notification.Name("com.quotabar.codexAccountsChanged")

    public enum Failure: Error, LocalizedError, Equatable {
        case invalidPath
        case alreadyRegistered(String)
        case notRegistered(String)
        case notVerified(String)
        case unknownAccount(String)
        case invalidMode
        case notRemoved(String)

        public var errorDescription: String? {
            switch self {
            case .invalidPath:
                return "Give an absolute or ~-relative path to a Codex home folder."
            case .alreadyRegistered(let home):
                return "\(home) is already registered."
            case .notRegistered(let home):
                return "\(home) is not registered."
            case .notVerified(let reason):
                return "\(reason) Run `CODEX_HOME=<home> codex login` first, or use Customize → Codex → Manage Accounts."
            case .unknownAccount(let id):
                return "Unknown Codex account \(id). Use an exact account ID from `quotabar accounts list`."
            case .invalidMode:
                return "Choose automatic or link-only."
            case .notRemoved(let id):
                return "\(id) does not have an expired link to restore."
            }
        }
    }

    @MainActor
    public static func list(defaults: UserDefaults) throws -> Data {
        let homes = CodexAccountRegistrationStore(defaults: defaults).registeredHomes
        let policy = CodexAccountLinkPolicy(defaults: defaults)
        let accounts = ProviderAccountsStore(defaults: defaults).records
            .filter { $0.family == "codex" && !$0.removedTombstone }
            .map { AccountLink(id: $0.id, visibility: policy.status(identity: $0.identityKey)) }
        return try encode(["codex": AccountList(registeredHomes: homes, accounts: accounts)])
    }

    @MainActor
    public static func setVisibility(accountID: String, mode rawMode: String, defaults: UserDefaults) throws -> Data {
        guard let mode = CodexAccountLinkPolicy.Mode(rawValue: rawMode) else { throw Failure.invalidMode }
        let record = try account(id: accountID, defaults: defaults)
        let policy = CodexAccountLinkPolicy(defaults: defaults)
        policy.setMode(mode, identity: record.identityKey)
        notifyRunningApp()
        return try encode(AccountLink(id: record.id, visibility: policy.status(identity: record.identityKey)))
    }

    @MainActor
    public static func restore(accountID: String, defaults: UserDefaults) throws -> Data {
        let record = try account(id: accountID, defaults: defaults)
        let policy = CodexAccountLinkPolicy(defaults: defaults)
        guard policy.status(identity: record.identityKey).state == .removed else { throw Failure.notRemoved(record.id) }
        policy.restore(identity: record.identityKey)
        notifyRunningApp()
        return try encode(AccountLink(id: record.id, visibility: policy.status(identity: record.identityKey)))
    }

    private struct AccountLink: Encodable {
        let id: String
        let visibility: CodexAccountLinkPolicy.Status
    }

    private struct AccountList: Encodable {
        let registeredHomes: [String]
        let accounts: [AccountLink]
        let freeRetentionDays = CodexAccountLinkPolicy.freeRetentionDays
    }

    @MainActor
    private static func account(id: String, defaults: UserDefaults) throws -> ProviderAccountRecord {
        guard let record = ProviderAccountsStore(defaults: defaults).records.first(where: {
            $0.family == "codex" && $0.id == id && !$0.removedTombstone
        }) else { throw Failure.unknownAccount(id) }
        return record
    }

    @MainActor
    public static func add(home rawHome: String, defaults: UserDefaults) async throws -> Data {
        // Registration persists absolute paths only (the store refuses anything else), so a
        // relative spelling must fail here instead of verifying against the caller's working
        // directory and then silently registering nothing.
        guard let home = CodexAccountRegistrationStore.normalizedHome(rawHome), home.hasPrefix("/") else {
            throw Failure.invalidPath
        }
        let store = CodexAccountRegistrationStore(defaults: defaults)
        guard !store.registeredHomes.contains(home) else { throw Failure.alreadyRegistered(home) }
        let credential = await loadOffMainActor {
            DefaultAccountObserver().inspectCodexHome(home, allowKeychain: false)
        }
        guard case .verified(_, let label) = credential else {
            throw Failure.notVerified(credential.recoveryMessage ?? "Codex did not save a readable sign-in in this home.")
        }
        guard store.register(normalizedAbsoluteHome: home) else { throw Failure.alreadyRegistered(home) }
        notifyRunningApp()
        var reply: [String: String] = ["registered": home]
        if let label { reply["account"] = label }
        return try encode(reply)
    }

    @MainActor
    public static func remove(home rawHome: String, defaults: UserDefaults) throws -> Data {
        guard let home = CodexAccountRegistrationStore.normalizedHome(rawHome) else { throw Failure.invalidPath }
        let store = CodexAccountRegistrationStore(defaults: defaults)
        guard store.registeredHomes.contains(home) else { throw Failure.notRegistered(home) }
        store.remove(home: home)
        notifyRunningApp()
        return try encode(["removed": home])
    }

    private static func notifyRunningApp() {
        DistributedNotificationCenter.default().postNotificationName(
            changedNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
