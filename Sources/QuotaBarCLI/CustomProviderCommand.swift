import Darwin
import Foundation
import QuotaBar

enum CustomProviderCommand: Equatable {
    case add(provider: String, subscription: String, name: String?)
    case list
    case receive(provider: String, subscription: String)
    case setQuota(provider: String, configuration: String)
    case listQuotas
    case removeQuota(provider: String)
    case addCard(file: String)
    case listCards
    case removeCard(id: String)
    case card([String])
    case history(ProviderHistoryCommand)
    case addAntigravityAccount(name: String, folder: String?)
    case listAntigravityAccounts
    case removeAntigravityAccount(name: String)
    case help

    static func parse(_ arguments: [String]) throws -> Self {
        if arguments.first == "history" {
            return .history(try ProviderHistoryCommand.parse(Array(arguments.dropFirst())))
        }
        if arguments.first == "quota" {
            switch Array(arguments.dropFirst()) {
            case ["list"]: return .listQuotas
            case let args where args.count == 3 && args[0] == "set":
                return .setQuota(provider: args[1].lowercased(), configuration: args[2])
            case let args where args.count == 2 && args[0] == "remove":
                return .removeQuota(provider: args[1].lowercased())
            default:
                throw CLIError.usage("Use 'quotabar provider --help' for custom quota commands.")
            }
        }
        if arguments.first == "account" {
            let args = Array(arguments.dropFirst())
            if args == ["list"] || args == ["list", "antigravity"] { return .listAntigravityAccounts }
            guard args.count >= 3, args[1].lowercased() == "antigravity" else {
                throw CLIError.usage("Extra accounts here are for antigravity. For Codex, use 'quotabar accounts'.")
            }
            switch args[0] {
            case "add" where args.count == 3: return .addAntigravityAccount(name: args[2], folder: nil)
            case "add" where args.count == 5 && args[3] == "--home":
                return .addAntigravityAccount(name: args[2], folder: args[4])
            case "remove" where args.count == 3: return .removeAntigravityAccount(name: args[2])
            default: throw CLIError.usage("Use 'quotabar provider --help' for account commands.")
            }
        }
        if arguments.first == "card" {
            switch Array(arguments.dropFirst()) {
            case ["list"]: return .listCards
            case let args where args.count == 2 && args[0] == "add": return .addCard(file: args[1])
            case let args where args.count == 2 && args[0] == "remove": return .removeCard(id: args[1].lowercased())
            case let args where args.first.map(ProviderCardCLI.commands.contains) == true: return .card(args)
            default: throw CLIError.usage("Use 'quotabar provider card help' for provider card commands.")
            }
        }
        switch arguments.first {
        case nil, "help", "--help", "-h":
            return .help
        case "list" where arguments.count == 1:
            return .list
        case "add" where arguments.count == 3:
            return .add(provider: arguments[1], subscription: arguments[2], name: nil)
        case "add" where arguments.count == 5 && arguments[3] == "--name":
            return .add(provider: arguments[1], subscription: arguments[2], name: arguments[4])
        case "receive" where arguments.count == 3:
            return .receive(provider: arguments[1], subscription: arguments[2])
        default:
            throw CLIError.usage("Use 'quotabar provider --help' for custom provider commands.")
        }
    }

    func run() async throws {
        let data: Data
        switch self {
        case .help:
            print(Self.usage)
            return
        case let .history(command):
            print(try command.run())
            return
        case let .card(arguments):
            print(try await ProviderCardCLI.run(arguments))
            return
        case let .addAntigravityAccount(name, folder):
            let account = try AntigravityAccounts().add(name: name, folder: folder)
            AntigravityAccounts.notifyRunningApp()
            print("""
            Added \(account.name). Sign in to it once:

              \(account.signInCommand)

            Then refresh QuotaBar.
            """)
            return
        case let .removeAntigravityAccount(name):
            let account = try AntigravityAccounts().remove(name: name)
            AntigravityAccounts.notifyRunningApp()
            print("Removed \(account.name). Its folder and sign-in are still at \(account.home).")
            return
        case .listAntigravityAccounts:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            data = try encoder.encode(AntigravityAccounts().list())
        case .list:
            data = try await CustomProviderUsage.list()
        case let .add(provider, subscription, name):
            data = try await CustomProviderUsage.add(provider: provider, subscription: subscription, name: name)
        case let .receive(provider, subscription):
            data = try await Self.receive(provider: provider, subscription: subscription)
        case .listQuotas:
            data = try JSONEncoder().encode(CustomProviderQuotas().list())
        case let .setQuota(provider, configuration):
            let store = CustomProviderQuotas()
            do {
                try store.set(provider: provider, source: URL(fileURLWithPath: (configuration as NSString).expandingTildeInPath))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                throw MessageError(message: "Quota configuration file not found: \(configuration)")
            }
            data = try JSONEncoder().encode(store.list())
        case let .removeQuota(provider):
            let store = CustomProviderQuotas()
            try store.remove(provider: provider)
            data = try JSONEncoder().encode(store.list())
        case let .addCard(file):
            let store = ProviderCardStore()
            do {
                _ = try store.add(URL(fileURLWithPath: (file as NSString).expandingTildeInPath))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                throw MessageError(message: "Provider card file not found: \(file)")
            }
            ProviderCardStore.notifyRunningApp()
            data = try JSONEncoder().encode(store.ids())
        case .listCards:
            data = try JSONEncoder().encode(ProviderCardStore().ids())
        case let .removeCard(id):
            let store = ProviderCardStore()
            try store.remove(id)
            ProviderCardStore.notifyRunningApp()
            data = try JSONEncoder().encode(store.ids())
        }
        FileHandle.standardOutput.write(data + Data([10]))
    }

    private struct Counts: Codable {
        var recorded = 0
        var duplicates = 0
    }

    /// Read from the pipe in bounded blocks. Commit every complete block so a long-running proxy
    /// can leave stdin open and still see its latest records in the dashboard.
    static func receive(
        provider: String,
        subscription: String,
        input: FileHandle = .standardInput,
        writeBatch: (String, String, [[String: Any]]) async throws -> Data = CustomProviderUsage.receive
    ) async throws -> Data {
        var line = Data()
        var lineNumber = 1
        var totals = Counts()
        var pending = [[String: Any]]()
        let blockSize = 16_384
        var buffer = [UInt8](repeating: 0, count: blockSize)

        func finishLine() throws {
            defer {
                line.removeAll(keepingCapacity: true)
                lineNumber += 1
            }
            guard !line.allSatisfy({ $0 == 9 || $0 == 13 || $0 == 32 }) else { return }
            guard let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                throw CLIError.usage("Invalid JSON receipt on line \(lineNumber).")
            }
            pending.append(record)
        }

        func flush() async throws {
            guard !pending.isEmpty else { return }
            let data = try await writeBatch(provider, subscription, pending)
            let reply = try JSONDecoder().decode(Counts.self, from: data)
            totals.recorded += reply.recorded
            totals.duplicates += reply.duplicates
            pending.removeAll(keepingCapacity: true)
        }

        // POSIX read returns available bytes from a live pipe without waiting for a full block.
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(input.fileDescriptor, $0.baseAddress, blockSize) }
            if count < 0 {
                if errno == EINTR { continue }
                throw CocoaError(.fileReadUnknown)
            }
            if count == 0 { break }
            for byte in buffer.prefix(count) {
                if byte == 10 {
                    try finishLine()
                    if pending.count == 64 { try await flush() }
                } else {
                    guard line.count < 8192 else {
                        throw CLIError.usage("Receipt on line \(lineNumber) exceeds 8192 bytes.")
                    }
                    line.append(byte)
                }
            }
            try await flush()
        }
        if !line.isEmpty { try finishLine() }
        try await flush()

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(totals)
    }

    private static let usage = """
    Usage: quotabar provider add <provider-id> <subscription-id> [--name <display-name>]
           quotabar provider list
           quotabar provider receive <provider-id> <subscription-id>
           quotabar provider history help
           quotabar provider quota set <provider-id> <configuration.json>
           quotabar provider quota list
           quotabar provider quota remove <provider-id>
           quotabar provider account add antigravity <name> [--home <folder>]
           quotabar provider account list
           quotabar provider account remove antigravity <name>
           quotabar provider card new <usage-url>
           quotabar provider card help
           quotabar provider card add <card.json>
           quotabar provider card list
           quotabar provider card remove <card-id>

    Repeat add with the same provider ID to bundle subscriptions in Token Speed.
    receive reads completed usage receipts as JSON Lines from stdin. Each receipt
    contains responseId, firstOutputMs, finishedMs, outputTokens, and optional model.
    Timestamps are Unix milliseconds. Replaying identical receipts is safe.

    History registers named local Codex-compatible log folders without a rebuild.
    Run 'quotabar provider history help' to add, rename, or remove token/TPS sources.

    Quota manages local live quota configuration independently of Token Speed.
    Freebuff supports a custom quota recipe with the existing Freebuff sign-in.

    An account adds another of your own Antigravity sign-ins to its card. You sign in to agy in
    that account's folder; QuotaBar only runs "agy usage --json" there.

    A card adds a provider with no rebuild. "card new" builds one from a usage URL and asks for the
    API key; "card add" takes a JSON file, and its key goes in Customize.
    Removing a card also removes its saved key.
    """
}

private struct MessageError: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}
