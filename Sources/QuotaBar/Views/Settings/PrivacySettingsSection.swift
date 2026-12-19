import SwiftUI

/// What others can see (screen sharing, account names) and what QuotaBar shares (analytics).
struct PrivacySettingsSection: View {
    @Environment(AppContainer.self) private var container
    @AppStorage(AccountNamePrivacySetting.key) private var blurAccountNames = AccountNamePrivacySetting.defaultValue

    var body: some View {
        @Bindable var privacy = container.privacy
        SettingsSection("Privacy") {
            SettingsToggleRow("Hide From Screen Share", isOn: $privacy.hideUsageWhileScreenSharing)
            SettingsCaption("While your screen is shared or recorded, the menu bar shows “QuotaBar” instead of your usage.")
            SettingsToggleRow("Hide Account Names", isOn: $blurAccountNames)
            SettingsCaption("Tap a masked account name to reveal it. Also applies to history, share cards, and popover menus.")
            SettingsToggleRow("Share Anonymous Analytics", isOn: Binding(
                get: { container.telemetry.isEnabled },
                set: { container.telemetry.setEnabled($0) }
            ))
            SettingsCaption("With analytics configured, this shares anonymous refresh and error data, and a daily activity ping is sent regardless of this setting. Crash reports, account details, credentials, and usage values are never sent.")
        }
    }
}
