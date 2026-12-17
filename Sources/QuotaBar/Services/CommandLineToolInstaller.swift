import AppKit
import Foundation
import Observation

/// Installs the bundled one-shot CLI on the stock macOS PATH without copying it out of the app.
/// The symlink points at a stable in-bundle path, so replacing the app bundle leaves it working.
@MainActor
@Observable
final class CommandLineToolInstaller {
    static let bundledHelperRelativePath = "Contents/Helpers/quotabar"
    static let defaultCommandPath = "/usr/local/bin/quotabar"

    enum Status: Equatable {
        case notInstalled
        case installed
        case staleOwnedLink
        case conflict
    }

    enum Operation { case install, uninstall }
    enum OperationResult { case success, cancelled, failure(String) }

    private(set) var status: Status
    private(set) var errorMessage: String?

    let destinationPath: String
    private let sourcePath: String
    private let fileManager: FileManager
    private let defaults: UserDefaults
    private let receiptKey: String
    private let performPrivileged: @MainActor (Operation, String, String) -> OperationResult

    init(
        sourcePath: String = Bundle.main.bundleURL
            .appendingPathComponent(CommandLineToolInstaller.bundledHelperRelativePath).path,
        destinationPath: String = CommandLineToolInstaller.defaultCommandPath,
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard,
        performPrivileged: (@MainActor (Operation, String, String) -> OperationResult)? = nil
    ) {
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.fileManager = fileManager
        self.defaults = defaults
        let receiptKey = "openusage.commandLineLinkTarget.v1:" + destinationPath
        self.receiptKey = receiptKey
        self.performPrivileged = performPrivileged ?? { operation, source, destination in
            CommandLineToolInstaller.runPrivileged(
                operation: operation,
                sourcePath: source,
                destinationPath: destination
            )
        }
        self.status = Self.currentStatus(
            sourcePath: sourcePath,
            destinationPath: destinationPath,
            previousTarget: defaults.string(forKey: receiptKey),
            fileManager: fileManager
        )
    }

    func refreshStatus() {
        status = Self.currentStatus(
            sourcePath: sourcePath,
            destinationPath: destinationPath,
            previousTarget: defaults.string(forKey: receiptKey),
            fileManager: fileManager
        )
    }

    func install() {
        refreshStatus()
        guard status != .installed else { return }
        guard status != .staleOwnedLink else {
            errorMessage = "Remove QuotaBar’s stale link before installing the helper again."
            return
        }
        guard status != .conflict else {
            errorMessage = "\(destinationPath) already exists and wasn't installed by QuotaBar."
            return
        }
        guard fileManager.isExecutableFile(atPath: sourcePath) else {
            errorMessage = "The bundled terminal helper couldn't be found. Reinstall QuotaBar and try again."
            return
        }
        let result = performPrivileged(.install, sourcePath, destinationPath)
        if case .success = result, currentLinkTarget == sourcePath {
            defaults.set(sourcePath, forKey: receiptKey)
        }
        handle(result, action: "install")
    }

    func uninstall() {
        refreshStatus()
        guard status == .installed else { return }
        removeOwnedLink(target: sourcePath)
    }

    /// Only remove links that still match the known target; the privileged removal also rechecks it.
    func removeStaleLink() {
        refreshStatus()
        guard status == .staleOwnedLink, let target = currentLinkTarget,
              Self.isStaleOwnedLink(target: target, sourcePath: sourcePath,
                                    previousTarget: defaults.string(forKey: receiptKey),
                                    fileManager: fileManager) else { return }
        removeOwnedLink(target: target)
    }

    private var currentLinkTarget: String? {
        try? fileManager.destinationOfSymbolicLink(atPath: destinationPath)
    }

    private func removeOwnedLink(target: String) {
        let result = performPrivileged(.uninstall, target, destinationPath)
        if case .success = result, currentLinkTarget != target {
            defaults.removeObject(forKey: receiptKey)
        }
        handle(result, action: "remove")
    }

    private func handle(_ result: OperationResult, action: String) {
        switch result {
        case .success:
            errorMessage = nil
        case .cancelled:
            break
        case .failure(let message):
            errorMessage = "Couldn't \(action) the terminal helper: \(message)"
            AppLog.error(.config, "Terminal helper \(action) failed: \(message)")
        }
        refreshStatus()
    }

    private static func currentStatus(
        sourcePath: String,
        destinationPath: String,
        previousTarget: String?,
        fileManager: FileManager
    ) -> Status {
        guard let target = try? fileManager.destinationOfSymbolicLink(atPath: destinationPath) else {
            return fileManager.fileExists(atPath: destinationPath) ? .conflict : .notInstalled
        }
        if isStaleOwnedLink(target: target, sourcePath: sourcePath, previousTarget: previousTarget,
                            fileManager: fileManager) {
            return .staleOwnedLink
        }
        return target == sourcePath ? .installed : .conflict
    }

    private static func isStaleOwnedLink(
        target: String, sourcePath: String, previousTarget: String?, fileManager: FileManager
    ) -> Bool {
        if target == sourcePath { return !fileManager.isExecutableFile(atPath: sourcePath) }
        // Do not infer ownership from a matching filename alone. Only a link previously written
        // and recorded by QuotaBar qualifies, and only once that app's helper has disappeared.
        return previousTarget == target && target.hasPrefix("/")
            && target.hasSuffix(".app/" + bundledHelperRelativePath)
            && !fileManager.fileExists(atPath: target)
    }

    private static func runPrivileged(
        operation: Operation,
        sourcePath: String,
        destinationPath: String
    ) -> OperationResult {
        let directory = (destinationPath as NSString).deletingLastPathComponent
        let command: String
        switch operation {
        case .install:
            command = """
            if [ -e \(shellQuote(destinationPath)) ] || [ -L \(shellQuote(destinationPath)) ]; then exit 73; fi
            /bin/mkdir -p \(shellQuote(directory)) && /bin/ln -s \(shellQuote(sourcePath)) \(shellQuote(destinationPath))
            """
        case .uninstall:
            command = """
            target=$(/usr/bin/readlink \(shellQuote(destinationPath))) || exit 74
            [ "$target" = \(shellQuote(sourcePath)) ] || exit 75
            /bin/rm \(shellQuote(destinationPath))
            """
        }

        let source = "do shell script \(appleScriptStringLiteral(command)) with administrator privileges"
        guard let script = NSAppleScript(source: source) else {
            return .failure("macOS couldn't prepare the authorization request.")
        }
        var errorInfo: NSDictionary?
        script.executeAndReturnError(&errorInfo)
        guard let errorInfo else { return .success }
        if let code = errorInfo[NSAppleScript.errorNumber] as? Int, code == -128 {
            return .cancelled
        }
        return .failure(
            (errorInfo[NSAppleScript.errorMessage] as? String)
                ?? "macOS rejected the authorization request."
        )
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptStringLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
