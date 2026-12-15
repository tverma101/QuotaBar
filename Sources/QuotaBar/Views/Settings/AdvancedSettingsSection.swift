import AppKit
import SwiftUI

/// Troubleshooting: the file log's level and location, and Reset All Settings.
///
/// The log lives at a fixed path (`~/Library/Logs/QuotaBar/QuotaBar.log`); raising the level here
/// applies live (no restart) and persists across launches. Default Info, Debug is opt-in.
struct AdvancedSettingsSection: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @AppStorage(LogLevelSetting.key) private var logLevel = LogLevelSetting.fallback
    /// Resets the state Settings itself owns (Launch at Login, the shortcut field) after the stores reset.
    let onResetAll: () -> Void

    /// Surfaced under the log buttons when copying the path or revealing the file fails.
    @State private var logActionError: String?
    /// Gates the destructive reset behind a confirmation. Settings stays mounted after its first
    /// visit, so leaving the screen explicitly dismisses a pending alert.
    @State private var isPresentingResetConfirm = false

    var body: some View {
        SettingsSection("Advanced") {
            SettingsRow("Log Level") {
                SettingsMenuPicker("Log Level", selection: $logLevel,
                                   options: LogLevelSetting.allCases, label: \.label)
                    .onChange(of: logLevel) {
                        // Apply the new floor to the file sink immediately, then record the transition.
                        AppLog.reloadLevel()
                        AppLog.info(.config, "Log level changed to \(logLevel.rawValue)")
                    }
            }
            SettingsActionButton("Copy Log Path") {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                guard pasteboard.setString(LogFile.url.path, forType: .string) else {
                    logActionError = "Couldn't copy the log path to the clipboard."
                    AppLog.warn(.config, "Copy log path failed")
                    return
                }
                logActionError = nil
            }
            SettingsActionButton("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([LogFile.url])
                logActionError = nil
            }
            if let logActionError {
                SettingsNotice(logActionError)
            }
            // Restores every preference to its default — the container-owned stores plus the
            // Settings-owned state (Launch at Login lives in the system's login-item registry).
            SettingsActionButton("Reset All Settings…", isDestructive: true) {
                isPresentingResetConfirm = true
            }
            .alert("Reset All Settings?", isPresented: $isPresentingResetConfirm) {
                Button("Reset", role: .destructive) {
                    withAnimation(Motion.spring) { container.resetAllSettings() }
                    onResetAll()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Restores settings and customization to their defaults, including Claude, Codex, Cursor, Freebuff, and registered Codex accounts. Other providers turn off. If iCloud sync is on, it turns off and this Mac's synced history is removed. Your anonymous analytics choice stays as it is. This cannot be undone.")
            }
        }
        .onChange(of: layout.screen) { _, screen in
            if screen != .settings { isPresentingResetConfirm = false }
        }
    }
}
