import KeyboardShortcuts
import SwiftUI

/// Start-up and the global shortcut — the options people set once.
struct GeneralSettingsSection: View {
    @Environment(LayoutStore.self) private var layout
    let launchAtLogin: LaunchAtLoginSetting
    /// Bumped by Reset All Settings. The recorder seeds its chip from the KeyboardShortcuts store
    /// only on appear (the store isn't observable), so a fresh identity makes it show the cleared shortcut.
    let shortcutFieldGeneration: Int

    var body: some View {
        SettingsSection("General") {
            SettingsToggleRow("Launch at Login", isOn: Binding(
                get: { launchAtLogin.isRequested },
                set: { launchAtLogin.update(to: $0) }
            ))
            if let launchAtLoginError = launchAtLogin.errorMessage {
                SettingsNotice(launchAtLoginError)
            }
            if launchAtLogin.needsApproval {
                SettingsNotice("Approve QuotaBar in System Settings before it can launch at login.")
                SettingsActionButton("Open Login Items") { launchAtLogin.openLoginItems() }
            }
            // Click-to-record field; its ⓧ clears the combo and disables the shortcut.
            SettingsRow("Global Shortcut") {
                ShortcutRecorderField(name: .togglePopover, isVisible: layout.screen == .settings)
                    .id(shortcutFieldGeneration)
                    .hoverTooltip("Open QuotaBar from anywhere")
            }
        }
    }
}
