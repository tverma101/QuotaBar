import SwiftUI

struct ProviderHealthSection: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    var body: some View {
        let providers = layout.presentedProviderIDs().compactMap { id -> Provider? in
            guard layout.isProviderEnabled(id), dataStore.headerNotice(for: id) != nil else { return nil }
            return layout.provider(id: id)
        }
        if !providers.isEmpty {
            SettingsSection("Provider Health") {
                ForEach(providers) { provider in
                    if provider.id != providers.first?.id { SettingsDivider() }
                    if let message = dataStore.headerNotice(for: provider.id) {
                        Self.row(provider: provider, message: message,
                                 canRetry: dataStore.errorMessage(for: provider.id) != nil,
                                 refreshing: dataStore.refreshingProviderIDs.contains(provider.id),
                                 density: density,
                                 retryTitle: provider.id == "cursor" && dataStore.grokBuildNeedsKeychainAccess
                                     ? "Request Keychain Access" : "Retry") {
                            Task { await dataStore.retryLiveStatus(for: provider.id) }
                        }
                    }
                }
            }
        }
    }

    static func row(
        provider: Provider, message: String, canRetry: Bool, refreshing: Bool,
        density: DensitySetting, retryTitle: String = "Retry", retry: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.notice)
                    .accessibilityHidden(true)
                AccountNameText(text: provider.displayName)
                Spacer(minLength: 8)
                if refreshing {
                    MotionAwareProgressView(controlSize: .mini)
                        .accessibilityLabel("Refreshing")
                }
                if canRetry {
                    Button(retryTitle, action: retry)
                        .controlSize(.small)
                        .disabled(refreshing)
                }
            }
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
    }
}
