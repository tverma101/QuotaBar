import SwiftUI

/// How the popover looks: theme, panel style, density, motion, time format, and transparency.
struct AppearanceSettingsSection: View {
    @Environment(AppContainer.self) private var container
    @AppStorage(AppearanceSetting.key) private var appearance = AppearanceSetting.system
    @AppStorage(TimeFormatSetting.key) private var timeFormat = TimeFormatSetting.auto
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    @AppStorage(OffsetShadowColorSetting.key) private var shadowColor = OffsetShadowColorSetting.fallback
    @AppStorage(ReduceAnimationsSetting.key) private var reduceAnimations = ReduceAnimationsSetting.fallback

    var body: some View {
        @Bindable var transparency = container.transparency
        SettingsSection("Appearance") {
            SettingsRow("Theme") {
                SettingsMenuPicker("Theme", selection: $appearance,
                                   options: AppearanceSetting.allCases, label: \.label)
                    // NSApp-level so the popover panel restyles too (it ignores preferredColorScheme).
                    .onChange(of: appearance) {
                        AppearanceSetting.applyCurrent()
                    }
            }
            SettingsRow("Panel Style") {
                SettingsMenuPicker("Panel Style", selection: $panelStyle,
                                   options: PanelStyleSetting.allCases, label: \.label)
            }
            if panelStyle == .offset {
                SettingsRow("Shadow Color") {
                    SettingsMenuPicker("Shadow Color", selection: $shadowColor,
                                       options: OffsetShadowColorSetting.allCases, label: \.label)
                }
            }
            SettingsRow("Density") {
                SettingsMenuPicker("Density", selection: $density,
                                   options: DensitySetting.allCases, label: \.label)
            }
            SettingsRow("Time Format") {
                SettingsMenuPicker("Time Format", selection: $timeFormat,
                                   options: TimeFormatSetting.allCases, label: \.label)
            }
            SettingsToggleRow("Reduce Animations", isOn: $reduceAnimations)
            SettingsRow("Increase Transparency") {
                Toggle("Increase Transparency", isOn: $transparency.increaseTransparency)
                    .settingsSwitchStyle()
            }
            if transparency.isPaused {
                SettingsNotice("macOS Reduce Transparency or Increase Contrast is on, so this stays paused.")
            }
        }
    }
}
