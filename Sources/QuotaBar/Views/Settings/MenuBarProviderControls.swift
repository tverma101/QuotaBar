import SwiftUI

/// Global menu bar visibility and per-provider menu bar switches. Metric starring lives in Customize
/// so each provider's metrics are configured in one place.
struct MenuBarProviderControls: View {
    @Bindable var layout: LayoutStore
    let snooze: MenuBarSnoozeStore
    let concealUsage: Bool
    let data: (WidgetDescriptor) -> WidgetData

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(AccountNamePrivacySetting.key) private var maskAccountNames = AccountNamePrivacySetting.defaultValue

    var body: some View {
        let rows = layout.customizeProviderRows
        let enabledRows = rows.filter(\.isEnabled)
        let hasDisabledRows = enabledRows.count < rows.count
        VStack(alignment: .leading, spacing: density.sectionSpacing) {
            SettingsSection("Visibility") {
                SettingsToggleRow("Show Usage in Menu Bar", isOn: $layout.showsMenuBarUsage)
                if !layout.showsMenuBarUsage {
                    SettingsCaption("The QuotaBar icon stays available. Your stars and provider choices are saved.")
                }
                if enabledRows.contains(where: { ProviderAccountID.family(of: $0.id) == "codex" }) {
                    SettingsDivider()
                    SettingsToggleRow("Hide All Codex Accounts", isOn: Binding(
                        get: { layout.suppressCodexMenuBar },
                        set: { layout.setSuppressCodexMenuBar($0) }
                    ))
                }
            }
            if !enabledRows.isEmpty {
                if layout.showsMenuBarUsage {
                    VisibilityGatedPeriodicTimeline(every: 60) { now in
                        providersSection(enabledRows, allRows: rows, now: now, hasDisabledRows: hasDisabledRows)
                    }
                } else {
                    providersSection(enabledRows, allRows: rows, now: nil, hasDisabledRows: hasDisabledRows)
                }
            } else if hasDisabledRows {
                SettingsCaption("Turn on a provider in Customize to show it in the menu bar.")
            }
        }
    }

    private func providersSection(
        _ enabledRows: [ProviderRow],
        allRows: [ProviderRow],
        now: Date?,
        hasDisabledRows: Bool
    ) -> some View {
        let presentation = now.map { MenuBarPresentation(layout: layout, snooze: snooze, now: $0, data: data) }
        return SettingsSection("Show in Menu Bar") {
            ForEach(enabledRows) { row in
                if row.id != enabledRows.first?.id { SettingsDivider() }
                providerRow(row, name: displayName(for: row, among: allRows), presentation: presentation)
            }
            if hasDisabledRows {
                SettingsDivider()
                SettingsCaption("Turned-off providers are hidden. Turn them on in Customize.")
            }
        }
    }

    private func providerRow(_ row: ProviderRow, name: String, presentation: MenuBarPresentation?) -> some View {
        let pinnable = layout.orderedSupportedMetrics(for: row.id).filter(\.pinnable)
        let starred = pinnable.filter { layout.isPinned($0.id) }
        return HStack(spacing: 8) {
            Button {
                withAnimation(Motion.modeSwitch) {
                    layout.screen = .customize
                    layout.customizeProviderID = row.id
                }
            } label: {
                HStack(spacing: 8) {
                    ProviderIcon(source: row.provider.icon).frame(width: 16, height: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                            .font(.system(size: density.headerPointSize, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text(status(for: row, starred: starred, presentation: presentation))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if !pinnable.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Customize \(name) metrics")
            Toggle("Show \(name) in Menu Bar", isOn: Binding(
                get: { layout.isMenuBarProviderVisible(for: row.id) },
                set: { layout.setMenuBarProviderVisible($0, for: row.id) }
            ))
            .settingsSwitchStyle()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
    }

    private func status(for row: ProviderRow, starred: [WidgetDescriptor], presentation: MenuBarPresentation?) -> String {
        if !layout.isMenuBarProviderVisible(for: row.id) { return "Hidden in Menu Bar" }
        if starred.isEmpty { return "No Starred Metrics" }
        if !layout.showsMenuBarUsage { return starred.map(\.title).joined(separator: ", ") }
        if layout.suppressCodexMenuBar && ProviderAccountID.family(of: row.id) == "codex" {
            return "All Codex Accounts Hidden"
        }
        if concealUsage { return "Hidden During Screen Sharing" }
        if let presentation {
            if presentation.snoozedProviderIDs.contains(row.id) { return "Snoozed" }
            let metrics = presentation.visibleMetrics(for: row.id, style: layout.menuBarStyle)
            if !metrics.isEmpty {
                return metrics.map { "\($0.label) \($0.value)" }.joined(separator: ", ")
            }
            if let group = presentation.content.groups.first(where: { $0.providerID == row.id }) {
                return group.metrics.contains(where: \.isBounded) ? "Outside the First Four Bars" : "Text Style Only"
            }
        }
        return starred.map(\.title).joined(separator: ", ")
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
