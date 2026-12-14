import Foundation
import QuotaBar

/// `quotabar accounts …`: manage extra Codex accounts from a script or agent.
enum AccountsCommand: Equatable {
    case list
    case add(home: String)
    case remove(home: String)
    case help

    static func parse(_ arguments: [String]) throws -> Self {
        switch arguments.first {
        case nil, "help", "--help", "-h":
            return .help
        case "list" where arguments.count == 1:
            return .list
        case "add" where arguments.count == 3 && arguments[1] == "codex":
            return .add(home: arguments[2])
        case "remove" where arguments.count == 3 && arguments[1] == "codex":
            return .remove(home: arguments[2])
        default:
            throw CLIError.usage("Use 'quotabar accounts --help' for account commands.")
        }
    }

    @MainActor
    func run(defaults: UserDefaults, settingsDomainName: String? = nil) async throws {
        let data: Data
        switch self {
        case .help:
            print(Self.usage)
            return
        case .list:
            data = try CodexAccountsCLI.list(defaults: defaults, settingsDomainName: settingsDomainName)
        case .add(let home):
            data = try await CodexAccountsCLI.add(home: home, defaults: defaults, settingsDomainName: settingsDomainName)
        case .remove(let home):
            data = try CodexAccountsCLI.remove(home: home, defaults: defaults, settingsDomainName: settingsDomainName)
        }
        FileHandle.standardOutput.write(data + Data([10]))
    }

    static let usage = """
    Usage: quotabar accounts list
           quotabar accounts add codex <codex-home>
           quotabar accounts remove codex <codex-home>

    add registers a Codex home that is already signed in (run `CODEX_HOME=<home> codex login`
    first). QuotaBar stores only the path and checks the home's saved sign-in before registering.
    A running QuotaBar reloads its Codex cards; with two or more accounts they share one card.
    remove stops tracking a home and never deletes Codex files.
    """
}
