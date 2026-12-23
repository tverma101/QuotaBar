import AppKit
import SwiftUI

/// Installs the `quotabar` terminal helper that agents and scripts use to read limits.
struct CommandLineSettingsSection: View {
    @Environment(LayoutStore.self) private var layout
    @State private var commandLineTool = CommandLineToolInstaller()
    @State private var confirmsStaleLinkRemoval = false

    var body: some View {
        SettingsSection("Command Line") {
            SettingsRow("Terminal Helper") {
                switch commandLineTool.status {
                case .installed:
                    Button("Uninstall") { commandLineTool.uninstall() }
                case .notInstalled:
                    Button("Install…") { commandLineTool.install() }
                case .staleOwnedLink:
                    Button("Remove Stale Link…") { confirmsStaleLinkRemoval = true }
                case .conflict:
                    Text("Unavailable")
                        .foregroundStyle(.secondary)
                }
            }
            SettingsCaption("Adds a global `quotabar` command agents can use to monitor limits and manage extra Codex accounts. Install QuotaBar in Applications first so the link stays valid after updates.")
            if commandLineTool.status == .conflict {
                SettingsNotice("\(commandLineTool.destinationPath) already exists and wasn't installed by QuotaBar.")
            } else if commandLineTool.status == .staleOwnedLink, commandLineTool.errorMessage == nil {
                SettingsNotice("QuotaBar’s terminal link points to a missing helper. Remove the stale link, then install from your current app.")
            } else if let errorMessage = commandLineTool.errorMessage {
                SettingsNotice(errorMessage)
            }
        }
        .alert("Remove QuotaBar’s Stale Terminal Link?", isPresented: $confirmsStaleLinkRemoval) {
            Button("Remove Link", role: .destructive) { commandLineTool.removeStaleLink() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only the link at \(commandLineTool.destinationPath) is removed, not the app, accounts, or usage history.")
        }
        // Settings stays mounted between visits, so re-check the install whenever it is shown again.
        .onChange(of: layout.screen) { _, screen in
            if screen == .settings { commandLineTool.refreshStatus() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard layout.screen == .settings else { return }
            commandLineTool.refreshStatus()
        }
    }
}
