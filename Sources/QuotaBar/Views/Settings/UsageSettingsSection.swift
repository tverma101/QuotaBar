import SwiftUI

/// How usage and spend read on the dashboard: used vs. left, reset times, pacing, the Total Spend
/// card, and the three spend periods it shows.
struct UsageSettingsSection: View {
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(LayoutStore.self) private var layout
    @AppStorage(TotalSpendSetting.key) private var showTotalSpend = true
    @AppStorage(TotalSpendSetting.breakdownKey) private var showProviderBreakdown = false

    var body: some View {
        @Bindable var store = dataStore
        @Bindable var layoutStore = layout
        SettingsSection("Usage & Spend") {
            SettingsRow("Show Usage As") {
                SettingsMenuPicker("Show Usage As", selection: $store.meterStyle,
                                   options: WidgetDisplayMode.allCases, label: \.label)
            }
            SettingsRow("Reset Times") {
                SettingsMenuPicker("Reset Times", selection: $store.resetDisplayMode,
                                   options: ResetDisplayMode.allCases, label: \.label)
            }
            // Off (default) leaves pacing on yellow and red only. On also surfaces projection
            // and the even-pace tick on blue rows.
            SettingsRow("Always Show Pacing") {
                Toggle("Always Show Pacing", isOn: $store.alwaysShowPacing)
                    .settingsSwitchStyle()
                    .hoverTooltip("Show how you're pacing on every metric with a reset window, not just ones near their limit")
            }
            // Turned-off providers keep their spend share and history by default; they are hidden
            // from the dashboard and never refreshed either way.
            SettingsToggleRow("Show Turned-Off Providers", isOn: $layoutStore.showsDisabledProviderUsage)
            SettingsCaption("Keeps a turned-off provider's saved usage in Total Spend and History. Turned-off providers are hidden from the dashboard and not refreshed.")
            SettingsDivider()
            // The dashboard's cross-provider Total Spend card; at least one enabled spend-capable
            // provider must exist, so this toggle can't conjure it up alone.
            SettingsToggleRow("Show Total Spend", isOn: $showTotalSpend)
            SettingsToggleRow("Show Provider Breakdown", isOn: $showProviderBreakdown)
            SettingsCaption("Lists every provider by name on the Total Spend card. Off keeps them on compact lines.")
            periodRow("First Period", selection: $store.spendPeriods.first)
            periodRow("Middle Period", selection: $store.spendPeriods.middle)
            periodRow("Last Period", selection: $store.spendPeriods.last)
            SettingsCaption("When on, Total Spend shows these three periods. Multi-day periods include today. Totals use available history.")
        }
    }

    private func periodRow(_ title: String, selection: Binding<SpendPeriodSettings.Selection>) -> some View {
        SettingsRow(title) {
            HStack(spacing: 6) {
                if selection.wrappedValue.preset == .custom {
                    TextField(
                        "\(title) Days",
                        value: Binding(
                            get: { selection.wrappedValue.days },
                            set: { selection.wrappedValue.customDays = $0 }
                        ),
                        format: .number.grouping(.never)
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 52)
                }
                SettingsMenuPicker(title, selection: selection.preset,
                                   options: SpendPeriodSettings.Preset.allCases, label: \.displayTitle)
            }
        }
    }
}
