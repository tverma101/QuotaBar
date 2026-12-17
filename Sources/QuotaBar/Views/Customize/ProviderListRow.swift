import SwiftUI

enum CustomizeAccountFamily {
    static func label(for providerID: String) -> String? {
        switch ProviderAccountID.family(of: providerID) {
        case "codex": "Codex"
        case "claude": "Claude"
        default: nil
        }
    }
}

/// Opens a provider's details from the label and chevron. The grip and the single-provider
/// enablement switch are separate controls.
struct ProviderListRow<Handle: View>: View {
    let provider: Provider
    let isEnabled: Bool
    let metricCount: Int
    var hasLocalSetup = false
    var accountSummary: String?
    let handle: (AnyView) -> Handle
    var onToggle: ((Bool) -> Void) = { _ in }
    var onOpen: () -> Void = {}

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    @AppStorage(AccountNamePrivacySetting.key) private var maskEnabled = AccountNamePrivacySetting.defaultValue

    private var accessibleName: String {
        AccountNameText.accessibleName(provider.displayName, maskEnabled: maskEnabled)
    }

    var body: some View {
        HStack(spacing: 10) {
            handle(AnyView(ReorderGrip().opacity(isEnabled ? 1 : 0)))

            Button(action: onOpen) {
                HStack(spacing: 10) {
                    ProviderIcon(source: provider.icon)
                        .frame(width: 18, height: 18)
                    VStack(alignment: .leading, spacing: 0) {
                        AccountNameText(
                            text: provider.displayName,
                            font: .system(size: density.headerPointSize, weight: .semibold),
                            foregroundStyle: AnyShapeStyle(.primary),
                            interactiveReveal: false
                        )
                        Text(summary)
                            .font(.system(size: density.planBadgePointSize))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(accessibleName)")
            .accessibilityValue(summary)

            if accountSummary == nil {
                Toggle("Enable \(accessibleName)", isOn: Binding(get: { isEnabled }, set: { onToggle($0) }))
                    .settingsSwitchStyle()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
    }

    private var summary: String {
        let detail = accountSummary ?? "\(metricCount) \(metricCount == 1 ? "metric" : "metrics")"
        return hasLocalSetup && !isEnabled ? "\(detail) · Setup Found" : detail
    }
}
