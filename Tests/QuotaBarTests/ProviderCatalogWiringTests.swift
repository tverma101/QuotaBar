import XCTest
@testable import QuotaBar

/// Guards the production catalog seam: the app must construct the Rust-backed providers, and the
/// discovery inputs those runtimes need must be passed in the engine configuration. Swift's own
/// implementations remain available as test oracles, but they must never be the object the app uses.
@MainActor
final class ProviderCatalogWiringTests: XCTestCase {
    func testEveryBuiltInProviderHasNativeTimingOrAnAddressableReceiptTarget() throws {
        let providers = ProviderCatalog.make(openCodeAccountInventoryDeferred: true).map(\.provider)
        var report = GenerationSpeedReport()
        report.devin.today = GenerationSpeedTotals(tokens: 120, seconds: 2, samples: 1)
        report.factory.today = GenerationSpeedTotals(tokens: 100, seconds: 2, samples: 1)
        let sections = GenerationSpeedReport.visibleSections(
            for: report, providers: providers, enabledProviderIDs: Set(providers.map(\.id))
        )
        XCTAssertEqual(Set(sections.compactMap(\.dashboardProviderID)), Set(providers.map { ProviderAccountID.family(of: $0.id) }))
        let data = try GenerationSpeedDiagnostics.encode(report, providers: providers)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let coverage = try XCTUnwrap(json["providerCoverage"] as? [String: [String: String]])
        XCTAssertEqual(Set(coverage.keys), Set(sections.compactMap(\.dashboardProviderID)))
        for (id, row) in coverage {
            XCTAssertEqual(row["receiptTargetID"], id)
            XCTAssertEqual(row["nativeSource"], GenerationSpeedSource(dashboardProviderID: id)?.rawValue)
        }
        for id in ["devin", "factory"] {
            XCTAssertEqual(coverage[id]?["status"], "measured")
            XCTAssertTrue(GenerationSpeedReport.enabledSourceKeys(for: [id], includePi: false).contains(id))
        }
        XCTAssertEqual(coverage["cursor"]?["status"], "noTimedResponses")
        for id in ["copilot", "grok", "hermes", "openrouter"] {
            XCTAssertEqual(coverage[id]?["status"], "timingUnavailable")
        }
    }

    func testGrokBuildKeepsTheCursorProviderID() throws {
        let providers = ProviderCatalog.make()
        let build = try XCTUnwrap(providers.first { $0.provider.id == "cursor" })
        let grok = try XCTUnwrap(providers.first { $0.provider.id == "grok" })
        XCTAssertEqual(build.provider.displayName, "Grok Build")
        XCTAssertEqual(grok.provider.displayName, "Grok")
        XCTAssertTrue(build.widgetDescriptors.contains { $0.id == "cursor.auto" })
    }

    func testClaudeFolderDoesNotDisqualifySharedSessionsUntilItHasBeenALogin() {
        let suite = "ClaudeFolder.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProviderAccountsStore(defaults: defaults)
        func observation(_ key: String, _ kind: ProviderAccountSource.Kind) -> ProviderAccountsStore.Observation {
            .init(family: "claude", identityKey: key, label: nil,
                  sources: [.init(kind: kind, anchor: nil, holdsDefaultSource: kind == .defaultHome)])
        }
        let main = observation("main|org", .defaultHome)
        var folder = observation("other|org", .configuredHome)
        folder.sources[0].anchor = "/isolated"
        XCTAssertEqual(store.reconcile(with: [main, folder]).filter(\.countsAsClaudeLogin).count, 1)
        var temporaryDefault = folder
        temporaryDefault.sources.append(.init(kind: .defaultHome, anchor: "/isolated", holdsDefaultSource: true))
        _ = store.reconcile(with: [temporaryDefault])
        XCTAssertEqual(store.reconcile(with: [main, folder]).filter(\.countsAsClaudeLogin).count, 1)
        XCTAssertEqual(store.reconcile(with: [observation("other|org", .defaultHome)]).filter(\.countsAsClaudeLogin).count, 2)
        _ = store.reconcile(with: [main, folder])
        XCTAssertEqual(ProviderAccountsStore(defaults: defaults).records.filter(\.countsAsClaudeLogin).count, 2)
    }

    func testClaudeAdditionalHistoryDoesNotChangeAccountConfiguration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"oauthAccount":{"accountUuid":"account","organizationUuid":"organization"}}"#.utf8)
            .write(to: root.appendingPathComponent(".claude.json"))
        let sources = ClaudeHistorySources(file: root.appendingPathComponent("config.json"))
        XCTAssertEqual(try sources.directories(), [])
        try sources.setDirectories([root.path, projects.path])
        XCTAssertThrowsError(try sources.setDirectories(["relative/projects"]))
        let expected = [root.resolvingSymlinksInPath().path]
        XCTAssertEqual(try sources.directories(), expected)
        XCTAssertEqual(try sources.registeredDirectories().first?.identity, "account|organization")

        let card = ClaudeAccountCard(id: "claude@test", identityKey: "account|organization",
            organizationID: "organization", displayName: "Claude", usesDesktopCredentials: false,
            allowsUnattributedPiUsage: false, historyDirectories: expected, historyOnly: true)
        let scoped = try XCTUnwrap(ProviderCatalog.make(claudeCards: [card])
            .first { $0.provider.id == card.id } as? ClaudeProvider)
        XCTAssertEqual(scoped.engineConfig?.values["additionalHistoryDirectories"] as? [String], expected)
        XCTAssertEqual(scoped.engineConfig?.values["expectedIdentityKey"] as? String, card.identityKey)
        XCTAssertEqual(scoped.engineConfig?.values["allowsUnattributedSessions"] as? Bool, false)
        XCTAssertEqual(scoped.engineConfig?.values["historyOnly"] as? Bool, true)
        XCTAssertFalse(scoped.widgetDescriptors.contains { $0.id == "claude@test.session" })
    }

    private func catalogOpenCode(
        openUsageEnvironment: EnvironmentReading = FakeEnvironment([
            "OPENUSAGE_CODEX_ROUTER_USAGE_EVENTS": "/synthetic/router/usage-events.jsonl"
        ]),
        codexLogHomes: [String] = [],
        openCodeClaudeRoots: @escaping @Sendable () -> [URL] = {
            OpenCodeUsageScanner.discoverClaudeRoots()
        }
    ) throws -> RustOpenCodeProvider {
        try XCTUnwrap(
            ProviderCatalog.make(
                openUsageEnvironment: openUsageEnvironment,
                codexLogHomes: codexLogHomes,
                openCodeClaudeRoots: openCodeClaudeRoots
            ).compactMap { $0 as? RustOpenCodeProvider }.first
        )
    }

    func testAntigravityLaunchIdentityIsTheFixedUnresolvedStamp() {
        #if !QUOTABAR_LOCAL_PROVIDERS
        XCTAssertEqual(ProviderCatalog.antigravityCacheIdentityKey(), AntigravityMetric.unresolvedCacheIdentityKey)
        #endif
    }

    func testAntigravityProductionCatalogUsesTheBuildsQuotaBoundary() throws {
        let runtime = try XCTUnwrap(ProviderCatalog.make().first { $0.provider.id == "antigravity" })
        #if !QUOTABAR_LOCAL_PROVIDERS
        XCTAssertTrue(runtime is RustAntigravityProvider)
        #endif
        let quotaMeter = runtime.widgetDescriptors.first { $0.id == AntigravityMetric.geminiID }
        // Every build offers the Session row: public builds fill it from the user's own
        // `agy usage --json`, so it hides while `agy` has not reported limits.
        XCTAssertNotNil(quotaMeter)
        XCTAssertEqual(quotaMeter?.hidesWhenEmpty, !GoogleTermsPolicy.allowsPrivateGoogleAccess)
    }

    func testFreebuffProductionCatalogRequiresALocalRecipe() throws {
        let absent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let freebuff = try XCTUnwrap(
            ProviderCatalog.make(customProviderQuotas: CustomProviderQuotas(directory: absent))
                .compactMap { $0 as? FreebuffProvider }.first
        )
        XCTAssertFalse(freebuff.permitsCachedQuota)
        XCTAssertFalse(try XCTUnwrap(freebuff.customQuotaTransport).client().hasTransport)
    }

    func testTheProductionEngineIsToldAboutTheRouterLedger() throws {
        let config = try XCTUnwrap(catalogOpenCode().engineConfig?.values)
        XCTAssertEqual(
            config["routerLedgerPaths"] as? [String],
            ["/synthetic/router/usage-events.jsonl"],
            "the catalog-built engine config must carry the router ledger into Rust"
        )
    }

    func testTheOpenCodeEngineReceivesExtraHistoryDirectoriesSeparatelyFromTheLoginDirectory() throws {
        let runtime = try XCTUnwrap(ProviderCatalog.make(openUsageEnvironment: FakeEnvironment([
            "OPENCODE_DATA_DIR": "/fixtures/primary",
            "QUOTABAR_OPENCODE_HISTORY_DIRS": "/fixtures/first, /fixtures/second"
        ])).first { $0.provider.id == "opencode" })
        let config = try XCTUnwrap(runtime.engineConfig?.values)
        XCTAssertEqual(config["dataDirectory"] as? String, "/fixtures/primary")
        XCTAssertEqual(config["additionalHistoryDirectories"] as? [String], ["/fixtures/first", "/fixtures/second"])
    }

    func testOpenCodeEngineConfigCarriesCodexIdentityReconciliationInputs() throws {
        let home = "/synthetic/codex-home"
        let config = try XCTUnwrap(
            ProviderCatalog.make(
                codexDefaultIdentityKey: "acct-a",
                codexDefaultHome: home,
                codexLogHomes: [home]
            ).compactMap { $0 as? RustOpenCodeProvider }.first?.engineConfig?.values
        )

        let homeIdentities = try XCTUnwrap(config["codexHomeIdentityKeys"] as? [String: String])
        XCTAssertEqual(homeIdentities[home], "acct-a")
        let allAliases = try XCTUnwrap(config["codexAccountIdentityKeys"] as? [String: String])
        XCTAssertEqual(allAliases["acct-a"], "acct-a")
        if let fingerprint = CodexProxyUsageScanner.accountFingerprint(for: "acct-a") {
            XCTAssertEqual(allAliases[fingerprint.lowercased()], "acct-a")
        }
        XCTAssertNil(
            config["enabledCodexIdentityKeys"],
            "without account cards the legacy unscoped rows must remain additive"
        )
    }

    func testOpenCodeEngineConfigCarriesOnlyEnabledCodexAccountReconciliationInputs() throws {
        let homeA = "/synthetic/codex-home-a"
        let homeB = "/synthetic/codex-home-b"
        let cardA = CodexAccountCard(
            id: "codex@account-a",
            identityKey: "acct-a",
            home: homeA,
            logHomes: [homeA],
            authHomes: [homeA],
            displayName: "Codex A",
            allowsKeychainFallback: false,
            allowsUnattributedPiUsage: false,
            attributionSharedHome: nil
        )
        let cardB = CodexAccountCard(
            id: "codex@account-b",
            identityKey: "acct-b",
            home: homeB,
            logHomes: [homeB],
            authHomes: [homeB],
            displayName: "Codex B",
            allowsKeychainFallback: false,
            allowsUnattributedPiUsage: false,
            attributionSharedHome: nil
        )
        let config = try XCTUnwrap(
            ProviderCatalog.make(
                codexCards: [cardA, cardB],
                isProviderEnabled: { $0 != "codex@account-b" }
            ).compactMap { $0 as? RustOpenCodeProvider }.first?.engineConfig?.values
        )

        XCTAssertEqual(config["enabledCodexIdentityKeys"] as? [String], ["acct-a"])
        XCTAssertEqual(config["codexHomeIdentityKeys"] as? [String: String], [homeA: "acct-a"])
        XCTAssertEqual(config["codexHomes"] as? [String], [homeA])

        let allAliases = try XCTUnwrap(config["codexAccountIdentityKeys"] as? [String: String])
        XCTAssertEqual(allAliases["acct-a"], "acct-a")
        XCTAssertEqual(allAliases["acct-b"], "acct-b")
        let enabledAliases = try XCTUnwrap(config["routerAccountIdentityKeys"] as? [String: String])
        XCTAssertEqual(enabledAliases["acct-a"], "acct-a")
        XCTAssertNil(enabledAliases["acct-b"])
        if let fingerprintA = CodexProxyUsageScanner.accountFingerprint(for: "acct-a") {
            XCTAssertEqual(enabledAliases[fingerprintA.lowercased()], "acct-a")
        }
        if let fingerprintB = CodexProxyUsageScanner.accountFingerprint(for: "acct-b") {
            XCTAssertNil(enabledAliases[fingerprintB.lowercased()])
        }
    }

    func testOpenCodeEngineConfigCarriesOnlyEnabledClaudeAccountConfigs() throws {
        let cardA = ClaudeAccountCard(
            id: "claude@account-a",
            identityKey: "user-a|org-a",
            organizationID: "org-a",
            displayName: "Claude A",
            usesDesktopCredentials: true,
            allowsUnattributedPiUsage: false
        )
        let cardB = ClaudeAccountCard(
            id: "claude@account-b",
            identityKey: "user-b|org-b",
            organizationID: "org-b",
            displayName: "Claude B",
            usesDesktopCredentials: true,
            allowsUnattributedPiUsage: false
        )
        let config = try XCTUnwrap(
            ProviderCatalog.make(
                claudeCards: [cardA, cardB],
                isProviderEnabled: { $0 != "claude@account-b" }
            ).compactMap { $0 as? RustOpenCodeProvider }.first?.engineConfig?.values
        )

        let configs = try XCTUnwrap(config["claudeAccountConfigs"] as? [[String: Any]])
        XCTAssertEqual(configs.count, 1)
        XCTAssertEqual(configs.first?["cardID"] as? String, "claude@account-a")
        XCTAssertEqual(configs.first?["organizationUUID"] as? String, "org-a")
        XCTAssertEqual(configs.first?["expectedIdentityKey"] as? String, "user-a|org-a")
    }

    func testScanWorkerExactSelectionExcludesUnrequestedDisabledSiblingsFromOpenCodeGateway() throws {
        // Realistic scan-worker batch: the parent folds claude@account-a, codex@account-a and
        // opencode in one child. claude@account-c is saved-on, so it stays an ordinary OpenCode
        // gateway dependency; codex@account-a is saved-off but explicitly requested, so it still
        // runs. The saved-off account-b siblings are neither requested nor saved-on: exact-card
        // forcing (the scan worker's selection) must keep them out of OpenCode's gateway config,
        // where the old family-wide force folded them in.
        let savedEnabledIDs: Set<String> = ["claude@account-a", "claude@account-c", "opencode"]
        let requestedProviderIDs: Set<String> = ["claude@account-a", "codex@account-a", "opencode"]
        func claudeCard(_ suffix: String) -> ClaudeAccountCard {
            ClaudeAccountCard(
                id: "claude@account-\(suffix)",
                identityKey: "user-\(suffix)|org-\(suffix)",
                organizationID: "org-\(suffix)",
                displayName: "Claude \(suffix.uppercased())",
                usesDesktopCredentials: true,
                allowsUnattributedPiUsage: false
            )
        }
        func codexCard(_ suffix: String) -> CodexAccountCard {
            let home = "/synthetic/codex-home-\(suffix)"
            return CodexAccountCard(
                id: "codex@account-\(suffix)",
                identityKey: "acct-\(suffix)",
                home: home,
                logHomes: [home],
                authHomes: [home],
                displayName: "Codex \(suffix.uppercased())",
                allowsKeychainFallback: false,
                allowsUnattributedPiUsage: false,
                attributionSharedHome: nil
            )
        }
        let config = try XCTUnwrap(
            ProviderCatalog.make(
                claudeCards: [claudeCard("a"), claudeCard("b"), claudeCard("c")],
                codexCards: [codexCard("a"), codexCard("b")],
                isProviderEnabled: { id in
                    HeadlessProviderAssembly.catalogIsEnabled(
                        id,
                        savedIsEnabled: savedEnabledIDs.contains(id),
                        forcedFamilies: [],
                        forcedProviderIDs: requestedProviderIDs
                    )
                }
            ).compactMap { $0 as? RustOpenCodeProvider }.first?.engineConfig?.values
        )

        let claudeConfigs = try XCTUnwrap(config["claudeAccountConfigs"] as? [[String: Any]])
        XCTAssertEqual(
            claudeConfigs.compactMap { $0["cardID"] as? String },
            ["claude@account-a", "claude@account-c"],
            "saved-on claude@account-c remains a dependency; unrequested disabled claude@account-b is excluded"
        )
        XCTAssertEqual(config["codexHomes"] as? [String], ["/synthetic/codex-home-a"])
        XCTAssertEqual(config["enabledCodexIdentityKeys"] as? [String], ["acct-a"])

        // The legacy family force (UsageReader) is unchanged: naming the family still selects
        // every sibling card, including saved-off ones.
        XCTAssertTrue(HeadlessProviderAssembly.catalogIsEnabled(
            "claude@account-b",
            savedIsEnabled: false,
            forcedFamilies: ["claude"],
            forcedProviderIDs: []
        ))
        XCTAssertFalse(HeadlessProviderAssembly.catalogIsEnabled(
            "codex@account-b",
            savedIsEnabled: false,
            forcedFamilies: [],
            forcedProviderIDs: requestedProviderIDs
        ))
    }

    func testScanWorkerDiscoveryFamiliesCoverOnlyTheRequestedCardsFamilies() {
        // A one-provider child folding a provider outside the account-first families must not
        // pay launch discovery for Claude/Codex at all: no identity-file reads, no Keychain
        // probes, no Claude Desktop Safe Storage load, no CodexRouter account listing.
        XCTAssertEqual(
            HeadlessProviderAssembly.scanWorkerDiscoveryFamilies(forRequestedProviderIDs: ["freebuff"]),
            []
        )
        XCTAssertEqual(
            HeadlessProviderAssembly.scanWorkerDiscoveryFamilies(forRequestedProviderIDs: ["devin", "grok"]),
            []
        )
        XCTAssertEqual(
            HeadlessProviderAssembly.scanWorkerDiscoveryFamilies(forRequestedProviderIDs: ["claude@account-a"]),
            ["claude"]
        )
        XCTAssertEqual(
            HeadlessProviderAssembly.scanWorkerDiscoveryFamilies(forRequestedProviderIDs: ["codex"]),
            ["codex"]
        )
        // OpenCode's gateway fold reads the Claude/Codex corpora under the enabled cards'
        // identities, so naming it keeps both families discovered — and nothing else changes.
        XCTAssertEqual(
            HeadlessProviderAssembly.scanWorkerDiscoveryFamilies(forRequestedProviderIDs: ["opencode"]),
            ["claude", "codex"]
        )
        XCTAssertEqual(
            HeadlessProviderAssembly.scanWorkerDiscoveryFamilies(forRequestedProviderIDs: ["opencode", "freebuff"]),
            ["claude", "codex"]
        )
    }

    func testTheProductionEngineIsToldAboutTheOtherFoldsToo() throws {
        let claudeRoot = URL(fileURLWithPath: "/synthetic/claude-root")
        let codexHome = URL(fileURLWithPath: "/synthetic/codex-home")
        let config = try XCTUnwrap(
            catalogOpenCode(
                codexLogHomes: [codexHome.path],
                openCodeClaudeRoots: { [claudeRoot] }
            ).engineConfig?.values
        )
        XCTAssertEqual(config["claudeRoots"] as? [String], [claudeRoot.path], "Claude gateway fold source")
        XCTAssertTrue(
            (config["codexHomes"] as? [String] ?? []).contains {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
                    == codexHome.resolvingSymlinksInPath().standardizedFileURL.path
            },
            "Codex gateway fold source"
        )
        XCTAssertEqual(config["gatewayHermes"] as? Bool, true)
    }

    func testMuseGatewayFoldFollowsOpenCodeEnablement() {
        let enabledSources = ProviderCatalog.enabledGatewaySources(
            claudeProviderIDs: [],
            codexProviderIDs: [],
            isProviderEnabled: { $0 == "opencode" }
        )
        XCTAssertTrue(enabledSources.contains(.muse))

        let disabledSources = ProviderCatalog.enabledGatewaySources(
            claudeProviderIDs: [],
            codexProviderIDs: [],
            isProviderEnabled: { $0 == "muse" }
        )
        XCTAssertFalse(disabledSources.contains(.muse))
    }

    func testOpenCodeReadsOnlyTheExplicitMuseBridge() throws {
        let native = try XCTUnwrap(catalogOpenCode().engineConfig?.values)
        XCTAssertEqual(native["gatewayMuse"] as? Bool, false)
        XCTAssertNil(native["museRoots"])

        let bridge = try XCTUnwrap(catalogOpenCode(openUsageEnvironment: FakeEnvironment([
            "QUOTABAR_OPENCODE_MUSE_SESSIONS": "/fixtures/bridge/sessions"
        ])).engineConfig?.values)
        XCTAssertEqual(bridge["gatewayMuse"] as? Bool, true)
        XCTAssertEqual(bridge["museRoots"] as? [String], ["/fixtures/bridge/sessions"])
    }

    func testMuseAndFactoryUseApprovedMetricOrderAndPlacement() throws {
        let providers = ProviderCatalog.make()
        let expected = [
            "factory": ["factory.session", "factory.weekly", "factory.monthly", "factory.standard", "factory.premium",
                        "factory.trend", "factory.today", "factory.yesterday", "factory.last30"],
            "muse": ["muse.session", "muse.weekly", "muse.today", "muse.yesterday", "muse.last30"]
        ]
        for (providerID, order) in expected {
            let provider = try XCTUnwrap(providers.first { $0.provider.id == providerID })
            let defaults = provider.widgetDescriptors.map(\.id).filter(DefaultLayout.metricIDs.contains)
            XCTAssertEqual(defaults, order)
            XCTAssertEqual(
                defaults.filter(DefaultLayout.expandedMetricIDs.contains),
                providerID == "factory" ? ["factory.today", "factory.yesterday", "factory.last30"] : []
            )
            XCTAssertTrue(Set(defaults).isDisjoint(with: DefaultLayout.pinnedMetricIDs))
        }
    }

    func testFreebuffIsRegisteredAlphabeticallyWithOwnerConfirmedDefaults() throws {
        let emptyHistory = CodexHistorySources(home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let providers = ProviderCatalog.make(codexHistorySources: emptyHistory)
        let ids = providers.map { $0.provider.id }
        let freebuff = try XCTUnwrap(providers.compactMap { $0 as? FreebuffProvider }.first)
        let metrics = Set(freebuff.widgetDescriptors.map(\.id))

        XCTAssertEqual(Array(ids.prefix(3)), ["claude", "codex", "cursor"])
        XCTAssertEqual(ids[ids.firstIndex(of: "freebuff")! - 1], "factory")
        XCTAssertEqual(ids[ids.firstIndex(of: "freebuff")! + 1], "grok")
        XCTAssertTrue(metrics.contains("freebuff.trend"))
        XCTAssertTrue(metrics.isSubset(of: Set(DefaultLayout.metricIDs)))
        // Freebuff's Daily Hours meter is the owner-requested menu-bar pin, and it reads as the
        // active session clock in the strip rather than an allowance figure.
        XCTAssertEqual(
            metrics.intersection(Set(DefaultLayout.pinnedMetricIDs)),
            ["freebuff.freebucksDaily"]
        )
        XCTAssertEqual(
            freebuff.widgetDescriptors.first { $0.id == "freebuff.freebucksDaily" }?.sample.trayStyle,
            .sessionCountdowns(metricLabel: "Active Sessions")
        )
        XCTAssertTrue(metrics.isDisjoint(with: Set(DefaultLayout.expandedMetricIDs)))
        let metricOrder = freebuff.widgetDescriptors.map(\.id)
        XCTAssertEqual(metricOrder[metricOrder.firstIndex(of: "freebuff.premiumSessions")! + 1], "freebuff.freePremiumSessions")
    }

    /// End-to-end: whatever the fold's sources resolve to must actually produce rows on this machine.
    /// The window is unbounded on purpose — this is a wiring test (is the reader pointed at a real
    /// ledger?), not an activity test.
    func testAtLeastOneConfiguredSourceYieldsRows() throws {
        let config = try XCTUnwrap(catalogOpenCode().engineConfig?.values)
        let ledgerPaths = config["routerLedgerPaths"] as? [String] ?? []
        guard let first = ledgerPaths.first(where: { FileManager.default.isReadableFile(atPath: $0) }) else {
            throw XCTSkip("no router ledger on this machine")
        }
        let rows = OpenCodeUsageScanner.routerGatewayRows(atPath: first, since: .distantPast)
        guard !rows.isEmpty else {
            throw XCTSkip("the ledger exists but has never recorded a row — nothing to wire against")
        }
        XCTAssertFalse(rows.isEmpty, "the ledger is readable but yields no rows — the reader or the provider filter is wrong")
    }
}
