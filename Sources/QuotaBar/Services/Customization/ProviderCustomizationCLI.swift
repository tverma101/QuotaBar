import Darwin
import Foundation

/// The running app owns both settings stores. CLI requests use a private per-call directory;
/// the notification only identifies that directory and wakes the app.
public enum ProviderCustomizationCLI {
    public static let help = """
    Usage: quotabar customize list
           quotabar customize show <provider>
           quotabar customize enable|disable <provider>
           quotabar customize menu-bar <provider|all|codex-family> <show|hide>
           quotabar customize metric <provider> <metric> <show|hide|always|on-demand|pin|unpin>
           quotabar customize move <provider> <first|last>
           quotabar customize move <provider> <before|after> <provider>
           quotabar customize move <provider> <metric> <first|last>
           quotabar customize move <provider> <metric> <before|after> <metric>
           quotabar customize reset <provider>
           quotabar customize undo
           quotabar customize export [file] [--force]
           quotabar customize import <file> [--check]
           quotabar customize history [<provider> <include|exclude>]

    Use the names you see in QuotaBar ("7 Days", "Claude") or the IDs from list and show.
    "codex" means every Codex account. If one account has the ID "claude", use "claude-family"
    for all of them. Grok Build is one card for every account you have signed in to; history lists
    the earlier accounts it counts. Reset clears undo, so export first to keep a copy.

    Output is JSON. Add --table for a readable view. Keep QuotaBar open; changes show right away.
    """

    public static let settingsHelp = """
    Usage: quotabar settings list
           quotabar settings get <setting>
           quotabar settings set <setting> <value>

    Examples: quotabar settings get token-speed-focus --table
              quotabar settings set token-speed-middle-period 14-days

    Output is JSON. Add --table for a readable view. Keep QuotaBar open; changes show right away.
    """

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    struct ProviderState: Codable {
        let id: String
        let name: String
        let enabled: Bool
        let menuBarVisible: Bool
        let metrics: [MetricState]?
    }

    struct MetricState: Codable {
        let id: String
        let title: String
        let visible: Bool
        let onDemand: Bool
        let pinned: Bool
        let pinnable: Bool
    }

    struct Response: Codable {
        struct HistoryState: Codable {
            let id: String
            let name: String?
            let included: Bool
            let days: Int
            let firstDay: String?
            let lastDay: String?
            let totalTokens: Int
        }

        struct SettingState: Codable {
            let name: String
            let title: String
            let value: String
            let options: [String]
        }

        static let version = "quotabar.customize.v1"
        var schema = Self.version
        var providers: [ProviderState] = []
        var retainedHistory: [HistoryState]?
        var menuBarUsageShown: Bool?
        var allCodexAccountsHidden: Bool?
        var settings: [SettingState]?
        var document: CustomizationDocument?
        var layoutValid: Bool?
        /// Things worth knowing about a change that worked, such as accounts it left out.
        var notes: [String]?
        var error: String?
    }

    private static let signal = Notification.Name("com.quotabar.customize")

    /// Large enough for a full layout file, small enough to refuse anything else.
    private static let maximumRequestBytes = 1 << 20

    /// What to print, plus notes for standard error.
    public struct Output: Sendable {
        public let text: String
        public let notes: [String]
    }

    public static func run(_ commandLine: [String], bundleIdentifier: String) async throws -> Output {
        var arguments = commandLine
        func takeFlag(_ flag: String) -> Bool {
            let count = arguments.count
            arguments.removeAll { $0 == flag }
            return arguments.count != count
        }
        let table = takeFlag("--table")
        let force = takeFlag("--force")
        let check = takeFlag("--check")
        if let flag = arguments.first(where: { $0.hasPrefix("--") }) { throw Failure("Unknown option \(flag).") }
        guard !force || (arguments.count == 2 && arguments[0] == "export") else {
            throw Failure("--force only works with 'customize export <file>'.")
        }
        guard !check || (arguments.count == 2 && arguments[0] == "import") else {
            throw Failure("--check only works with 'customize import <file>'.")
        }

        var file: URL?
        var document: CustomizationDocument?
        if arguments.count == 2, ["export", "import"].contains(arguments[0]) {
            let url = URL(fileURLWithPath: (arguments.removeLast() as NSString).expandingTildeInPath)
            file = url
            if arguments[0] == "import" {
                document = try readLayout(at: url)
                if check { arguments[0] = "check-import" }
            }
        } else if arguments == ["import"] {
            throw Failure("Provide a layout file: quotabar customize import <file>")
        }
        let isExport = arguments == ["export"]
        if isExport, !force, let file, FileManager.default.fileExists(atPath: file.path) {
            throw Failure("\(file.path) already exists. Choose another name or add --force to replace it.")
        }

        let (data, response) = try await send(.parse(arguments, document: document), bundleIdentifier: bundleIdentifier)
        let notes = response.notes ?? []
        guard isExport else { return Output(text: table ? response.table : String(decoding: data, as: UTF8.self), notes: notes) }
        guard let layout = response.document else { throw Failure("QuotaBar returned no layout. Update QuotaBar, then try again.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(layout), as: UTF8.self)
        guard let file else { return Output(text: text, notes: notes) }
        do {
            try Data((text + "\n").utf8).write(to: file, options: force ? .atomic : .withoutOverwriting)
        } catch let error as CocoaError where !force && error.code == .fileWriteFileExists {
            throw Failure("\(file.path) already exists. Choose another name or add --force to replace it.")
        }
        return Output(text: "Saved your layout to \(file.path)", notes: notes)
    }

    private static func readLayout(at url: URL) throws -> CustomizationDocument {
        try .read(readRegularFile(at: url, flags: O_RDONLY | O_NONBLOCK))
    }

    private static func readRegularFile(at url: URL, flags: Int32) throws -> Data {
        // Check the opened file itself. Nonblocking open also lets us refuse a named pipe
        // before a read can wait for a writer.
        let descriptor = open(url.path, flags)
        guard descriptor >= 0 else {
            throw Failure("Couldn't open \(url.path): \(String(cString: strerror(errno))).")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size <= maximumRequestBytes else {
            throw Failure("Use a regular layout file no larger than 1 MiB.")
        }
        let data = try handle.read(upToCount: maximumRequestBytes + 1) ?? Data()
        guard data.count <= maximumRequestBytes else { throw Failure("That layout file is too large.") }
        return data
    }

    private static func send(_ request: Request, bundleIdentifier: String) async throws -> (Data, Response) {
        let body = try JSONEncoder().encode(request)
        guard body.count <= maximumRequestBytes else { throw Failure("That layout file is too large.") }
        let id = UUID()
        let directory = requestDirectory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        try body.write(to: directory.appendingPathComponent("request.json"), options: .atomic)
        DistributedNotificationCenter.default().postNotificationName(
            signal, object: bundleIdentifier, userInfo: ["id": id.uuidString], deliverImmediately: true
        )
        let deadline = ContinuousClock.now + .seconds(5)
        let reply = directory.appendingPathComponent("response.json")
        repeat {
            do {
                let data = try Data(contentsOf: reply)
                let response = try JSONDecoder().decode(Response.self, from: data)
                guard response.schema == Response.version else { throw Failure("Unsupported customization response.") }
                if let error = response.error { throw Failure(error) }
                return (data, response)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                try await Task.sleep(for: .milliseconds(40))
            }
        } while ContinuousClock.now < deadline
        throw Failure("QuotaBar did not respond. Make sure the latest QuotaBar is open, then try again.")
    }

    @MainActor
    static func observe(
        bundleIdentifier: String,
        apply: @escaping @MainActor @Sendable (Request) throws -> Response
    ) -> any NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(forName: signal, object: bundleIdentifier, queue: .main) { note in
            guard let text = note.userInfo?["id"] as? String, let id = UUID(uuidString: text) else { return }
            MainActor.assumeIsolated { respond(id, apply: apply) }
        }
    }

    private static func requestDirectory(_ id: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("quotabar-customize-\(id.uuidString)", isDirectory: true)
    }

    @MainActor
    private static func respond(_ id: UUID, apply: (Request) throws -> Response) {
        let directory = requestDirectory(id)
        let files = FileManager.default
        guard let attrs = try? files.attributesOfItem(atPath: directory.path),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700 else { return }
        let path = directory.appendingPathComponent("request.json")
        let claimed = directory.appendingPathComponent("processing.json")
        // One observer owns the request even if the same notification reaches two app instances.
        guard rename(path.path, claimed.path) == 0 else { return }
        let response: Response
        do {
            let data = try readRegularFile(at: claimed, flags: O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
            let request = try JSONDecoder().decode(Request.self, from: data)
            let valid = try Request.parse([request.action] + request.arguments, document: request.document)
            guard valid == request else { throw Failure("Invalid customization request.") }
            response = try apply(request)
        } catch {
            response = Response(error: error.localizedDescription)
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(response).write(to: directory.appendingPathComponent("response.json"), options: .atomic)
        } catch {
            AppLog.warn(.config, "Could not return the CLI customization response")
        }
    }
}
