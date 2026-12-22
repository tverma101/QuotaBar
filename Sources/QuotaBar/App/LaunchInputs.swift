import Foundation

/// The accounts and identities found on this Mac before the composition root is built. The app and the
/// headless panel load them the same way, so both show the same cards.
@MainActor
struct LaunchInputs {
    let discovery: ProviderAccountDiscovery
    let assembly: ProviderAccountAssembly
    let cursorHistoryIdentityKey: String?
    let antigravityIdentityKey: String
    let openCodeGoAccountInventory: OpenCodeGoAccountInventory?

    static func load(forceClaudeAccountDiscovery: Bool = false) async -> LaunchInputs {
        let rawRegisteredHomes = UserDefaults.standard.stringArray(
            forKey: CodexAccountRegistrationStore.storageKey
        ) ?? []
        let enablement = ProviderEnablementStore()
        let shouldDiscoverOpenCodeAccounts = enablement.hasEnabledProviderFamily("opencode")
        let discoverClaudeDesktopOrganizations = enablement.hasEnabledProviderFamily("claude")
        async let discoveryLoad = loadOffMainActor {
            ProviderAccountAssembly.scanForLaunch(
                waitsForLoginShell: true,
                rawRegisteredCodexHomes: rawRegisteredHomes,
                discoverClaudeDesktopOrganizations: discoverClaudeDesktopOrganizations,
                forceClaudeAccountDiscovery: forceClaudeAccountDiscovery
            )
        }
        async let cursorHistoryIdentityKeyLoad = loadOffMainActor { CursorProvider.cacheIdentityKeyForLaunch() }
        async let antigravityIdentityKeyLoad = loadOffMainActor { ProviderCatalog.antigravityCacheIdentityKey() }
        async let openCodeAccountLoad: OpenCodeGoAccountInventory? = shouldDiscoverOpenCodeAccounts
            ? OpenCodeProvider.discoverAccountInventory()
            : nil
        let discovery = await discoveryLoad
        return LaunchInputs(
            discovery: discovery,
            assembly: ProviderAccountAssembly.make(
                observer: DefaultAccountObserver(),
                accountsStore: ProviderAccountsStore(),
                precomputedDiscovery: discovery
            ),
            cursorHistoryIdentityKey: await cursorHistoryIdentityKeyLoad,
            antigravityIdentityKey: await antigravityIdentityKeyLoad,
            openCodeGoAccountInventory: await openCodeAccountLoad
        )
    }
}
