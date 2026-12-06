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

    /// A visible error-button retry is aimed at restoring the provider's live status. Publish that
    /// result as soon as auth/API work finishes, then fold local token history in a separate task so
    /// the error action isn't held open by accounting work.
    func retryProvider(_ providerID: String) {
        Task {
            let attempt = await withManualRefresh {
                let manualActionID = ProviderRefreshContext.manualActionID
                let interactionGate = ProviderRefreshContext.credentialInteractionGate
                let outcome = await withThrottledPanelMeters {
                    await dataStore.refresh(providerID: providerID, force: true)
                }
                return (outcome, manualActionID, interactionGate)
            }
            guard attempt.0 == .refreshed || attempt.0 == .failed else { return }

            Task { @MainActor in
                _ = await dataStore.refreshProviderHistoryAfterRetry(
                    providerID: providerID,
                    manualActionID: attempt.1,
                    credentialInteractionGate: attempt.2
                )
            }
        }
    }
}
