import Darwin
import SwiftUI
import XCTest
@testable import QuotaBar

/// Keeps `quotabar headless-panel` able to read, click, and hover the interface, and unable to change
/// anything, as macOS and the app move on.
@MainActor
final class HeadlessPanelTests: XCTestCase {
    // MARK: - Driving a view

    private struct Probe: View {
        @State private var count = 0
        @State private var size = 0
        @State private var isHovered = false
        @State private var isPopoverShown = false
        @State private var isAlertShown = false

        var body: some View {
            ScrollView {
                VStack(spacing: 0) {
                    Button("Add One") { count += 1 }.frame(height: 40)
                    Text("Count \(count)").frame(height: 40)
                    Button("Show Popover") { isPopoverShown = true }.frame(height: 40)
                        .popover(isPresented: $isPopoverShown) {
                            Button("Add Ten") { count += 10 }.padding(40)
                        }
                    Button("Show Alert") { isAlertShown = true }.frame(height: 40)
                        .alert("Are You Sure?", isPresented: $isAlertShown) { Button("Yes") { count = 0 } }
                    Menu("Choose") { Button("Add Hundred") { count += 100 } }.frame(height: 40)
                    Menu("Older Style") { Button("Subtract Hundred") { count -= 100 } }
                        .menuStyle(.borderlessButton).frame(height: 40)
                    Picker("Size", selection: $size) { Text("Small").tag(0); Text("Large").tag(1) }
                        .pickerStyle(.menu).frame(height: 40)
                    Text("Right Click Me").frame(height: 40)
                        .contextMenu { Button("Add Thousand") { count += 1000 } }
                    Text(isHovered ? "Pointer Inside" : "Pointer Outside")
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            if case .active = phase { isHovered = true } else { isHovered = false }
                        }
                }
            }
        }
    }

    private func panel() -> HeadlessPanel {
        let clamp = MenuBarPopover.clampHeight, apply = MenuBarPopover.applyHeight
        addTeardownBlock { @MainActor in
            MenuBarPopover.clampHeight = clamp
            MenuBarPopover.applyHeight = apply
        }
        let panel = HeadlessPanel(rootView: AnyView(Probe()), timing: .fast) { _ in }
        addTeardownBlock { @MainActor in
            panel.screen.windows.forEach { $0.orderOut(nil) }
            panel.screen.stop()
        }
        return panel
    }

    func testReadsClicksAndHoversByLabel() async throws {
        // Typing hides the real cursor, which must not stop the pretend one.
        NSCursor.hide()
        addTeardownBlock { @MainActor in NSCursor.unhide() }
        let panel = panel()
        let folder = FileManager.default.temporaryDirectory
        try await panel.settle()
        XCTAssertTrue(panel.elements().contains { $0.label == "Count 0" })

        try await panel.perform(.click("add one"), output: folder)
        XCTAssertTrue(panel.elements().contains { $0.label == "Count 1" })

        try await panel.perform(.hover("Pointer Outside", x: 0.3, y: 0.5), output: folder)
        XCTAssertTrue(panel.elements().contains { $0.label == "Pointer Inside" })

        try await panel.perform(.hover("Count 1", x: 0.5, y: 0.5), output: folder)
        XCTAssertTrue(panel.elements().contains { $0.label == "Pointer Outside" })
        XCTAssertGreaterThan(try XCTUnwrap(NSImage(data: panel.png())).size.width, 0)
    }

    func testMenusPopoversAndAlertsWorkWithoutShowingOnScreen() async throws {
        let panel = panel()
        let folder = FileManager.default.temporaryDirectory
        let before = Set(visibleWindows())
        func labels() -> [String] { panel.elements().map(\.label) }
        try await panel.settle()

        try await panel.perform(.click("Choose"), output: folder)
        XCTAssertEqual(labels().first, "Add Hundred")
        try await panel.perform(.click("Add Hundred"), output: folder)
        XCTAssertTrue(labels().contains("Count 100"), "\(labels())")

        try await panel.perform(.click("Older Style"), output: folder)
        try await panel.perform(.click("Subtract Hundred"), output: folder)
        XCTAssertTrue(labels().contains("Count 0"), "\(labels())")
        try await panel.perform(.click("Choose"), output: folder)
        try await panel.perform(.click("Add Hundred"), output: folder)

        try await panel.perform(.click("Size / Small"), output: folder)
        try await panel.perform(.click("Large"), output: folder)
        XCTAssertTrue(labels().contains("Size / Large"), "\(labels())")

        try await panel.perform(.menu("Right Click Me"), output: folder)
        try await panel.perform(.click("Add Thousand"), output: folder)
        XCTAssertTrue(labels().contains("Count 1100") || labels().contains("Count 1,100"), "\(labels())")

        try await panel.perform(.click("Show Popover"), output: folder)
        XCTAssertEqual(Set(visibleWindows()).subtracting(before), [], "The popover reached the screen")
        try await panel.perform(.click("Add Ten"), output: folder)
        XCTAssertTrue(labels().contains("Count 1110") || labels().contains("Count 1,110"), "\(labels())")

        try await panel.perform(.click("Show Alert"), output: folder)
        XCTAssertEqual(Set(visibleWindows()).subtracting(before), [], "The alert reached the screen")
        try await panel.perform(.click("Yes"), output: folder)
        XCTAssertTrue(labels().contains("Count 0"), "\(labels())")
    }

    /// This process's windows the window server is showing with any opacity.
    private func visibleWindows() -> [Int] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.filter {
            $0[kCGWindowOwnerPID as String] as? Int32 == getpid() && ($0[kCGWindowAlpha as String] as? Double ?? 1) > 0
        }.compactMap { $0[kCGWindowNumber as String] as? Int }
    }

    func testAMissingLabelNamesWhatIsOnScreen() async throws {
        let panel = panel()
        try await panel.settle()
        do {
            try await panel.perform(.click("Nowhere"), output: FileManager.default.temporaryDirectory)
            XCTFail("Clicking a missing control should fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Add One"), error.localizedDescription)
        }
    }

    // MARK: - Script

    func testParsesStepsInOrder() throws {
        let script = try HeadlessPanelScript.parse([
            "--dark", "--out", "/tmp/panel", "open", "speed", "click", "Codex",
            "hover", "Over Time@0.3,0.5", "hover", "me@example.com", "menu", "Codex", "list", "wait", "2", "shot", "readout"
        ])
        XCTAssertEqual(script.appearance, .dark)
        XCTAssertEqual(script.output, "/tmp/panel")
        XCTAssertEqual(script.steps, [
            .open(.generationSpeed), .click("Codex"), .hover("Over Time", x: 0.3, y: 0.5),
            .hover("me@example.com", x: 0.5, y: 0.5), .menu("Codex"), .list, .wait(2), .shot("readout")
        ])
    }

    func testRejectsBadSteps() {
        for arguments in [[], ["open", "nowhere"], ["click"], ["shot", "../x"], ["wait", "900"], ["dance"],
                          ["--fixture", "unknown", "list"]] {
            XCTAssertThrowsError(try HeadlessPanelScript.parse(arguments), "\(arguments)")
        }
    }

    func testParsesQuotaComparisonFixture() throws {
        let script = try HeadlessPanelScript.parse(["--fixture", "codex-limit-speed", "shot", "comparison"])
        XCTAssertEqual(script.fixture, .codexLimitSpeed)
        XCTAssertEqual(script.steps, [.shot("comparison")])
    }

    // MARK: - Isolation

    func testSettingsAreReadableAndWritesStayInMemory() {
        let defaults = HeadlessDefaults(copying: ["quotabar.test.count": 3, "quotabar.test.on": true])
        XCTAssertEqual(defaults.integer(forKey: "quotabar.test.count"), 3)
        XCTAssertTrue(defaults.bool(forKey: "quotabar.test.on"))

        defaults.set(7, forKey: "quotabar.test.count")
        defaults.set("new", forKey: "quotabar.test.name")
        defaults.removeObject(forKey: "quotabar.test.on")
        XCTAssertEqual(defaults.integer(forKey: "quotabar.test.count"), 7)
        XCTAssertEqual(defaults.string(forKey: "quotabar.test.name"), "new")
        XCTAssertNil(defaults.object(forKey: "quotabar.test.on"))

        let onDisk = UserDefaults(suiteName: "com.quotabar.headless-panel")
        XCTAssertNil(onDisk?.object(forKey: "quotabar.test.count"))
        XCTAssertNil(onDisk?.object(forKey: "quotabar.test.name"))
    }

    func testAHeadlessRunNeverAllowsAKeychainDialog() throws {
        let marker = "QUOTABAR_HEADLESS_PANEL_SANDBOXED"
        let requests = Requests()
        let interaction = KeychainUserInteraction(
            getAllowed: { (errSecSuccess, false) },
            setAllowed: { requests.values.append($0); return errSecSuccess }
        )
        _ = interaction.perform(allowInteraction: true) { errSecSuccess }
        XCTAssertEqual(requests.values, [true, false])

        setenv(marker, "1", 1)
        defer { unsetenv(marker) }
        requests.values = []
        _ = interaction.perform(allowInteraction: true) { errSecSuccess }
        XCTAssertEqual(requests.values, [false, false])
        XCTAssertTrue(try KeychainAuthenticationContextLease(interactionAllowed: true).context.interactionNotAllowed)
    }

    private final class Requests: @unchecked Sendable { var values: [Bool] = [] }

    func testOutputCannotContainTheHomeFolder() {
        let home = NSHomeDirectory()
        XCTAssertTrue(HeadlessPanelSandbox.contains(home, home))
        XCTAssertTrue(HeadlessPanelSandbox.contains("/", home))
        XCTAssertFalse(HeadlessPanelSandbox.contains(NSTemporaryDirectory(), home))
    }

    func testSandboxAllowsOnlyItsOwnFolder() throws {
        let root = try temporaryFolder()
        let allowed = root.appendingPathComponent("allowed"), outside = root.appendingPathComponent("outside")
        for folder in [allowed, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        XCTAssertEqual(try sandboxed(allowed, "/usr/bin/touch", allowed.path + "/file"), 0)
        XCTAssertNotEqual(try sandboxed(allowed, "/usr/bin/touch", outside.path + "/file"), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path + "/file"))
    }

    func testSandboxBlocksPreferenceWrites() throws {
        let domain = "com.quotabar.headless-test-\(UUID().uuidString)"
        defer { _ = try? run(["/usr/bin/defaults", "delete", domain]) }
        _ = try sandboxed(try temporaryFolder(), "/usr/bin/defaults", "write", domain, "key", "value")
        XCTAssertNotEqual(try run(["/usr/bin/defaults", "read", domain, "key"]), 0)

        XCTAssertEqual(try run(["/usr/bin/defaults", "write", domain, "key", "value"]), 0)
        XCTAssertEqual(try run(["/usr/bin/defaults", "read", domain, "key"]), 0, "The same write works outside the sandbox")
    }

    func testSandboxBlocksNetwork() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(Darwin.bind(listener, $0, length), 0)
                XCTAssertEqual(Darwin.listen(listener, 4), 0)
                XCTAssertEqual(getsockname(listener, $0, &length), 0)
            }
        }
        let connect = ["/usr/bin/nc", "-z", "-w", "2", "127.0.0.1", String(UInt16(bigEndian: address.sin_port))]
        XCTAssertEqual(try run(connect), 0, "The listener should be reachable without the sandbox")
        XCTAssertNotEqual(try run(sandbox(try temporaryFolder()) + connect), 0)
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("headless-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        // Sandbox rules match real paths, and /var is a link.
        let real = try XCTUnwrap(realpath(folder.path, nil))
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real))
    }

    private func sandbox(_ folder: URL) -> [String] {
        ["/usr/bin/sandbox-exec", "-p", HeadlessPanelSandbox.profile(writable: [folder.path])]
    }

    private func sandboxed(_ folder: URL, _ command: String...) throws -> Int32 { try run(sandbox(folder) + command) }

    private func run(_ command: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
