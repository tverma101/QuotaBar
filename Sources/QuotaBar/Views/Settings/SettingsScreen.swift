import AppKit
import SwiftUI

/// The in-popover Settings screen — the popover's third mode alongside the dashboard and Customize.
/// It replaces the old separate Settings window, which forced the popover closed every time it opened.
///
/// Each section is its own view in this folder, built from `SettingsComponents`. The order runs from
/// everyday options to troubleshooting: General, Appearance, Menu Bar, Usage & Spend, Notifications,
/// then accounts and data (Codex Accounts, Privacy, iCloud Sync), then tools (Command Line, Advanced).
struct SettingsScreen: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    @State private var launchAtLogin = LaunchAtLoginSetting()
    /// Remounts the shortcut recorder after Reset All Settings (see `GeneralSettingsSection`).
    @State private var shortcutFieldGeneration = 0
    /// Settings stays mounted between visits, so explicitly restore its previous scroll-to-top behavior.
    @State private var scrollPosition = ScrollPosition(edge: .top)

    /// Fills the region the dashboard's pinned footer leaves. Same scroller treatment as Customize:
    /// the overlay scroller stays (the scroll edge effect needs it) but is invisible.
    var body: some View {
        PopoverScrollView {
            content
        }
        .scrollPosition($scrollPosition)
    }

    private var content: some View {
        // Same section rhythm as the dashboard and Customize (all read the density setting).
        VStack(alignment: .leading, spacing: density.sectionSpacing) {
            GeneralSettingsSection(launchAtLogin: launchAtLogin,
                                   shortcutFieldGeneration: shortcutFieldGeneration)
            AppearanceSettingsSection()
            MenuBarSettingsSection(snooze: container.snooze)
            UsageSettingsSection()
            NotificationsSettingsSection()
            CodexAccountsSettingsSection(
                accounts: container.codexAccounts,
                registration: container.codexAccountRegistration,
                autoReset: container.codexAutoReset
            )
            PrivacySettingsSection()
            ICloudSyncSettingsSection(sync: container.iCloudSync)
            CommandLineSettingsSection()
            ProviderHealthSettingsSection()
            AdvancedSettingsSection {
                launchAtLogin.update(to: false)
                shortcutFieldGeneration += 1
            }
            // Mirror of the Customize cross-link — the layout controls live on the other screen.
            ScreenCrossLinkRow(
                systemImage: "slider.horizontal.3",
                title: "Customize",
                subtitle: "Choose what's visible and where",
                destination: .customize
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .onChange(of: layout.screen) { _, screen in
            guard screen == .settings else { return }
            scrollPosition.scrollTo(edge: .top)
            launchAtLogin.refreshStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard layout.screen == .settings else { return }
            launchAtLogin.refreshStatus()
        }
    }
}
