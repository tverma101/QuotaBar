import Darwin
import Foundation

/// Confines a headless run before it loads anything: no network, no file writes outside its output and
/// temporary folders, no saved preferences, clipboard, login items, or opened links.
enum HeadlessPanelSandbox {
    private static let marker = "QUOTABAR_HEADLESS_PANEL_SANDBOXED"
    private static let tool = "/usr/bin/sandbox-exec"

    struct Unavailable: LocalizedError {
        let reason: String
        var errorDescription: String? { "The headless panel only runs sandboxed. \(reason)" }
    }

    /// True in a process this sandbox restarted. Keychain dialogs come from a system process the sandbox
    /// can't stop, so `KeychainUserInteraction` checks this before letting a read ask.
    static var isActive: Bool { getenv(marker) != nil }

    static func profile(writable folders: [String]) -> String {
        let paths = folders.map { "(subpath \(quoted($0)))" }.joined(separator: " ")
        return """
        (version 1)
        (allow default)
        (deny network-outbound (remote ip))
        (deny network-bind (local ip))
        (deny file-write*)
        (allow file-write* (subpath "/dev") \(paths))
        (deny user-preference-write)
        (deny lsopen)
        (deny distributed-notification-post)
        (deny mach-lookup (global-name "com.apple.pasteboard.1") (global-name "com.apple.xpc.smd")
          (global-name "com.apple.backgroundtaskmanagement") (global-name "com.apple.usernotifications.usernotificationservice"))
        """
    }

    /// Restarts this process inside the sandbox, or returns when it is already there. Checks the lock
    /// itself rather than trusting the marker, so a run can never continue unprotected.
    static func enter(output: String) throws {
        if getenv(marker) != nil {
            try verify()
            return
        }
        try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
        guard !contains(output, NSHomeDirectory()) else {
            throw Unavailable(reason: "Choose a folder inside your home folder, or elsewhere, with --out.")
        }
        guard let executable = Bundle.main.executablePath else { throw Unavailable(reason: "Its own path is unknown.") }
        setenv(marker, "1", 1)
        let arguments = [tool, "-p", profile(writable: [resolved(output), resolved(NSTemporaryDirectory())]), executable]
            + CommandLine.arguments.dropFirst()
        var pointers: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        pointers.append(nil)
        execv(tool, &pointers)
        throw Unavailable(reason: "Could not start \(tool): \(String(cString: strerror(errno))).")
    }

    private static func verify() throws {
        let probe = NSHomeDirectory() + "/.quotabar-headless-probe-\(getpid())"
        let descriptor = open(probe, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else { return }
        close(descriptor)
        unlink(probe)
        throw Unavailable(reason: "The sandbox did not take effect.")
    }

    /// Whether `folder` is `other` or one of its parents, which would leave all of it writable.
    static func contains(_ folder: String, _ other: String) -> Bool {
        let parent = resolved(folder), child = resolved(other)
        return parent == "/" || child == parent || child.hasPrefix(parent + "/")
    }

    /// Rules match real paths, and `/tmp` and `/var` are links.
    private static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    private static func quoted(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
