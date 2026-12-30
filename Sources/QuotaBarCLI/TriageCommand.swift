import Foundation

/// `quotabar triage`: write the facts a coding agent needs to diagnose QuotaBar on this Mac.
struct TriageCommand: Equatable {
    static let playbookURL = "https://raw.githubusercontent.com/tverma101/QuotaBar/main/.github/triage/PLAYBOOK.md"
    private static let agents = ["claude", "codex", "cursor-agent", "opencode", "grok"]

    static let usage = """
    Usage: quotabar triage [--print]

    Saves a short file that a coding agent can use to diagnose QuotaBar on this Mac, and shows how to start
    the agent with it. Nothing is sent, and no provider is contacted.

      --print   Print the file instead of saving it
    """

    var printsOnly = false

    static func parse(_ arguments: [String]) throws -> Self {
        switch arguments {
        case []: Self()
        case ["--print"]: Self(printsOnly: true)
        default: throw CLIError.usage("Use 'quotabar triage --help' for the triage command.")
        }
    }

    func run(app: AppBundleLocator) throws {
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let agents = Self.installedAgents(path: path)
        let report = Self.context(app: app, home: NSHomeDirectory(), agents: agents)
        guard !printsOnly else { return print(report) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("quotabar-triage.md").path
        try report.write(toFile: file, atomically: true, encoding: .utf8)
        print("""
        Saved \(file)

        Start your coding agent with:
          \(agents.first ?? "claude") "Read \(file) and follow it"

        Nothing was sent. What your agent reads goes to the company that runs it.
        """)
    }

    static func installedAgents(path: [String]) -> [String] {
        agents.filter { name in path.contains { FileManager.default.isExecutableFile(atPath: "\($0)/\(name)") } }
    }

    /// The reader may paste this into a public issue, so the home folder never appears in it.
    static func context(app: AppBundleLocator, home: String, agents: [String]) -> String {
        func folder(_ relative: String) -> String {
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: "\(home)/\(relative)", isDirectory: &isDirectory)
            return "`~/\(relative)`" + (exists && isDirectory.boolValue ? "" : " (not found)")
        }
        let system = ProcessInfo.processInfo.operatingSystemVersion
        return """
        # QuotaBar Triage

        Diagnose QuotaBar on this Mac. Fetch the playbook and follow it: \(playbookURL)

        If you cannot fetch it: ask the user what went wrong, investigate without changing anything, never read \
        or print credentials, and post nothing without the user's yes to the complete text.

        ## Facts

        - Command: `quotabar` \(app.version ?? "(development build)")
        - System: macOS \(system.majorVersion).\(system.minorVersion).\(system.patchVersion)
        - App data: \(folder("Library/Application Support/QuotaBar"))
        - Logs: \(folder("Library/Logs/QuotaBar"))
        - Coding tools on PATH: \(agents.isEmpty ? "none found" : agents.joined(separator: ", "))
        """
    }
}
