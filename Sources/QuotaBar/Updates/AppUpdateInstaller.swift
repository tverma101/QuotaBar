import CryptoKit
import Foundation
import Security

/// An unpacked, verified app waiting to be installed.
struct StagedAppUpdate: Sendable, Equatable {
    let version: AppUpdateVersion
    let appURL: URL
}

protocol AppUpdateInstalling: Sendable {
    func latest(for channel: AppUpdateChannel) async throws -> AppUpdateFeed?
    func stage(_ feed: AppUpdateFeed, for channel: AppUpdateChannel) async throws -> StagedAppUpdate
    /// Swaps the app on disk and starts the helper that reopens it once this process exits.
    func install(_ update: StagedAppUpdate) async throws
    func discard(_ update: StagedAppUpdate)
    func removeLeftovers()
}

extension AppUpdateInstalling {
    /// Removes a staged update that will no longer be used. Other installers keep no folder.
    func discard(_ update: StagedAppUpdate) {}
}

/// Downloads, verifies, and installs QuotaBar updates. The archive must carry a signature from the key
/// built into this app, and must contain the version and bundle ID the feed promised.
struct AppUpdateInstaller: AppUpdateInstalling {
    var http: any HTTPClient = URLSessionHTTPClient()
    var bundleURL = Bundle.main.bundleURL
    var bundleIdentifier = Bundle.main.bundleIdentifier ?? ""
    /// Holds the unpacked update and, until the new version has started, the previous app.
    var workFolder = URL.applicationSupportDirectory.appending(path: "QuotaBar/Updates", directoryHint: .isDirectory)
    var relaunch: @Sendable (_ app: URL, _ previous: URL) throws -> Void = Self.relaunchAfterExit

    func latest(for channel: AppUpdateChannel) async throws -> AppUpdateFeed? {
        let response = try await http.send(HTTPRequest(method: "GET", url: AppUpdateChannel.feedURL))
        guard response.statusCode == 200 else { throw AppUpdateError.feedUnavailable(response.statusCode) }
        let feed = try JSONDecoder().decode(AppUpdateFeed.self, from: response.body)
        guard feed.comesFromQuotaBar else { throw AppUpdateError.untrustedLocation }
        guard let version = AppUpdateVersion(feed.version) else {
            AppLog.error(.lifecycle, "Update feed has an invalid version: \(feed.version)")
            throw AppUpdateError.badArchive("bad version")
        }
        guard version > channel.currentVersion else { return nil }
        guard feed.supports(ProcessInfo.processInfo.operatingSystemVersion) else {
            AppLog.info(.lifecycle, "Update \(feed.version) needs macOS \(feed.minimumSystemVersion); not offering it")
            return nil
        }
        return feed
    }

    func stage(_ feed: AppUpdateFeed, for channel: AppUpdateChannel) async throws -> StagedAppUpdate {
        guard let version = AppUpdateVersion(feed.version) else { throw AppUpdateError.badArchive("bad version") }
        guard FileManager.default.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path) else {
            throw AppUpdateError.notWritable
        }
        let response = try await http.send(HTTPRequest(method: "GET", url: feed.url, timeout: 120, logsErrorBody: false))
        guard response.statusCode == 200 else { throw AppUpdateError.downloadFailed(response.statusCode) }
        guard let signature = Data(base64Encoded: feed.signature),
              let ecdsa = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              channel.publicKey.isValidSignature(ecdsa, for: response.body)
        else { throw AppUpdateError.badSignature }

        let folder = workFolder.appending(path: "staged-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let archive = folder.appending(path: "QuotaBar.zip")
            try response.body.write(to: archive)
            let unpacked = folder.appending(path: "unpacked", directoryHint: .isDirectory)
            let result = try SystemProcessRunner().run(
                executable: "/usr/bin/ditto", arguments: ["-x", "-k", archive.path, unpacked.path],
                environment: [:], timeout: 120
            )
            guard result.succeeded else { throw AppUpdateError.badArchive("ditto exited \(result.exitCode)") }
            try FileManager.default.removeItem(at: archive)
            let app = unpacked.appending(path: "QuotaBar.app", directoryHint: .isDirectory)
            try check(app, version: version)
            return StagedAppUpdate(version: version, appURL: app)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    func install(_ update: StagedAppUpdate) async throws {
        // The unpacked copy has been sitting on disk since the download, so check it again.
        try check(update.appURL, version: update.version)
        let files = FileManager.default
        let previous = workFolder.appending(path: "previous-\(UUID().uuidString).app", directoryHint: .isDirectory)
        do {
            try files.moveItem(at: bundleURL, to: previous)
        } catch {
            throw AppUpdateError.couldNotReplace(error.localizedDescription)
        }
        do {
            try files.moveItem(at: update.appURL, to: bundleURL)
            try relaunch(bundleURL, previous)
        } catch {
            if files.fileExists(atPath: bundleURL.path) { try? files.removeItem(at: bundleURL) }
            do {
                try files.moveItem(at: previous, to: bundleURL)
            } catch let restoreError {
                AppLog.error(.lifecycle, "Could not restore the previous app from \(previous.path): \(restoreError.localizedDescription)")
            }
            throw AppUpdateError.couldNotReplace(error.localizedDescription)
        }
    }

    /// Removes one unused staged download without touching any previous-app backup.
    func discard(_ update: StagedAppUpdate) {
        let folder = update.appURL.deletingLastPathComponent().deletingLastPathComponent()
        guard folder.lastPathComponent.hasPrefix("staged-"),
              folder.deletingLastPathComponent().standardizedFileURL == workFolder.standardizedFileURL
        else { return }
        do {
            try FileManager.default.removeItem(at: folder)
        } catch {
            AppLog.warn(.lifecycle, "Could not remove staged update: \(error.localizedDescription)")
        }
    }

    /// Called once the new version is running, when the previous app is no longer needed.
    func removeLeftovers() {
        guard FileManager.default.fileExists(atPath: workFolder.path) else { return }
        do {
            try FileManager.default.removeItem(at: workFolder)
        } catch {
            AppLog.warn(.lifecycle, "Could not remove update leftovers: \(error.localizedDescription)")
        }
    }

    private func check(_ app: URL, version: AppUpdateVersion) throws {
        let plist = app.appending(path: "Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw AppUpdateError.badArchive("no QuotaBar.app") }
        guard info["CFBundleIdentifier"] as? String == bundleIdentifier else {
            throw AppUpdateError.badArchive("different bundle ID")
        }
        // Stops an older, genuinely signed archive from being offered under a newer number.
        guard info["CFBundleShortVersionString"] as? String == version.description else {
            throw AppUpdateError.badArchive("different version")
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw AppUpdateError.badArchive("unreadable code signature")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidity(code, flags, nil)
        guard status == errSecSuccess else { throw AppUpdateError.badArchive("code signature status \(status)") }
    }

    /// The running copy holds the single-instance lock, so the new one can only open after it exits.
    /// If the new version cannot be opened, the helper puts the previous one back.
    static func relaunchAfterExit(app: URL, previous: URL) throws {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", relaunchScript, "quotabar-relaunch", String(ProcessInfo.processInfo.processIdentifier),
                            app.path, previous.path]
        try helper.run()
    }

    static let relaunchScript = """
    tries=0
    while kill -0 "$1" 2>/dev/null && [ "$tries" -lt 300 ]; do sleep 0.2; tries=$((tries + 1)); done
    /usr/bin/open -g "$2" && exit 0
    mv "$2" "$3.failed" && mv "$3" "$2" && /usr/bin/open -g "$2"
    """
}
