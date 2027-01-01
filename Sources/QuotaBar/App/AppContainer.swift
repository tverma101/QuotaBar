import AppKit
import Darwin
import Dispatch
import Foundation
import KeyboardShortcuts
import Observation

/// Composition root: owns the (constant) registry and the (mutable) stores, injected
/// into the SwiftUI environment.
@MainActor
@Observable
final class AppContainer {
    /// User-registered additional Codex homes. The registration survives relaunch; credentials remain
    /// owned by the Codex CLI and are never copied into QuotaBar settings.
    let codexAccounts: CodexAccountRegistrationStore
    /// Owns the in-app handoff to Codex's official browser OAuth login for an additional account.
    let codexAccountRegistration: CodexAccountRegistrationService
    let registry: WidgetRegistry
    let layout: LayoutStore
    let dataStore: WidgetDataStore
    /// Opt-in private iCloud document sync for additive machine-local daily history.
    let iCloudSync: ICloudUsageSyncStore
    /// Single source of truth for which providers the user has turned off. Both stores consult it (via
    /// injected closures) and the Customize provider list drives it.
    let enablement: ProviderEnablementStore
    /// Local-only setup matches surfaced in Customize; results never affect enablement.
    let providerSetupDiscovery: ProviderSetupDiscoveryStore
    /// Providers that need a user-supplied API key (currently OpenRouter and Z.ai), conforming to
    /// `APIKeyManaging`. Each matching Customize provider detail shows an API Key section and writes
    /// changes through the capability. Empty when no installed provider needs a user key.
    let apiKeyProviders: [any APIKeyManaging]
    /// Providers with app-saved multi-key support (currently OpenCode), conforming to
    /// `GoKeyManaging`. Each matching Customize provider detail shows a Go Keys section: add or
    /// remove keys and pin which account the card shows. Empty when no installed provider supports it.
    let goKeyProviders: [any GoKeyManaging]
    /// Quota pace notification preferences (three independent triggers). Drives the Settings section
    /// and is read by `WidgetDataStore.evaluateNotifications`.
    let notificationSettings: NotificationSettingsStore
    /// Menu-bar icon snooze preferences for low or exhausted subscriptions.
    let snooze: MenuBarSnoozeStore
    /// Anonymous usage telemetry (mandatory daily activity and crashes, optional provider rollups).
    /// Exposed so Settings can toggle extra analytics and termination can flush queued events.
    let telemetry: TelemetryRecorder
    /// Source of truth for the persisted Increase Transparency toggle and the system accessibility
    /// flags it yields to. Read by both
    /// the SwiftUI surface and the AppKit panel (`StatusItemController`).
    let transparency: PopoverTransparencyStore
    /// The menu bar's screen-share privacy mode: the persisted Hide From Screen Share toggle
    /// plus the live capture signal. Read by `StatusItemImageUpdater` to swap the strip for the
    /// wordmark while the screen is shared or recorded.
    let privacy: MenuBarPrivacyStore
    /// One-time onboarding state (the first-run Customize hint card). Only ever marked pending by
    /// `FirstRunSeeder` on a fresh install, so existing installs never see the card.
    let onboarding: OnboardingStore
    /// Account-routed manual Codex reset claims. Each account card gets a service bound to its own
    /// auth store and usage client; the legacy single-service environment remains for unscoped rows.
    let codexResetClaim: CodexResetClaimService?
    let codexResetClaims: CodexResetClaimRouter
    let codexAutoReset: CodexAutoResetCoordinator
    /// Provider runtimes, kept so Customize's Reset All can restore the owner-selected default set and
    /// register the current provider IDs.
    private let providers: [ProviderRuntime]
    /// Shared with the enablement callback so turning off the final Codex card disarms ledger watches
    /// immediately, without waiting for the periodic refresh loop to consume its buffered wake.
    @ObservationIgnored private let ledgerWatcher: CodexRouterLedgerWatcher
    /// Read-only usage API on 127.0.0.1:6736 for other local apps (silently off when the port is taken).
    private let localAPI: LocalUsageServer
    // A `let` of a `Sendable` `Task` is implicitly nonisolated, so the nonisolated `deinit` can cancel it.
    private let refreshTask: Task<Void, Never>
    private let codexLinkTask: Task<Void, Never>?
    /// Synchronous fresh-install provider seeding (`FirstRunSeeder`); nil when no seeding is needed.
    private let seedTask: Task<Void, Never>?
    /// Synchronous registry bookkeeping (`NewProviderSeeder`); it never starts a credential probe.
    private let newProviderTask: Task<Void, Never>?
    /// Persists a fresh `ShellEnvironmentSnapshot` once the login-shell capture completes, so the next
    /// launch can read shell-exported facts (provider home overrides) even when its own capture is slow.
    private let shellEnvironmentSnapshotTask: Task<Void, Never>
    /// Drops parse caches when the OS warns about memory pressure.
    private let memoryPressureSource: DispatchSourceMemoryPressure

    /// `isFreshInstall` must be captured by the caller BEFORE `SettingsMigrator.migrate()` runs (the
    /// migrator's schema stamp makes the defaults domain non-empty). See `AppDelegate`.
    init(
        isFreshInstall: Bool = false,
        accountDiscovery: ProviderAccountDiscovery,
        accountAssembly: ProviderAccountAssembly,
        cursorHistoryIdentityKey: String? = nil,
        antigravityIdentityKey: String = AntigravityMetric.unresolvedCacheIdentityKey,
        openCodeGoAccountIdentities: [OpenCodeGoAccountIdentity]? = nil,
        openCodeGoAccountInventory: OpenCodeGoAccountInventory? = nil,
        onOpenCodeGoKeysChanged: @escaping @MainActor () -> Void = {},
        onOpenCodeEnablementRequiresCatalogReload: @escaping @MainActor () -> Void = {},
        onClaudeEnablementRequiresCatalogReload: @escaping @MainActor () -> Void = {},
        onCodexLinkVisibilityChanged: @escaping @MainActor () -> Void = {},
        isHeadless: Bool = false
    ) {
        // Capture the user's login-shell environment off-main so provider keys exported in a shell
        // profile (e.g. OPENROUTER_API_KEY) resolve in a Finder/Dock-launched build, not only when
        // run from a terminal. Warmed here so the first refresh finds the cache ready.
        // A headless panel only shows saved usage: it starts no refresh, reset claim, seeding,
        // telemetry, or local server.
        if !isHeadless { LoginShellEnvironment.shared.prewarm() }
        // Once the capture lands, persist its identity-relevant facts so the NEXT launch has them
        // even if that launch's own capture is slow (see `ShellEnvironmentSnapshot`).
        self.shellEnvironmentSnapshotTask = isHeadless
            ? Task {} : ShellEnvironmentSnapshotStore(defaults: .standard).startRefreshTask()
        // The launch account pass: which account is signed in at each family's default home. Feeds
        // the snapshot cache's account stamp and reconciles the account registry.
        let codexAccounts = CodexAccountRegistrationStore(
            preNormalizedHomes: accountDiscovery.registeredCodexHomes
        )
        let codexAccountRegistration = CodexAccountRegistrationService(accounts: codexAccounts)
        let enablement = ProviderEnablementStore()
        let codexLinks = CodexAccountLinkPolicy(defaults: .standard)
        let snapshotCache = ProviderSnapshotCache()
        let accountIdentities = accountAssembly.identityKeysByCard
        if !isHeadless { codexLinks.seedFromCache(identities: accountIdentities, cache: snapshotCache) }
        let backendOnlyIDs = codexLinks.backendOnlyIDs(for: accountIdentities, readingCache: isHeadless ? snapshotCache : nil)
        let isProviderActive: @MainActor (String) -> Bool = { id in
            !backendOnlyIDs.contains(id) && enablement.isEnabled(id)
        }
        let providerSetupDiscovery = ProviderSetupDiscoveryStore()
        for card in accountAssembly.claudeCards where card.historyOnly && !enablement.userChoiceProviderIDs.contains(card.id) {
            enablement.enableDetectedProvider(card.id)
        }
        if !accountAssembly.claudeCards.isEmpty,
           !accountAssembly.claudeCards.contains(where: { $0.id == "claude" })
        {
            _ = enablement.transferEnabledGenericClaudeFamily(
                to: accountAssembly.claudeCards.map(\.id)
            )
        }
        let hasPreloadedOpenCodeAccountInventory = openCodeGoAccountInventory != nil
            || openCodeGoAccountIdentities != nil
        let catalog = ProviderCatalog.make(
            claudeCards: accountAssembly.claudeCards,
            codexCards: accountAssembly.codexCards,
            claudeIdentityKeys: accountAssembly.identityKeysByCard,
            claudeDesktopKeyCache: accountAssembly.desktopKeyCache,
            codexDefaultIdentityKey: accountAssembly.identityKeysByCard["codex"],
            codexDefaultHome: accountAssembly.defaultCodexHome,
            codexLogHomes: codexAccounts.registeredHomes,
            openCodeGoAccountIdentities: openCodeGoAccountIdentities,
            openCodeGoAccountInventory: openCodeGoAccountInventory,
            openCodeAccountInventoryDeferred: !hasPreloadedOpenCodeAccountInventory,
            onOpenCodeGoKeysChanged: onOpenCodeGoKeysChanged,
            isProviderEnabled: isProviderActive
        )
        let providers = catalog.filter { !backendOnlyIDs.contains($0.provider.id) }
        let providerCards = providers.compactMap { $0 as? ProviderCardRuntime }
        // Explicit CLI registration is the user's choice to use a card/history source. Preserve
        // every later manual disable, including when its name or home folders change.
        let registeredIDs = providerCards.map { $0.provider.id } + providers.compactMap { runtime in
            guard let codex = runtime as? CodexProvider, codex.isHistoryOnly else { return nil as String? }
            return codex.provider.id
        }
        for id in registeredIDs where !enablement.userChoiceProviderIDs.contains(id) {
            enablement.enableDetectedProvider(id)
        }
        // Keep the metric definitions so an upgrade or restore brings the saved layout back.
        let registry = WidgetRegistry.from(catalog)
        let apiKeyProviders = providers.compactMap { $0 as? any APIKeyManaging }
        let goKeyProviders = providers.compactMap { $0 as? any GoKeyManaging }
        let notificationSettings = NotificationSettingsStore()
        let layout = LayoutStore(
            registry: registry,
            defaultMetricIDs: LayoutOrdering.knownMetricIDs(
                Self.accountScopedDefaults(DefaultLayout.metricIDs, registry: registry) + registry.descriptors
                    .filter { $0.isSpendTile && $0.metricLabel == TotalSpendPeriod.last30.lineLabel }.map(\.id)
                    + providerCards.flatMap(\.defaultMetricIDs),
                registry: registry
            ),
            defaultPinnedMetricIDs: Self.accountScopedDefaults(DefaultLayout.pinnedMetricIDs, registry: registry),
            defaultExpandedMetricIDs: Self.accountScopedDefaults(DefaultLayout.expandedMetricIDs, registry: registry)
                + providerCards.flatMap(\.defaultOnDemandMetricIDs),
            backendOnlyProviderIDs: backendOnlyIDs,
            isProviderEnabled: isProviderActive
        )
        var providerIdentityKeys = accountAssembly.identityKeysByCard
        providerIdentityKeys["cursor"] = cursorHistoryIdentityKey
            ?? CursorAuthStore.unresolvedCacheIdentityPrefix + UUID().uuidString
        providerIdentityKeys["antigravity"] = antigravityIdentityKey
        if let openCodeGoAccountInventory {
            providerIdentityKeys["opencode"] = openCodeGoAccountInventory.cacheIdentityKey
        }
        let dataStore = WidgetDataStore(
            registry: registry,
            providers: providers,
            cache: snapshotCache,
            isProviderEnabled: isProviderActive,
            orderedDescriptors: { [layout] in layout.visiblePlaced.compactMap { layout.descriptor(for: $0) } },
            placedDescriptors: { [layout] in layout.placed.compactMap { layout.descriptor(for: $0) } },
            showsDisabledProviderUsage: { [layout] in layout.showsDisabledProviderUsage },
            pinnedMetricIDs: { [layout] in layout.pinnedMetricIDs },
            hiddenMenuBarProviderIDs: { [layout] in layout.effectiveHiddenMenuBarProviderIDs },
            notificationSettings: { notificationSettings },
            providerIdentityKeys: providerIdentityKeys,
            savedAccountRecords: ProviderAccountsStore().records,
            backendOnlyProviderIDs: backendOnlyIDs
        )
        dataStore.startPeriodicRenderRefresh()
        let iCloudSync = ICloudUsageSyncStore(dataStore: dataStore)
        layout.onShowsDisabledProviderUsageChange = { [weak dataStore] in
            dataStore?.usageVisibilityDidChange()
        }
        let ledgerWatcher = CodexRouterLedgerWatcher()
        // Re-enabling a provider should fetch it promptly, so clear any leftover failure backoff before
        // the enablement wake refreshes. `weak` breaks the cycle (dataStore already captures enablement).
        enablement.onProviderEnabled = { [weak dataStore] id in dataStore?.clearFailureBackoff(for: id) }
        enablement.onChange = { [weak layout, weak dataStore, weak iCloudSync, weak enablement] changedProviderIDs in
            layout?.providerEnablementDidChange()
            dataStore?.providerEnablementDidChange(changedProviderIDs: changedProviderIDs)
            iCloudSync?.scheduleWrite()
            if !hasPreloadedOpenCodeAccountInventory,
               changedProviderIDs.contains("opencode"),
               enablement?.isEnabled("opencode") == true
            {
                onOpenCodeEnablementRequiresCatalogReload()
            }
            if accountDiscovery.didSkipClaudeDesktopDiscovery,
               changedProviderIDs.contains(where: {
                   ProviderAccountID.family(of: $0) == "claude"
                       && enablement?.isEnabled($0) == true
               })
            {
                onClaudeEnablementRequiresCatalogReload()
            }
        }
        // Fresh installs start with the owner-selected defaults; Customize setup discovery is separate.
        let onboarding = OnboardingStore()
        self.seedTask = isHeadless ? nil : FirstRunSeeder.seedIfNeeded(
            isFreshInstall: isFreshInstall,
            providers: catalog,
            enablement: enablement,
            onboarding: onboarding
        )
        // Providers added by an update are registered for Customize but remain off. Runs every launch;
        // fresh installs were just baselined by FirstRunSeeder.
        self.newProviderTask = isHeadless ? nil : NewProviderSeeder.reconcileIfNeeded(
            providers: catalog,
            enablement: enablement
        )
        self.providers = providers
        self.codexAccounts = codexAccounts
        self.codexAccountRegistration = codexAccountRegistration
        self.onboarding = onboarding
        self.registry = registry
        self.enablement = enablement
        self.providerSetupDiscovery = providerSetupDiscovery
        self.apiKeyProviders = apiKeyProviders
        self.goKeyProviders = goKeyProviders
        self.notificationSettings = notificationSettings
        self.snooze = MenuBarSnoozeStore()
        self.layout = layout
        self.dataStore = dataStore
        self.iCloudSync = iCloudSync
        self.ledgerWatcher = ledgerWatcher

        // Each reset service shares its Codex provider's credential loading and HTTP client. Manual
        // claims route by provider card, and automatic claims are admitted only for verified identities.
        let codexProviders = providers.compactMap { $0 as? CodexProvider }.filter { !$0.isHistoryOnly }
        let codexIdentityByProviderID = Dictionary(uniqueKeysWithValues: codexProviders.compactMap { codex -> (String, String)? in
            guard let identity = CodexAutoResetCoordinator.verifiedIdentity(
                providerID: codex.provider.id,
                expectedIdentityKey: codex.expectedIdentityKey,
                defaultCodexIdentity: accountAssembly.identityKeysByCard["codex"]
            ) else { return nil }
            return (codex.provider.id, identity)
        })
        let codexClaimServices = Dictionary(uniqueKeysWithValues: codexProviders.map { codex in
            (codex.provider.id, CodexResetClaimService(
                providerID: codex.provider.id,
                engineConfig: codex.rawConfig,
                verifiedAccountIdentity: codexIdentityByProviderID[codex.provider.id],
                refreshAfterClaim: { [weak dataStore] in
                    // The bound must outlast the provider's slowest refresh: usage fetch (10s timeout)
                    // + token refresh (15s) + usage retry (10s) + reset-credit fetch (10s) ≈ 45s. The
                    // common race (the periodic timer's probe) clears in a couple of seconds; the
                    // pathological one keeps the popover's honest "Resetting…" up rather than showing
                    // a success banner over pre-claim meters. A `.failed` probe is retried a few times
                    // too — a transient flake right after the claim must not strand pre-claim meters
                    // behind a success banner — before giving up loudly (the provider error already
                    // shows on the card, so the staleness isn't silent).
                    var failures = 0
                    for attempt in 0..<45 {
                        guard let dataStore else { return }
                        // The claim only changes meters: probe the live quota APIs but do not pay
                        // a full history fold on each of the up-to-45 post-claim refreshes.
                        let outcome = await withThrottledPanelMeters {
                            await dataStore.refresh(providerID: codex.provider.id, force: true)
                        }
                        switch outcome {
                        case .refreshed, .cacheHit, .backedOff:
                            return
                        case .failed:
                            failures += 1
                            guard failures < 3 else {
                                AppLog.error(LogTag.plugin("codex"), "post-claim refresh failed \(failures) times; meters may lag until the next cycle")
                                return
                            }
                            try? await Task.sleep(for: .seconds(2))
                        case .skipped:
                            // Auto-use also monitors disabled cards. Rotate only this account's
                            // credentials when the dashboard refresh intentionally skips its card.
                            if !enablement.isEnabled(codex.provider.id) {
                                _ = await codex.refresh()
                                return
                            }
                            try? await Task.sleep(for: .seconds(1))
                        case .inFlight:
                            AppLog.info(LogTag.plugin("codex"), "post-claim refresh waiting out an in-flight refresh (attempt \(attempt + 1))")
                            try? await Task.sleep(for: .seconds(1))
                        }
                    }
                    AppLog.error(LogTag.plugin("codex"), "post-claim refresh kept being skipped; meters may lag until the next cycle")
                }
            ))
        })
        self.codexResetClaims = CodexResetClaimRouter(services: codexClaimServices)
        self.codexResetClaim = codexProviders.count == 1
            ? codexClaimServices[codexProviders[0].provider.id] : nil
        self.codexAutoReset = CodexAutoResetCoordinator(
            services: codexClaimServices.filter { codexIdentityByProviderID[$0.key] != nil },
            verifiedAccountIdentityByProviderID: codexIdentityByProviderID
        )

        // Anonymous usage telemetry (mandatory daily activity and crashes, optional provider rollups).
        // Its state lives in a dedicated UserDefaults suite, kept separate from app settings so the user's
        // optional-analytics choice and the install id stay independent of any settings change. The
        // snapshot closure reads the live layout/enablement so `app_daily_active` always reflects
        // the current configuration.
        let telemetryStore = TelemetryStore()
        // Card names and IDs are words the user chose, so they stay on this Mac.
        let cardIDs = Set(providerCards.map(\.provider.id))
        let telemetry = TelemetryRecorder(
            sink: isHeadless ? InertTelemetrySink() : PostHogTelemetrySink(enabled: telemetryStore.enabled),
            store: telemetryStore,
            snapshot: { [registry, layout] in
                // Report the *active* configuration: a metric whose provider is turned off is hidden
                // from the dashboard and menu bar, so exclude it here too — keeping the metric arrays
                // consistent with `enabledProviders` (which is also enablement-filtered).
                let providerOn: (String) -> Bool = { metricID in
                    guard let providerID = registry.descriptor(id: metricID)?.providerID,
                          !cardIDs.contains(providerID) else { return false }
                    return isProviderActive(providerID)
                }
                return TelemetryConfigSnapshot(
                    enabledProviders: registry.providers.map(\.id).filter {
                        isProviderActive($0) && !cardIDs.contains($0)
                    },
                    enabledMetricIDs: layout.placed.map(\.descriptorID).filter(providerOn),
                    pinnedMetricIDs: layout.pinnedMetricIDs.filter(providerOn),
                    expandedMetricIDs: layout.expandedMetricIDs.filter(providerOn),
                    menuBarStyle: layout.menuBarStyle.rawValue
                )
            }
        )
        dataStore.onRefreshOutcome = { [weak telemetry, weak dataStore] providerID, outcome, category, manual in
            if !isHeadless, outcome == .refreshed, !ProviderRefreshContext.scope.suppressesLiveQuota,
               ProviderAccountID.family(of: providerID) == "codex",
               let identity = accountIdentities[providerID], let snapshot = dataStore?.localSnapshots[providerID],
               codexLinks.observe(snapshot, identity: identity) {
                onCodexLinkVisibilityChanged()
            }
            guard !cardIDs.contains(providerID) else { return }
            telemetry?.record(providerID: providerID, outcome: outcome, category: category, manual: manual)
        }
        self.telemetry = telemetry
        self.transparency = PopoverTransparencyStore()
        self.privacy = MenuBarPrivacyStore()
        self.localAPI = LocalUsageServer(state: { [layout, dataStore] in
            LocalUsageAPI.State(
                enabledOrderedIDs: layout.presentedProviderIDs().filter(isProviderActive),
                knownIDs: Set(layout.presentedProviderIDs()),
                snapshots: dataStore.snapshots,
                limitDescriptors: registry.limitDescriptorsByProvider,
                errors: dataStore.providerErrors
            )
        })
        self.memoryPressureSource = Self.makeMemoryPressureSource(dataStore: dataStore)
        self.refreshTask = isHeadless ? Task {} : Self.startPeriodicRefresh(
            dataStore: dataStore,
            telemetry: telemetry,
            transparency: self.transparency,
            ledgerWatcher: ledgerWatcher,
            isICloudSyncEnabled: { iCloudSync.enabled }
        )
        self.codexLinkTask = isHeadless ? nil : CodexAccountLinkMonitor.start(
            providers: catalog.compactMap { $0 as? CodexProvider }.filter { backendOnlyIDs.contains($0.provider.id) },
            identities: accountIdentities, policy: codexLinks, onDashboardChange: onCodexLinkVisibilityChanged
        )
        guard !isHeadless else { return }
        self.codexAutoReset.start()
        localAPI.start()
        // Become the notification-center delegate so banners show while frontmost — a menu-bar accessory
        // effectively always is. Notification authorization is requested the first time a trigger is
        // turned on in Settings, not at launch — triggers default off. No-op under tests.
        //
        // Defer one turn past `AppContainer` init / `applicationDidFinishLaunching` so Launch Services
        // has a bundle proxy (macOS 26 `UNUserNotificationCenter.current()` aborts otherwise — Sep 22
        // DiagnosticReports). `canUseUserNotifications` still skips naked-binary launches.
        DispatchQueue.main.async {
            AppNotifications.shared.registerAsDelegate()
        }
    }

    /// Copies each family metric onto registered account cards and each OpenCode cap onto the
    /// configured account-specific descriptors. The registry is the single source for the account
    /// inventory, so new OpenCode keys added during this run become placed by the same default seeder.
    static func accountScopedDefaults(_ metricIDs: [String], registry: WidgetRegistry) -> [String] {
        let additionalAccountIDsByFamily = Dictionary(
            grouping: registry.providers.map(\.id).filter { id in
                let family = ProviderAccountID.family(of: id)
                return id != family && ProviderAccountID.families.contains(family)
            },
            by: ProviderAccountID.family
        )
        let additionalOpenCodeMetricIDsByMetricID = Dictionary(
            grouping: registry.descriptors.compactMap { descriptor -> (String, String)? in
                guard let marker = descriptor.id.range(of: ".account.") else { return nil }
                return (String(descriptor.id[..<marker.lowerBound]), descriptor.id)
            },
            by: { $0.0 }
        ).mapValues { $0.map(\.1) }

        return metricIDs.flatMap { metricID -> [String] in
            guard let separator = metricID.firstIndex(of: ".") else { return [metricID] }
            let family = String(metricID[..<separator])
            var accountMetricIDs = [metricID]
            if let additionalIDs = additionalAccountIDsByFamily[family], !additionalIDs.isEmpty {
                let suffix = metricID[separator...]
                accountMetricIDs += additionalIDs.map { "\($0)\(suffix)" }
            }
            accountMetricIDs += additionalOpenCodeMetricIDsByMetricID[metricID] ?? []
            return accountMetricIDs
        }
    }

    deinit {
        refreshTask.cancel()
        codexLinkTask?.cancel()
        seedTask?.cancel()
        newProviderTask?.cancel()
        shellEnvironmentSnapshotTask.cancel()
        memoryPressureSource.cancel()
    }

    /// Restores the owner-selected default enabled-provider set for Customize's "Reset All" action
    /// (`LayoutStore.resetToDefault` handles metrics, order, pins, and expansion).
    /// Delegates to `FirstRunSeeder.reseed`; the returned task is completed after synchronous updates.
    @discardableResult
    func reseedEnabledProviders() -> Task<Void, Never> {
        FirstRunSeeder.reseed(providers: providers, enablement: enablement)
    }

    /// Checks supported provider setup sources only when the user opens Customize.
    func discoverLocalProviderSetups(rescan: Bool = false) {
        if rescan {
            providerSetupDiscovery.rescan(providers: providers)
        } else {
            providerSetupDiscovery.scanIfNeeded(providers: providers)
        }
    }

    /// Stop work owned by the old account registry before a replacement store starts refreshing.
    /// OpenCode key inventory changes also invalidate its quota meters: the new descriptor label may
    /// be the same while the credential behind that label has rotated.
    func prepareForProviderCatalogReload(invalidateOpenCodeQuota: Bool = false) {
        codexLinkTask?.cancel()
        if invalidateOpenCodeQuota {
            dataStore.invalidateQuotaStateForCatalogReload(providerID: "opencode")
        }
        dataStore.cancelActiveProviderRefreshesForCatalogReload()
        // A released listener keeps the port, so without this the replacement could never serve.
        localAPI.stop()
    }

    /// The Settings "Reset All Settings" action: restores every user preference the container owns to
    /// its default (see `docs/settings.md` § Reset). Composes the Customize reset (`resetToDefault` +
    /// provider reseed) with the Settings-only preferences. Deliberately untouched: telemetry (the
    /// optional-analytics choice and install id stay independent of settings changes — see the
    /// `TelemetryStore` note above), the iCloud sync device identity, provider credentials, and
    /// cached usage snapshots.
    /// Launch at Login lives outside the container (in the system's login-item registry); the
    /// Settings screen resets that alongside this call.
    func resetAllSettings() {
        // Persist the provider-reset intent before touching any other settings so a crash during this
        // action cannot leave credential-detected optional providers enabled on the next launch.
        reseedEnabledProviders()
        layout.resetToDefault()
        // The menu-bar Icon Style is a Settings preference, not part of the Customize layout reset.
        layout.menuBarStyle = .text
        // Registered Codex homes are account data, not a presentation setting. Keep them intact when
        // Reset All Settings runs; an account can only be removed through its explicit account action.
        dataStore.resetDisplaySettings()
        dataStore.resetExcludedRetainedHistory()
        CodexAccountLinkPolicy(defaults: .standard).resetAll()
        codexAutoReset.resetToDefaults()
        notificationSettings.resetToDefaults()
        snooze.resetToDefaults()
        transparency.resetToDefaults()
        privacy.hideUsageWhileScreenSharing = false
        // Same as flipping the Settings toggle off: stops syncing and removes this Mac's document
        // from the shared iCloud container (peers keep their own history).
        iCloudSync.enabled = false
        // Removing an `@AppStorage` key restores its declared default; the Settings screen's
        // `@AppStorage` properties observe the change. New settings must be added here.
        for key in [
            AppearanceSetting.key, TimeFormatSetting.key, DensitySetting.key, PanelStyleSetting.key, OffsetShadowColorSetting.key,
            ReduceAnimationsSetting.key, LogLevelSetting.key, TotalSpendSetting.key,
            TotalSpendSetting.periodKey, TotalSpendSetting.metricKey, TotalSpendSetting.breakdownKey,
            CostFocusedCards.key, CardPeriods.key, GenerationSpeedFocus.key,
            GenerationSpeedPeriodSettings.key, GenerationSpeedPeriodSettings.slotKey, GenerationSpeedPeriodSettings.legacyPeriodKey,
            HistoryTimelineRange.key, PopoverOpeningScreen.key,
            UsagePresentationSettings.fullModelIDsKey, UsagePresentationSettings.historyModelLimitKey,
            UsagePresentationSettings.speedModelLimitKey,
            AccountNamePrivacySetting.key, CodexAccountPoolSetting.key,
        ] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        KeyboardShortcuts.reset(.togglePopover)
        AppearanceSetting.applyCurrent()
        AppLog.reloadLevel()
        AppLog.info(.config, "All settings reset to defaults")
    }

    /// Drives live updates: refresh on launch, then again at each quota deadline. Each pass honors the
    /// cache, so it only hits the network once a snapshot has actually expired. `@Observable` propagates
    /// the resulting snapshot changes to the menu-bar label and any open widgets. Fold-only accounting
    /// wakes can run between quota passes, but do not restart that deadline.
    ///
    /// Between passes the loop waits via `RefreshWakeSignal` for only the remaining time until the next
    /// quota deadline. It also wakes early for provider enablement, ledger, external refresh, and
    /// system-wake notifications. Quota stamps use `SleepAwareMonotonicClock`, so time asleep counts
    /// toward the deadline: a normal wake re-evaluates due-ness at once (a quota-only pass when due,
    /// no pass — and no history fold — when not), instead of leaving stale meters for the remaining
    /// uptime interval while the footer already shows 0s. Accounting stamps stay on `systemUptime`,
    /// so wake never forces a heavy history fold by itself. Panel presentation never advances a
    /// deadline or starts provider work. The signal
    /// subscribes BEFORE the first pass and buffers, so a change that
    /// lands during a pass (a provider toggle, registry bookkeeping, or Customize's "Reset All" reseed)
    /// is never lost. Early passes still honor the cache and per-provider failure
    /// backoff.
    ///
    /// Wake subscriptions are limited to relevant named changes — not the firehose
    /// `UserDefaults.didChangeNotification`, which fires for the app's own snapshot-cache writes and
    /// unrelated global-domain changes from other processes. Those writes previously collapsed the
    /// fixed cadence into a refresh storm.
    private static func makeMemoryPressureSource(dataStore: WidgetDataStore) -> DispatchSourceMemoryPressure {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        // Capture the store weakly: unloading mid-refresh races the shared CodexRouter tail / session
        // caches. Prefer waiting until the in-flight provider batch settles, then unload once.
        source.setEventHandler(handler: makeMemoryPressureHandler(
            unload: { [weak dataStore] in
                await PersistentJSONLScanCaches.unloadForMemoryPressure()
                await dataStore?.unloadProviderCachesForMemoryPressure()
                await ModelPricingStore.shared.clearCaches()
                ProcessMemoryBudget.releaseAllocatorFreePages()
            },
            shouldDefer: { [weak dataStore] in
                await MainActor.run { !(dataStore?.refreshingProviderIDs.isEmpty ?? true) }
            }
        ))
        source.resume()
        return source
    }

    /// Runs `unload` on a background task. When `shouldDefer` is true (a provider refresh is in
    /// flight), waits briefly and retries so a kernel memory-pressure event does not clear the
    /// shared router tail mid-fold. Tests inject both hooks.
    nonisolated static func makeMemoryPressureHandler(
        unload: @escaping @Sendable () async -> Void = PersistentJSONLScanCaches.unloadForMemoryPressure,
        shouldDefer: (@Sendable () async -> Bool)? = nil
    ) -> @Sendable () -> Void {
        {
            Task {
                if let shouldDefer {
                    // Bounded wait (~5s): do not block unload forever if a provider is wedged.
                    for _ in 0..<50 {
                        if await !shouldDefer() { break }
                        try? await Task.sleep(for: .milliseconds(100), tolerance: .milliseconds(50))
                    }
                }
                await unload()
            }
        }
    }

    private static func startPeriodicRefresh(
        dataStore: WidgetDataStore,
        telemetry: TelemetryRecorder,
        transparency: PopoverTransparencyStore,
        ledgerWatcher: CodexRouterLedgerWatcher,
        isICloudSyncEnabled: @escaping @MainActor () -> Bool = { false }
    ) -> Task<Void, Never> {
        ProviderRefreshContext.withBackgroundContext {
            Task {
            let wakeSignal = RefreshWakeSignal(
                names: [
                    ProviderEnablementStore.didChangeNotification,
                    CodexRouterLedgerWatcher.didChangeNotification,
                    BackgroundRefreshTrigger.didChangeNotification,
                    HistoryScanQueue.localChange,
                    LocalHistoryWatcher.museDidChange,
                    LocalHistoryWatcher.capyDidChange,
                    FreebuffHistoryTrigger.didChangeNotification,
                ],
                // Normal system wake lives on NSWorkspace's own center. It only interrupts the
                // wait so the loop re-evaluates the sleep-aware quota deadline — it latches no
                // full or history pass (see the drain switch below).
                additionalObservations: [
                    (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification)
                ]
            )
            // Queue mode/claim/finish file work runs off the main actor.
            let scanQueue = HistoryScanQueueWorker()
            let museWatcher = LocalHistoryWatcher(isVisible: {
                transparency.popoverShown || dataStore.closedPanelHistoryIsVisible(family: "muse")
            })
            // Capy reads only the files that changed, so it can follow a running chat closely.
            let capyWatcher = LocalHistoryWatcher(
                notification: LocalHistoryWatcher.capyDidChange,
                sources: { CapyLocalHistory().watchSources },
                isVisible: { transparency.popoverShown || dataStore.closedPanelHistoryIsVisible(family: "capy") },
                minimumInterval: .seconds(15), hiddenInterval: .seconds(5 * 60)
            )
            let queueObserver = HistoryScanQueue.observeChanges()
            defer { DistributedNotificationCenter.default().removeObserver(queueObserver) }
            do { try await scanQueue.recoverInterrupted() }
            catch { AppLog.error(.refresh, "Could not recover the history scan queue: \(error.localizedDescription)") }
            func currentScanMode() async -> HistoryScanQueue.Mode {
                do {
                    let mode = try await scanQueue.mode()
                    DiagnosticGate.clearFailure("automatic-history.mode")
                    return mode
                } catch {
                    DiagnosticGate.logOnce(for: "automatic-history.mode") {
                        AppLog.error(.refresh, "Could not read history scan mode: \(error.localizedDescription)")
                    }
                    return .onDemand
                }
            }
            var automaticHistoryEnabled = await currentScanMode() == .automatic
            if Task.isCancelled { return }
            dataStore.schedulesHistorySeparately = true
            dataStore.onDeferredRefreshReady = { [weak wakeSignal] request in
                wakeSignal?.signalDeferredRefreshReady(request)
            }
            dataStore.onDeferredRefreshesInvalidated = { [weak wakeSignal] providerIDs in
                wakeSignal?.cancelDeferredRefreshes(forProviderIDs: providerIDs)
            }
            // Tap-free external trigger (see `BackgroundRefreshTrigger`). Armed here, outside the
            // loop body, so a request landing mid-pass is still observed and applied to the *next*
            // pass rather than being lost.
            let backgroundTrigger = BackgroundRefreshTrigger()
            backgroundTrigger.start()
            // Watch the router ledger and coalesce visible spend updates into an admitted narrow fold.
            ledgerWatcher.setEnabled(automaticHistoryEnabled && dataStore.hasEnabledProviderFamily("codex"))
            museWatcher.setEnabled(automaticHistoryEnabled && dataStore.hasEnabledProviderFamily("muse"))
            capyWatcher.setEnabled(automaticHistoryEnabled && dataStore.hasEnabledProviderFamily("capy"))
            defer {
                backgroundTrigger.stop()
                ledgerWatcher.stop()
                museWatcher.setEnabled(false)
                capyWatcher.setEnabled(false)
            }
            var isFirstPass = true
            /// `.localAccounting` wakes do not reset this deadline. The ledger watcher
            /// can wake faster than its local folds finish; measuring the next wait from every fold
            /// let a buffered ledger wake keep postponing menu-bar quota refreshes indefinitely.
            /// Quota stamps use sleep-aware monotonic time so sleep counts toward the deadline;
            /// accounting stamps below stay on `systemUptime` and are not made due by wake alone.
            var lastQuotaRefreshContinuousTime: TimeInterval?
            // Pinned-only ticks cannot postpone checks for the other providers.
            var lastAllMeterCheckContinuousTime: TimeInterval?
            /// Detect manual meter attempts made outside this loop so their already-fresh cache
            /// does not make the next due tick postpone the real fetch by another full interval.
            var lastObservedLiveQuotaRefreshContinuousTime = dataStore.lastLiveQuotaRefreshContinuousTime
            var automaticAccounting = AutomaticAccountingSchedule(
                defaults: .standard,
                cachedHistoryAt: dataStore.latestLocalHistoryRefreshAt,
                now: Date(),
                uptime: ProcessInfo.processInfo.systemUptime
            )
            // Devin's session database and log checks also run off the main actor.
            let devinHistoryProbe = DevinHistoryRefreshProbe()
            // Stat-only history probes walk local trees; keep that file-system work off the main actor.
            let localHistoryProbe = LocalHistoryChangeProbe()
            @MainActor func ledgerUsageIsVisible() -> Bool {
                automaticHistoryEnabled && dataStore.hasEnabledProviderFamily("codex")
                    && (transparency.popoverShown || dataStore.closedPanelLedgerWakeAffectsVisibleMetrics())
            }
            /// Latched by an external trigger; all enabled meters refresh first, followed by a fold.
            var pendingFullScopePass = false
            var explicitHistoryRequested = false
            /// Deferred-request resumes grouped by scope. A skipped provider refresh used to latch
            /// its scope's whole scheduled pass — so one deferred Freebuff fold re-folded all nine
            /// providers, re-deferred the members still busy, and chained the next full pass. Each
            /// resume instead folds only the deferred provider set, keeping its own bypass flags.
            var pendingNarrowResumes: [ProviderRefreshContext.Scope:
                (providerIDs: Set<String>, bypassSnapshotCache: Bool, bypassFailureBackoff: Bool, skipModelCatalogRefresh: Bool)] = [:]
            /// Accounting folds run in a tracked task so they cannot block the next meter deadline.
            var pendingHistoryAccountingPass = false
            /// A scheduled history deadline must perform a new fold even when its cached snapshot has
            /// no carry marker. This is separate from `force`, which changes merge and backoff rules.
            var pendingForcedHistoryAccountingPass = false

            var accountingTask: Task<Void, Never>?
            var accountingTaskIsAutomatic = false
            var queuedScanCompletion: (claim: HistoryScanQueue.Claim, providerIDs: Set<String>, date: Date)?
            var retryQueueWriteAfter: TimeInterval = 0
            /// Holds one external request through the cooldown.
            var triggerGate = BackgroundRefreshGate()
            /// Bound the cost of recomputing notifications when several wakes coalesce.
            var lastPulseUptime: TimeInterval = -1_000_000
            defer {
                accountingTask?.cancel()
                dataStore.cancelProviderRefreshes(scopes: [.localAccounting, .panelAccounting])
            }
            while !Task.isCancelled {
                // This is independent of the history-accounting pass: even on-demand history
                // users retain Token Speed reports and engine rows. Run on regular quota wakes
                // (one/two minutes), including no-accounting wakes, while the panel is closed.
                if await GenerationSpeedStore.shared.maintainIdleTimingCaches(
                    panelIsClosed: !transparency.popoverShown,
                    unload: { await RustEngine.unloadTimingCaches() }
                ) {
                    ProcessMemoryBudget.releaseAllocatorFreePages()
                }
                if Task.isCancelled { break }
                if triggerGate.takeReadyRequest(at: Date()) {
                    pendingFullScopePass = true
                    explicitHistoryRequested = true
                    dataStore.invalidateLocalAccountingFreshness()
                }
                let quotaRefreshInterval = RefreshSetting.backgroundInterval
                dataStore.setScheduledQuotaInterval(quotaRefreshInterval)
                let syncEnabled = isICloudSyncEnabled()
                let nowUptime = ProcessInfo.processInfo.systemUptime
                let nowContinuousTime = SleepAwareMonotonicClock.now()
                let scanMode = await currentScanMode()
                if Task.isCancelled { break }
                let nextModeIsAutomatic = scanMode == .automatic
                if nextModeIsAutomatic != automaticHistoryEnabled {
                    automaticHistoryEnabled = nextModeIsAutomatic
                    ledgerWatcher.setEnabled(nextModeIsAutomatic && dataStore.hasEnabledProviderFamily("codex"))
                    museWatcher.setEnabled(nextModeIsAutomatic && dataStore.hasEnabledProviderFamily("muse"))
                    capyWatcher.setEnabled(nextModeIsAutomatic && dataStore.hasEnabledProviderFamily("capy"))
                    if !nextModeIsAutomatic {
                        if accountingTaskIsAutomatic { accountingTask?.cancel() }
                        automaticAccounting.dropLedger()
                        pendingHistoryAccountingPass = explicitHistoryRequested
                        pendingForcedHistoryAccountingPass = false
                        pendingNarrowResumes[.localAccounting] = nil
                        pendingNarrowResumes[.panelAccounting] = nil
                    }
                }
                if let completion = queuedScanCompletion, nowUptime >= retryQueueWriteAfter {
                    do {
                        try await scanQueue.finish(completion.claim, successfulIDs: completion.providerIDs, now: completion.date)
                        queuedScanCompletion = nil
                        DiagnosticGate.clearFailure("history-scan-queue.finish")
                    } catch {
                        retryQueueWriteAfter = nowUptime + RefreshSetting.ledgerCollectionInterval
                        DiagnosticGate.logOnce(for: "history-scan-queue.finish") {
                            AppLog.error(.refresh, "Could not finish the queued history scan: \(error.localizedDescription)")
                        }
                    }
                }
                if Task.isCancelled { break }
                if accountingTask == nil, queuedScanCompletion == nil {
                    do {
                        let enabledHistoryIDs = dataStore.enabledHistoryScanProviderIDs
                        try await scanQueue.enqueueRouterArchiveBackfill(enabledHistoryIDs: enabledHistoryIDs, mode: scanMode)
                        if Task.isCancelled { break }
                        let claim = try await scanQueue.claim(
                            availableIDs: enabledHistoryIDs, now: Date(), mode: scanMode
                        )
                        if Task.isCancelled {
                            // Cancellation can arrive after the worker returns the persisted attempt,
                            // but before this scheduler starts its scan.
                            if let claim { try await scanQueue.releaseUnstartedClaim(claim) }
                            break
                        }
                        DiagnosticGate.clearFailure("history-scan-queue.claim")
                        if let claim {
                            accountingTaskIsAutomatic = false
                            accountingTask = Task { @MainActor in
                                let outcomes = await ProviderRefreshContext.$scope.withValue(.panelAccounting) {
                                    await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(claim.paced) {
                                        await ProviderRefreshContext.$handlesAccountingRetryExternally.withValue(true) {
                                            await dataStore.refreshAllWithOutcomes(
                                                bypassSnapshotCache: true, bypassFailureBackoff: true,
                                                maxConcurrentProviders: 1, onlyProviderIDs: claim.providerIDs
                                            )
                                        }
                                    }
                                }
                                let complete = Set(outcomes.compactMap { id, outcome in
                                    outcome == .refreshed ? id : nil
                                })
                                if !Task.isCancelled {
                                    queuedScanCompletion = (claim, complete, Date())
                                    retryQueueWriteAfter = 0
                                }
                                accountingTask = nil
                                wakeSignal.signalWorkCompletion()
                            }
                        }
                    } catch {
                        DiagnosticGate.logOnce(for: "history-scan-queue.claim") {
                            AppLog.error(.refresh, "Could not claim a queued history scan: \(error.localizedDescription)")
                        }
                    }
                }
                if Task.isCancelled { break }
                let quotaRefreshDue = Self.quotaRefreshIsDue(
                    lastQuotaRefreshContinuousTime: lastQuotaRefreshContinuousTime,
                    nowContinuousTime: nowContinuousTime,
                    interval: quotaRefreshInterval
                )
                if automaticHistoryEnabled, accountingTask == nil,
                   automaticAccounting.maintenanceWait(at: nowUptime, iCloudSyncEnabled: syncEnabled) == 0 {
                    pendingHistoryAccountingPass = true
                    pendingForcedHistoryAccountingPass = true
                }
                if quotaRefreshDue, automaticHistoryEnabled, accountingTask == nil, !pendingHistoryAccountingPass,
                   dataStore.hasEnabledProviderFamily("devin"),
                   await devinHistoryProbe.requestIfChanged(
                       historyRefreshedAt: dataStore.localHistoryRefreshAt(for: "devin"),
                       now: Date(), uptime: nowUptime
                   ), !Task.isCancelled {
                    var group = pendingNarrowResumes[.panelAccounting]
                        ?? (providerIDs: [], bypassSnapshotCache: false, bypassFailureBackoff: false, skipModelCatalogRefresh: true)
                    group.providerIDs.insert("devin")
                    group.bypassSnapshotCache = true
                    pendingNarrowResumes[.panelAccounting] = group
                }
                if Task.isCancelled { break }
                if quotaRefreshDue, automaticHistoryEnabled, accountingTask == nil, !pendingHistoryAccountingPass {
                    let onBatteryOrLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled || PowerSourceInfo.isOnBattery
                    let enabledHistoryIDs = dataStore.enabledHistoryScanProviderIDs
                    var historyRefreshedAt: [String: Date] = [:]
                    historyRefreshedAt.reserveCapacity(enabledHistoryIDs.count)
                    for id in enabledHistoryIDs {
                        if let refreshedAt = dataStore.localHistoryRefreshAt(for: id) {
                            historyRefreshedAt[id] = refreshedAt
                        }
                    }
                    let cursorFallback = dataStore.grokBuildFallback
                    await localHistoryProbe.observeCursorFallback(
                        isNeeded: cursorFallback.isNeeded,
                        readAt: cursorFallback.readAt,
                        exportUnavailable: cursorFallback.exportUnavailable
                    )
                    let changedIDs = await localHistoryProbe.requestChangedProviderIDs(
                        .init(
                            enabledProviderIDs: enabledHistoryIDs,
                            historyRefreshedAt: historyRefreshedAt,
                            isVisible: transparency.popoverShown,
                            onBatteryOrLowPower: onBatteryOrLowPower,
                            now: Date(),
                            uptime: nowUptime
                        )
                    )
                    if !Task.isCancelled, !changedIDs.isEmpty {
                        if changedIDs.contains(GrokBuildAccountHistory.providerID) {
                            dataStore.allowGrokBuildFallbackRefresh()
                        }
                        var group = pendingNarrowResumes[.panelAccounting]
                            ?? (providerIDs: [], bypassSnapshotCache: false, bypassFailureBackoff: false, skipModelCatalogRefresh: true)
                        group.providerIDs.formUnion(changedIDs)
                        group.bypassSnapshotCache = true
                        // New models show up in these folds first. Only the four-hour sweep used to
                        // revalidate catalogues, so a model released in between stayed unpriced.
                        // The engine limits this to one refresh an hour, or a few sooner for a model it can't price.
                        group.skipModelCatalogRefresh = false
                        pendingNarrowResumes[.panelAccounting] = group
                    }
                }
                if Task.isCancelled { break }
                let ledgerDue = automaticHistoryEnabled && accountingTask == nil
                    && automaticAccounting.ledgerWait(at: nowUptime, iCloudSyncEnabled: syncEnabled) == 0
                let pendingLocalAccountingPass = ledgerDue && ledgerUsageIsVisible()
                if ledgerDue && !pendingLocalAccountingPass {
                    automaticAccounting.dropLedger()
                }
                // Set inside whichever pass block actually launches work (meters or accounting), so the
                // pulse below runs right after fresh data lands — not on post-consumed flag values and
                // not on every 1 Hz poll while a fold is in flight.
                var passRan = false
                let hasPriorityPass = Self.hasPriorityRefreshPass(
                    quotaRefreshDue: quotaRefreshDue,
                    fullScopePassPending: pendingFullScopePass,
                    historyAccountingPassPending: pendingHistoryAccountingPass,
                    localAccountingPassPending: pendingLocalAccountingPass,
                    narrowResumesPending: !pendingNarrowResumes.isEmpty
                )
                if !hasPriorityPass {
                    // A timeout/notification race can leave a stale wake token in the shared stream
                    // after its cause has already been drained. With no deadline or latched work,
                    // consume the token without starting an early/default menu-bar pass.
                    AppLog.debug(.refresh, "ignoring wake with no pending refresh work")
                } else {
                    // The first accounting pass can cold-load local indexes. Serialize those folds so
                    // large Codex and OpenCode corpora do not stack their parse arrays in memory. A
                    // closed-panel launch starts with quota-only menu-bar work instead; those independent
                    // provider requests stay concurrent so one slow endpoint cannot hold other pinned
                    // meters in line. Stale snapshots are already painted by the store.
                    let overSoftMemoryLimit = ProcessMemoryBudget.isOverSoftLimit
                    let serializeAccountingProviders = isFirstPass || overSoftMemoryLimit
                    // All-enabled meter work runs every few minutes on the same background quota cadence.
                    // History folds run separately so a slow local corpus cannot hold the next subscription
                    // meter deadline.
                    let runAllMeters = Self.runsAllMeterRefresh(
                        fullScopePassPending: pendingFullScopePass,
                        quotaRefreshDue: quotaRefreshDue,
                        lastAllMeterCheckUptime: lastAllMeterCheckContinuousTime,
                        nowUptime: nowContinuousTime
                    )
                    let hasNarrowMeterResume = pendingNarrowResumes[.menuBar] != nil
                        || pendingNarrowResumes[.panelMeters] != nil
                    if runAllMeters || quotaRefreshDue || hasNarrowMeterResume {
                        passRan = true
                        let requestsHistoryFold = pendingFullScopePass && explicitHistoryRequested
                        if runAllMeters || quotaRefreshDue {
                            let meterScope: ProviderRefreshContext.Scope = runAllMeters ? .panelMeters : .menuBar
                            // A scheduled pass already refreshes every provider its scope selects, so it
                            // covers that scope's deferred resumes (a .panelMeters pass selects all
                            // enabled providers, covering .menuBar resumes too). Their bypass requests
                            // fold into the covering pass rather than being dropped.
                            let coveredScopes: [ProviderRefreshContext.Scope] = runAllMeters
                                ? [.panelMeters, .menuBar] : [.menuBar]
                            let covered = coveredScopes.compactMap { pendingNarrowResumes.removeValue(forKey: $0) }
                            let coveredBypassSnapshotCache = covered.contains { $0.bypassSnapshotCache }
                            let coveredBypassFailureBackoff = covered.contains { $0.bypassFailureBackoff }
                            await ProviderRefreshContext.$scope.withValue(meterScope) {
                                await ProviderRefreshContext.$skipModelCatalogRefresh.withValue(true) {
                                    await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(true) {
                                        await dataStore.refreshAll(
                                            bypassSnapshotCache: coveredBypassSnapshotCache,
                                            bypassFailureBackoff: coveredBypassFailureBackoff,
                                            maxConcurrentProviders: overSoftMemoryLimit ? 1 : nil
                                        )
                                    }
                                }
                            }
                        }
                        for resumeScope in [ProviderRefreshContext.Scope.menuBar, .panelMeters] {
                            guard let resume = pendingNarrowResumes.removeValue(forKey: resumeScope)
                            else { continue }
                            await ProviderRefreshContext.$scope.withValue(resumeScope) {
                                await ProviderRefreshContext.$skipModelCatalogRefresh.withValue(true) {
                                    await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(true) {
                                        await dataStore.refreshAll(
                                            bypassSnapshotCache: resume.bypassSnapshotCache,
                                            bypassFailureBackoff: resume.bypassFailureBackoff,
                                            onlyProviderIDs: resume.providerIDs
                                        )
                                    }
                                }
                            }
                        }
                        // Only a live provider attempt can move an early pass's deadline. A cache-hit
                        // early pass at 49s must not move the 60s tick to 109s. A due pass still
                        // advances when every provider is disabled, backed off, or otherwise skipped,
                        // preventing an immediate no-work loop.
                        if let liveRefreshContinuousTime = dataStore.lastLiveQuotaRefreshContinuousTime,
                           liveRefreshContinuousTime != lastObservedLiveQuotaRefreshContinuousTime {
                            lastObservedLiveQuotaRefreshContinuousTime = liveRefreshContinuousTime
                            lastQuotaRefreshContinuousTime = liveRefreshContinuousTime
                        } else if quotaRefreshDue {
                            lastQuotaRefreshContinuousTime = SleepAwareMonotonicClock.now()
                            dataStore.markQuotaRefreshCheckCompleted()
                        }
                        if runAllMeters {
                            lastAllMeterCheckContinuousTime = nowContinuousTime
                            pendingFullScopePass = false
                            if requestsHistoryFold {
                                pendingHistoryAccountingPass = true
                            }
                        }
                        if dataStore.hasEnabledProviderFamily("cursor") {
                            await localHistoryProbe.observeCursorSnapshot(dataStore.snapshots["cursor"])
                            let cursorID = GrokBuildAccountHistory.providerID
                            if automaticHistoryEnabled, accountingTask == nil, !pendingHistoryAccountingPass,
                               dataStore.enabledHistoryScanProviderIDs.contains(cursorID),
                               pendingNarrowResumes[.panelAccounting]?.providerIDs.contains(cursorID) != true {
                                let onBatteryOrLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled || PowerSourceInfo.isOnBattery
                                let cursorFallback = dataStore.grokBuildFallback
                                await localHistoryProbe.observeCursorFallback(
                                    isNeeded: cursorFallback.isNeeded,
                                    readAt: cursorFallback.readAt,
                                    exportUnavailable: cursorFallback.exportUnavailable
                                )
                                var cursorHistoryRefreshedAt: [String: Date] = [:]
                                if let refreshedAt = dataStore.localHistoryRefreshAt(for: cursorID) {
                                    cursorHistoryRefreshedAt[cursorID] = refreshedAt
                                }
                                let cursorChanged = await localHistoryProbe.requestChangedProviderIDs(
                                    .init(
                                        enabledProviderIDs: [cursorID],
                                        historyRefreshedAt: cursorHistoryRefreshedAt,
                                        isVisible: transparency.popoverShown,
                                        onBatteryOrLowPower: onBatteryOrLowPower,
                                        now: Date(),
                                        uptime: ProcessInfo.processInfo.systemUptime
                                    )
                                )
                                if !Task.isCancelled, !cursorChanged.isEmpty {
                                    dataStore.allowGrokBuildFallbackRefresh()
                                    var group = pendingNarrowResumes[.panelAccounting]
                                        ?? (providerIDs: [], bypassSnapshotCache: false, bypassFailureBackoff: false, skipModelCatalogRefresh: true)
                                    group.providerIDs.formUnion(cursorChanged)
                                    group.bypassSnapshotCache = true
                                    group.skipModelCatalogRefresh = false
                                    pendingNarrowResumes[.panelAccounting] = group
                                }
                            }
                        }
                    }

                    if Task.isCancelled { break }
                    let hasNarrowAccountingResume = pendingNarrowResumes[.localAccounting] != nil
                        || pendingNarrowResumes[.panelAccounting] != nil
                    if accountingTask == nil,
                       pendingHistoryAccountingPass || pendingLocalAccountingPass || hasNarrowAccountingResume {
                        let scheduledScope: ProviderRefreshContext.Scope? = pendingHistoryAccountingPass
                            ? .panelAccounting
                            : (pendingLocalAccountingPass ? .localAccounting : nil)
                        var bypassSnapshotCache = scheduledScope == .localAccounting
                            || (scheduledScope == .panelAccounting && pendingForcedHistoryAccountingPass)
                        var bypassFailureBackoff = false
                        let isAutomaticAccounting = !explicitHistoryRequested
                        accountingTaskIsAutomatic = isAutomaticAccounting
                        if scheduledScope == .panelAccounting { explicitHistoryRequested = false }
                        pendingHistoryAccountingPass = false
                        pendingForcedHistoryAccountingPass = false
                        if let scheduledScope {
                            automaticAccounting.recordStart(
                                full: scheduledScope == .panelAccounting,
                                now: Date(),
                                uptime: ProcessInfo.processInfo.systemUptime
                            )
                        }
                        // A scheduled pass folds every provider its scope selects, so it already covers
                        // those scopes' deferred resumes (panelAccounting covers the localAccounting
                        // subset too). Their bypass requests fold into the covering pass rather than
                        // being dropped; whatever remains drains as narrow provider subsets.
                        let coveredScopes: [ProviderRefreshContext.Scope] = scheduledScope == .panelAccounting
                            ? [.localAccounting, .panelAccounting]
                            : (scheduledScope == .localAccounting ? [.localAccounting] : [])
                        for coveredScope in coveredScopes {
                            guard let covered = pendingNarrowResumes.removeValue(forKey: coveredScope)
                            else { continue }
                            bypassSnapshotCache = bypassSnapshotCache || covered.bypassSnapshotCache
                            bypassFailureBackoff = bypassFailureBackoff || covered.bypassFailureBackoff
                        }
                        let narrowResumes: [(scope: ProviderRefreshContext.Scope, providerIDs: Set<String>, bypassSnapshotCache: Bool, bypassFailureBackoff: Bool, skipModelCatalogRefresh: Bool)] =
                            [ProviderRefreshContext.Scope.localAccounting, .panelAccounting].compactMap { scope in
                                pendingNarrowResumes.removeValue(forKey: scope).map {
                                    (scope, $0.providerIDs, $0.bypassSnapshotCache, $0.bypassFailureBackoff, $0.skipModelCatalogRefresh)
                                }
                            }
                        let narrowUsesInteractiveBudget = transparency.popoverShown
                        // Scheduled accounting is background bookkeeping: pace the engine batch members
                        // (the paced flag caps each at a fraction of a core) and cap concurrency so the
                        // periodic history sweep cannot stack one 100%-core fold per provider.
                        passRan = true
                        accountingTask = Task { @MainActor in
                            // Rust provider runtimes own pricing in-process, including due catalog
                            // revalidation. Warming the legacy Swift oracle store here would decode a
                            // second copy of every catalog and keep it resident without serving a
                            // production provider.
                            if let scheduledScope {
                                await ProviderRefreshContext.$scope.withValue(scheduledScope) {
                                    await ProviderRefreshContext.$skipModelCatalogRefresh.withValue(
                                        scheduledScope == .localAccounting
                                    ) {
                                        await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(isAutomaticAccounting) {
                                            await ProviderRefreshContext.$handlesAccountingRetryExternally.withValue(isAutomaticAccounting) {
                                                await dataStore.refreshAll(
                                                    bypassSnapshotCache: bypassSnapshotCache,
                                                    bypassFailureBackoff: bypassFailureBackoff,
                                                    maxConcurrentProviders: scheduledScope == .panelAccounting
                                                        ? (serializeAccountingProviders ? 1 : 2)
                                                        : (overSoftMemoryLimit ? 1 : nil)
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                            for resume in narrowResumes {
                                await ProviderRefreshContext.$scope.withValue(resume.scope) {
                                    await ProviderRefreshContext.$skipModelCatalogRefresh.withValue(
                                        resume.scope == .localAccounting
                                            || resume.skipModelCatalogRefresh
                                            || resume.providerIDs.isSubset(of: ["muse", "devin", "freebuff"])
                                    ) {
                                        await ProviderRefreshContext.$accountingCPUInteractiveBudgetEnabled.withValue(narrowUsesInteractiveBudget) {
                                            await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(true) {
                                                await dataStore.refreshAll(
                                                    bypassSnapshotCache: resume.bypassSnapshotCache,
                                                    bypassFailureBackoff: resume.bypassFailureBackoff,
                                                    maxConcurrentProviders: resume.scope == .panelAccounting
                                                        ? (serializeAccountingProviders ? 1 : 2)
                                                        : (overSoftMemoryLimit ? 1 : nil),
                                                    onlyProviderIDs: resume.providerIDs
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                            let shouldUnloadCaches = ProcessMemoryBudget.isOverSoftUnloadCeiling
                            await PersistentJSONLScanCaches.unloadAfterRefreshCycle(
                                underMemoryPressure: shouldUnloadCaches
                            )
                            if shouldUnloadCaches {
                                await dataStore.unloadProviderCachesForMemoryPressure(keepingTiming: true)
                                await ModelPricingStore.shared.clearCaches()
                            }
                            ProcessMemoryBudget.releaseAllocatorFreePages()
                            accountingTask = nil
                            accountingTaskIsAutomatic = false
                            wakeSignal.signalWorkCompletion()
                        }
                    }
                    isFirstPass = false
                }
                // Check quota pace after a refresh or at a bounded cadence so elapsed time
                // alone can still trigger an alert.
                let pulseNow = ProcessInfo.processInfo.systemUptime
                if passRan || pulseNow - lastPulseUptime >= 30 {
                    lastPulseUptime = pulseNow
                    await dataStore.evaluateNotifications()
                    // Day-rollover beat: always emits `app_daily_active` once per local day; flushes
                    // prior-day provider rollups only while optional analytics are on. Runs on launch
                    // and every bounded interval, so always-running instances still produce a
                    // daily-active signal.
                    telemetry.tick()
                }
                let waitNow = ProcessInfo.processInfo.systemUptime
                // Quota remaining uses the same sleep-aware stamps as due-ness above; the accounting
                // waits below keep `waitNow` (uptime), so the `min` only ever shortens this wait to
                // an accounting deadline — wake alone never makes accounting due sooner.
                let quotaWaitRemaining = Self.quotaWaitRemaining(
                    lastQuotaRefreshContinuousTime: lastQuotaRefreshContinuousTime,
                    nowContinuousTime: SleepAwareMonotonicClock.now(),
                    interval: quotaRefreshInterval
                )
                let hasRunnableAccounting = accountingTask == nil
                    && (pendingHistoryAccountingPass
                        || pendingNarrowResumes[.localAccounting] != nil
                        || pendingNarrowResumes[.panelAccounting] != nil)
                let hasRunnableMeters = pendingFullScopePass
                    || pendingNarrowResumes[.menuBar] != nil
                    || pendingNarrowResumes[.panelMeters] != nil
                // Account work signals completion. While a worker is in flight, sleep until a
                // quota deadline or a real wake instead of polling an expired history deadline.
                let deadlineWait = !automaticHistoryEnabled || accountingTask != nil ? quotaWaitRemaining : min(
                    quotaWaitRemaining,
                    automaticAccounting.maintenanceWait(at: waitNow, iCloudSyncEnabled: syncEnabled),
                    automaticAccounting.ledgerWait(at: waitNow, iCloudSyncEnabled: syncEnabled) ?? .infinity
                )
                let wakeTimeout = hasRunnableAccounting || hasRunnableMeters
                    ? 0 : min(deadlineWait, triggerGate.pendingDelay(at: Date()) ?? .infinity)
                _ = await wakeSignal.waitForWake(timeout: wakeTimeout)
                // Ledger changes queue one demand. The admitted fold bypasses its own history cache
                // without invalidating the meter cache for every unrelated provider on every write.
                for name in wakeSignal.takePendingNotifications() {
                    switch name {
                    case CodexRouterLedgerWatcher.didChangeNotification:
                        if ledgerUsageIsVisible() {
                            automaticAccounting.queueLedger(
                                now: Date(), uptime: ProcessInfo.processInfo.systemUptime
                            )
                        }
                    case LocalHistoryWatcher.museDidChange, LocalHistoryWatcher.capyDidChange,
                         FreebuffHistoryTrigger.didChangeNotification:
                        let providerID = switch name {
                        case LocalHistoryWatcher.museDidChange: "muse"
                        case LocalHistoryWatcher.capyDidChange: "capy"
                        default: "freebuff"
                        }
                        guard automaticHistoryEnabled, dataStore.hasEnabledProviderFamily(providerID) else { continue }
                        var group = pendingNarrowResumes[.panelAccounting]
                            ?? (providerIDs: [], bypassSnapshotCache: false, bypassFailureBackoff: false, skipModelCatalogRefresh: true)
                        group.providerIDs.insert(providerID)
                        group.bypassSnapshotCache = true
                        // Prices a model Capy just released. The engine limits how often this runs.
                        if providerID == "capy" { group.skipModelCatalogRefresh = false }
                        pendingNarrowResumes[.panelAccounting] = group
                    case NSWorkspace.didWakeNotification:
                        // Normal wake: latch nothing. The next loop iteration re-evaluates the
                        // sleep-aware quota deadline — due → quiet quota-only meter pass, not due
                        // (short sleep) → no work. No full scope or history fold is forced, and a
                        // wake buffered during active work coalesces into that same re-evaluation.
                        AppLog.debug(.refresh, "system wake received; re-evaluating quota deadline")
                    case ProviderEnablementStore.didChangeNotification:
                        // A meter pass covers the changed provider list immediately.
                        // Only keep the CodexRouter vnode sources armed while a Codex card is enabled.
                        let codexEnabled = dataStore.hasEnabledProviderFamily("codex")
                        ledgerWatcher.setEnabled(automaticHistoryEnabled && codexEnabled)
                        museWatcher.setEnabled(automaticHistoryEnabled && dataStore.hasEnabledProviderFamily("muse"))
                        capyWatcher.setEnabled(automaticHistoryEnabled && dataStore.hasEnabledProviderFamily("capy"))
                        if !codexEnabled { automaticAccounting.dropLedger() }
                        pendingFullScopePass = true
                    case BackgroundRefreshTrigger.didChangeNotification:
                        triggerGate.enqueue()
                    default:
                        break
                    }
                }
                for request in wakeSignal.takePendingDeferredRefreshes() {
                    switch request.scope {
                    case .panelAccounting where request.manualActionID != nil:
                        // A visible retry may have deferred its provider-local fold behind
                        // conflicting work. Resume that exact request with its original Keychain
                        // action context; a global scheduled pass would be silent and lose the
                        // one-dialog budget that phase one established.
                        Task { @MainActor in
                            _ = await dataStore.resumeDeferredManualHistoryRetry(request)
                        }
                    case .full:
                        pendingFullScopePass = true
                        explicitHistoryRequested = true
                    case .menuBar, .panelMeters, .localAccounting, .panelAccounting:
                        if request.scope.suppressesLiveQuota && !automaticHistoryEnabled { continue }
                        // Resume only the deferred provider in its original scope. Latching the
                        // scope's scheduled pass here re-folded every enabled provider for one
                        // deferred member — the dominant source of redundant accounting batches.
                        var group = pendingNarrowResumes[request.scope]
                            ?? (providerIDs: [], bypassSnapshotCache: false, bypassFailureBackoff: false, skipModelCatalogRefresh: false)
                        group.providerIDs.insert(request.providerID)
                        group.bypassSnapshotCache = group.bypassSnapshotCache || request.bypassSnapshotCache
                        group.bypassFailureBackoff = group.bypassFailureBackoff || request.bypassFailureBackoff
                        group.skipModelCatalogRefresh = false
                        pendingNarrowResumes[request.scope] = group
                    }
                    AppLog.info(
                        .refresh,
                        "resuming deferred provider refresh (\(request.providerID), scope=\(WidgetDataStore.batchScopeLabel(request.scope)))"
                    )
                }
            }
            }
        }
    }

    /// Trims presentation-side memory when the panel closes. Capped accounting and pricing caches stay
    /// warm (only memory pressure releases them), so closing the panel never forces the next ledger
    /// wake to re-decode unchanged history.
    func purgeClosedPanelCaches() {
        // Cancel the read-ahead in hidePanel's synchronous close turn; SwiftUI may unmount
        // DashboardView without delivering its `.onChange(false)`.
        GenerationSpeedStore.shared.releaseStaleChartPoints()
        Task { @MainActor in
            URLCache.shared.removeAllCachedResponses()
            ProcessMemoryBudget.releaseAllocatorFreePages()
        }
    }

    /// The first quota tick and subsequent background meter deadlines cover every enabled
    /// provider. In between, ticks cover the menu bar. Opening the panel stays snapshot-only and
    /// never widens a routine tick. The tick stamps are sleep-aware monotonic seconds, so the
    /// five-minute all-provider widening also counts time asleep instead of lagging after wake.
    nonisolated static func runsAllMeterRefresh(
        fullScopePassPending: Bool,
        quotaRefreshDue: Bool,
        lastAllMeterCheckUptime: TimeInterval?,
        nowUptime: TimeInterval
    ) -> Bool {
        if fullScopePassPending { return true }
        guard quotaRefreshDue else { return false }
        let backgroundAllMetersDue = lastAllMeterCheckUptime.map {
            nowUptime - $0 >= RefreshSetting.backgroundAllMeterInterval
        } ?? true
        return backgroundAllMetersDue
    }

    /// Quota due-ness on sleep-aware monotonic time (`SleepAwareMonotonicClock`): time asleep
    /// counts toward the deadline, so a wake after a long sleep is immediately due at either the
    /// AC (60s) or battery/low-power (120s) interval, while a short sleep is not due early.
    /// `systemUptime` would exclude sleep here while the footer (wall clock) already showed 0s.
    nonisolated static func quotaRefreshIsDue(
        lastQuotaRefreshContinuousTime: TimeInterval?,
        nowContinuousTime: TimeInterval,
        interval: TimeInterval
    ) -> Bool {
        lastQuotaRefreshContinuousTime.map {
            nowContinuousTime - $0 >= interval
        } ?? true
    }

    /// Remaining wait to the same deadline, on the same clock as `quotaRefreshIsDue` — never a
    /// separate timebase, so the wait and the due check cannot disagree after wake.
    nonisolated static func quotaWaitRemaining(
        lastQuotaRefreshContinuousTime: TimeInterval?,
        nowContinuousTime: TimeInterval,
        interval: TimeInterval
    ) -> TimeInterval {
        guard let lastQuotaRefreshContinuousTime else { return 0 }
        return max(0, interval - (nowContinuousTime - lastQuotaRefreshContinuousTime))
    }

    nonisolated static func hasPriorityRefreshPass(
        quotaRefreshDue: Bool,
        fullScopePassPending: Bool,
        historyAccountingPassPending: Bool,
        localAccountingPassPending: Bool,
        narrowResumesPending: Bool = false
    ) -> Bool {
        quotaRefreshDue || fullScopePassPending
            || historyAccountingPassPending || localAccountingPassPending || narrowResumesPending
    }
}
