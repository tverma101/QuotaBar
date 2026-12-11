import SwiftUI

/// Dashboard section actions shared by the header and row context menus.
extension ProviderSectionView {
    /// From the dashboard, jump straight into this provider's Customize metrics (L2), not the provider list.
    func openCustomize(for providerID: String) {
        // Context menus host on the dashboard tree. Leaving for Customize synchronously would tear
        // that host down while NSMenu is still dismissing — same Menu-host race as Options ▸ Customize.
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
}
