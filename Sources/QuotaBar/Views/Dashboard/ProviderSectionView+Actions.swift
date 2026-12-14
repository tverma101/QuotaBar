import SwiftUI

/// Dashboard section actions shared by the header and row context menus.
extension ProviderSectionView {
    /// From the dashboard, jump straight into this provider's Customize metrics (L2), not the provider list.
    func openCustomize(for providerID: String) {
        // Context menus host on the dashboard tree. Leaving for Customize synchronously would tear
        // that host down while NSMenu is still dismissing.
        MenuHostSafeNavigation.afterMenuDismiss {
            withAnimation(Motion.modeSwitch) {
                layout.customizeProviderID = providerID
                layout.isEditing = true
            }
        }
    }

    func refreshProvider(_ providerID: String) {
        Task {
            await withManualRefresh {
                await withThrottledFullAccounting {
                    await dataStore.refresh(providerID: providerID, force: true)
                }
            }
        }
    }

    func grokBuildKeychainAccessRow(refreshing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Allow QuotaBar in the macOS prompt to load your Grok Build usage.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Request Keychain Access") {
                Task { await dataStore.retryLiveStatus(for: group.provider.id) }
            }
            .controlSize(.small)
            .disabled(refreshing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, WidgetRowView.horizontalInset)
        .padding(.vertical, 6)
    }
}
