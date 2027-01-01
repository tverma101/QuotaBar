import Foundation
import QuotaBar

/// Local transcript registration is independent of HTTP quota recipes and timed-receipt ingestion.
enum ProviderHistoryCommand: Equatable {
    case list
    case set(id: String, name: String?, homes: [String]?, cost: CodexHistorySources.CostMode? = nil)
    case remove(id: String)
    case help

    static func parse(_ arguments: [String]) throws -> Self {
        switch arguments {
        case [], ["help"], ["--help"], ["-h"]: return .help
        case ["list"]: return .list
        case let args where args.count == 2 && args[0] == "remove":
            return .remove(id: args[1].lowercased())
        case let args where args.count >= 2 && args[0] == "set":
            var name: String?
            var homes: [String] = []
            var cost: CodexHistorySources.CostMode?
            var index = 2
            while index < args.count {
                guard index + 1 < args.count else { throw invalidArguments }
                switch args[index] {
                case "--name" where name == nil: name = args[index + 1]
                case "--home": homes.append(args[index + 1])
                case "--cost" where cost == nil:
                    guard let mode = CodexHistorySources.CostMode(rawValue: args[index + 1]) else {
                        throw CLIError.usage("Use '--cost estimates' or '--cost none'.")
                    }
                    cost = mode
                default: throw invalidArguments
                }
                index += 2
            }
            return .set(id: args[1].lowercased(), name: name, homes: homes.isEmpty ? nil : homes, cost: cost)
        default: throw invalidArguments
        }
    }

    func run(
        store: CodexHistorySources = CodexHistorySources(),
        notify: () -> Void = CodexHistorySources.notifyRunningApp
    ) throws -> String {
        if self == .help { return Self.helpText }
        switch self {
        case let .set(id, name, homes, cost):
            try store.set(id: id, name: name, homes: homes, cost: cost)
            notify()
        case let .remove(id):
            try store.remove(id: id)
            notify()
        case .list, .help: break
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(store.sources().map(ListedSource.init)), as: UTF8.self)
    }

    private struct ListedSource: Encodable {
        let id: String
        let name: String
        let homes: [String]
        let cost: CodexHistorySources.CostMode
        let providerID: String
        let format = "codex"

        init(_ source: CodexHistorySources.Source) {
            id = source.id
            name = source.name
            homes = source.homes
            cost = source.cost
            providerID = source.providerID
        }
    }

    private static var invalidArguments: CLIError {
        .usage("Use 'quotabar provider history help' for local history commands.")
    }

    static let helpText = """
    Usage: quotabar provider history set <source-id> --name <name> --home <codex-home> [--home <codex-home> ...]
           quotabar provider history set <source-id> [--name <name>] [--home <codex-home> ...] [--cost estimates|none]
           quotabar provider history list
           quotabar provider history remove <source-id>

    Register local Codex-compatible logs, including non-subscription ChatGPT adapters.
    All sources share the Codex card and its Usage History and Token Speed views.
    Dollar estimates use the shared model pricing catalog by default, not billed spend.
    Use --cost none for tokens-only history, or --cost estimates to enable dollar estimates.
    No sign-in or subscription quota meters are added for these sources.

    A home contains sessions or archived_sessions. Repeat --home to bundle folders.
    Repeating set updates the source without changing its ID or saved customization.
    Omitted fields keep their values; supplied homes replace the folder list.
    Names default to the source ID. Settings are stored in ~/.quotabar/codex-history/.
    The running app reloads changes automatically; no rebuild or restart is needed.
    Removing a source stops reading its folders and keeps previously saved history.
    Use 'quotabar customize history' to include or exclude retained history.
    """
}
