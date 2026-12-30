import Foundation

/// Shared headless assembly for the one-shot CLI (`UsageReader`): settings migration,
/// shell-environment capture, account discovery,
/// provider construction, and cache-identity keys. Both entry points must resolve the same
/// credential sources in the same order, so the sequence lives in exactly one place — a second
/// copy here would let the child classify accounts differently from the app and CLI.
///
/// `forceEnabledFamilies` forces whole provider families on top of saved enablement while the
/// catalog is built — the legacy CLI/API selection, where naming a family selects all its cards.
/// `forceEnabledProviderIDs` forces only the exact cards named — the scan worker, whose parent
/// asked it to fold those cards and nothing else. Extra cards built by either force are never
/// refreshed unless the caller actually requests them.
@MainActor
struct HeadlessProviderAssembly {
    let defaults: UserDefaults
    let settingsDomainName: String
    let providers: [ProviderRuntime]
    let registry: WidgetRegistry
    /// Keys resolved during assembly. When `identityKeyProviderIDs` narrowed the build, the keys
    /// that need their own credential probe stayed deferred — `providerIdentityKey(for:)` resolves
    /// either source to the same value, so consumers never have to know which happened.
    let providerIdentityKeys: [String: String]
    /// Identity-key probes assembly skipped because the caller named the cards it would refresh.
    /// Each loader runs exactly one provider's identity read (Cursor's sqlite3 queries) on first
    /// access — the deferred cost a one-shot headless read avoids for providers its parent never
    /// asked it to fold.
    private let deferredIdentityKeyLoaders: [String: @Sendable () async -> String]

    /// The launch identity key for `providerID`: the value resolved at assembly, or the provider's
    /// own deferred probe when assembly skipped it. Nil means the provider stamps no account
    /// identity, matching the dictionary's absent-key contract.
    func providerIdentityKey(for providerID: String) async -> String? {
        if let key = providerIdentityKeys[providerID] { return key }
        guard let loader = deferredIdentityKeyLoaders[providerID] else { return nil }
        return await loader()
    }

    /// Whether the catalog treats `id` as enabled: saved enablement, or a caller force — by
    /// family (legacy CLI/API selection) or by exact card (the scan worker's requested set).
    /// The scan worker must use the exact form: a family force would switch on every disabled
    /// Claude/Codex sibling card in the catalog, and OpenCode's gateway config reads this same
    /// predicate, so it would fold sibling accounts the parent never asked for.
    static func catalogIsEnabled(
        _ id: String,
        savedIsEnabled: Bool,
        forcedFamilies: Set<String>,
        forcedProviderIDs: Set<String>
    ) -> Bool {
        savedIsEnabled
            || forcedProviderIDs.contains(id)
            || forcedFamilies.contains(ProviderAccountID.family(of: id))
    }

    /// The account families the scan worker's launch discovery must pay for, given the exact
    /// cards it was asked to fold: only those cards' own Claude/Codex families. Providers
    /// outside the account-first families (Freebuff, Devin, Grok, …) resolve their own local
    /// credentials inside their fold, so a child folding only those must not re-read Claude's
    /// identity file and Desktop Safe Storage secret, probe Codex's Keychain item and homes,
    /// or list CodexRouter accounts — none of that can stamp an identity onto a fold that
    /// never runs. OpenCode is the one exception: its gateway fold reads the saved-enabled
    /// Claude/Codex corpora under those cards' identities (the exact-card isolation above
    /// keeps disabled siblings out), so naming `opencode` still discovers both families
    /// exactly as the app's catalog builds them.
    static func scanWorkerDiscoveryFamilies(forRequestedProviderIDs requested: Set<String>) -> Set<String> {
        let requestedFamilies = Set(requested.map { ProviderAccountID.family(of: $0) })
        var families = requestedFamilies.intersection(ProviderAccountID.families)
        if requestedFamilies.contains("opencode") {
            families.formUnion(ProviderAccountID.families)
        }
        return families
    }

    static func assemble(
        defaults: UserDefaults,
        settingsDomainName: String,
        forceEnabledFamilies: Set<String>,
        forceEnabledProviderIDs: Set<String> = [],
        identityKeyProviderIDs: Set<String>? = nil
    ) async throws -> HeadlessProviderAssembly {
        // The CLI shares the app's provider settings, so migrate them before a
        // store interprets the enabled/disabled lists. If migration stops partway through, fail
        // closed before discovery can read optional providers' local credentials under the legacy
        // "everything on" rule.
        let version = SettingsMigrator.migrate(defaults: defaults, domainName: settingsDomainName)
        guard version >= SettingsSchema.current else {
            throw UsageReaderError.refreshFailed(
                "Provider settings could not be updated safely. Launch QuotaBar and try again."
            )
        }

        // A Muse-only history worker has no account-scoped snapshot key. Its parent can supply the
        // two local history paths directly. Standalone workers resolve those paths on demand.
        if identityKeyProviderIDs == ["muse"] {
            let environment: (any EnvironmentReading)? = MuseHistoryEnvironment(
                workerEnvironment: ProcessInfo.processInfo.environment
            )
            let command = MuseUsageCommand(environment: environment ?? QuotaBarEnvironmentReader())
            let providers = [MuseProvider(command: command)]
            return HeadlessProviderAssembly(
                defaults: defaults,
                settingsDomainName: settingsDomainName,
                providers: providers,
                registry: WidgetRegistry.from(providers),
                providerIdentityKeys: [:],
                deferredIdentityKeyLoaders: [:]
            )
        }

        // Warm the login-shell capture FIRST (off-main, one bounded subprocess). Identity-relevant
        // keys are pinned to the persisted shell-environment snapshot, but a headless process
        // spawned without the user's shell exports AND without a snapshot (the app never ran here)
        // still needs the live capture warm before the identity read — a MainActor read never
        // triggers the capture itself, so identity would read one home while the providers'
        // off-main reads (which do trigger it) fetch usage from another.
        //
        // With a snapshot present, skip the eager warm in the one-shot CLI: identity keys
        // resolve from the snapshot (frozen for the session), and off-main readers trigger the
        // one-time capture on demand if a non-identity key is actually needed — so the spawn is
        // paid only when a fold path truly reads one, not by every short-lived child. Freebuff's
        // scheduled fold, for example, reads no shell exports at all.
        if ShellEnvironmentSnapshotStore.launchSnapshot == nil {
            let captured = await Task.detached(priority: .userInitiated) {
                LoginShellEnvironment.shared.ensureCaptured()
            }.value
            if !captured {
                await Task.detached(priority: .utility) {
                    _ = LoginShellEnvironment.shared.retryCaptureAfterFailure()
                }.value
            }
        }
        let registeredCodexHomes = CodexAccountRegistrationStore(defaults: defaults).registeredHomes
        let enablement = ProviderEnablementStore(defaults: defaults)
        // Discovery is family-scoped (org/account inventory), so exact forced cards count toward
        // their family's discovery need even though they do not widen catalog enablement.
        let forcedFamilies = forceEnabledFamilies.union(
            forceEnabledProviderIDs.map { ProviderAccountID.family(of: $0) }
        )
        let discoverClaudeDesktopOrganizations = enablement.hasEnabledProviderFamily("claude")
            || forcedFamilies.contains("claude")
        // The scan worker names the exact cards it will fold (`identityKeyProviderIDs`), so its
        // discovery is scoped to those cards' account families — the same narrowing that
        // already defers Cursor's and Antigravity's identity probes below. The CLI passes nil
        // and keeps the whole launch pass, since it serves the full catalog.
        let requestedDiscoveryFamilies = identityKeyProviderIDs.map {
            Self.scanWorkerDiscoveryFamilies(forRequestedProviderIDs: $0)
        }
        let scanWorkerRequestedFamilies = identityKeyProviderIDs.map {
            Set($0.map { ProviderAccountID.family(of: $0) })
        }
        // Account discovery reads provider auth files and performs silent Keychain metadata
        // queries. Keep that synchronous work off the MainActor, matching app launch.
        let discovery = await loadOffMainActor {
            ProviderAccountAssembly.scanForLaunch(
                waitsForLoginShell: false,
                rawRegisteredCodexHomes: registeredCodexHomes,
                discoverClaudeDesktopOrganizations: discoverClaudeDesktopOrganizations,
                requestedFamilies: requestedDiscoveryFamilies
            )
        }
        let accountAssembly = ProviderAccountAssembly.make(
            observer: DefaultAccountObserver(),
            accountsStore: ProviderAccountsStore(defaults: defaults),
            precomputedDiscovery: discovery
        )
        if !accountAssembly.claudeCards.isEmpty,
           !accountAssembly.claudeCards.contains(where: { $0.id == "claude" })
        {
            _ = enablement.transferEnabledGenericClaudeFamily(
                to: accountAssembly.claudeCards.map(\.id)
            )
        }
        // The inventory feeds only the OpenCode provider's own cards and identity key. A scan
        // worker folding other providers must not read OpenCode's credential files for a
        // provider it will never refresh — with discovery skipped the provider is built
        // deferred (see `openCodeAccountInventoryDeferred` below), so its descriptor fallback
        // stays unread as well. The CLI (nil) keeps the catalog-wide read.
        let shouldDiscoverOpenCodeAccounts = (enablement.hasEnabledProviderFamily("opencode")
            || forcedFamilies.contains("opencode"))
            && (scanWorkerRequestedFamilies?.contains("opencode") ?? true)
        let openCodeAccountInventory: OpenCodeGoAccountInventory?
        if shouldDiscoverOpenCodeAccounts {
            openCodeAccountInventory = await OpenCodeProvider.discoverAccountInventory()
        } else {
            openCodeAccountInventory = nil
        }
        let backendOnlyIDs = CodexAccountLinkPolicy(defaults: defaults).backendOnlyIDs(
            for: accountAssembly.identityKeysByCard, readingCache: ProviderSnapshotCache(userDefaults: defaults)
        )
        let providers = ProviderCatalog.make(
            defaults: defaults,
            claudeCards: accountAssembly.claudeCards,
            codexCards: accountAssembly.codexCards,
            claudeIdentityKeys: accountAssembly.identityKeysByCard,
            claudeDesktopKeyCache: accountAssembly.desktopKeyCache,
            codexDefaultIdentityKey: accountAssembly.identityKeysByCard["codex"],
            codexDefaultHome: accountAssembly.defaultCodexHome,
            codexLogHomes: registeredCodexHomes,
            openCodeGoAccountInventory: openCodeAccountInventory,
            openCodeAccountInventoryDeferred: !shouldDiscoverOpenCodeAccounts,
            // Requested cards are built (and their local sources readable) for this action even
            // when saved enablement turned them off; the caller refreshes only the providers it
            // actually wants. Family forcing stays available to the legacy CLI/API caller, while
            // the scan worker forces exact cards so disabled siblings stay out of this predicate
            // (and therefore out of OpenCode's gateway config).
            isProviderEnabled: { id in
                !backendOnlyIDs.contains(id) && Self.catalogIsEnabled(
                    id,
                    savedIsEnabled: enablement.isEnabled(id),
                    forcedFamilies: forceEnabledFamilies,
                    forcedProviderIDs: forceEnabledProviderIDs
                )
            }
        ).filter { !backendOnlyIDs.contains($0.provider.id) }
        var providerIdentityKeys = accountAssembly.identityKeysByCard
        var deferredIdentityKeyLoaders: [String: @Sendable () async -> String] = [:]
        // Cursor's key costs sqlite3 reads — a real per-provider probe, not shared discovery. A caller that names the cards it will
        // refresh leaves them deferred behind `providerIdentityKey(for:)`: a one-shot scan
        // worker's own fold usually reports the live identity first, so the probe fires only
        // when something actually asks. `nil` keeps the CLI's catalog-wide read.
        if identityKeyProviderIDs == nil {
            providerIdentityKeys["cursor"] = await loadOffMainActor {
                CursorProvider.cacheIdentityKeyForLaunch()
            }
            providerIdentityKeys["antigravity"] = await loadOffMainActor {
                ProviderCatalog.antigravityCacheIdentityKey()
            }
        } else {
            deferredIdentityKeyLoaders["cursor"] = {
                await loadOffMainActor { CursorProvider.cacheIdentityKeyForLaunch() }
            }
            deferredIdentityKeyLoaders["antigravity"] = {
                await loadOffMainActor { ProviderCatalog.antigravityCacheIdentityKey() }
            }
        }
        if let openCodeAccountInventory {
            providerIdentityKeys["opencode"] = openCodeAccountInventory.cacheIdentityKey
        }
        let registry = WidgetRegistry.from(providers)
        return HeadlessProviderAssembly(
            defaults: defaults,
            settingsDomainName: settingsDomainName,
            providers: providers,
            registry: registry,
            providerIdentityKeys: providerIdentityKeys,
            deferredIdentityKeyLoaders: deferredIdentityKeyLoaders
        )
    }
}
