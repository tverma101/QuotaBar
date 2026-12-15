import SwiftUI

/// Everything about the menu bar item: its icon style and snoozing subscriptions that are out of usage.
struct MenuBarSettingsSection: View {
    @Bindable var snooze: MenuBarSnoozeStore
    @Environment(LayoutStore.self) private var layout

    var body: some View {
        @Bindable var layout = layout
        SettingsSection("Menu Bar") {
            SettingsRow("Icon Style") {
                SettingsMenuPicker("Icon Style", selection: $layout.menuBarStyle,
                                   options: MenuBarStyle.allCases, label: \.label)
            }
            SettingsDivider()
            SnoozeControls(snooze: snooze)
        }
    }
}

/// The snooze rows, separated so they can be rendered with synthetic data.
struct SnoozeControls: View {
    @Bindable var snooze: MenuBarSnoozeStore

    var body: some View {
        SettingsToggleRow("Snooze Low Usage", isOn: $snooze.isEnabled)
        SettingsCaption("Temporarily hide menu bar icons for subscriptions that are out of usage or at or below the threshold until they reset.")
        if snooze.isEnabled {
            SettingsDivider()
            SettingsRow("Threshold") {
                SettingsMenuPicker("Threshold", selection: $snooze.threshold,
                                   options: SnoozeThreshold.allCases, label: \.label)
            }
        }
    }
}
