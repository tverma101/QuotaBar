import Foundation

/// Extra Antigravity accounts: a name and the folder the user signs in to `agy` with.
///
/// The engine runs the official `agy usage --json` once per folder (see `accounts.rs`). Nothing here
/// reads, copies, or checks for a login. The list stays in `~/.quotabar`, so updates keep it.
public struct AntigravityAccounts: Sendable {
    public struct Account: Codable, Equatable, Sendable {
        public let name: String
        public let home: String

        /// The one-time sign-in, typed by the user: QuotaBar never runs it.
        public var signInCommand: String {
            "HOME='\(home.replacingOccurrences(of: "'", with: "'\\''"))' agy"
        }
    }

    /// Posted by the CLI after a change so a running app reads the new list right away.
    static let changedNotification = Notification.Name("com.quotabar.antigravityAccounts.changed")
    static let registrySubpath = ".quotabar/antigravity-accounts.json"
    static let mainAccountName = "Main"
    static let maximumCount = 8

    private struct Registry: Codable {
        var version = 1
        var accounts: [Account]
    }

    private let userHome: URL
    private let files: any TextFileAccessing
    private var registry: URL { userHome.appendingPathComponent(Self.registrySubpath) }

    public init() {
        self.init(userHome: FileManager.default.homeDirectoryForCurrentUser)
    }

    init(userHome: URL, files: any TextFileAccessing = LocalTextFileAccessor()) {
        self.userHome = userHome
        self.files = files
    }

    public func list() throws -> [Account] {
        guard let text = try files.readTextIfPresent(registry.path) else { return [] }
        guard let saved = try? JSONDecoder().decode(Registry.self, from: Data(text.utf8)), saved.version == 1 else {
            throw AccountError.unreadable(registry.path)
        }
        return saved.accounts
    }

    /// Creates the folder when it doesn't exist yet. Without `folder`, the account gets one inside
    /// `~/.quotabar/antigravity`.
    @discardableResult
    public func add(name rawName: String, folder: String?) throws -> Account {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 40, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw AccountError.invalidName
        }
        var accounts = try list()
        guard !Self.matches(name, Self.mainAccountName), !accounts.contains(where: { Self.matches($0.name, name) }) else {
            throw AccountError.nameTaken(name)
        }
        guard accounts.count < Self.maximumCount else { throw AccountError.tooMany }

        let home = try resolvedHome(folder, name: name)
        let used = [userHome.path] + accounts.map(\.home)
        guard !used.contains(where: { Self.resolved($0) == Self.resolved(home.path) }) else {
            throw AccountError.folderTaken(home.path)
        }
        // The folder will hold a login, so only this user may open one QuotaBar creates.
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let account = Account(name: name, home: home.path)
        accounts.append(account)
        try save(accounts)
        return account
    }

    /// Forgets the account. Its folder holds the user's own login and history, so it stays.
    @discardableResult
    public func remove(name: String) throws -> Account {
        var accounts = try list()
        guard let index = accounts.firstIndex(where: { Self.matches($0.name, name) }) else {
            throw AccountError.notFound(name)
        }
        let removed = accounts.remove(at: index)
        try save(accounts)
        return removed
    }

    public static func notifyRunningApp() {
        DistributedNotificationCenter.default().postNotificationName(
            changedNotification, object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    private func save(_ accounts: [Account]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(Registry(accounts: accounts)), as: UTF8.self)
        try files.writeText(registry.path, text + "\n")
    }

    private func resolvedHome(_ folder: String?, name: String) throws -> URL {
        if let folder {
            let expanded = (folder as NSString).expandingTildeInPath
            guard !expanded.isEmpty else { throw AccountError.invalidName }
            // Relative paths start at the directory the command ran in.
            return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        let slug = name.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-")
        guard !slug.isEmpty else { throw AccountError.needsFolder(name) }
        return userHome.appendingPathComponent(".quotabar/antigravity/\(slug)", isDirectory: true).standardizedFileURL
    }

    private static func matches(_ left: String, _ right: String) -> Bool {
        left.caseInsensitiveCompare(right) == .orderedSame
    }

    private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    enum AccountError: LocalizedError, Equatable {
        case unreadable(String)
        case invalidName
        case nameTaken(String)
        case folderTaken(String)
        case needsFolder(String)
        case notFound(String)
        case tooMany

        var errorDescription: String? {
            switch self {
            case .unreadable(let path):
                "The Antigravity account list could not be read: \(path). Fix or move that file, then try again."
            case .invalidName: "Use an account name between 1 and 40 characters."
            case .nameTaken(let name): "An Antigravity account named \(name) already exists."
            case .folderTaken(let path): "That folder already belongs to another Antigravity account: \(path)"
            case .needsFolder(let name): "Choose a folder for \(name) with --home <folder>."
            case .notFound(let name): "No Antigravity account named \(name). Run 'quotabar provider account list'."
            case .tooMany: "QuotaBar supports up to \(AntigravityAccounts.maximumCount) extra Antigravity accounts."
            }
        }
    }
}
