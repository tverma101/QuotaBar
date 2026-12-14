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
            }
        }
    }

    @MainActor
    public static func list(defaults: UserDefaults, settingsDomainName: String? = nil) throws -> Data {
        let homes = try CodexAccountRegistrationStore.readHomes(
            defaults: defaults, file: settingsDomainName.flatMap(CodexAccountRegistrationStore.file(for:))
        )
        return try encode(["codex": ["registeredHomes": homes]])
    }

    @MainActor
    public static func add(
        home rawHome: String, defaults: UserDefaults, settingsDomainName: String? = nil
    ) async throws -> Data {
        guard let home = CodexAccountRegistrationStore.normalizedHome(rawHome) else { throw Failure.invalidPath }
        let store = CodexAccountRegistrationStore(
            defaults: defaults, storageFile: settingsDomainName.flatMap(CodexAccountRegistrationStore.file(for:))
        )
        guard !store.registeredHomes.contains(home) else { throw Failure.alreadyRegistered(home) }
        let credential = await loadOffMainActor {
            DefaultAccountObserver().inspectCodexHome(home, allowKeychain: false)
        }
        guard case .verified(_, let label) = credential else {
            throw Failure.notVerified(credential.recoveryMessage ?? "Codex did not save a readable sign-in in this home.")
        }
        guard try store.register(normalizedAbsoluteHome: home) else { throw Failure.alreadyRegistered(home) }
        notifyRunningApp()
        var reply: [String: String] = ["registered": home]
        if let label { reply["account"] = label }
        return try encode(reply)
    }

    @MainActor
    public static func remove(
        home rawHome: String, defaults: UserDefaults, settingsDomainName: String? = nil
    ) throws -> Data {
        guard let home = CodexAccountRegistrationStore.normalizedHome(rawHome) else { throw Failure.invalidPath }
        let store = CodexAccountRegistrationStore(
            defaults: defaults, storageFile: settingsDomainName.flatMap(CodexAccountRegistrationStore.file(for:))
        )
        guard try store.remove(home: home) else { throw Failure.notRegistered(home) }
        notifyRunningApp()
        return try encode(["removed": home])
    }

    private static func notifyRunningApp() {
        DistributedNotificationCenter.default().postNotificationName(
            changedNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
