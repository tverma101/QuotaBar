import SwiftUI

/// How usage and spend read on the dashboard: used vs. left, reset times, pacing, the Total Spend
/// card, and the three spend periods it shows.
struct UsageSettingsSection: View {
    @Environment(WidgetDataStore.self) private var dataStore
    @AppStorage(TotalSpendSetting.key) private var showTotalSpend = true
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    var body: some View {
        @Bindable var store = dataStore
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
                    .hoverTooltip("Show how you're pacing on every metric, not just ones near their limit")
            }
            Divider().opacity(0.4)
            // The dashboard's cross-provider Total Spend card; at least one enabled spend-capable
            // provider must exist, so this toggle can't conjure it up alone.
            SettingsToggleRow("Show Total Spend", isOn: $showTotalSpend)
            periodRow("First Period", selection: $store.spendPeriods.first)
            periodRow("Middle Period", selection: $store.spendPeriods.middle)
            periodRow("Last Period", selection: $store.spendPeriods.last)
            SettingsCaption("Total Spend shows these three periods. Multi-day periods include today. Totals use available history.")
        }
    }

    private func periodRow(_ title: String, selection: Binding<SpendPeriodSettings.Selection>) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                SettingsMenuPicker(title, selection: selection.preset,
                                   options: SpendPeriodSettings.Preset.allCases, label: \.rawValue)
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
                    .multilineTextAlignment(.trailing)
                    .frame(width: 68)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
    }
}
