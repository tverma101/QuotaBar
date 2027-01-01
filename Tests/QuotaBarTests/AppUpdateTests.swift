import CryptoKit
import Foundation
import XCTest
@testable import QuotaBar

final class AppUpdateFeedTests: XCTestCase {
    func testVersionsOrderBetasBelowTheirRelease() throws {
        let ordered = ["0.7.9", "0.7.10-beta.2", "0.7.10-beta.10", "0.7.10", "0.8.0-beta.1"].map { AppUpdateVersion($0) }
        for (older, newer) in zip(ordered, ordered.dropFirst()) {
            XCTAssertLessThan(try XCTUnwrap(older), try XCTUnwrap(newer))
        }
        for bad in ["", "1.2", "1.2.3-dev", "1.2.3-beta", "v1.2.3", "1.2.3 "] { XCTAssertNil(AppUpdateVersion(bad), bad) }
    }

    func testOnlyBuildsWithAnUpdateKeyHaveAChannel() {
        let key = P256.Signing.PrivateKey().publicKey.derRepresentation.base64EncodedString()
        XCTAssertNil(AppUpdateChannel(infoDictionary: ["CFBundleShortVersionString": "1.0.0"]))
        XCTAssertNil(AppUpdateChannel(infoDictionary: ["CFBundleShortVersionString": "1.0.0", "QuotaBarUpdatePublicKey": "junk"]))
        XCTAssertNil(AppUpdateChannel(infoDictionary: ["CFBundleShortVersionString": "1.0.0-dev", "QuotaBarUpdatePublicKey": key]))
        XCTAssertNotNil(AppUpdateChannel(infoDictionary: ["CFBundleShortVersionString": "1.0.0", "QuotaBarUpdatePublicKey": key]))
    }

    func testDownloadsMustComeFromQuotaBarsRepository() {
        func trusted(_ url: String) -> Bool {
            AppUpdateFeed(version: "1.0.0", url: URL(string: url)!, signature: "", minimumSystemVersion: "15.0").comesFromQuotaBar
        }
        XCTAssertTrue(trusted("https://raw.githubusercontent.com/tverma101/QuotaBar/abc/macos/a.zip"))
        XCTAssertTrue(trusted("https://github.com/tverma101/QuotaBar/releases/download/v1/a.zip"))
        for bad in [
            "http://github.com/tverma101/QuotaBar/releases/download/v1/a.zip",
            "https://github.com/other/QuotaBar/releases/download/v1/a.zip",
            "https://raw.githubusercontent.com/tverma101/QuotaBar/../../other/a.zip",
            "https://raw.githubusercontent.com.example.com/tverma101/QuotaBar/a.zip",
            "https://github.com@example.com/tverma101/QuotaBar/releases/download/a.zip",
        ] { XCTAssertFalse(trusted(bad), bad) }
    }
}

final class AppUpdateInstallerTests: XCTestCase {
    private var root: URL!
    private let key = P256.Signing.PrivateKey()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "AppUpdate-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testInstallsAVerifiedUpdateAndKeepsThePreviousAppUntilTheNextLaunch() async throws {
        let world = try makeWorld()
        let found = try await world.installer.latest(for: world.channel)
        let feed = try XCTUnwrap(found)
        let staged = try await world.installer.stage(feed, for: world.channel)
        XCTAssertEqual(try version(of: world.installed), "1.0.0")
        try await world.installer.install(staged)
        XCTAssertEqual(try version(of: world.installed), "1.1.0")
        XCTAssertEqual(try previousVersions(world), ["1.0.0"])
        world.installer.removeLeftovers()
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.installer.workFolder.path))
    }

    func testDoesNotOfferTheSameOrAnOlderVersion() async throws {
        for offered in ["1.0.0", "0.9.0", "1.0.0-beta.9"] {
            let world = try makeWorld(offered: offered)
            let feed = try await world.installer.latest(for: world.channel)
            XCTAssertNil(feed, offered)
        }
    }

    func testRejectsAMalformedFeedVersionInsteadOfIgnoringIt() async throws {
        let world = try makeWorld(offered: "not-a-version")
        do {
            _ = try await world.installer.latest(for: world.channel)
            XCTFail("latest should reject a malformed version")
        } catch {
            XCTAssertEqual(error as? AppUpdateError, .badArchive("bad version"))
        }
    }

    func testDoesNotOfferAnUpdateThatNeedsNewerMacOS() async throws {
        let world = try makeWorld(minimumSystem: "99.0")
        let feed = try await world.installer.latest(for: world.channel)
        XCTAssertNil(feed)
    }

    func testRejectsAnotherKeysSignature() async throws {
        try await assertStageFails(makeWorld(signer: P256.Signing.PrivateKey()), .badSignature)
    }

    func testRejectsAnOlderSignedArchiveOfferedUnderANewerNumber() async throws {
        try await assertStageFails(makeWorld(packaged: "0.9.0"), .badArchive("different version"))
    }

    func testRejectsAnotherAppsBundle() async throws {
        try await assertStageFails(makeWorld(packagedID: "com.example.other"), .badArchive("different bundle ID"))
    }

    func testPutsTheCurrentAppBackWhenTheRestartCannotBeArranged() async throws {
        var world = try makeWorld()
        world.installer.relaunch = { _, _ in throw CocoaError(.fileNoSuchFile) }
        let found = try await world.installer.latest(for: world.channel)
        let staged = try await world.installer.stage(try XCTUnwrap(found), for: world.channel)
        do {
            try await world.installer.install(staged)
            XCTFail("install should fail")
        } catch {}
        XCTAssertEqual(try version(of: world.installed), "1.0.0")
    }

    func testRefusesAStagedAppThatChangedAfterTheDownload() async throws {
        let world = try makeWorld()
        let found = try await world.installer.latest(for: world.channel)
        let staged = try await world.installer.stage(try XCTUnwrap(found), for: world.channel)
        try Data("#!/bin/sh\necho changed\n".utf8).write(to: staged.appURL.appending(path: "Contents/MacOS/QuotaBar"))
        do {
            try await world.installer.install(staged)
            XCTFail("install should fail")
        } catch {}
        XCTAssertEqual(try version(of: world.installed), "1.0.0")
    }

    /// Runs the real helper with an app macOS cannot open, so it must restore the previous one.
    func testRelaunchHelperRestoresThePreviousAppWhenTheNewOneCannotOpen() throws {
        let app = root.appending(path: "Helper.app"), previous = root.appending(path: "previous.app")
        for (folder, name) in [(app, "new"), (previous, "old")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appending(path: "name"))
        }
        // `false` stands in for `open`, so the test never launches anything.
        let script = AppUpdateInstaller.relaunchScript.replacingOccurrences(of: "/usr/bin/open", with: "/usr/bin/false")
        let ended = Process()
        ended.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try ended.run()
        ended.waitUntilExit()
        _ = try SystemProcessRunner().run(
            executable: "/bin/sh",
            arguments: ["-c", script, "helper", String(ended.processIdentifier), app.path, previous.path],
            environment: [:], timeout: 20
        )
        XCTAssertEqual(try String(contentsOf: app.appending(path: "name"), encoding: .utf8), "old")
    }

    private struct World {
        var installer: AppUpdateInstaller
        let channel: AppUpdateChannel
        let installed: URL
    }

    private func makeWorld(
        offered: String = "1.1.0", packaged: String? = nil, packagedID: String = "com.example.quotabar",
        signer: P256.Signing.PrivateKey? = nil, minimumSystem: String = "15.0"
    ) throws -> World {
        let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let installed = folder.appending(path: "Applications/QuotaBar.app", directoryHint: .isDirectory)
        try makeApp(at: installed, version: "1.0.0", id: "com.example.quotabar")
        let update = folder.appending(path: "build/QuotaBar.app", directoryHint: .isDirectory)
        try makeApp(at: update, version: packaged ?? offered, id: packagedID)
        let zip = folder.appending(path: "update.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", update.path, zip.path])
        let archive = try Data(contentsOf: zip)
        let url = "https://raw.githubusercontent.com/tverma101/QuotaBar/abc/macos/update.zip"
        let feed = try JSONSerialization.data(withJSONObject: [
            "version": offered, "url": url, "minimum_system_version": minimumSystem,
            "signature": try (signer ?? key).signature(for: archive).derRepresentation.base64EncodedString(),
        ])
        let channel = try XCTUnwrap(AppUpdateChannel(infoDictionary: [
            "CFBundleShortVersionString": "1.0.0",
            "QuotaBarUpdatePublicKey": key.publicKey.derRepresentation.base64EncodedString(),
        ]))
        let installer = AppUpdateInstaller(
            http: StubHTTP(bodies: [AppUpdateChannel.feedURL.absoluteString: feed, url: archive]),
            bundleURL: installed, bundleIdentifier: "com.example.quotabar",
            workFolder: folder.appending(path: "Updates", directoryHint: .isDirectory), relaunch: { _, _ in }
        )
        return World(installer: installer, channel: channel, installed: installed)
    }

    private func assertStageFails(_ world: World, _ expected: AppUpdateError, line: UInt = #line) async throws {
        let found = try await world.installer.latest(for: world.channel)
        do {
            _ = try await world.installer.stage(try XCTUnwrap(found), for: world.channel)
            XCTFail("stage should fail", line: line)
        } catch {
            XCTAssertEqual(error as? AppUpdateError, expected, line: line)
        }
        XCTAssertEqual(try version(of: world.installed), "1.0.0", line: line)
    }

    private func makeApp(at app: URL, version: String, id: String) throws {
        let binary = app.appending(path: "Contents/MacOS/QuotaBar")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let info = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version,
                    "CFBundleExecutable": "QuotaBar", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
    }

    private func run(_ tool: String, _ arguments: [String]) throws {
        let result = try SystemProcessRunner().run(executable: tool, arguments: arguments, environment: [:], timeout: 30)
        XCTAssertTrue(result.succeeded, result.stderr)
    }

    private func version(of app: URL) throws -> String? {
        let data = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
        return (try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }

    private func previousVersions(_ world: World) throws -> [String?] {
        try FileManager.default.contentsOfDirectory(at: world.installer.workFolder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("previous-") }.map(version)
    }
}

private struct StubHTTP: HTTPClient {
    let bodies: [String: Data]
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = bodies[request.url.absoluteString]
        return HTTPResponse(statusCode: body == nil ? 404 : 200, headers: [:], body: body ?? Data())
    }
}

@MainActor
final class AppUpdateStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    private var quits = 0
    private var panelOpen = false

    override func setUp() {
        suite = "AppUpdateStoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        quits = 0
        panelOpen = false
    }

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testSourceBuildsNeverCheck() async {
        let installer = FakeInstaller()
        let store = AppUpdateStore(channel: nil, installer: installer, defaults: defaults, quit: {})
        await store.check()
        XCTAssertFalse(store.isAvailable)
        XCTAssertEqual(store.status, .idle)
        let checks = await installer.state.checks
        XCTAssertEqual(checks, 0)
    }

    func testAsksOnceAndLaterKeepsTheUpdateAvailable() async throws {
        let installer = FakeInstaller()
        let store = try makeStore(installer)
        await store.check()
        XCTAssertEqual(store.promptVersion, "1.1.0")
        store.remindLater()
        await store.check()
        XCTAssertNil(store.promptVersion)
        XCTAssertEqual(store.readyVersion, "1.1.0")
        let stages = await installer.state.stages
        XCTAssertEqual(stages, 1, "the same version is downloaded once")
        await installer.state.offer("1.2.0")
        await store.check()
        XCTAssertEqual(store.promptVersion, "1.2.0")
    }

    func testAFailedCheckKeepsADownloadedUpdate() async throws {
        let installer = FakeInstaller()
        let store = try makeStore(installer)
        await store.check()
        await installer.state.failChecks()
        await store.check()
        XCTAssertEqual(store.readyVersion, "1.1.0")
    }

    func testAlwaysUpdateWaitsForThePanelToCloseAndTriesEachVersionOnce() async throws {
        let installer = FakeInstaller()
        defaults.set(true, forKey: AppUpdateStore.alwaysUpdateKey)
        panelOpen = true
        let store = try makeStore(installer)
        await store.check()
        XCTAssertEqual(store.readyVersion, "1.1.0")
        panelOpen = false
        store.panelDidClose()
        await waitUntil { self.quits == 1 }

        let relaunched = try makeStore(installer)
        await relaunched.check()
        XCTAssertEqual(relaunched.promptVersion, "1.1.0", "an update that did not stick asks instead of looping")
        XCTAssertEqual(quits, 1)
    }

    func testAFailedInstallShowsAMessageAndDoesNotQuit() async throws {
        let installer = FakeInstaller(installError: .notWritable)
        let store = try makeStore(installer)
        await store.check()
        store.install()
        await waitUntil { if case .failed = store.status { true } else { false } }
        XCTAssertEqual(store.status, .failed(AppUpdateError.notWritable.localizedDescription))
        XCTAssertEqual(quits, 0)
    }

    private func makeStore(_ installer: FakeInstaller) throws -> AppUpdateStore {
        let channel = try XCTUnwrap(AppUpdateChannel(infoDictionary: [
            "CFBundleShortVersionString": "1.0.0",
            "QuotaBarUpdatePublicKey": P256.Signing.PrivateKey().publicKey.derRepresentation.base64EncodedString(),
        ]))
        return AppUpdateStore(channel: channel, installer: installer, defaults: defaults,
                              quit: { self.quits += 1 }, isPanelOpen: { self.panelOpen })
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }
}

private struct FakeInstaller: AppUpdateInstalling {
    actor State {
        var checks = 0, stages = 0, version = "1.1.0", fails = false
        func offer(_ next: String) { version = next }
        func failChecks() { fails = true }
        func check() throws -> String {
            checks += 1
            if fails { throw AppUpdateError.feedUnavailable(503) }
            return version
        }
        func stage() { stages += 1 }
    }

    let state = State()
    var installError: AppUpdateError?

    func latest(for channel: AppUpdateChannel) async throws -> AppUpdateFeed? {
        AppUpdateFeed(version: try await state.check(), url: AppUpdateChannel.feedURL, signature: "", minimumSystemVersion: "15.0")
    }
    func stage(_ feed: AppUpdateFeed, for channel: AppUpdateChannel) async throws -> StagedAppUpdate {
        await state.stage()
        return StagedAppUpdate(version: AppUpdateVersion(feed.version)!, appURL: URL(fileURLWithPath: "/nonexistent"))
    }
    func install(_ update: StagedAppUpdate) async throws { if let installError { throw installError } }
    func removeLeftovers() {}
}
