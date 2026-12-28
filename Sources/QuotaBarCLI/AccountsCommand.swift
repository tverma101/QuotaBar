import Foundation
import QuotaBar

/// `quotabar accounts …`: manage extra Codex accounts from a script or agent.
enum AccountsCommand: Equatable {
    case list
    case add(home: String)
    case remove(home: String)
    case visibility(id: String, mode: String)
    case restore(id: String)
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
        case "visibility" where arguments.count == 4 && arguments[1] == "codex":
            return .visibility(id: arguments[2], mode: arguments[3])
        case "restore" where arguments.count == 3 && arguments[1] == "codex":
            return .restore(id: arguments[2])
        default:
            throw CLIError.usage("Use 'quotabar accounts --help' for account commands.")
        }
    }

    @MainActor
    func run(defaults: UserDefaults) async throws {
        let data: Data
        switch self {
        case .help:
            print(Self.usage)
            return
        case .list:
            data = try CodexAccountsCLI.list(defaults: defaults)
        case .add(let home):
            data = try await CodexAccountsCLI.add(home: home, defaults: defaults)
        case .remove(let home):
            data = try CodexAccountsCLI.remove(home: home, defaults: defaults)
        case .visibility(let id, let mode):
            data = try CodexAccountsCLI.setVisibility(accountID: id, mode: mode, defaults: defaults)
        case .restore(let id):
            data = try CodexAccountsCLI.restore(accountID: id, defaults: defaults)
        }
        FileHandle.standardOutput.write(data + Data([10]))
    }

    static let usage = """
    Usage: quotabar accounts list
           quotabar accounts add codex <codex-home>
           quotabar accounts remove codex <codex-home>
           quotabar accounts visibility codex <account-id> <automatic|link-only>
           quotabar accounts restore codex <account-id>

    add registers a Codex home that is already signed in (run `CODEX_HOME=<home> codex login`
    first). The home must be an absolute or ~-relative path. QuotaBar stores only the path and
    checks the home's saved sign-in before registering.
    A running QuotaBar reloads its Codex cards; with two or more accounts they share one
    card unless Combine Accounts on Dashboard is off.
    remove stops tracking a home and never deletes Codex files.
    list reports the visibility and expiry of known accounts. Free accounts stay linked out of
    view for 30 days, then the link expires. restore starts a new check for an expired link.
    """
}
