import SwiftUI

/// Opens one group of app-wide preferences.
struct SettingsPageRow: View {
    let systemImage: String
    let title: String
    let subtitle: String
    let action: () -> Void

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.activityInk)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(.system(size: density.headerPointSize, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.system(size: density.planBadgePointSize))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, density.controlRowPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct SettingsIndexView: View {
    let selectPage: (SettingsPage) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(SettingsPage.allCases, id: \.self) { page in
                if page != SettingsPage.allCases.first { SettingsDivider() }
                let (icon, subtitle) = page.contents
                SettingsPageRow(systemImage: icon, title: page.rawValue, subtitle: subtitle) { selectPage(page) }
            }
        }
        .cardSurface()
    }
}

private extension SettingsPage {
    var contents: (icon: String, subtitle: String) {
        switch self {
        case .general: ("gearshape", "Launch and keyboard shortcut")
        case .appearance: ("paintbrush", "Theme, density, and motion")
        case .menuBarMetrics: ("menubar.rectangle", "Show or hide providers in the menu bar")
        case .usageAndSpend: ("chart.bar", "Spend periods and dashboard meters")
        case .notifications: ("bell", "Quota and reset alerts")
        case .privacyAndSync: ("lock", "Visibility, analytics, and iCloud")
        case .tools: ("terminal", "Terminal helper, logs, and reset")
        }
    }
}
