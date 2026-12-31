import Darwin
import XCTest
@testable import QuotaBar

/// `quotabar customize` and `quotabar settings`: names, moves, settings, and layout files.
@MainActor
final class CustomizationCLITests: XCTestCase {
    private typealias CLI = ProviderCustomizationCLI
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "CustomizationCLITests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    private func makeStores(oneCodexAccount: Bool = false) -> CustomizationStores {
        let providers = [
            Provider(id: "claude", displayName: "Claude — Work", icon: .providerMark("claude")),
            Provider(id: "claude@0000000a", displayName: "Claude — Home", icon: .providerMark("claude")),
            Provider(id: "codex@0000000a", displayName: "Codex — first@example.com", icon: .providerMark("codex")),
            Provider(id: "codex@0000000b", displayName: "Codex — second@example.com", icon: .providerMark("codex")),
            Provider(id: "zai", displayName: "Z.ai", icon: .providerMark("zai")),
        ].filter { !oneCodexAccount || $0.id != "codex@0000000b" }
        let registry = WidgetRegistry(providers: providers, descriptors: providers.flatMap { provider in
            [.percent(id: "\(provider.id).session", provider: provider, title: "Session"),
             .percent(id: "\(provider.id).weekly", provider: provider, title: "Weekly")]
                + WidgetDescriptor.spendTiles(provider: provider)
        })
        let enablement = ProviderEnablementStore(defaults: defaults)
        return .testing(
            registry: registry,
            layout: LayoutStore(registry: registry, defaults: defaults, isProviderEnabled: enablement.isEnabled),
            enablement: enablement, defaults: defaults
        )
    }

    @discardableResult
    private func run(_ arguments: String..., in stores: CustomizationStores) throws -> CLI.Response {
        try CLI.apply(.parse(arguments), to: stores)
    }

    private func message(_ body: () throws -> Void) -> String {
        do { try body() } catch { return error.localizedDescription }
        return "no error"
    }

    func testPortableProfilePreviewsTheSharedFixtureAndKeepsLocalAccountChoices() throws {
        let stores = makeStores()
        let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/portable-layout-profile.json")
        let document = try PortableLayoutProfile.read(fixture)
        let before = stores.layout.orderedProviderIDs()
        let preview = try PortableLayoutProfile.preview(document, for: stores)
        XCTAssertEqual(preview.settings, 4)
        XCTAssertEqual(preview.providers, 1)
        XCTAssertEqual(preview.metrics, 2)
        XCTAssertEqual(preview.skipped, 4, "Privacy, menu bar suppression, unknown row, ambiguous Codex account")
        XCTAssertEqual(stores.layout.orderedProviderIDs(), before)
        XCTAssertNil(defaults.string(forKey: DensitySetting.key), "Preview does not persist any settings")

        _ = try preview.document.apply(to: stores)
        XCTAssertEqual(defaults.string(forKey: DensitySetting.key), DensitySetting.compact.rawValue)
        XCTAssertEqual(stores.dataStore.spendPeriods.middle.days, 14)
        XCTAssertTrue(stores.layout.expandedMetricIDs.contains("claude.weekly"))
        XCTAssertTrue(stores.layout.isPinned("claude.weekly"))
        XCTAssertFalse(stores.layout.isMetricEnabled("claude.session"))
        XCTAssertFalse(stores.layout.isMenuBarProviderVisible(for: "claude"))
        XCTAssertFalse(stores.layout.suppressCodexMenuBar)
        XCTAssertEqual(stores.layout.orderedProviderIDs().filter { $0.hasPrefix("codex") },
                       before.filter { $0.hasPrefix("codex") })

        let exported = try PortableLayoutProfile.export(from: stores)
        let restored = try CustomizationDocument.read(exported)
        XCTAssertEqual(restored.providers?.map(\.id), ["claude", "zai"])
        XCTAssertNil(restored.allCodexAccountsHidden)
        XCTAssertNil(restored.menuBarUsageShown)
        XCTAssertNil(restored.settings?["hide-account-names"])
        XCTAssertEqual(restored.settings?["middle-period"], "14-days")
        XCTAssertTrue(restored.providers?.allSatisfy { $0.metrics.allSatisfy { $0.title == nil } } == true)
    }

    func testPortableProfileRejectsInvalidValuesBeforeEditing() throws {
        let stores = makeStores()
        var document = try CustomizationDocument.read(Data("""
        {"schema":"quotabar.layout.v1","settings":{"density":"compact","last-period":"-5-days"}}
        """.utf8))
        XCTAssertThrowsError(try PortableLayoutProfile.preview(document, for: stores))
        XCTAssertNil(defaults.string(forKey: DensitySetting.key))
        document.schema = "quotabar.layout.v2"
        XCTAssertThrowsError(try PortableLayoutProfile.preview(document, for: stores))
    }

    func testPortableProfileMatchesASingleAccountWithoutExportingItsIdentity() throws {
        let stores = makeStores(oneCodexAccount: true)
        let account = "codex@0000000a"
        let exported = try PortableLayoutProfile.export(from: stores)
        let document = try CustomizationDocument.read(exported)
        let codex = try XCTUnwrap(document.providers?.first { $0.id == "codex" })
        XCTAssertEqual(
            codex.metrics.map(\.id),
            ["codex.session", "codex.weekly", "codex.today", "codex.yesterday", "codex.last30"]
        )
        let text = String(decoding: exported, as: UTF8.self)
        XCTAssertFalse(text.contains(account))
        XCTAssertFalse(text.contains("example.com"))
        let preview = try PortableLayoutProfile.preview(document, for: stores)
        XCTAssertTrue(preview.document.providers?.contains { $0.id == account } == true)
    }

    // MARK: - Names

    func testSpendRowsUseTheNameShownInTheApp() throws {
        let stores = makeStores()
        func titles() throws -> [String] { try XCTUnwrap(run("show", "zai", in: stores).providers.first?.metrics).map(\.title) }
        XCTAssertEqual(try titles(), ["Session", "Weekly", "Today", "7 Days", "30 Days"])
        stores.dataStore.spendPeriods.middle = .init(preset: .custom, customDays: 14)
        XCTAssertEqual(try titles()[3], "14 Days")

        try run("metric", "zai", "14 days", "show", in: stores)
        XCTAssertTrue(stores.layout.isMetricEnabled("zai.yesterday"))
        try run("metric", "zai.yesterday", "hide", in: stores)
        XCTAssertFalse(stores.layout.isMetricEnabled("zai.yesterday"), "old IDs keep working")
    }

    func testPlainNamesFindProvidersAndFamilies() throws {
        let stores = makeStores()
        func ids(_ text: String) throws -> [String] { try stores.names.providers(text).map(\.id) }
        XCTAssertEqual(try ids("codex"), ["codex@0000000a", "codex@0000000b"])
        XCTAssertEqual(try ids("Z.AI"), ["zai"])
        XCTAssertEqual(try ids("second@example.com"), ["codex@0000000b"])
        XCTAssertEqual(try ids("claude"), ["claude"], "an exact ID still names one account")
        XCTAssertEqual(try ids("claude-family"), ["claude", "claude@0000000a"])

        try run("disable", "codex", in: stores)
        XCTAssertFalse(stores.enablement.isEnabled("codex@0000000a"))
        XCTAssertFalse(stores.enablement.isEnabled("codex@0000000b"))
        let single = try run("disable", "claude", in: stores)
        XCTAssertTrue(stores.enablement.isEnabled("claude@0000000a"))
        XCTAssertTrue(try XCTUnwrap(single.notes?.first).contains("claude-family"))
        XCTAssertNil(try run("disable", "claude-family", in: stores).notes)
    }

    func testTyposSuggestTheClosestName() {
        let stores = makeStores()
        XCTAssertTrue(message { try run("show", "codx", in: stores) }.contains("Did you mean \"codex\"?"))
        XCTAssertTrue(message { try run("metric", "zai", "Wekly", "show", in: stores) }.contains("Did you mean \"Weekly\"?"))
        XCTAssertTrue(message { try run("settings", "set", "densty", "compact", in: stores) }.contains("Did you mean \"density\"?"))
        XCTAssertTrue(message { try run("show", "nothing-like-it", in: stores) }.contains("customize list"))
        XCTAssertTrue(message { try run("metric", "Weekly", "show", in: stores) }.contains("Several providers"))
    }

    // MARK: - Changes

    func testPinningAFamilyChecksEveryAccountFirst() throws {
        let stores = makeStores()
        for id in ["today", "last30"] { stores.layout.setPinned(true, for: "codex@0000000b.\(id)") }
        for id in ["session", "weekly"] { stores.layout.setPinned(false, for: "codex@0000000b.\(id)") }
        for id in ["today", "last30"] { stores.layout.setPinned(true, for: "codex@0000000b.\(id)") }
        XCTAssertEqual(stores.layout.pinnedCount(forProvider: "codex@0000000b"), 2)
        let before = stores.layout.pinnedMetricIDs
        XCTAssertThrowsError(try run("metric", "codex", "7 Days", "pin", in: stores))
        XCTAssertEqual(stores.layout.pinnedMetricIDs, before)
    }

    func testMovingProvidersKeepsFamiliesTogether() throws {
        let stores = makeStores()
        func order() -> [String] { stores.layout.orderedProviderIDs().map { $0.replacingOccurrences(of: "@0000000", with: "-") } }
        try run("move", "zai", "first", in: stores)
        XCTAssertEqual(order(), ["zai", "claude", "claude-a", "codex-a", "codex-b"])
        try run("move", "codex", "before", "claude", in: stores)
        XCTAssertEqual(order(), ["zai", "codex-a", "codex-b", "claude", "claude-a"])
        try run("move", "codex@0000000a", "last", in: stores)
        XCTAssertEqual(order(), ["zai", "claude", "claude-a", "codex-a", "codex-b"])
        try run("move", "codex@0000000b", "before", "codex@0000000a", in: stores)
        XCTAssertEqual(order(), ["zai", "claude", "claude-a", "codex-b", "codex-a"])
        XCTAssertThrowsError(try run("move", "codex", "after", "codex", in: stores))

        for _ in 0..<4 { try run("undo", in: stores) }
        XCTAssertEqual(order(), ["claude", "claude-a", "codex-a", "codex-b", "zai"])
        XCTAssertThrowsError(try run("undo", in: stores))
    }

    func testMovingAMetricJoinsTheOtherMetricsSection() throws {
        let stores = makeStores()
        func metrics() throws -> [String] {
            try XCTUnwrap(run("show", "zai", in: stores).providers.first?.metrics).map { $0.title + ($0.onDemand ? "*" : "") }
        }
        try run("metric", "zai", "Session", "always", in: stores)
        for name in ["Today", "7 Days", "30 Days"] { try run("metric", "zai", name, "on-demand", in: stores) }
        try run("metric", "zai", "Weekly", "always", in: stores)
        try run("move", "zai", "7 Days", "after", "Session", in: stores)
        XCTAssertEqual(try metrics().prefix(3), ["Session", "7 Days", "Weekly"])
        try run("move", "zai", "Session", "last", in: stores)
        XCTAssertEqual(try metrics().prefix(3), ["7 Days", "Weekly", "Session"])
        try run("move", "zai", "30 Days", "first", in: stores)
        XCTAssertEqual(try metrics()[3], "30 Days*")
        XCTAssertThrowsError(try run("move", "zai", "Weekly", "after", "Weekly", in: stores))

        try run("reset", "zai", in: stores)
        XCTAssertEqual(stores.layout.metricOrder(for: "zai"), stores.registry.descriptors(for: "zai").map(\.id))
    }

    func testCLIDoesNotInterruptAnInProgressLayoutDrag() throws {
        let stores = makeStores()
        let before = CustomizationDocument(stores)
        stores.layout.beginCoalescedEdit()
        XCTAssertThrowsError(try run("move", "zai", "first", in: stores)) {
            XCTAssertTrue($0.localizedDescription.contains("Finish the drag"))
        }
        XCTAssertThrowsError(try CLI.apply(.parse(["import"], document: before), to: stores))
        XCTAssertNoThrow(try CLI.apply(.parse(["check-import"], document: before), to: stores))
        XCTAssertEqual(CustomizationDocument(stores), before)
        stores.layout.endCoalescedEdit()
        try run("move", "zai", "first", in: stores)
        XCTAssertEqual(stores.layout.orderedProviderIDs().first, "zai")
        XCTAssertEqual(stores.layout.undoDepthForTesting, 1)
    }

    // MARK: - Settings

    func testEverySettingAcceptsTheValuesItLists() throws {
        let stores = makeStores()
        let settings = CustomizationSetting.all(stores)
        XCTAssertGreaterThanOrEqual(settings.count, 40)
        XCTAssertEqual(Set(settings.map(\.name)).count, settings.count)
        for setting in settings where setting.portable {
            let original = setting.read()
            for option in setting.options where !option.contains("<") {
                try setting.prepare(option)()
                XCTAssertEqual(setting.read(), option, setting.name)
            }
            XCTAssertThrowsError(try setting.prepare("not-a-value"), setting.name)
            try setting.prepare(original)()
            XCTAssertEqual(setting.read(), original, setting.name)
        }
    }

    func testSettingsAcceptEverydayValues() throws {
        let stores = makeStores()
        func set(_ name: String, _ value: String) throws -> String? {
            try run("settings", "set", name, value, in: stores).settings?.first?.value
        }
        XCTAssertEqual(try set("density", "compact"), "compact")
        XCTAssertEqual(defaults.string(forKey: DensitySetting.key), "compact")
        XCTAssertEqual(try set("Time Format", "24h"), "24-hour")
        XCTAssertEqual(try set("snooze-threshold", "10"), "10%")
        XCTAssertEqual(try set("middle-period", "14 days"), "14-days")
        XCTAssertEqual(try set("middle-period", "30"), "30-days")
        for invalid in ["0", "-5", "1.5", "1-4", "1 4", "1/4", "last-14days extra"] {
            XCTAssertThrowsError(try set("middle-period", invalid), invalid)
        }
        XCTAssertThrowsError(try set("middle-period", "4000 days"))
        XCTAssertThrowsError(try set("snooze-threshold", "1-0%"))
        XCTAssertEqual(stores.snooze.threshold, .tenPercent)
        XCTAssertThrowsError(try set("launch-at-login", "on"), "a macOS refusal is reported")
    }

    func testNewSettingsUseTheAppsPresentationPreferences() throws {
        let stores = makeStores()
        let updates: [(String, String)] = [
            ("popover-opening-screen", "history"),
            ("spend-period-slot", "middle"),
            ("spend-focus", "api-cost"),
            ("history-chart-range", "90-days"),
            ("history-model-limit", "10"),
            ("show-full-model-ids", "on"),
            ("token-speed-focus", "response-time"),
            ("token-speed-period-slot", "last"),
            ("token-speed-first-period", "yesterday"),
            ("token-speed-middle-period", "14-days"),
            ("token-speed-last-period", "90-days"),
            ("token-speed-model-limit", "5"),
        ]
        defaults.set("Yesterday", forKey: GenerationSpeedPeriodSettings.legacyPeriodKey)
        let legacy = try run("settings", "get", "token-speed-period-slot", in: stores)
        XCTAssertEqual(legacy.settings?.first?.value, "middle")
        XCTAssertNil(defaults.object(forKey: GenerationSpeedPeriodSettings.slotKey))

        var layout = CustomizationDocument(stores)
        for (name, value) in updates { layout.settings?[name] = value }
        // Older exports named the trend's unit separately. It follows the spend focus now.
        layout.settings?["usage-trend-unit"] = "tokens"

        _ = try CLI.apply(.parse(["check-import"], document: layout), to: stores)
        XCTAssertNil(defaults.data(forKey: GenerationSpeedPeriodSettings.key))
        XCTAssertNil(defaults.object(forKey: PopoverOpeningScreen.key))
        _ = try CLI.apply(.parse(["import"], document: layout), to: stores)
        for (name, value) in updates {
            let result = try run("settings", "get", name, in: stores)
            XCTAssertEqual(result.settings?.map(\.name), [name])
            XCTAssertEqual(result.settings?.map(\.value), [value])
        }
        let openingScreen = defaults.enumValue(forKey: PopoverOpeningScreen.key, default: PopoverOpeningScreen.fallback)
        XCTAssertEqual(openingScreen.screen, .history)
        XCTAssertEqual(defaults.string(forKey: TotalSpendSetting.periodKey), TotalSpendPeriod.yesterday.rawValue)
        XCTAssertEqual(defaults.string(forKey: HistoryTimelineRange.key), HistoryTimelineRange.quarter.rawValue)
        XCTAssertEqual(defaults.integer(forKey: GenerationSpeedPeriodSettings.slotKey), GenerationSpeedPeriodSlot.last.rawValue)
        let speed = GenerationSpeedPeriodSettings.load(defaults)
        XCTAssertEqual(speed[.first].preset, .yesterday)
        XCTAssertEqual(speed[.middle].days, 14)
        XCTAssertEqual(speed[.last].days, 90)
        XCTAssertEqual(speed.historyDays, 90)
        XCTAssertThrowsError(try run("settings", "set", "token-speed-last-period", "91-days", in: stores))
        XCTAssertThrowsError(try run("settings", "set", "history-model-limit", "1-0", in: stores))
        XCTAssertEqual(GenerationSpeedPeriodSettings.load(defaults), speed)
        XCTAssertEqual(defaults.integer(forKey: UsagePresentationSettings.historyModelLimitKey), 10)
    }

    // MARK: - Layout files

    func testALayoutFileRestoresTheWholeLayout() throws {
        let stores = makeStores()
        try run("move", "zai", "first", in: stores)
        try run("metric", "zai", "Weekly", "show", in: stores)
        try run("metric", "zai", "Today", "hide", in: stores)
        try run("metric", "zai", "Weekly", "on-demand", in: stores)
        try run("disable", "codex", in: stores)
        try run("menu-bar", "claude", "hide", in: stores)
        try run("settings", "set", "density", "compact", in: stores)
        let saved = try XCTUnwrap(run("export", in: stores).document)
        let data = try JSONEncoder().encode(saved)
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["example.com", "Work", "analytics"] { XCTAssertFalse(text.contains(secret), secret) }

        stores.layout.resetToDefault()
        try run("enable", "codex", in: stores)
        try run("settings", "set", "density", "default", in: stores)
        XCTAssertNotEqual(try run("export", in: stores).document, saved)
        try CLI.apply(.parse(["import"], document: .read(data)), to: stores)
        XCTAssertEqual(try run("export", in: stores).document, saved)
    }

    func testMetricsAreListedAsShownWhenTheSavedOrderMixesSections() throws {
        let stores = makeStores()
        stores.layout.metricOrderByProvider["zai"] = ["session", "today", "weekly", "yesterday", "last30"].map { "zai.\($0)" }
        stores.layout.expandedMetricIDs = ["zai.today", "zai.yesterday"]
        let shown = ["session", "weekly", "last30", "today", "yesterday"].map { "zai.\($0)" }
        XCTAssertEqual(try run("show", "zai", in: stores).providers.first?.metrics?.map(\.id), shown)
        let saved = CustomizationDocument(stores)
        try CLI.apply(.parse(["import"], document: saved), to: stores)
        XCTAssertEqual(CustomizationDocument(stores), saved)
    }

    func testABadLayoutFileChangesNothing() throws {
        let stores = makeStores()
        let good = CustomizationDocument(stores)
        func layout(_ id: String, metric: String = "zai.weekly", pins: Int = 0) -> CustomizationDocument.ProviderLayout {
            let pinned = stores.registry.descriptors(for: "zai").prefix(pins).map {
                CustomizationDocument.MetricLayout(id: $0.id, visible: true, onDemand: false, pinned: true)
            }
            return .init(id: id, enabled: false, menuBarVisible: false,
                         metrics: pins > 0 ? pinned : [.init(id: metric, visible: false, onDemand: false, pinned: false)])
        }
        var bad: [CustomizationDocument] = []
        for change: (inout CustomizationDocument) -> Void in [
            { $0.schema = "something-else" },
            { $0.settings?["density"] = "huge" },
            { $0.settings?["Density"] = "compact" },
            { $0.settings?["token-speed-middle-period"] = "91 days" },
            { $0.settings?["launch-at-login"] = "on" },
            { $0.providers = [layout("zai"), layout("zai")] },
            { $0.providers = [layout("zai"), layout("zia", metric: "zia.weekly")] },
            { $0.providers = [layout("zai", metric: "zai.wekly")] },
            { $0.providers = [layout("zai", pins: 3)] },
            { $0.providers = [layout("claude@typo")] },
            { $0.providers = [layout("zai", metric: String(repeating: "x", count: 513))] },
            { $0.providers = [layout("zai", metric: "opencode.weekly.account.aa")] },
        ] {
            var document = good
            document.settings?["theme"] = "dark"
            document.menuBarUsageShown = false
            change(&document)
            bad.append(document)
        }
        for document in bad {
            let error = message { try CLI.apply(.parse(["import"], document: document), to: stores) }
            XCTAssertTrue(error.hasPrefix("Nothing was changed."), error)
            XCTAssertEqual(message { try CLI.apply(.parse(["check-import"], document: document), to: stores) }, error)
            XCTAssertEqual(CustomizationDocument(stores), good)
        }
        let broken = Data(#"{"schema":"quotabar.layout.v1","providers":[{"id":"zai","enabled":true}]}"#.utf8)
        XCTAssertTrue(message { _ = try CustomizationDocument.read(broken) }.contains("providers → item 1 → menuBarVisible is missing"))
        XCTAssertTrue(message { _ = try CustomizationDocument.read(Data("nope".utf8)) }.contains("valid JSON"))
    }

    func testOldLayoutsKeepLocalPrivacyAndAlertSettings() throws {
        var stores = makeStores()
        var requestedPermission = false
        stores.requestNotificationPermission = { requestedPermission = true }
        try run("settings", "set", "hide-from-screen-share", "on", in: stores)
        try run("settings", "set", "hide-account-names", "on", in: stores)

        var document = CustomizationDocument(stores)
        for (name, value) in [("hide-from-screen-share", "off"), ("hide-account-names", "off"), ("almost-out", "on")] {
            XCTAssertNil(document.settings?[name])
            document.settings?[name] = value
        }
        document.settings?["density"] = "compact"
        let notes = try document.apply(to: stores)
        XCTAssertEqual(notes.count, 3)
        XCTAssertTrue(stores.privacy.hideUsageWhileScreenSharing)
        XCTAssertTrue(AccountNamePrivacySetting.isBlurEnabled(defaults))
        XCTAssertFalse(stores.notifications.underTenPercent)
        XCTAssertFalse(requestedPermission)
        XCTAssertEqual(defaults.string(forKey: DensitySetting.key), "compact")

        try run("settings", "set", "almost-out", "on", in: stores)
        XCTAssertTrue(stores.notifications.underTenPercent)
        XCTAssertTrue(requestedPermission)
    }

    func testImportSkipsAccountsThisMacDoesNotHave() throws {
        let stores = makeStores()
        var document = CustomizationDocument(stores)
        document.providers?.append(.init(id: "codex@ffffffff", enabled: true, menuBarVisible: true, metrics: []))
        let response = try CLI.apply(.parse(["import"], document: document), to: stores)
        XCTAssertTrue(try XCTUnwrap(response.notes?.first).contains("codex@ffffffff"))
    }

    func testOpenCodeAccountRowsStayPrivateAndSkipWhenMissing() throws {
        let provider = Provider(id: "opencode", displayName: "OpenCode", icon: .providerMark("opencode"))
        func stores(accounts: [String]) -> CustomizationStores {
            let registry = WidgetRegistry(providers: [provider], descriptors: [
                .percent(id: "opencode.session", provider: provider, title: "Session"),
            ] + accounts.map {
                .percent(id: "opencode.session.account.\($0)", provider: provider, title: "Session (me@example.com)")
            })
            let enablement = ProviderEnablementStore(defaults: defaults)
            return .testing(
                registry: registry,
                layout: LayoutStore(registry: registry, defaults: defaults, isProviderEnabled: enablement.isEnabled),
                enablement: enablement, defaults: defaults
            )
        }
        let saved = CustomizationDocument(stores(accounts: ["aa", "bb"]))
        let text = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        XCTAssertTrue(text.contains("opencode.session.account.bb"))
        XCTAssertFalse(text.contains("me@example.com"))

        let response = try CLI.apply(.parse(["import"], document: saved), to: stores(accounts: ["aa"]))
        let note = try XCTUnwrap(response.notes?.first)
        XCTAssertTrue(note.contains("opencode.session.account.bb"))
        XCTAssertFalse(note.contains("account.aa"))
    }

    // MARK: - Command line

    func testCommandShapes() {
        for text in ["move zai", "move zai sideways", "move zai Weekly Session last", "metric zai pin now", "reset", "undo now",
                     "settings set density", "settings get", "settings get theme dark", "settings", "import"] {
            XCTAssertThrowsError(try CLI.Request.parse(text.split(separator: " ").map(String.init)), text)
        }
        XCTAssertEqual(CLI.Move(["codex", "7 Days", "after", "Weekly"])?.metric, "7 Days")
        XCTAssertEqual(CLI.Move(["codex", "after", "claude"])?.place, .after("claude"))
    }

    func testImportRefusesPipesAndOversizedFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pipe = folder.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, S_IRUSR | S_IWUSR), 0)
        let large = folder.appendingPathComponent("large.json")
        try Data(count: (1 << 20) + 1).write(to: large)
        for input in [pipe, large, folder] {
            do {
                _ = try await CLI.run(["import", input.path, "--check"], bundleIdentifier: suite)
                XCTFail("Import should reject \(input.lastPathComponent)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("regular layout file no larger than 1 MiB"))
            }
        }
    }

    /// The real route: a request file, a notification to the app, and its reply.
    func testCommandsReachTheAppAndLayoutFilesRoundTrip() async throws {
        let stores = makeStores()
        let observer = CLI.observe(bundleIdentifier: suite) { try CLI.apply($0, to: stores) }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("layout.json").path

        _ = try await CLI.run(["export", file], bundleIdentifier: suite)
        do {
            _ = try await CLI.run(["export", file], bundleIdentifier: suite)
            XCTFail("an existing file must not be replaced")
        } catch { XCTAssertTrue(error.localizedDescription.contains("--force")) }
        _ = try await CLI.run(["export", file, "--force"], bundleIdentifier: suite)

        let moved = try await CLI.run(["move", "zai", "first", "--table"], bundleIdentifier: suite)
        XCTAssertTrue(moved.text.split(separator: "\n")[1].hasPrefix("Z.ai"), moved.text)
        let checked = try await CLI.run(["import", file, "--check", "--table"], bundleIdentifier: suite)
        XCTAssertEqual(checked.text, "Layout is valid. Nothing was changed.")
        XCTAssertEqual(stores.layout.orderedProviderIDs().first, "zai")
        _ = try await CLI.run(["import", file], bundleIdentifier: suite)
        XCTAssertEqual(stores.layout.orderedProviderIDs().first, "claude")
        let settings = try await CLI.run(["settings", "list", "--table"], bundleIdentifier: suite)
        XCTAssertTrue(settings.text.contains("panel-style"))
        let focus = try await CLI.run(["settings", "get", "token-speed-focus", "--table"], bundleIdentifier: suite)
        XCTAssertTrue(focus.text.contains("response-time"))
        XCTAssertFalse(focus.text.contains("panel-style"))
    }
}
