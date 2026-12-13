import SwiftUI

/// The menu bar switches stay visible even while a provider is disabled, snoozed, or has no data.
struct MenuBarProviderControls: View {
    @Bindable var layout: LayoutStore
    let snooze: MenuBarSnoozeStore
    let concealUsage: Bool
    let data: (WidgetDescriptor) -> WidgetData

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(AccountNamePrivacySetting.key) private var maskAccountNames = AccountNamePrivacySetting.defaultValue
    @State private var editingStarsFor: String?

    var body: some View {
        let rows = layout.customizeProviderRows
        // Keep enabled providers at the top. Changing a menu bar switch never moves its row.
        let orderedRows = rows.filter(\.isEnabled) + rows.filter { !$0.isEnabled }
        VStack(alignment: .leading, spacing: density.sectionSpacing) {
            SettingsSection("Visibility") {
                SettingsToggleRow("Show Usage in Menu Bar", isOn: $layout.showsMenuBarUsage)
                if !layout.showsMenuBarUsage {
                    SettingsCaption("The QuotaBar icon stays available. Your stars and provider choices are saved.")
                }
                if rows.contains(where: { ProviderAccountID.family(of: $0.id) == "codex" }) {
                    SettingsDivider()
                    SettingsToggleRow("Hide All Codex Accounts", isOn: Binding(
                        get: { layout.suppressCodexMenuBar },
                        set: { layout.setSuppressCodexMenuBar($0) }
                    ))
                }
            }
            VisibilityGatedPeriodicTimeline(every: 60) { now in
                let presentation = MenuBarPresentation(layout: layout, snooze: snooze, now: now, data: data)
                SettingsSection("Show in Menu Bar") {
                    ForEach(orderedRows) { row in
                        if row.id != orderedRows.first?.id { SettingsDivider() }
                        providerRow(row, name: displayName(for: row, among: rows), presentation: presentation)
                    }
                }
            }
        }
    }

    private func providerRow(_ row: ProviderRow, name: String, presentation: MenuBarPresentation) -> some View {
        let editing = editingStarsFor == row.id
        let pinnable = layout.orderedSupportedMetrics(for: row.id).filter(\.pinnable)
        let hasStars = pinnable.contains { layout.isPinned($0.id) }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                ProviderIcon(source: row.provider.icon).frame(width: 16, height: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.system(size: density.headerPointSize, weight: .semibold))
                        .lineLimit(2)
                    Text(status(for: row, hasStars: hasStars, presentation: presentation))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !pinnable.isEmpty {
                    Button(editing ? "Done" : "Stars") {
                        editingStarsFor = editing ? nil : row.id
                    }
                    .panelButtonStyle()
                    .controlSize(.small)
                    .accessibilityLabel(editing ? "Done Editing Stars" : "Edit Stars for \(name)")
                }
                Toggle("Show \(name) in Menu Bar", isOn: Binding(
                    get: { layout.isMenuBarProviderVisible(for: row.id) },
                    set: { layout.setMenuBarProviderVisible($0, for: row.id) }
                ))
                .settingsSwitchStyle()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, density.controlRowPadding)
            if editing {
                SettingsDivider()
                SettingsCaption("Choose Up to \(LayoutStore.maxPinsPerProvider) Metrics")
                ForEach(pinnable) { metric in
                    SettingsToggleRow(metric.title, isOn: Binding(
                        get: { layout.isPinned(metric.id) },
                        set: { layout.setPinned($0, for: metric.id) }
                    ))
                    .disabled(!layout.canPin(metric.id))
                }
            }
        }
    }

    private func status(for row: ProviderRow, hasStars: Bool, presentation: MenuBarPresentation) -> String {
        if !layout.isMenuBarProviderVisible(for: row.id) { return "Hidden in Menu Bar" }
        if !row.isEnabled { return "Provider Off in Customize" }
        if !hasStars { return "No Starred Metrics" }
        if !layout.showsMenuBarUsage { return "Menu Bar Metrics Are Off" }
        if layout.suppressCodexMenuBar && ProviderAccountID.family(of: row.id) == "codex" {
            return "All Codex Accounts Hidden"
        }
        if concealUsage { return "Hidden During Screen Sharing" }
        if presentation.snoozedProviderIDs.contains(row.id) { return "Snoozed" }
        let metrics = presentation.visibleMetrics(for: row.id, style: layout.menuBarStyle)
        if !metrics.isEmpty {
            return metrics.map { "\($0.label) \($0.value)" }.joined(separator: ", ")
        }
        if let group = presentation.content.groups.first(where: { $0.providerID == row.id }) {
            return group.metrics.contains(where: \.isBounded) ? "Outside the First Four Bars" : "Text Style Only"
        }
        return "No Current Values"
    }

    private func displayName(for row: ProviderRow, among rows: [ProviderRow]) -> String {
        guard maskAccountNames, let family = CustomizeAccountFamily.label(for: row.id) else {
            return row.provider.displayName
        }
        let accounts = rows.filter { CustomizeAccountFamily.label(for: $0.id) == family }
        guard accounts.count > 1, let index = accounts.firstIndex(where: { $0.id == row.id }) else {
            return family
        }
        return "\(family) \(family == "Claude" ? "Source" : "Account") \(index + 1)"
    }
}
