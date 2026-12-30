import AppKit
import SwiftUI

/// `quotabar headless-panel`: a private copy of the panel for checking the interface without opening it.
@MainActor
public enum HeadlessPanelCommand {
    public static var help: String { HeadlessPanelScript.help }

    /// - Parameter settingsDomain: the app whose saved settings and usage the panel shows.
    public static func run(_ arguments: [String], settingsDomain: String) async throws {
        let script = try HeadlessPanelScript.parse(arguments)
        try HeadlessPanelSandbox.enter(output: script.output)
        // Piped output would otherwise wait for the end, hiding how far a stuck run got.
        setvbuf(stdout, nil, _IOLBF, 0)
        let preferences = script.fixture == nil ? HeadlessDefaults.saved(in: settingsDomain) : [:]
        let defaults = HeadlessDefaults(copying: preferences)
        defaults.installAsStandard()
        guard UserDefaults.standard === defaults else {
            throw HeadlessPanel.Failure("Could not isolate QuotaBar's settings.")
        }

        // No Dock icon, menu bar, or activation.
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApplication.shared.appearance = switch script.appearance {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case nil: AppearanceSetting.current.nsAppearance
        }

        if script.fixture == .codexLimitSpeed {
            let panel = HeadlessPanel(rootView: AnyView(CodexLimitSpeedFixture()), height: 350) { _ in }
            try await run(panel, script: script)
            return
        }

        let inputs = await ProviderRefreshContext.withBackgroundContext { Task { await LaunchInputs.load() } }.value
        let container = AppContainer(
            accountDiscovery: inputs.discovery,
            accountAssembly: inputs.assembly,
            cursorHistoryIdentityKey: inputs.cursorHistoryIdentityKey,
            antigravityIdentityKey: inputs.antigravityIdentityKey,
            openCodeGoAccountInventory: inputs.openCodeGoAccountInventory,
            isHeadless: true
        )
        container.transparency.setPopoverShown(true)
        let panel = HeadlessPanel(rootView: container.dashboardRootView()) { container.layout.screen = $0 }
        try await run(panel, script: script)
    }

    private static func run(_ panel: HeadlessPanel, script: HeadlessPanelScript) async throws {
        try await panel.settle()
        for step in script.steps {
            try await panel.perform(step, output: URL(fileURLWithPath: script.output, isDirectory: true))
        }
    }
}
