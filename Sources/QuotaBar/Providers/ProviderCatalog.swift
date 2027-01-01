import Foundation

/// The installed provider set and its canonical order. Both the menu-bar app and one-shot CLI build
/// their runtimes here so credentials, refresh behavior, pricing, and normalization can never drift.
@MainActor
enum ProviderCatalog {
    static func make(
        defaults: UserDefaults = .standard,
        openUsageEnvironment: EnvironmentReading = QuotaBarEnvironmentReader(),
        customProviderQuotas: CustomProviderQuotas = CustomProviderQuotas(),
        providerCards: ProviderCardStore = ProviderCardStore(),
        claudeCards: [ClaudeAccountCard] = [],
        codexCards: [CodexAccountCard] = [],
        claudeIdentityKeys: [String: String] = [:],
        claudeDesktopKeyCache: SafeStorageKeyCache? = nil,
        codexDefaultIdentityKey: String? = nil,
        codexDefaultHome: String? = nil,
        codexLogHomes: [String] = [],
        codexHistorySources: CodexHistorySources = CodexHistorySources(),
        openCodeClaudeRoots: @escaping @Sendable () -> [URL] = {
            OpenCodeUsageScanner.discoverClaudeRoots()
        },
        openCodeGoAccountIdentities: [OpenCodeGoAccountIdentity]? = nil,
        openCodeGoAccountInventory: OpenCodeGoAccountInventory? = nil,
        openCodeAccountInventoryDeferred: Bool = false,
        onOpenCodeGoKeysChanged: @escaping @MainActor () -> Void = {},
        isProviderEnabled: @escaping @MainActor (String) -> Bool = { _ in true }
    ) -> [ProviderRuntime] {
        if let claudeDesktopKeyCache {
            RustEngineHost.useClaudeDesktopKeyCache(claudeDesktopKeyCache)
        }
        var providers: [ProviderRuntime]
        if claudeCards.isEmpty {
            providers = [ClaudeProvider()]
        } else {
            // All Claude account cards decrypt the same read-only Desktop Safe Storage secret. Share
            // the cache so one explicit approval serves the whole refresh instead of prompting per card.
            providers = claudeCards.map { card in
                let identity = claudeIdentityKeys[card.id] ?? card.identityKey
                let user = identity.split(separator: "|").first.map(String.init)
                return ClaudeProvider(
                    provider: ClaudeProvider.makeProvider(
                        id: card.id,
                        displayName: claudeCards.count == 1 ? "Claude" : card.displayName
                    ),
                    engineConfig: [
                        "cardID": card.id,
                        "displayName": claudeCards.count == 1 ? "Claude" : card.displayName,
                        "expectedIdentityKey": identity,
                        "accountUUID": user ?? "",
                        "organizationUUID": card.organizationID,
                        "desktopOrganization": card.organizationID,
                        "desktopOnly": card.usesDesktopCredentials,
                        "preferOrganizationScopedDesktop": claudeCards.count > 1 && !card.usesDesktopCredentials,
                        "allowsUnattributedSessions": card.allowsUnattributedPiUsage,
                        "allowsUnattributedPiUsage": card.allowsUnattributedPiUsage,
                        "additionalHistoryDirectories": card.historyDirectories,
                        "historyOnly": card.historyOnly
                    ]
                )
            }
        }

        let codexProviders: [ProviderRuntime]
        if codexCards.isEmpty {
            let reloginHome = CodexAccountRegistrationStore.normalizedHome(
                codexDefaultHome ?? openUsageEnvironment.value(for: "CODEX_HOME") ?? "~/.codex"
            )
            codexProviders = [CodexProvider(
                engineConfig: [
                    "initialAccountIdentityKey": codexDefaultIdentityKey ?? ""
                ],
                reloginHome: reloginHome
            )]
        } else {
            let sharedRoot = codexCards.compactMap(\.attributionSharedHome).first
            codexProviders = codexCards.map { card in
                let defaultHomePath = CodexAccountRegistrationStore.normalizedHome(
                    "~/.codex", homeDirectory: FileManager.default.homeDirectoryForCurrentUser
                )
                // When the card's own home is not the stock CLI home, offer it as a fallback:
                // router pools can hold a stale/revoked grant while the same account is live in
                // ~/.codex/auth.json. The anchor home is always tried before the fallback
                // (see CodexAuthStore.additionalAuthHomes).
                let authFallbackHomes: [String] = {
                    guard let defaultHomePath else { return [] }
                    let resolvedCardHome = URL(fileURLWithPath: card.home, isDirectory: true)
                        .resolvingSymlinksInPath().standardizedFileURL.path
                    return resolvedCardHome == defaultHomePath ? [] : [defaultHomePath]
                }()
                // Router peers have private auth homes but their stamped rollouts also live
                // in the shared CLI tree. Only the default owner may take untagged records.
                let routerPeer = card.home.contains("/codex-router/chatgpt-accounts/")
                let sharedAttribution = (card.attributionSharedHome ?? (routerPeer ? sharedRoot : nil)).map {
                    CodexLogUsageScanner.SharedAttribution(
                        home: $0,
                        identity: card.identityKey,
                        keepsUnattributed: card.attributionSharedHome != nil
                    )
                }
                var logHomeList = card.logHomes.isEmpty ? [card.home] : card.logHomes
                if let root = sharedAttribution?.home, !logHomeList.contains(root) {
                    logHomeList.append(root)
                }
                // Peer homes are identity-only sources: they let a managed card exclude hardlinked
                // rollout files copied from another account. Keep higher-priority owners in this map
                // even when their card is disabled; their provider is not refreshed or folded while off.
                let peerHomes: @MainActor () -> [URL] = {
                    let defaultHome = CodexAccountRegistrationStore.normalizedHome(
                        "~/.codex", homeDirectory: FileManager.default.homeDirectoryForCurrentUser
                    )
                    @MainActor func normalizedHomes(_ value: CodexAccountCard) -> [String] {
                        (value.logHomes.isEmpty ? [value.home] : value.logHomes)
                            .compactMap {
                                CodexAccountRegistrationStore.normalizedHome(
                                    $0, homeDirectory: FileManager.default.homeDirectoryForCurrentUser
                                )
                            }
                    }
                    @MainActor func priority(_ value: CodexAccountCard) -> (Int, String) {
                        let homes = normalizedHomes(value).sorted()
                        if let defaultHome, homes.contains(defaultHome) { return (0, defaultHome) }
                        return (1, homes.first ?? value.id)
                    }
                    let currentPriority = priority(card)
                    return codexCards
                        .filter { other in
                            guard other.id != card.id else { return false }
                            let otherPriority = priority(other)
                            return otherPriority.0 < currentPriority.0
                                || (otherPriority.0 == currentPriority.0 && otherPriority.1 < currentPriority.1)
                        }
                        .flatMap { normalizedHomes($0).map { URL(fileURLWithPath: $0) } }
                }
                return CodexProvider(
                    provider: CodexProvider.makeProvider(
                        id: card.id,
                        displayName: codexCards.count == 1 ? "Codex" : card.displayName
                    ),
                    engineConfig: [
                        "cardID": card.id,
                        "displayName": codexCards.count == 1 ? "Codex" : card.displayName,
                        "expectedIdentityKey": card.identityKey,
                        "candidateAuthHomes": card.authHomes.isEmpty
                            ? [card.home] + authFallbackHomes
                            : card.authHomes,
                        "additionalAuthHomes": authFallbackHomes,
                        "logHomes": logHomeList,
                        "peerHomes": peerHomes().map(\.path),
                        "sharedAttributionHome": sharedAttribution?.home ?? "",
                        "sharedAttributionIdentity": sharedAttribution?.identity ?? "",
                        "sharedAttributionKeepsUnattributed": sharedAttribution?.keepsUnattributed ?? false,
                        "allowsKeychainFallback": card.allowsKeychainFallback,
                        "allowsUnattributedPiUsage": card.allowsUnattributedPiUsage,
                        "keychainAuthHomes": card.keychainAuthHomes
                    ],
                    reloginHome: card.home
                )
            }
        }

        providers += codexProviders
        // Only verified subscription owners reserve a home. A non-subscription adapter may
        // itself be CODEX_HOME; an unverified default must not swallow its explicit history source.
        let verifiedDefaultHomes = codexCards.isEmpty && codexDefaultIdentityKey?.isEmpty == false
            ? [codexDefaultHome ?? openUsageEnvironment.value(for: "CODEX_HOME")
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path]
            : []
        var assignedHistoryHomes = Set((codexCards.flatMap { $0.logHomes.isEmpty ? [$0.home] : $0.logHomes }
            + verifiedDefaultHomes).map {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
            })
        for entry in codexHistorySources.catalogSources() {
            let source = entry.source
            let homes = source.homes.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path }
                .filter { assignedHistoryHomes.insert($0).inserted }
            providers.append(CodexProvider(
                provider: CodexProvider.makeProvider(id: source.providerID, displayName: "Codex — \(source.name)"),
                engineConfig: ["cardID": source.providerID, "displayName": "Codex — \(source.name)",
                               "historyOnly": true, "logHomes": homes,
                               "estimateCosts": source.cost == .estimates,
                               "historyConfigurationError": entry.error ?? "",
                               "allowsKeychainFallback": false, "allowsUnattributedPiUsage": false]
            ))
        }
        let claudeProviderIDs = providers.map(\.provider.id).filter {
            ProviderAccountID.family(of: $0) == "claude"
        }
        let codexProviderIDs = codexProviders.map { $0.provider.id }
        // Capture an immutable copy for OpenCode's escaping config closure. `providers` continues
        // to grow below, and Swift correctly rejects capturing that mutable local in a sendable closure.
        let claudeRuntimes = providers.compactMap { $0 as? ClaudeProvider }
        let codexHomesByProviderID = Dictionary(uniqueKeysWithValues: zip(codexProviderIDs, codexCards).map { id, card in
            (id, card.logHomes.isEmpty ? [card.home] : card.logHomes)
        })
        var homeIdentityCandidates: [String: Set<String>] = [:]
        func recordCodexHome(_ rawHome: String, identityKey: String) {
            guard let normalized = CodexAccountRegistrationStore.normalizedHome(
                rawHome, homeDirectory: FileManager.default.homeDirectoryForCurrentUser
            ) else { return }
            let path = URL(fileURLWithPath: normalized).resolvingSymlinksInPath().standardizedFileURL.path
            homeIdentityCandidates[path, default: []].insert(identityKey.lowercased())
        }
        for card in codexCards {
            for home in card.logHomes.isEmpty ? [card.home] : card.logHomes {
                recordCodexHome(home, identityKey: card.identityKey)
            }
        }
        if codexCards.isEmpty,
           let codexDefaultHome,
           let codexDefaultIdentityKey
        {
            recordCodexHome(codexDefaultHome, identityKey: codexDefaultIdentityKey)
        }
        let codexHomeIdentityKeys = homeIdentityCandidates.compactMapValues { identities in
            identities.count == 1 ? identities.first : nil
        }
        @MainActor func allCodexRouterAccountIdentityKeys() -> [String: String] {
            let identities = Set(
                codexCards.isEmpty
                    ? codexDefaultIdentityKey.map { [$0.lowercased()] } ?? []
                    : codexCards.map { $0.identityKey.lowercased() }
            )
            guard !identities.isEmpty else { return [:] }
            var identitiesByIdentifier: [String: Set<String>] = [:]
            for identity in identities {
                identitiesByIdentifier[identity, default: []].insert(identity)
                if let fingerprint = CodexProxyUsageScanner.accountFingerprint(for: identity) {
                    identitiesByIdentifier[fingerprint.lowercased(), default: []].insert(identity)
                }
            }
            let aliases = CodexRouterUsageScanner.loadPoolIdentityAliases(
                environment: openUsageEnvironment,
                homeDirectory: FileManager.default.homeDirectoryForCurrentUser
            )
            for (alias, identity) in aliases where identities.contains(identity.lowercased()) {
                identitiesByIdentifier[alias.lowercased(), default: []].insert(identity.lowercased())
            }
            return identitiesByIdentifier.compactMapValues { identities in
                identities.count == 1 ? identities.first : nil
            }
        }
        @MainActor func enabledCodexIdentityKeys() -> Set<String> {
            guard !codexCards.isEmpty else { return [] }
            return Set(
                zip(codexProviderIDs, codexCards)
                    .filter { isProviderEnabled($0.0) }
                    .map { $0.1.identityKey.lowercased() }
            )
        }
        @MainActor func enabledRouterAccountIdentityKeys() -> [String: String] {
            let enabledIdentities: Set<String>
            if codexCards.isEmpty {
                enabledIdentities = isProviderEnabled("codex")
                    ? Set(codexDefaultIdentityKey.map { [$0.lowercased()] } ?? [])
                    : []
            } else {
                enabledIdentities = enabledCodexIdentityKeys()
            }
            guard !enabledIdentities.isEmpty else { return [:] }
            return allCodexRouterAccountIdentityKeys().filter {
                enabledIdentities.contains($0.value)
            }
        }
        let registeredCodexURLs = (
            codexLogHomes + codexCards.flatMap { card in
                card.logHomes.isEmpty ? [card.home] : card.logHomes
            }
        ).compactMap {
            URL(fileURLWithPath: $0)
        }
        let openCode = RustOpenCodeProvider(
            authStore: OpenCodeAuthStore(environment: openUsageEnvironment),
            makeConfig: {
                let enabled = Self.enabledGatewaySources(
                    claudeProviderIDs: claudeProviderIDs,
                    codexProviderIDs: codexProviderIDs,
                    isProviderEnabled: isProviderEnabled
                )
                var values: [String: Any] = [
                    "dataDirectory": OpenCodePaths.dataDirectory(
                        environment: openUsageEnvironment,
                        homeDirectory: FileManager.default.homeDirectoryForCurrentUser
                    ),
                    "additionalHistoryDirectories": OpenCodePaths.additionalHistoryDirectories(
                        environment: openUsageEnvironment
                    ),
                    "gatewayClaude": enabled.contains(.claude),
                    "gatewayCodex": enabled.contains(.codex),
                    "gatewayHermes": enabled.contains(.hermes),
                    "gatewayMuse": false
                ]
                if enabled.contains(.claude) {
                    values["claudeRoots"] = openCodeClaudeRoots().map(\.path)
                }
                if enabled.contains(.codex) {
                    let homes: [URL]
                    if !codexCards.isEmpty {
                        // Account cards own separate homes. Do not let OpenCode's gateway fold walk a
                        // disabled Codex account's session corpus just because another Codex card is on.
                        homes = codexHomesByProviderID
                            .filter { isProviderEnabled($0.key) }
                            .flatMap(\.value)
                            .map { URL(fileURLWithPath: $0) }
                    } else {
                        homes = CodexLogUsageScanner.discoverCodexHomes(environment: openUsageEnvironment)
                            + registeredCodexURLs
                    }
                    values["codexHomes"] = OpenCodeUsageScanner.uniqueCodexHomes(homes).map(\.path)
                }
                if enabled.contains(.hermes),
                   let hermes = try? OpenCodeUsageScanner.configuredHermesStateDBPath(
                       environment: openUsageEnvironment,
                       homeDirectory: FileManager.default.homeDirectoryForCurrentUser
                   ) {
                    values["hermesStateDB"] = hermes
                }
                if enabled.contains(.muse), let bridge = MuseLocalHistory.bridgeRoot(environment: openUsageEnvironment) {
                    values["gatewayMuse"] = true
                    values["museRoots"] = [bridge.path]
                }
                if enabled.contains(.codex) {
                    values["routerLedgerPaths"] = OpenCodeUsageScanner.configuredRouterLedgerPaths(
                        environment: openUsageEnvironment,
                        homeDirectory: FileManager.default.homeDirectoryForCurrentUser
                    )
                    let enabledHomeIdentityKeys: [String: String]
                    if codexCards.isEmpty {
                        let enabledIdentities: Set<String> = isProviderEnabled("codex")
                            ? Set(codexDefaultIdentityKey.map { [$0.lowercased()] } ?? [])
                            : []
                        enabledHomeIdentityKeys = codexHomeIdentityKeys.filter {
                            enabledIdentities.contains($0.value)
                        }
                    } else {
                        let enabledIdentities = enabledCodexIdentityKeys()
                        enabledHomeIdentityKeys = codexHomeIdentityKeys.filter {
                            enabledIdentities.contains($0.value)
                        }
                        // Presence matters here: account cards mean rows positively attributed to a
                        // disabled account are excluded, while no cards keeps legacy unscoped behavior.
                        values["enabledCodexIdentityKeys"] = enabledIdentities.sorted()
                    }
                    values["codexHomeIdentityKeys"] = enabledHomeIdentityKeys
                    values["codexAccountIdentityKeys"] = allCodexRouterAccountIdentityKeys()
                    values["routerAccountIdentityKeys"] = enabledRouterAccountIdentityKeys()
                }
                if enabled.contains(.claude) {
                    values["claudeAccountConfigs"] = claudeRuntimes
                        .filter { isProviderEnabled($0.provider.id) }
                        .compactMap { $0.engineConfig?.values }
                }
                return values
            },
            onGoKeysChanged: onOpenCodeGoKeysChanged,
            // The app and CLI decide whether credential inventory is authorized before catalog
            // construction. An empty preload means "not discovered this pass" and prevents this
            // synchronous descriptor fallback from reading OpenCode credentials while disabled.
            preloadedAccountIdentities: openCodeGoAccountInventory?.identities
                ?? openCodeGoAccountIdentities
                ?? [],
            preloadedAccountInventory: openCodeGoAccountInventory,
            accountInventoryDiscoveryDeferred: openCodeAccountInventoryDeferred
        )
        providers += [
            CursorProvider(),
            RustAntigravityProvider(),
            CapyProvider(),
            CopilotProvider(),
            DevinProvider(),
            FactoryProvider(auth: FactoryAuthStore(environment: openUsageEnvironment),
                            history: .configured(environment: openUsageEnvironment)),
            FreebuffProvider(authStore: FreebuffAuthStore(environment: openUsageEnvironment),
                             customQuotaTransport: FreebuffCustomQuotaTransport(store: customProviderQuotas),
                             receiptLedger: FreebuffReceiptLedger(),
                             defaults: defaults),
            GrokProvider(),
            HermesProvider(),
            MuseProvider(command: MuseUsageCommand(environment: openUsageEnvironment)),
            openCode,
            OpenRouterProvider(),
            ZAIProvider()
        ]
        appendCards(from: providerCards, to: &providers)
        #if QUOTABAR_LOCAL_PROVIDERS
        return providers.map { provider in
            guard let replacement = LocalProviderOverrides.override(provider) else { return provider }
            guard replacement.provider.id == provider.provider.id else {
                AppLog.error(.lifecycle, "Local provider override changed the registered ID for \(provider.provider.id)")
                return provider
            }
            return replacement
        }
        #else
        return providers
        #endif
    }

    /// Slot each JSON-described card into the alphabetical tail that follows Claude, Codex, and Cursor.
    private static func appendCards(from store: ProviderCardStore, to providers: inout [ProviderRuntime]) {
        for recipe in store.recipes() {
            // Reserved IDs already refuse this; an update that ships the same provider wins over the card.
            guard !providers.contains(where: { $0.provider.id == recipe.id }) else {
                AppLog.error(.config, "skipping provider card \(recipe.id): a built-in provider has that ID")
                continue
            }
            let tail = providers.lastIndex { ["claude", "codex", "cursor"].contains(ProviderAccountID.family(of: $0.provider.id)) }
            let index = providers.indices.dropFirst((tail ?? -1) + 1).first {
                providers[$0].provider.displayName.localizedCaseInsensitiveCompare(recipe.name) == .orderedDescending
            }
            providers.insert(
                ProviderCardRuntime(recipe: recipe, keys: store.keyStore(for: recipe)),
                at: index ?? providers.endIndex
            )
        }
    }

    nonisolated static func antigravityCacheIdentityKey() -> String {
        #if QUOTABAR_LOCAL_PROVIDERS
        if let identity = LocalProviderOverrides.cacheIdentityKey(for: "antigravity") {
            return identity
        }
        #endif
        return AntigravityMetric.unresolvedCacheIdentityKey
    }

    static func enabledGatewaySources(
        claudeProviderIDs: [String],
        codexProviderIDs: [String],
        isProviderEnabled: @MainActor (String) -> Bool
    ) -> Set<OpenCodeUsageScanner.GatewaySource> {
        Set(OpenCodeUsageScanner.GatewaySource.allCases.filter { source in
            let providerIDs: [String]
            switch source {
            case .claude: providerIDs = claudeProviderIDs
            case .codex: providerIDs = codexProviderIDs
            case .hermes: providerIDs = ["hermes"]
            case .muse: providerIDs = ["opencode"]
            }
            return providerIDs.contains(where: isProviderEnabled)
        })
    }
}
