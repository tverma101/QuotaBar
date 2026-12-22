import Foundation
import QuotaBar

enum ScanCommand: Equatable {
    case mode(HistoryScanQueue.Mode?)
    case enqueue(String?)
    case status
    case retry(UUID)
    case claudeFolders([String]?)
    case museFolders([String]?)
    case opencodeProviders([String]?)
    case help

    static func parse(_ arguments: [String]) throws -> Self {
        switch arguments.first {
        case nil, "help", "--help", "-h":
            return .help
        case "mode" where arguments.count == 1:
            return .mode(nil)
        case "mode" where arguments.count == 2:
            guard let mode = HistoryScanQueue.Mode(rawValue: arguments[1]) else {
                throw CLIError.usage("Scan mode must be automatic or on-demand.")
            }
            return .mode(mode)
        case "enqueue" where arguments.count == 1:
            return .enqueue(nil)
        case "enqueue" where arguments.count == 2:
            let providerID = arguments[1]
            guard !providerID.isEmpty, !providerID.hasPrefix("-"), providerID.utf8.count <= 256,
                  providerID.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0)
                      && !CharacterSet.controlCharacters.contains($0) }) else {
                throw CLIError.usage("Enter one provider ID for this scan.")
            }
            return .enqueue(providerID.lowercased())
        case "status" where arguments.count == 1:
            return .status
        case "claude-folders" where arguments.count == 1:
            return .claudeFolders(nil)
        case "claude-folders" where arguments.dropFirst().first == "set":
            return .claudeFolders(Array(arguments.dropFirst(2)))
        case "muse-folders" where arguments.count == 1:
            return .museFolders(nil)
        case "muse-folders" where arguments.dropFirst().first == "set":
            return .museFolders(Array(arguments.dropFirst(2)))
        case "opencode-providers" where arguments.count == 1:
            return .opencodeProviders(nil)
        case "opencode-providers" where arguments.dropFirst().first == "set":
            return .opencodeProviders(Array(arguments.dropFirst(2)))
        case "retry" where arguments.count == 2:
            guard let id = UUID(uuidString: arguments[1]) else {
                throw CLIError.usage("Enter a scan request ID from 'quotabar scan status'.")
            }
            return .retry(id)
        default:
            throw CLIError.usage("Use 'quotabar scan --help' for scan commands.")
        }
    }

    func run(queue: HistoryScanQueue = HistoryScanQueue()) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        switch self {
        case .help:
            print(Self.helpText)
            return
        case .mode(let mode):
            if let mode { try queue.setMode(mode) }
            data = try encoder.encode(["mode": queue.mode()])
        case .status:
            data = try encoder.encode(queue.status())
        case .enqueue(let providerID):
            data = try encoder.encode(queue.enqueue(providerID: providerID))
        case .retry(let id):
            data = try encoder.encode(queue.retry(id: id))
        case .claudeFolders(let paths):
            let sources = ClaudeHistorySources()
            if let paths { try sources.setDirectories(paths) }
            data = try encoder.encode(sources.directories())
        case .museFolders(let paths):
            let sources = MuseHistorySources()
            if let paths { try sources.setDirectories(paths) }
            data = try encoder.encode(sources.directories())
        case .opencodeProviders(let providers):
            let sources = OpenCodeHistorySources()
            if let providers { try sources.setProviders(providers) }
            data = try encoder.encode(sources.providers())
        }
        FileHandle.standardOutput.write(data + Data([10]))
    }

    private static let helpText = """
    Usage: quotabar scan mode [automatic|on-demand]
           quotabar scan enqueue [provider]
           quotabar scan status
           quotabar scan retry <request-id>
           quotabar scan claude-folders [set [<folder> ...]]
           quotabar scan muse-folders [set [<sessions-folder> ...]]
           quotabar scan opencode-providers [set [<provider-id> ...]]

    On-demand disables routine history scans. Quota checks still run.
    The app processes queued history scans when it is running.
    Running `set` with no arguments clears the list.
    """
}
