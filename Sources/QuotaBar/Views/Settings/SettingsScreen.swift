import AppKit
import SwiftUI

/// The Settings index and one page of app-wide preferences within the menu-bar popover.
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
        VStack(alignment: .leading, spacing: density.sectionSpacing) {
            if let page = layout.settingsPage {
                settings(for: page)
            } else {
                SettingsIndexView { page in
                    withAnimation(Motion.modeSwitch) { layout.settingsPage = page }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .onChange(of: layout.settingsPage) { _, _ in scrollPosition.scrollTo(edge: .top) }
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

    @ViewBuilder
    private func settings(for page: SettingsPage) -> some View {
        switch page {
        case .general:
            GeneralSettingsSection(launchAtLogin: launchAtLogin,
                                   shortcutFieldGeneration: shortcutFieldGeneration)
            UpdatesSettingsSection(updates: .shared)
        case .appearance:
            AppearanceSettingsSection()
        case .menuBarMetrics:
            MenuBarProviderControls(layout: layout, snooze: container.snooze, concealUsage: container.privacy.concealUsage) {
                container.dataStore.widgetDataByDescriptorID[$0.id] ?? container.dataStore.data(for: $0)
            }
            MenuBarSettingsSection(snooze: container.snooze)
        case .usageAndSpend:
            UsageSettingsSection()
        case .notifications:
            NotificationsSettingsSection()
        case .privacyAndSync:
            PrivacySettingsSection()
            ICloudSyncSettingsSection(sync: container.iCloudSync)
        case .tools:
            SavedLayoutsSection()
            PortableLayoutSettingsSection()
            CommandLineSettingsSection()
            AdvancedSettingsSection {
                launchAtLogin.update(to: false)
                shortcutFieldGeneration += 1
            }
        }
    }
}
