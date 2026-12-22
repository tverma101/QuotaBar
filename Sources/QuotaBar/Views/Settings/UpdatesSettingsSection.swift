import SwiftUI

/// Update choices for public builds. Source and owner builds have no updater, so the section is absent.
struct UpdatesSettingsSection: View {
    @Bindable var updates: AppUpdateStore

    var body: some View {
        if updates.isAvailable {
            SettingsSection("Updates") {
                SettingsToggleRow("Always Update", isOn: $updates.alwaysUpdate)
                SettingsCaption("Installs new versions when the QuotaBar panel is closed, then restarts QuotaBar.")
                if let version = updates.readyVersion {
                    SettingsActionButton("Update to \(version)") { updates.install() }
                } else {
                    SettingsActionButton("Check for Updates") { Task { await updates.check() } }
                }
                switch updates.status {
                case .checking: SettingsCaption("Checking…")
                case .downloading: SettingsCaption("Downloading the update…")
                case .installing: SettingsCaption("Installing the update…")
                case .upToDate: SettingsCaption("QuotaBar \(AppInfo.version) is up to date.")
                case .failed(let message): SettingsNotice(message)
                case .idle, .ready: EmptyView()
                }
            }
        }
    }
}
