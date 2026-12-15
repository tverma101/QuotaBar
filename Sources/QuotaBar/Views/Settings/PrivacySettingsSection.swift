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
            // The toggle gates only the extra analytics. A daily activity ping rides only on a
            // maintainer-configured token (stock builds send nothing), and crash reports never send.
            SettingsCaption("Helps make QuotaBar better. This shares extra anonymous usage analytics — provider refreshes and error types. No account details, credentials, or usage values are sent. As shipped, nothing is sent because no analytics token is configured; in a build with one configured, a daily anonymous active ping is always sent. Crash reports are never sent.")
        }
    }
}
