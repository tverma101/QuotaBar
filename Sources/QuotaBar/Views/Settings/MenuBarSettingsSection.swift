import SwiftUI

/// Everything about the menu bar item: its icon style and snoozing subscriptions that are out of usage.
struct MenuBarSettingsSection: View {
    @Bindable var snooze: MenuBarSnoozeStore
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    var body: some View {
        @Bindable var layout = layout
        SettingsSection("Menu Bar") {
            SettingsRow("Icon Style") {
                SettingsMenuPicker("Icon Style", selection: $layout.menuBarStyle,
                                   options: MenuBarStyle.allCases, label: \.label)
            }
            Divider().opacity(0.4)
            SnoozeControls(snooze: snooze) { subscriptionRows }
        }
    }

    @ViewBuilder
    private var subscriptionRows: some View {
        let enabledProviderIDs = layout.orderedProviderIDs().filter { layout.isProviderEnabled($0) }
        ForEach(enabledProviderIDs, id: \.self) { providerID in
            if let provider = layout.provider(id: providerID) {
                Divider().opacity(0.4)

                let pinned = layout.pinnedMetrics(for: providerID)
                let status = snooze.statusText(
                    for: providerID,
                    pinnedMetrics: pinned,
                    data: { container.dataStore.widgetDataByDescriptorID[$0.id]
                        ?? container.dataStore.data(for: $0) }
                )
                HStack(spacing: 8) {
                    if let mark = ProviderMarks.mark(for: provider.icon.providerID) {
                        ProviderIconShape(mark: mark, inset: 0.04)
                            .fill(Color.primary)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: ProviderMarks.symbolFallback(for: provider.icon.providerID))
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 14, height: 14)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(provider.displayName)
                            .font(.body)
                        if let status {
                            Text(status.text)
                                .font(.caption2)
                                .foregroundStyle(status.isSnoozed ? Color.orange : Color.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    Toggle("Snooze \(provider.displayName)", isOn: Binding(
                        get: { snooze.isSubscriptionEnabled(providerID) },
                        set: { snooze.setSubscriptionEnabled(providerID, enabled: $0) }
                    ))
                    .settingsSwitchStyle()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, density.controlRowPadding)
                .contextMenu {
                    if let status, status.isSnoozed {
                        Button("Un-snooze") {
                            snooze.unSnooze(providerID: providerID)
                        }
                    } else if let status, let resetsAt = status.resetsAt {
                        Button("Snooze Until Reset") {
                            snooze.snoozeUntilReset(providerID: providerID, resetsAt: resetsAt)
                        }
                    }
                }
            }
        }
    }
}

/// The snooze rows, separated so they can be rendered with synthetic data.
struct SnoozeControls<SubscriptionRows: View>: View {
    @Bindable var snooze: MenuBarSnoozeStore
    @ViewBuilder var subscriptionRows: () -> SubscriptionRows

    var body: some View {
        SettingsToggleRow("Snooze Low Usage", isOn: $snooze.isEnabled)
        SettingsCaption("Temporarily hide menu bar icons for subscriptions that are out of usage or below the threshold until they reset.")
        if snooze.isEnabled {
            Divider().opacity(0.4)
            SettingsRow("Threshold") {
                SettingsMenuPicker("Threshold", selection: $snooze.threshold,
                                   options: SnoozeThreshold.allCases, label: \.label)
            }
            subscriptionRows()
        }
    }
}
