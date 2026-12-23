import Foundation

struct ClaudeAccountCard: Equatable, Sendable {
    let id: String
    let identityKey: String
    let organizationID: String
    let displayName: String
    let usesDesktopCredentials: Bool
    let allowsUnattributedPiUsage: Bool
    var historyDirectories: [String] = []
    var historyOnly = false
}

struct CodexAccountCard: Equatable, Sendable {
    let id: String
    let identityKey: String
    /// Preferred auth home for this identity (default source first, else configured).
    let home: String
    /// All unique Codex homes that belong to this identity and should be scanned for session logs.
    let logHomes: [String]
    /// Every home verified to hold this identity's credentials, in preference order. Two homes for
    /// one account can rotate the same OAuth bundle independently, so a dead token in the first must
    /// not hide a usable one in the second.
    var authHomes: [String] = []
    let displayName: String
    let allowsKeychainFallback: Bool
    let allowsUnattributedPiUsage: Bool
    /// When set (2+ router homes, card anchored to the shared `~/.codex`), the scanner re-enables
    /// that shared home with per-file attribution via `session_meta.creator_account_id`, keeping
    /// this account's own rollouts and (for the default-anchored card) unattributed ones.
    var attributionSharedHome: String? = nil
    var keychainAuthHomes: [String] = []
}

struct ProviderAccountDiscovery: Sendable {
    struct FamilyOutcome: Sendable {
        let family: String
        let outcome: DefaultAccountObserver.Outcome
    }

    struct ConfiguredCodexOutcome: Sendable {
        let home: String
        let isOrcaManaged: Bool
        let outcome: DefaultAccountObserver.Outcome
    }

    let families: Set<String>
    let registeredCodexHomes: [String]
    let configuredCodexHomes: [String]
    let defaultOutcomes: [FamilyOutcome]
    let configuredCodexOutcomes: [ConfiguredCodexOutcome]
    let desktopOrganizations: [DesktopOrganization]
    let desktopKeyCache: SafeStorageKeyCache
    let didSkipClaudeDesktopDiscovery: Bool
    let desktopAnchor: String
    let normalizedCodexHomesByAnchor: [String: String]
    let defaultCodexHome: String?
}

struct DesktopOrganization: Sendable {
    let id: String
    let identityKey: String
    let label: String
}

/// The launch-time account pass: read which account is signed in at each family's known homes,
/// reconcile the account registry, and expose the per-card identity map that guards snapshot caches.
@MainActor
struct ProviderAccountAssembly {
    let identityKeysByCard: [String: String]
    var desktopKeyCache: SafeStorageKeyCache = SafeStorageKeyCache()
    var defaultCodexHome: String? = nil
    var claudeCards: [ClaudeAccountCard] = []
    var codexCards: [CodexAccountCard] = []

    static func make(
        defaults: UserDefaults = .standard,
        waitsForLoginShell: Bool,
        registeredCodexHomes: [String]? = nil
    ) -> ProviderAccountAssembly {
        let registeredHomes = registeredCodexHomes
            ?? CodexAccountRegistrationStore(defaults: defaults).registeredHomes
        let discovery = scanForLaunch(
            waitsForLoginShell: waitsForLoginShell,
            rawRegisteredCodexHomes: registeredHomes
        )
        return make(
            observer: DefaultAccountObserver(),
            accountsStore: ProviderAccountsStore(defaults: defaults),
            precomputedDiscovery: discovery
        )
    }

    /// `requestedFamilies` narrows the pass to the account families a one-shot caller will
    /// actually fold (the scan worker). It only ever intersects the cold-shell pass above —
    /// narrowing can skip a family's credential reads, never widen past the shell-facts rule.
    /// `nil` keeps the launch pass whole, as the app and CLI need it.
    nonisolated static func scanForLaunch(
        waitsForLoginShell: Bool,
        rawRegisteredCodexHomes: [String],
        discoverClaudeDesktopOrganizations: Bool = true,
        forceClaudeAccountDiscovery: Bool = false,
        requestedFamilies: Set<String>? = nil,
        observer: DefaultAccountObserver = DefaultAccountObserver()
    ) -> ProviderAccountDiscovery {
        let homeDirectory = observer.homeDirectory()
        let shellFactsReadable = !waitsForLoginShell
            || LoginShellEnvironment.shared.capturedSuccessfully
            || ShellEnvironmentSnapshotStore.launchSnapshot != nil
        // Router-home discovery reads shell-only env keys (the router state dirs are not pinned
        // by the shell-environment snapshot), so looking for CodexRouter homes on behalf of a
        // pass that will not observe Codex would spawn a login-shell capture — and list the
        // router accounts directory — in every short-lived child for nothing.
        let routerHomes = requestedFamilies?.contains("codex") == false
            ? []
            : discoveredCodexRouterChatGPTHomes(
                environment: observer.environment,
                homeDirectory: homeDirectory
            )
        var seenRegisteredHomes: Set<String> = []
        let registeredHomes = rawRegisteredCodexHomes.compactMap {
            CodexAccountRegistrationStore.normalizedHome($0, homeDirectory: homeDirectory)
        }.filter { seenRegisteredHomes.insert($0).inserted }
        let shellFamilies = familiesForAccountPass(
            shellFactsReadable: shellFactsReadable,
            processEnvironment: ProcessInfo.processInfo.environment,
            registeredCodexHomes: registeredHomes,
            hasRouterChatGPTHomes: !routerHomes.isEmpty,
            forceClaudeAccountDiscovery: forceClaudeAccountDiscovery
        )
        if shellFamilies.count < ProviderAccountID.families.count {
            AppLog.info(.config, "account identity read skipped for \(ProviderAccountID.families.subtracting(shellFamilies).sorted().joined(separator: ", ")): login shell cold and no shell-environment snapshot exists yet")
        }
        let families = requestedFamilies.map { shellFamilies.intersection($0) } ?? shellFamilies
        return scan(
            observer: observer,
            families: families,
            registeredCodexHomes: registeredHomes,
            discoverClaudeDesktopOrganizations: discoverClaudeDesktopOrganizations,
            discoveredRouterHomes: routerHomes
        )
    }

    /// Select the account families that can be read before the login-shell environment is ready.
    /// App-registered Codex homes and an explicit process-level `OPENUSAGE_CODEX_HOMES` override do
    /// not depend on shell capture, so keeping Codex in this pass prevents a cold/failed capture from
    /// hiding an account the user deliberately registered.
    nonisolated static func familiesForAccountPass(
        shellFactsReadable: Bool,
        processEnvironment: [String: String],
        registeredCodexHomes: [String],
        hasRouterChatGPTHomes: Bool = false,
        forceClaudeAccountDiscovery: Bool = false
    ) -> Set<String> {
        guard !shellFactsReadable else { return ProviderAccountID.families }
        let homeOverrideKeys = ["claude": "CLAUDE_CONFIG_DIR", "codex": "CODEX_HOME"]
        var families = Set(ProviderAccountID.families.filter { family in
            if family == "codex",
               !registeredCodexHomes.isEmpty
                || processEnvironment["OPENUSAGE_CODEX_HOMES"]?.nilIfEmpty != nil
                || hasRouterChatGPTHomes
            {
                return true
            }
            guard let key = homeOverrideKeys[family] else { return false }
            return processEnvironment[key]?.nilIfEmpty != nil
        })
        if forceClaudeAccountDiscovery { families.insert("claude") }
        return families
    }

    nonisolated static func scan(
        observer: DefaultAccountObserver,
        families: Set<String>,
        registeredCodexHomes: [String] = [],
        desktop: ClaudeDesktopAuthStore? = nil,
        discoverClaudeDesktopOrganizations: Bool = true,
        listDesktopOrganizationDirectories: @escaping @Sendable (URL) -> [String] = { root in
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            return urls.compactMap { url in
                guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink != true
                else { return nil }
                return url.lastPathComponent
            }
        },
        discoveredRouterHomes: [String]? = nil
    ) -> ProviderAccountDiscovery {
        let homeDirectory = observer.homeDirectory()
        var seenRegisteredHomes: Set<String> = []
        let registeredHomes = registeredCodexHomes.compactMap {
            CodexAccountRegistrationStore.normalizedHome($0, homeDirectory: homeDirectory)
        }.filter { seenRegisteredHomes.insert($0).inserted }
        let defaultOutcomes: [ProviderAccountDiscovery.FamilyOutcome] = [
            families.contains("claude")
                ? .init(family: "claude", outcome: observer.observeClaude())
                : nil,
            families.contains("codex")
                ? .init(family: "codex", outcome: observer.observeCodex())
                : nil,
        ].compactMap { $0 }

        // Router homes only ever feed Codex's configured-home pass below; discovering them for
        // a pass that excludes Codex would read shell-only router env keys (and list the router
        // accounts directory) for results nothing consumes.
        let routerHomes = families.contains("codex")
            ? (discoveredRouterHomes ?? discoveredCodexRouterChatGPTHomes(
                environment: observer.environment,
                homeDirectory: homeDirectory
            ))
            : []
        let configuredHomes = families.contains("codex")
            ? configuredCodexHomes(
                environment: observer.environment,
                registeredHomes: registeredHomes,
                homeDirectory: homeDirectory,
                discoveredRouterHomes: routerHomes
            )
            : []
        let orderedHomes = configuredHomes.filter {
            !isOrcaManagedCodexHome($0, environment: observer.environment)
        } + configuredHomes.filter {
            isOrcaManagedCodexHome($0, environment: observer.environment)
        }
        let configuredOutcomes = orderedHomes.map { home in
            ProviderAccountDiscovery.ConfiguredCodexOutcome(
                home: home,
                isOrcaManaged: isOrcaManagedCodexHome(home, environment: observer.environment),
                outcome: observer.observeCodex(home: home, allowScopedKeychain: registeredHomes.contains(home))
            )
        }

        let defaultClaudeIdentity = defaultOutcomes.first(where: { $0.family == "claude" }).flatMap {
            if case .resolved(let key, _, _) = $0.outcome { return key }
            return nil
        }
        var desktopOrganizations: [DesktopOrganization] = []
        let desktopStore = desktop ?? ClaudeDesktopAuthStore(
            files: observer.files, homeDirectory: observer.homeDirectory
        )
        if discoverClaudeDesktopOrganizations,
           families.contains("claude"), defaultClaudeIdentity?.contains("|") != false {
            desktopOrganizations = discoverDesktopOrganizations(
                desktop: desktopStore,
                cliIdentity: defaultClaudeIdentity,
                listDirectories: listDesktopOrganizationDirectories
            )
        }
        let codexAnchors = defaultOutcomes.compactMap { item -> String? in
            guard item.family == "codex",
                  case .resolved(_, _, let anchor) = item.outcome
            else { return nil }
            return anchor
        } + configuredOutcomes.compactMap { item -> String? in
            guard case .resolved(_, _, let anchor) = item.outcome else { return nil }
            return anchor
        }
        var normalizedCodexHomesByAnchor: [String: String] = [:]
        for anchor in codexAnchors where normalizedCodexHomesByAnchor[anchor] == nil {
            if let normalized = CodexAccountRegistrationStore.normalizedHome(
                anchor, homeDirectory: homeDirectory
            ) {
                normalizedCodexHomesByAnchor[anchor] = normalized
            }
        }
        let defaultCodexHome = CodexAccountRegistrationStore.normalizedHome(
            homeDirectory.appendingPathComponent(".codex").path,
            homeDirectory: homeDirectory
        )
        return ProviderAccountDiscovery(
            families: families,
            registeredCodexHomes: registeredHomes,
            configuredCodexHomes: configuredHomes,
            defaultOutcomes: defaultOutcomes,
            configuredCodexOutcomes: configuredOutcomes,
            desktopOrganizations: desktopOrganizations,
            desktopKeyCache: desktopStore.keyCache,
            didSkipClaudeDesktopDiscovery: !families.contains("claude") || !discoverClaudeDesktopOrganizations,
            desktopAnchor: desktopStore.homeDirectory()
                .appendingPathComponent("Library/Application Support/Claude").path,
            normalizedCodexHomesByAnchor: normalizedCodexHomesByAnchor,
            defaultCodexHome: defaultCodexHome
        )
    }

    static func make(
        observer: DefaultAccountObserver,
        accountsStore: ProviderAccountsStore,
        families: Set<String> = ProviderAccountID.families,
        registeredCodexHomes: [String] = [],
        desktop: ClaudeDesktopAuthStore? = nil,
        listDesktopOrganizationDirectories: @escaping @Sendable (URL) -> [String] = { root in
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            return urls.compactMap { url in
                guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink != true
                else { return nil }
                return url.lastPathComponent
            }
        },
        precomputedDiscovery: ProviderAccountDiscovery? = nil
    ) -> ProviderAccountAssembly {
        let discovery = precomputedDiscovery ?? scan(
            observer: observer,
            families: families,
            registeredCodexHomes: registeredCodexHomes,
            desktop: desktop,
            listDesktopOrganizationDirectories: listDesktopOrganizationDirectories
        )
        let outcomes = discovery.defaultOutcomes.map { (family: $0.family, outcome: $0.outcome) }
        var identityKeys: [String: String] = [:]
        var observations: [ProviderAccountsStore.Observation] = []

        for (family, outcome) in outcomes {
            switch outcome {
            case .resolved(let identityKey, let label, let anchor):
                identityKeys[family] = identityKey
                observations.append(ProviderAccountsStore.Observation(
                    family: family,
                    identityKey: identityKey,
                    label: label,
                    sources: [ProviderAccountSource(kind: .defaultHome, anchor: anchor, holdsDefaultSource: true)]
                ))
                AppLog.info(.config, "accounts: \(family) default identity resolved (\(ProviderAccountID.make(family: family, identityKey: identityKey)))")
            case .unresolved(let reason):
                AppLog.info(.config, "accounts: \(family) default identity unresolved — \(reason)")
            case .absent:
                AppLog.debug(.config, "accounts: \(family) has no default login")
            }
        }

        let configuredCodexHomes = discovery.configuredCodexHomes
        // Resolve ordinary QuotaBar homes first. If an old registration or an inherited explicit
        // list also names an Orca home carrying the same OAuth identity, the Orca source must not be
        // appended to the ordinary card's logHomes. This ordering makes the rule independent of
        // registration/list order and prevents the two roots from becoming one accounting source.
        for configuredHome in discovery.configuredCodexOutcomes {
            let home = configuredHome.home
            let isOrcaManagedHome = configuredHome.isOrcaManaged
            switch configuredHome.outcome {
            case .resolved(let identityKey, let label, let anchor):
                if isOrcaManagedHome,
                   observations.contains(where: {
                       $0.family == "codex" && $0.identityKey == identityKey
                   })
                {
                    AppLog.info(.config, "accounts: ignored Orca Codex home for an identity already bound to an earlier source")
                    continue
                }
                let source = ProviderAccountSource(
                    kind: .configuredHome,
                    anchor: anchor,
                    holdsDefaultSource: false
                )
                if let index = observations.firstIndex(where: {
                    $0.family == "codex" && $0.identityKey == identityKey
                }) {
                    if !observations[index].sources.contains(source) {
                        observations[index].sources.append(source)
                    }
                    if observations[index].label == nil { observations[index].label = label }
                } else {
                    observations.append(ProviderAccountsStore.Observation(
                        family: "codex", identityKey: identityKey, label: label, sources: [source]
                    ))
                }
                AppLog.info(.config, "accounts: codex configured home resolved (\(ProviderAccountID.make(family: "codex", identityKey: identityKey)))")
            case .unresolved(let reason):
                AppLog.warn(.config, "accounts: configured Codex home \(home) is unattributed — \(reason)")
            case .absent:
                AppLog.debug(.config, "accounts: configured Codex home \(home) has no login")
            }
        }

        let desktopOrganizations = discovery.desktopOrganizations
        for organization in desktopOrganizations {
            let source = ProviderAccountSource(
                kind: .defaultHome, anchor: discovery.desktopAnchor, holdsDefaultSource: false
            )
            if let index = observations.firstIndex(where: {
                $0.family == "claude" && $0.identityKey == organization.identityKey
            }) {
                observations[index].sources.append(source)
            } else {
                observations.append(ProviderAccountsStore.Observation(
                    family: "claude", identityKey: organization.identityKey,
                    label: organization.label, sources: [source]
                ))
            }
        }

        let defaultClaudeIdentity = identityKeys["claude"]
        var customClaudeFolders: [String: [String]] = [:]
        if discovery.families.contains("claude") {
            do {
                let configuration = ClaudeHistorySources(file: observer.homeDirectory()
                    .appendingPathComponent(".quotabar/claude-history.json"))
                for folder in try configuration.registeredDirectories() {
                    guard case let .resolved(identity, label, anchor) = observer.observeClaudeHistory(at: folder.directory),
                          identity == folder.identity else {
                        AppLog.warn(.config, "A Claude history folder could not be matched to its registered account.")
                        continue
                    }
                    customClaudeFolders[identity, default: []].append(anchor)
                    let source = ProviderAccountSource(kind: .configuredHome, anchor: anchor,
                                                       holdsDefaultSource: false)
                    if let index = observations.firstIndex(where: { $0.family == "claude" && $0.identityKey == identity }) {
                        observations[index].sources.append(source)
                    } else {
                        observations.append(.init(family: "claude", identityKey: identity, label: label, sources: [source]))
                    }
                }
            } catch {
                AppLog.warn(.config, "Unable to load Claude history folders: \(error.localizedDescription)")
            }
        }
        let records = accountsStore.reconcile(with: observations)

        // A folder with its own private logs never shared the default CLI or pi session roots.
        let allowsUnattributedClaudeUsage = records.count { $0.countsAsClaudeLogin } == 1
        var claudeCards: [ClaudeAccountCard] = []
        if let defaultIdentity = defaultClaudeIdentity,
           let organization = defaultIdentity.split(separator: "|").last,
           defaultIdentity.contains("|"),
           let record = records.first(where: {
               $0.family == "claude" && $0.identityKey == defaultIdentity && !$0.removedTombstone
           })
        {
            let label = outcomes.first(where: { $0.family == "claude" }).flatMap { outcome -> String? in
                guard case .resolved(_, let value, _) = outcome.outcome else { return nil }
                return organizationLabel(value)
            } ?? "Organization"
            claudeCards.append(ClaudeAccountCard(
                id: record.id, identityKey: defaultIdentity, organizationID: String(organization),
                displayName: "Claude — \(label)", usesDesktopCredentials: false,
                allowsUnattributedPiUsage: allowsUnattributedClaudeUsage
            ))
            identityKeys.removeValue(forKey: "claude")
            identityKeys[record.id] = defaultIdentity
        }
        for organization in desktopOrganizations where organization.identityKey != defaultClaudeIdentity {
            guard let record = records.first(where: {
                $0.family == "claude" && $0.identityKey == organization.identityKey && !$0.removedTombstone
            }) else { continue }
            let cardID = record.id
            guard !claudeCards.contains(where: { $0.id == cardID }) else { continue }
            claudeCards.append(ClaudeAccountCard(
                id: cardID, identityKey: organization.identityKey, organizationID: organization.id,
                displayName: "Claude — \(organizationLabel(record.label) ?? organization.label)",
                usesDesktopCredentials: true, allowsUnattributedPiUsage: allowsUnattributedClaudeUsage
            ))
            identityKeys[cardID] = organization.identityKey
        }
        for (identity, directories) in customClaudeFolders.sorted(by: { $0.key < $1.key }) {
            if let index = claudeCards.firstIndex(where: { $0.identityKey == identity }) {
                claudeCards[index].historyDirectories = directories
                continue
            }
            guard let record = records.first(where: {
                $0.family == "claude" && $0.identityKey == identity && !$0.removedTombstone
            }), let organization = identity.split(separator: "|").last else { continue }
            claudeCards.append(ClaudeAccountCard(
                id: record.id, identityKey: identity, organizationID: String(organization),
                displayName: "Claude — \(organizationLabel(record.label) ?? "Local History")",
                usesDesktopCredentials: false, allowsUnattributedPiUsage: false,
                historyDirectories: directories, historyOnly: true
            ))
            identityKeys[record.id] = identity
        }

        var codexCards: [CodexAccountCard] = []
        if !configuredCodexHomes.isEmpty {
            var observedCodex = observations.filter { $0.family == "codex" }
            for item in discovery.configuredCodexOutcomes where discovery.registeredCodexHomes.contains(item.home) {
                if case .resolved = item.outcome { continue }
                let matching = records.filter { record in
                    record.family == "codex" && !record.removedTombstone && record.sources.contains {
                        $0.kind == .configuredHome && $0.anchor == item.home
                    }
                }
                guard matching.count == 1, let record = matching.first else { continue }
                let source = ProviderAccountSource(kind: .configuredHome, anchor: item.home, holdsDefaultSource: false)
                if let index = observedCodex.firstIndex(where: { $0.identityKey == record.identityKey }) {
                    if !observedCodex[index].sources.contains(source) { observedCodex[index].sources.append(source) }
                } else {
                    observedCodex.append(.init(family: "codex", identityKey: record.identityKey, label: record.label, sources: [source]))
                }
            }
            let allowsUnattributedPiUsage = records.count {
                $0.family == "codex" && !$0.removedTombstone
            } == 1
            let routerAccountHomeCount = observedCodex.reduce(into: Set<String>()) { seen, observation in
                for entry in observation.sources {
                    guard let anchor = entry.anchor?.nilIfEmpty,
                          anchor.contains("codex-router/chatgpt-accounts")
                    else { continue }
                    seen.insert(discovery.normalizedCodexHomesByAnchor[anchor] ?? anchor)
                }
            }.count
            let defaultCodexHome = discovery.defaultCodexHome
            for observation in observedCodex {
                guard let record = records.first(where: {
                    $0.family == "codex" && $0.identityKey == observation.identityKey && !$0.removedTombstone
                }) else { continue }
                guard !codexCards.contains(where: { $0.id == record.id }) else { continue }
                // Prefer the per-account CodexRouter home for auth when the pool owns credentials.
                let preferredSource = observation.sources.first(where: {
                    ($0.anchor ?? "").contains("codex-router/chatgpt-accounts")
                })
                    ?? observation.sources.first(where: \.holdsDefaultSource)
                    ?? observation.sources.first(where: { $0.kind == .configuredHome })
                guard let source = preferredSource, let home = source.anchor?.nilIfEmpty else { continue }
                var seenLogHomes = Set<String>()
                let defaultAnchored = observation.sources.contains(where: \.holdsDefaultSource)
                let logHomes = observation.sources.compactMap { entry -> String? in
                    guard let anchor = entry.anchor?.nilIfEmpty else { return nil }
                    return discovery.normalizedCodexHomesByAnchor[anchor]
                        ?? (discovery.registeredCodexHomes.contains(anchor) ? anchor : nil)
                }.filter { candidate in
                    // With 2+ router account homes, shared ~/.codex mixes both accounts' rollouts.
                    // The default-anchored card keeps it anyway: the scanner re-filters by
                    // `session_meta.creator_account_id`, so each file lands on its own account only.
                    // Managed cards keep the exclusion — they have no unattributed right to the
                    // shared tree and must not double-count it.
                    if routerAccountHomeCount >= 2,
                       let defaultCodexHome,
                       candidate == defaultCodexHome {
                        return defaultAnchored
                    }
                    return seenLogHomes.insert(candidate).inserted
                }
                var seenAuthHomes = Set<String>()
                let authHomes = ([home] + observation.sources.compactMap { entry -> String? in
                    guard let anchor = entry.anchor?.nilIfEmpty else { return nil }
                    return discovery.normalizedCodexHomesByAnchor[anchor]
                        ?? CodexAccountRegistrationStore.normalizedHome(
                            anchor,
                            homeDirectory: FileManager.default.homeDirectoryForCurrentUser
                        )
                }).filter { seenAuthHomes.insert($0).inserted }
                let label = observation.label?.nilIfEmpty ?? record.label?.nilIfEmpty
                let attributionSharedHome = (defaultAnchored && routerAccountHomeCount >= 2
                    && defaultCodexHome.map(logHomes.contains) == true)
                    ? defaultCodexHome
                    : nil
                codexCards.append(CodexAccountCard(
                    id: record.id,
                    identityKey: observation.identityKey,
                    home: home,
                    logHomes: logHomes.isEmpty ? [home] : logHomes,
                    authHomes: authHomes,
                    displayName: label.map { "Codex — \($0)" } ?? "Codex — \(record.id == "codex" ? "Account" : String(record.id.suffix(8)))",
                    allowsKeychainFallback: source.holdsDefaultSource,
                    allowsUnattributedPiUsage: allowsUnattributedPiUsage,
                    attributionSharedHome: attributionSharedHome,
                    keychainAuthHomes: authHomes.filter { discovery.registeredCodexHomes.contains($0) }
                ))
            }
            if !codexCards.isEmpty {
                identityKeys.removeValue(forKey: "codex")
                for card in codexCards { identityKeys[card.id] = card.identityKey }
            }
        }

        let defaultCodexHome: String? = discovery.defaultOutcomes.first(where: { $0.family == "codex" }).flatMap {
            guard case .resolved(_, _, let anchor) = $0.outcome else { return nil }
            return discovery.normalizedCodexHomesByAnchor[anchor]
        }
        return ProviderAccountAssembly(
            identityKeysByCard: identityKeys,
            desktopKeyCache: discovery.desktopKeyCache,
            defaultCodexHome: defaultCodexHome,
            claudeCards: claudeCards,
            codexCards: codexCards
        )
    }

    /// Additional Codex homes are deliberately explicit. Registered homes are persisted by the app;
    /// `OPENUSAGE_CODEX_HOMES` remains supported for scripts, harnesses, and existing setups. Orca
    /// homes are not implicitly attached: Orca maintains a runtime bridge and a backfilled copy of
    /// `~/.codex`, so auto-discovery would silently merge another application's rollouts into the
    /// default card. Callers that intentionally want an Orca home must pass it explicitly. All
    /// sources share one path normalizer so slash/tilde/symlink spellings cannot duplicate a source.
    nonisolated static func configuredCodexHomes(
        environment: EnvironmentReading,
        registeredHomes: [String] = [],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        discoveredOrcaHomes: [String] = [],
        discoveredRouterHomes: [String] = []
    ) -> [String] {
        var seen: Set<String> = []
        var rawHomes = registeredHomes
        if let raw = environment.value(for: "OPENUSAGE_CODEX_HOMES")?.nilIfEmpty {
            rawHomes.append(contentsOf: raw.split(whereSeparator: { $0 == "," || $0 == "\n" }).map(String.init))
        }
        // CodexRouter subscription profiles are first-class Codex homes (auth + optional
        // sessions). Auto-discover them so both pool accounts keep separate QuotaBar cards
        // when the router owns credentials under chatgpt-accounts/*/.
        rawHomes.append(contentsOf: discoveredRouterHomes)
        rawHomes.append(contentsOf: discoveredOrcaHomes)
        return rawHomes.compactMap {
            CodexAccountRegistrationStore.normalizedHome($0, homeDirectory: homeDirectory)
        }
        .filter { seen.insert($0).inserted }
    }

    nonisolated private static func isOrcaManagedCodexHome(
        _ home: String,
        environment: EnvironmentReading
    ) -> Bool {
        OrcaCodexHomeBoundary.isManaged(
            home,
            orcaUserDataPath: environment.value(for: "ORCA_USER_DATA_PATH")?.nilIfEmpty
        )
    }

    /// Find authenticated Orca-managed Codex homes for an explicit opt-in flow: account-scoped
    /// `~/Library/Application Support/orca/codex-accounts/*/home` directories plus Orca's runtime
    /// bridge `~/Library/Application Support/orca/codex-runtime-home/home`. The normal QuotaBar
    /// account pass deliberately does not call this helper because Orca backfills copies of the
    /// default history and matching OAuth ids are not a safe source boundary.
    static func discoveredOrcaCodexHomes(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        listDirectory: @escaping (URL) -> [URL] = { root in
            (try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
        }
    ) -> [String] {
        let orcaRoot = homeDirectory
            .appendingPathComponent("Library/Application Support/orca", isDirectory: true)
        let accountsRoot = orcaRoot
            .appendingPathComponent("codex-accounts", isDirectory: true)
        let runtimeHome = orcaRoot
            .appendingPathComponent("codex-runtime-home/home", isDirectory: true)

        var homes: [String] = []
        var seen: Set<String> = []
        var candidates: [URL] = []
        if fileExists(accountsRoot.path) {
            candidates.append(contentsOf: listDirectory(accountsRoot).map {
                $0.appendingPathComponent("home", isDirectory: true)
            })
        }
        candidates.append(runtimeHome)

        for home in candidates {
            let auth = home.appendingPathComponent("auth.json")
            guard fileExists(auth.path),
                  let normalized = CodexAccountRegistrationStore.normalizedHome(
                      home.path, homeDirectory: homeDirectory
                  ),
                  seen.insert(normalized).inserted
            else { continue }
            homes.append(normalized)
        }
        return homes
    }

    /// Find CodexRouter-managed ChatGPT subscription homes:
    /// `~/.codex/codex-router/chatgpt-accounts/*/auth.json` (and env overrides for the router state
    /// dir). Unlike Orca, these homes are the router's authoritative per-account auth boundary and
    /// must be auto-discovered so QuotaBar keeps a card + meters for every pool account.
    nonisolated static func discoveredCodexRouterChatGPTHomes(
        environment: EnvironmentReading = QuotaBarEnvironmentReader(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        listDirectory: @escaping (URL) -> [URL] = { root in
            (try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
        }
    ) -> [String] {
        var roots: [URL] = []
        if let override = environment.value(for: "MODEL_ROUTER_CHATGPT_ACCOUNT_HOMES")?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            roots.append(URL(fileURLWithPath: override, isDirectory: true))
        }
        for key in ["CODEX_ROUTER_STATE_DIR", "MODEL_ROUTER_STATE_DIR"] {
            if let state = environment.value(for: key)?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                roots.append(
                    URL(fileURLWithPath: state, isDirectory: true)
                        .appendingPathComponent("chatgpt-accounts", isDirectory: true)
                )
            }
        }
        roots.append(
            homeDirectory
                .appendingPathComponent(".codex/codex-router/chatgpt-accounts", isDirectory: true)
        )

        var homes: [String] = []
        var seen: Set<String> = []
        for accountsRoot in roots {
            guard fileExists(accountsRoot.path) else { continue }
            for accountDir in listDirectory(accountsRoot) {
                // Pool opaque ids look like acct_<base64url>; skip AppleDouble noise.
                let name = accountDir.lastPathComponent
                if name.hasPrefix("._") { continue }
                let auth = accountDir.appendingPathComponent("auth.json")
                guard fileExists(auth.path),
                      let normalized = CodexAccountRegistrationStore.normalizedHome(
                          accountDir.path, homeDirectory: homeDirectory
                      ),
                      seen.insert(normalized).inserted
                else { continue }
                homes.append(normalized)
            }
        }
        return homes
    }


    private static func organizationLabel(_ value: String?) -> String? {
        guard let value, let opening = value.lastIndex(of: "("), value.last == ")" else { return value }
        return String(value[value.index(after: opening)..<value.index(before: value.endIndex)])
    }

    nonisolated private static func discoverDesktopOrganizations(
        desktop: ClaudeDesktopAuthStore,
        cliIdentity: String?,
        listDirectories: @Sendable (URL) -> [String]
    ) -> [DesktopOrganization] {
        guard let user = desktop.lastKnownAccountUUID() else { return [] }

        let root = desktop.homeDirectory().appendingPathComponent("Library/Application Support/Claude")
        let memberships = Set(["claude-code-sessions", "local-agent-mode-sessions"].flatMap { directory in
            listDirectories(root.appendingPathComponent(directory).appendingPathComponent(user))
                .compactMap { UUID(uuidString: $0)?.uuidString.lowercased() }
        })
        let cliOrganization = cliIdentity.flatMap { identity -> String? in
            let parts = identity.split(separator: "|")
            guard parts.count == 2,
                  String(parts[0]).caseInsensitiveCompare(user) == .orderedSame
            else { return nil }
            return String(parts[1]).lowercased()
        }
        let candidates = memberships.union(cliOrganization.map { [$0] } ?? [])
        let loaded = desktop.loadOrganizations(
            candidates,
            allowInteraction: false,
            expectedAccountUUID: user
        )
        let activeOrganization = loaded.activeOrganization
        let organizations = memberships
            .union(activeOrganization.map { [$0] } ?? [])
            .union(cliOrganization.map { [$0] } ?? [])

        return organizations.sorted { lhs, rhs in
            if lhs == rhs { return false }
            return lhs == activeOrganization ? true : rhs == activeOrganization ? false : lhs < rhs
        }.compactMap { organization in
            guard let result = loaded.credentialsByOrganization[organization] else { return nil }
            guard result.status == .available || result.status == .permissionRequired else { return nil }
            let plan = result.oauth?.subscriptionType?.lowercased()
            let label = plan.map { ["max", "pro", "free"].contains($0) } == true ? "Personal"
                : plan?.capitalized ?? "Organization \(organization.prefix(8))"
            return DesktopOrganization(id: organization, identityKey: "\(user)|\(organization)", label: label)
        }
    }
}
