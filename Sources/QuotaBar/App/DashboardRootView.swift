import SwiftUI

extension AppContainer {
    /// The dashboard with everything it reads from its environment, for the menu-bar panel (which
    /// rebuilds it on every open) and the headless panel.
    func dashboardRootView() -> AnyView {
        AnyView(
            DashboardView()
                .reduceAnimationsWhenRequested()
                .environment(self)
                .environment(layout)
                .environment(dataStore)
                .environment(transparency)
                .environment(codexAutoReset)
                .environment(\.codexResetClaim, codexResetClaim)
                .environment(\.codexResetClaimRouter, codexResetClaims)
        )
    }
}
