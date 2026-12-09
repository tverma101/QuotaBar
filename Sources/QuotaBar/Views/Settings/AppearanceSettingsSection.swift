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
            // Translucent popover the proper way (behind-window vibrancy, text stays legible). It
            // yields to the system accessibility settings, and to the party easter egg while that's
            // running (the egg drives the look) — either way, see the paused notice below.
            SettingsRow("Increase Transparency") {
                Toggle("Increase Transparency", isOn: $transparency.increaseTransparency)
                    .settingsSwitchStyle()
                    // Party mode owns the look while it's active, so dim the toggle to show it has
                    // no effect right now — its stored value resumes once the egg is exited.
                    .disabled(transparency.secretCodeActive)
            }
            // Egg first: while Party runs it overrides the toggle regardless of the system flags, so
            // its notice takes precedence over the accessibility one.
            if transparency.secretCodeActive {
                SettingsNotice("Party mode is on, so this stays paused.")
            } else if transparency.isPaused {
                SettingsNotice("macOS Reduce Transparency or Increase Contrast is on, so this stays paused.")
            }
            // Both rows surface only after the secret code has been entered. Party Mode is the egg's
            // own switch: turning it off (like re-typing the code) exits the egg and hides both rows.
            // Drunk Mode escalates the readable party into the woozy state and back — turning it off
            // stays in the party, while turning Party Mode off from there clears Drunk Mode too.
            if transparency.secretCodeActive {
                SettingsToggleRow("Party Mode", isOn: $transparency.partyModeActive)
                SettingsToggleRow("Drunk Mode", isOn: $transparency.drunkMode)
                // The egg yields to the accessibility flags too: when one is on the panel stays
                // opaque, so explain why the party looks normal rather than leaving it a mystery.
                if transparency.partyPaused {
                    SettingsNotice("macOS Reduce Transparency or Increase Contrast is on, so the party stays paused.")
                }
            }
        }
    }
}
