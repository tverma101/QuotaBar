import Darwin
import Foundation
import QuotaBar

@main
struct QuotaBarCLI {
    static func main() async {
        defer { QuotaBarLogging.flush() }
        do {
            let commandLine = Array(CommandLine.arguments.dropFirst())
            if let command = commandLine.first, ["customize", "settings"].contains(command) {
                let subcommand = Array(commandLine.dropFirst())
                if let first = subcommand.first, ["help", "--help", "-h"].contains(first) {
                    print(command == "settings" ? ProviderCustomizationCLI.settingsHelp : ProviderCustomizationCLI.help)
                    return
                }
                let output = try await ProviderCustomizationCLI.run(
                    command == "settings" ? ["settings"] + (subcommand.isEmpty ? ["list"] : subcommand) : subcommand,
                    bundleIdentifier: AppBundleLocator.locate().bundleIdentifier
                )
                print(output.text)
                output.notes.forEach { writeError("note: \($0)") }
                return
            }
            if commandLine.first == "headless-panel" {
                let arguments = Array(commandLine.dropFirst())
                if arguments.isEmpty || ["help", "--help", "-h"].contains(arguments[0]) {
                    print(await HeadlessPanelCommand.help)
                    return
                }
                try await HeadlessPanelCommand.run(arguments, settingsDomain: AppBundleLocator.locate().bundleIdentifier)
                // Views still hold timers and observers; nothing is left to save.
                QuotaBarLogging.flush()
                exit(0)
            }
            if commandLine.first == "triage" {
                let arguments = Array(commandLine.dropFirst())
                if let first = arguments.first, ["help", "--help", "-h"].contains(first) {
                    return print(TriageCommand.usage)
                }
                return try TriageCommand.parse(arguments).run(app: AppBundleLocator.locate())
            }
            if commandLine.first == "scan" {
                try ScanCommand.parse(Array(commandLine.dropFirst())).run()
                return
            }
            if commandLine.first == "provider" {
                try await CustomProviderCommand.parse(Array(commandLine.dropFirst())).run()
                return
            }
            if commandLine.first == "accounts" {
                let command = try AccountsCommand.parse(Array(commandLine.dropFirst()))
                guard command != .help else { return try await command.run(defaults: .standard) }
                let app = AppBundleLocator.locate()
                guard let defaults = UserDefaults(suiteName: app.bundleIdentifier) else {
                    throw CLIError.appDefaultsUnavailable
                }
                try await command.run(defaults: defaults)
                return
            }
            let arguments = try CLIArguments.parse(commandLine)
            if arguments.showHelp {
                print(help)
                return
            }

            let app = AppBundleLocator.locate()
            if arguments.showVersion {
                print(app.version.map { "quotabar \($0)" } ?? "quotabar (development build)")
                return
            }

            guard let defaults = UserDefaults(suiteName: app.bundleIdentifier) else {
                throw CLIError.appDefaultsUnavailable
            }
            if arguments.diagnoseTPS {
                let report = try await GenerationSpeedDiagnostics.read(defaults: defaults, warmCache: arguments.warmCache)
                FileHandle.standardOutput.write(report + Data([10]))
                return
            }

            let result = try await UsageReader(
                userDefaults: defaults,
                settingsDomainName: app.bundleIdentifier
            ).read(
                providerID: arguments.providerID,
                force: arguments.force,
                diagnostic: arguments.diagnostic
            )
            FileHandle.standardOutput.write(result.data)
            FileHandle.standardOutput.write(Data("\n".utf8))
            if !result.warnings.isEmpty {
                result.warnings.forEach { writeError("warning: \($0)") }
                QuotaBarLogging.flush()
                exit(4)
            }
        } catch CLIError.usage(let message) {
            fail("\(message)\nRun 'quotabar --help' for usage.", code: 2)
        } catch CLIError.appDefaultsUnavailable {
            fail("Could not open the QuotaBar settings domain.", code: 4)
        } catch UsageReaderError.unknownProvider(let providerID) {
            fail("Unknown provider: \(providerID)", code: 2)
        } catch {
            fail(error.localizedDescription, code: 4)
        }
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data("quotabar: \(message)\n".utf8))
    }

    private static func fail(_ message: String, code: Int32) -> Never {
        writeError(message)
        QuotaBarLogging.flush()
        exit(code)
    }

    private static let help = """
    Usage: quotabar [provider] [--force] [--diagnose]
           quotabar --diagnose-tps [--warm-cache]
           quotabar provider --help
           quotabar accounts --help
           quotabar headless-panel --help
           quotabar scan --help
           quotabar triage --help
           quotabar customize --help
           quotabar settings --help

    Read limits through QuotaBar's shared five-minute cache. Usage is printed as JSON.
    Errors go to standard error.

    Options:
      --force      Refresh even when the shared cache is still fresh
      --diagnose   Headless backend report: metrics, widgets, clocks, freshness, and warnings
      --diagnose-tps  Local TPS rates, measured sample counts, and source coverage
      --warm-cache    Run a second TPS scan in the same process to expose cache hits
      -v, --version
      -h, --help
    """
}
