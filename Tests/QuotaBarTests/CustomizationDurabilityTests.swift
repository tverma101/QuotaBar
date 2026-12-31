import Foundation
import XCTest
@testable import QuotaBar

/// Regression tests for macOS customization durability: corruption quarantine & verified envelope
/// recovery, undoable resets with backup snapshots, coherent seed markers, interleaved disabled
/// drag preservation, full family→account identity migration, and portable profile parity.
@MainActor
final class CustomizationDurabilityTests: XCTestCase {
    func testCorruptLayoutKeysAreQuarantinedAndRecoveredFromVerifiedEnvelope() throws {
        let defaults = makeDefaults("CorruptEnvelopeRecovery")
        let registry = makeRegistry(providers: [
            ("claude", ["session", "weekly", "extra"]),
            ("cursor", ["usage", "api"]),
            ("devin", ["daily", "weekly"]),
        ])
        let store = LayoutStore(
            registry: registry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.weekly", "cursor.usage", "devin.daily"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["claude.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        store.applyProviderOrder(["devin", "cursor", "claude"])
        store.setMetricEnabled("claude.extra", true)
        store.setPinned(true, for: "claude.weekly")
        _ = store.setProviderExpanded(true, for: "claude")

        // Corrupt multiple primary UserDefaults keys (bad JSON bytes + wrong-typed string array).
        let corruptBytes = Data("{not valid json".utf8)
        defaults.set(corruptBytes, forKey: "layout")
        defaults.set(corruptBytes, forKey: "layout.providerOrder")
        defaults.set("wrong-type-string", forKey: "layout.menuBarPins")

        let recovered = LayoutStore(
            registry: registry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.weekly", "cursor.usage", "devin.daily"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["claude.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )

        XCTAssertEqual(recovered.orderedProviderIDs(), ["devin", "cursor", "claude"])
        XCTAssertTrue(recovered.isMetricEnabled("claude.extra"))
        XCTAssertTrue(recovered.isPinned("claude.weekly"))
        XCTAssertEqual(defaults.data(forKey: "layout.quarantine"), corruptBytes)
        XCTAssertEqual(defaults.data(forKey: "layout.providerOrder.quarantine"), corruptBytes)
        XCTAssertEqual(defaults.string(forKey: "layout.menuBarPins.quarantine"), "wrong-type-string")

        // Recovery must heal the primary keys so quarantine is strictly one-shot.
        defaults.removeObject(forKey: "layout.quarantine")
        defaults.removeObject(forKey: "layout.providerOrder.quarantine")
        defaults.removeObject(forKey: "layout.menuBarPins.quarantine")
        let reloaded = LayoutStore(
            registry: registry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.weekly", "cursor.usage", "devin.daily"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["claude.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        XCTAssertEqual(reloaded.orderedProviderIDs(), ["devin", "cursor", "claude"])
        XCTAssertTrue(reloaded.isMetricEnabled("claude.extra"))
        XCTAssertTrue(reloaded.isPinned("claude.weekly"))
        XCTAssertNil(defaults.object(forKey: "layout.quarantine"), "healed primary key must not re-quarantine on relaunch")
        XCTAssertNil(defaults.object(forKey: "layout.providerOrder.quarantine"))
        XCTAssertNil(defaults.object(forKey: "layout.menuBarPins.quarantine"))
    }

    func testResetToDefaultRebuildsAllSeedMarkersAndIsUndoableWithBackupSnapshot() throws {
        let defaults = makeDefaults("ResetSeedMarkersAndUndo")
        let registry = makeRegistry(providers: [
            ("claude", ["session", "weekly", "extra"]),
            ("cursor", ["usage", "api"]),
        ])
        let store = LayoutStore(
            registry: registry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.weekly", "cursor.usage"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["claude.session", "cursor.usage"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: ["claude.weekly"]
        )
        store.applyProviderOrder(["cursor", "claude"])
        store.setMetricEnabled("claude.extra", true)
        store.setMenuBarProviderVisible(false, for: "cursor")

        store.resetToDefault()
        XCTAssertEqual(store.backupSnapshotCountForTesting, 1, "resetToDefault must record a preReset backup snapshot")
        XCTAssertEqual(store.orderedProviderIDs(), ["claude", "cursor"])
        XCTAssertFalse(store.isMetricEnabled("claude.extra"))
        XCTAssertTrue(store.isMenuBarProviderVisible(for: "cursor"))

        // Verify all 4 seed markers were rebuilt coherently (H2).
        XCTAssertNotNil(defaults.data(forKey: "layout.seededDefaults"))
        XCTAssertNotNil(defaults.data(forKey: "layout.seededAccountPins"))
        XCTAssertNotNil(defaults.data(forKey: "layout.seededDefaultPins"))
        XCTAssertNotNil(defaults.data(forKey: "layout.seededExpandOnEnable"))

        // Undo must completely restore the pre-reset layout + menu-bar visibility.
        XCTAssertTrue(store.canUndo)
        XCTAssertTrue(store.undo())
        XCTAssertEqual(store.orderedProviderIDs(), ["cursor", "claude"])
        XCTAssertTrue(store.isMetricEnabled("claude.extra"))
        XCTAssertFalse(store.isMenuBarProviderVisible(for: "cursor"))
    }

    func testDashboardReorderProviderPreservesInterleavedDisabledAndDormantProviders() {
        let defaults = makeDefaults("ReorderPreservesDisabled")
        let fullRegistry = makeRegistry(providers: [
            ("a", ["m"]),
            ("b", ["m"]),
            ("c", ["m"]),
            ("d", ["m"]),
            ("e", ["m"]),
        ])
        let enabled: Set<String> = ["a", "c", "e"]
        let store = LayoutStore(
            registry: fullRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["a.m", "b.m", "c.m", "d.m", "e.m"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: [],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: [],
            isProviderEnabled: { enabled.contains($0) }
        )
        // Initial order: a (on), b (off), c (on), d (off), e (on).
        XCTAssertEqual(store.providerOrder, ["a", "b", "c", "d", "e"])
        // Drag enabled `e` before enabled `a` on the dashboard.
        XCTAssertTrue(store.reorderProvider(dragged: "e", target: "a"))
        // Disabled `b` and `d` must remain at indices 1 and 3, NOT pushed to the tail!
        XCTAssertEqual(store.providerOrder, ["e", "b", "a", "d", "c"])
    }

    func testFamilyToAccountMigrationTransfersAllLayoutAndAuxiliaryFields() throws {
        let defaults = makeDefaults("FamilyToAccountMigration")
        let familyRegistry = makeRegistry(providers: [
            ("claude", ["session", "weekly", "extra"]),
            ("codex", ["session", "weekly", "extra"]),
        ])
        let initial = LayoutStore(
            registry: familyRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "codex.session", "codex.weekly"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["codex.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        initial.setMetricEnabled("codex.extra", true)
        initial.setPinned(true, for: "codex.weekly")
        let divider = "codex::divider"
        XCTAssertTrue(initial.applyMetricDividerOrder(
            ["codex.extra", "codex.weekly", divider, "codex.session"],
            dragged: "codex.extra",
            dividerID: divider,
            in: "codex"
        ))

        // Relaunch with scoped account `codex@11223344` added alongside `codex`.
        let scopedRegistry = makeRegistry(providers: [
            ("claude", ["session", "weekly", "extra"]),
            ("codex", ["session", "weekly", "extra"]),
            ("codex@11223344", ["session", "weekly", "extra"]),
        ])
        let migrated = LayoutStore(
            registry: scopedRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "codex.session", "codex.weekly", "codex@11223344.session", "codex@11223344.weekly"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["codex.session", "codex@11223344.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )

        XCTAssertTrue(migrated.isMetricEnabled("codex@11223344.extra"), "placed metrics should inherit from family")
        XCTAssertTrue(migrated.isPinned("codex@11223344.weekly"), "pins should inherit from family")
        XCTAssertTrue(migrated.expandedMetricIDs.contains("codex@11223344.session"), "on-demand state should inherit from family")
        XCTAssertEqual(
            migrated.orderedSupportedMetrics(for: "codex@11223344").map(\.id),
            ["codex@11223344.extra", "codex@11223344.weekly", "codex@11223344.session"]
        )

        // Direct identity move via Rust engine + auxiliary stores.
        migrated.setMenuBarProviderVisible(false, for: "codex")
        XCTAssertTrue(migrated.migrateProviderIdentity(from: "codex", to: "codex@aabbccdd"))
        XCTAssertFalse(migrated.isMenuBarProviderVisible(for: "codex@aabbccdd"))

        let snooze = MenuBarSnoozeStore(defaults: defaults)
        snooze.setSubscriptionEnabled("codex", enabled: false)
        let future = Date().addingTimeInterval(3600)
        snooze.snoozeUntilReset(providerID: "codex", resetsAt: future)
        snooze.migrateProviderID(from: "codex", to: "codex@aabbccdd")
        XCTAssertTrue(snooze.isSubscriptionEnabled("codex"))
        XCTAssertFalse(snooze.isSubscriptionEnabled("codex@aabbccdd"))
        XCTAssertNotNil(snooze.manualSnoozeUntil["codex@aabbccdd"])

        var focus = CostFocusedCards()
        focus["codex"] = .cost
        let movedFocus = focus.migrating(from: "codex", to: "codex@aabbccdd")
        XCTAssertEqual(movedFocus["codex"], .tokens)
        XCTAssertEqual(movedFocus["codex@aabbccdd"], .cost)
    }

    func testProviderEnablementCorruptValueQuarantinesAndNeverEntersLegacyAllOnMode() {
        let defaults = makeDefaults("EnablementCorruption")
        let initial = ProviderEnablementStore(defaults: defaults)
        initial.seedEnabledProviders(["claude", "codex"])
        initial.setEnabled(true, for: "devin")
        XCTAssertTrue(initial.isEnabled("devin"))
        XCTAssertFalse(initial.isEnabled("zai"))

        // Corrupt primary key with wrong type (non-array).
        defaults.set("corrupt-string-not-array", forKey: "openusage.enabledProviders.v1")
        let recovered = ProviderEnablementStore(defaults: defaults)

        XCTAssertNotNil(recovered.enabledIDs, "corrupt enabledProviders must NEVER drop into legacy disabled-list mode")
        XCTAssertTrue(recovered.isEnabled("devin"), "should recover enabled set from verified Rust envelope")
        XCTAssertFalse(recovered.isEnabled("zai"), "turned-off providers must stay off")
        XCTAssertEqual(defaults.string(forKey: "openusage.enabledProviders.v1.quarantine"), "corrupt-string-not-array")

        // When BOTH primary and envelope are corrupt, fall back to core defaults rather than legacy all-on.
        defaults.set("corrupt-again", forKey: "openusage.enabledProviders.v1")
        defaults.set(Data("corrupt-envelope".utf8), forKey: "openusage.enabledProviders.envelope.v1")
        let safeFallback = ProviderEnablementStore(defaults: defaults)
        XCTAssertEqual(safeFallback.enabledIDs, ProviderEnablementPersistence.initiallyEnabledProviderIDs)
        XCTAssertFalse(safeFallback.isEnabled("zai"))
    }

    func testProviderAccountsStoreCorruptPrimaryRecoversFromVerifiedBackupEnvelope() {
        let defaults = makeDefaults("AccountsCorruption")
        let store = ProviderAccountsStore(defaults: defaults)
        store.reconcile(with: [
            .init(
                family: "codex",
                identityKey: "acct-alpha",
                label: "Alpha",
                sources: [.init(kind: .defaultHome, anchor: "/tmp/codex-a", holdsDefaultSource: true)]
            ),
            .init(
                family: "codex",
                identityKey: "acct-beta",
                label: "Beta",
                sources: [.init(kind: .configuredHome, anchor: "/tmp/codex-b", holdsDefaultSource: false)]
            ),
        ])
        let originalIDs = store.records.map(\.id)
        XCTAssertEqual(originalIDs.count, 2)

        // Corrupt primary key.
        let badBytes = Data("not-json-accounts".utf8)
        defaults.set(badBytes, forKey: ProviderAccountsStore.storageKey)

        let reloaded = ProviderAccountsStore(defaults: defaults)
        XCTAssertEqual(reloaded.records.map(\.id), originalIDs, "account registry must recover from verified backup envelope")
        XCTAssertEqual(defaults.data(forKey: ProviderAccountsStore.quarantineStorageKey), badBytes)
    }

    func testSavedLayoutsCorruptDataIsQuarantinedAndRecoveredOrResetCleanly() throws {
        let defaults = makeDefaults("SavedLayoutsCorruption")
        let stores = makeStores(defaults: defaults)
        let saved = SavedLayouts(stores: stores)
        let lib = try saved.save(name: "Work")
        XCTAssertEqual(lib.entries.count, 1)

        // Corrupt primary key: should quarantine and recover from verified envelope.
        let bad = Data("corrupt-saved-layouts".utf8)
        defaults.set(bad, forKey: SavedLayouts.key)
        let recovered = try saved.load()
        XCTAssertEqual(recovered.entries.map(\.name), ["Work"])
        XCTAssertEqual(defaults.data(forKey: "\(SavedLayouts.key).quarantine"), bad)

        // Corrupt both primary and envelope: must quarantine and return empty Library rather than throwing forever.
        defaults.set(bad, forKey: SavedLayouts.key)
        defaults.set(bad, forKey: "quotabar.savedLayouts.envelope.v1")
        let empty = try saved.load()
        XCTAssertTrue(empty.entries.isEmpty)
        XCTAssertNoThrow(try saved.save(name: "Fresh"))
    }

    func testSnoozeMixedCorruptEntriesPreservesValidOnesAndLinkPolicyResetClearsKeys() {
        let defaults = makeDefaults("SnoozeAndLinks")
        let future = Date().addingTimeInterval(1800).timeIntervalSince1970
        defaults.set(["claude": future, "broken": "not-a-timestamp"], forKey: MenuBarSnoozeStore.manualSnoozeUntilKey)

        let snooze = MenuBarSnoozeStore(defaults: defaults)
        XCTAssertNotNil(snooze.manualSnoozeUntil["claude"], "valid manual snooze must survive a corrupt sibling entry")
        XCTAssertNil(snooze.manualSnoozeUntil["broken"])

        let policy = CodexAccountLinkPolicy(defaults: defaults)
        policy.setMode(.linkOnly, identity: "acct-1")
        policy.restore(identity: "acct-1")
        XCTAssertEqual(policy.status(identity: "acct-1").mode, .linkOnly)
        policy.resetAll()
        XCTAssertEqual(policy.status(identity: "acct-1").mode, .automatic)
    }

    func testPortableProfileRoundTripsShowProviderBreakdownFlagsAndWindowsDefaultSpendPeriods() throws {
        let defaults = makeDefaults("PortableRoundTrip")
        let stores = makeStores(defaults: defaults)
        defaults.set(true, forKey: TotalSpendSetting.breakdownKey)
        stores.dataStore.spendPeriods.middle = .init(preset: .custom, customDays: 14)
        stores.layout.setMetricEnabled("claude.session", false)
        stores.layout.setMetricEnabled("claude.session", true)
        XCTAssertTrue(stores.layout.explicitlyEnabledMetricIDs.contains("claude.session"))

        let exportedData = try PortableLayoutProfile.export(from: stores)
        let exported = try CustomizationDocument.read(exportedData)
        XCTAssertEqual(exported.settings?["show-provider-breakdown"], "on")
        let claudeSession = try XCTUnwrap(
            exported.providers?.first(where: { $0.id == "claude" })?.metrics.first(where: { $0.id == "claude.session" })
        )
        XCTAssertEqual(claudeSession.explicitlyEnabled, true)

        // Windows profile with windowsDefaultSpendPeriods: true resets spend periods cleanly in one undo step.
        let windowsProfile = try CustomizationDocument.read(Data("""
        {
          "schema": "quotabar.layout.v1",
          "settings": { "show-provider-breakdown": "off" },
          "windowsDefaultSpendPeriods": true,
          "providers": [
            {
              "id": "claude",
              "enabled": true,
              "menuBarVisible": false,
              "metrics": [
                { "id": "claude.session", "visible": false, "onDemand": false, "pinned": false },
                { "id": "claude.weekly", "visible": true, "onDemand": true, "pinned": true }
              ]
            }
          ]
        }
        """.utf8))
        let preview = try PortableLayoutProfile.preview(windowsProfile, for: stores)
        XCTAssertTrue(preview.canApply)

        let depthBefore = stores.layout.undoDepthForTesting
        _ = try preview.document.apply(to: stores)
        XCTAssertEqual(defaults.bool(forKey: TotalSpendSetting.breakdownKey), false)
        XCTAssertEqual(stores.dataStore.spendPeriods, SpendPeriodSettings())
        XCTAssertEqual(stores.layout.undoDepthForTesting, depthBefore + 1, "import must record a single undo step")
        XCTAssertEqual(stores.layout.backupSnapshotCountForTesting, 1, "import must record a preImport backup snapshot")

        // Single undo restores both metric layout AND menu-bar visibility.
        XCTAssertTrue(stores.layout.undo())
        XCTAssertTrue(stores.layout.isMetricEnabled("claude.session"))
        XCTAssertTrue(stores.layout.isMenuBarProviderVisible(for: "claude"))

        // Conflicting windowsDefaultSpendPeriods + explicit first-period must be rejected.
        let conflicting = try CustomizationDocument.read(Data("""
        {
          "schema": "quotabar.layout.v1",
          "settings": { "first-period": "today" },
          "windowsDefaultSpendPeriods": true
        }
        """.utf8))
        XCTAssertThrowsError(try PortableLayoutProfile.preview(conflicting, for: stores))
    }

    func testSeedMarkersAndMenuBarPreferencesRecoverFromVerifiedEnvelopeWhenCorrupted() {
        let defaults = makeDefaults("SeedMarkersAndMenuBarRecovery")
        let registry = makeRegistry(providers: [
            ("claude", ["session", "weekly"]),
            ("codex", ["session", "weekly"]),
            ("codex@11223344", ["session", "weekly"]),
        ])
        let store = LayoutStore(
            registry: registry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "codex.session", "codex@11223344.session"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["claude.session", "codex.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: ["claude.weekly"]
        )
        store.menuBarStyle = .bars
        store.showsMenuBarUsage = false
        store.setSuppressCodexMenuBar(true)
        store.showsDisabledProviderUsage = false

        // Corrupt menu-bar preferences + all seed marker keys.
        let badBytes = Data("{broken".utf8)
        defaults.set("invalid-style-value", forKey: "layout.menuBarStyle")
        defaults.set("not-a-bool", forKey: "layout.showsMenuBarUsage")
        defaults.set("not-a-bool", forKey: "layout.suppressCodexMenuBar")
        defaults.set("not-a-bool", forKey: "layout.showsDisabledProviderUsage")
        defaults.set(badBytes, forKey: "layout.seededDefaults")
        defaults.set(badBytes, forKey: "layout.seededDefaultPins")
        defaults.set(badBytes, forKey: "layout.seededExpandOnEnable")
        defaults.set(badBytes, forKey: "layout.seededAccountLayouts")

        let persistence = LayoutPersistence(defaults: defaults, storageKey: "layout")
        XCTAssertNotNil(persistence.loadSeededDefaults())
        XCTAssertNotNil(persistence.loadSeededDefaultPins())
        XCTAssertNotNil(persistence.loadSeededExpandOnEnable())
        XCTAssertEqual(persistence.loadSeededAccountLayouts(), ["codex@11223344"])

        let recovered = LayoutStore(
            registry: registry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "codex.session", "codex@11223344.session"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["claude.session", "codex.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: ["claude.weekly"]
        )
        XCTAssertEqual(recovered.menuBarStyle, .bars)
        XCTAssertFalse(recovered.showsMenuBarUsage)
        XCTAssertTrue(recovered.suppressCodexMenuBar)
        XCTAssertFalse(recovered.showsDisabledProviderUsage)
        XCTAssertEqual(defaults.string(forKey: "layout.menuBarStyle.quarantine"), "invalid-style-value")
        XCTAssertEqual(defaults.string(forKey: "layout.showsMenuBarUsage.quarantine"), "not-a-bool")
        XCTAssertEqual(defaults.data(forKey: "layout.seededDefaults.quarantine"), badBytes)
    }

    func testResetToDefaultAndUndoRestoresPreResetSeedMarkers() {
        let defaults = makeDefaults("ResetUndoSeedMarkers")
        let registry = makeRegistry(providers: [
            ("codex", ["session", "weekly"]),
            ("codex@11223344", ["session", "weekly"]),
        ])
        let store = LayoutStore(
            registry: registry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["codex.session", "codex@11223344.session"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["codex.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        let persistence = LayoutPersistence(defaults: defaults, storageKey: "layout")
        XCTAssertEqual(persistence.loadSeededAccountLayouts(), ["codex@11223344"])
        let pinsBeforeReset = persistence.loadSeededAccountPins()

        store.resetToDefault()
        XCTAssertEqual(persistence.loadSeededAccountLayouts(), [])
        XCTAssertEqual(persistence.loadSeededAccountPins(), [])

        XCTAssertTrue(store.undo())
        XCTAssertEqual(persistence.loadSeededAccountLayouts(), ["codex@11223344"])
        XCTAssertEqual(persistence.loadSeededAccountPins(), pinsBeforeReset)
    }

    func testResetToDefaultAndUndoStartingFromNilSeedMarkersClearsNewlyCreatedMarkers() {
        let defaults = makeDefaults("ResetUndoNilSeedMarkers")
        let registry = makeRegistry(providers: [
            ("claude", ["session", "weekly"]),
        ])
        let store = LayoutStore(
            registry: registry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["claude.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        // Fresh single-family store has no scoped account markers yet.
        let persistence = LayoutPersistence(defaults: defaults, storageKey: "layout")
        XCTAssertNil(persistence.loadSeededAccountLayouts())
        XCTAssertNil(persistence.loadSeededAccountPins())

        store.setMetricEnabled("claude.weekly", true)
        store.resetToDefault()
        XCTAssertEqual(persistence.loadSeededAccountLayouts(), [])
        XCTAssertEqual(persistence.loadSeededAccountPins(), [])

        XCTAssertTrue(store.undo())
        XCTAssertTrue(store.isMetricEnabled("claude.weekly"))
        XCTAssertNil(persistence.loadSeededAccountLayouts(), "undo must clear newly created marker keys back to nil")
        XCTAssertNil(persistence.loadSeededAccountPins(), "undo must clear newly created marker keys back to nil")
    }

    func testScopedAccountIntentionallyClearedOrAllAlwaysVisibleDoesNotResurrectFamilyLayout() {
        let defaults = makeDefaults("ScopedAccountOneTimeLayoutCopy")
        let familyRegistry = makeRegistry(providers: [
            ("codex", ["session", "weekly", "extra"]),
        ])
        let initial = LayoutStore(
            registry: familyRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["codex.session", "codex.weekly"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["codex.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        initial.setMetricEnabled("codex.extra", true)
        let divider = "codex::divider"
        XCTAssertTrue(initial.applyMetricDividerOrder(
            ["codex.extra", divider, "codex.session", "codex.weekly"],
            dragged: "codex.session",
            dividerID: divider,
            in: "codex"
        ))

        let scopedRegistry = makeRegistry(providers: [
            ("codex", ["session", "weekly", "extra"]),
            ("codex@11223344", ["session", "weekly", "extra"]),
        ])
        let firstScopedLaunch = LayoutStore(
            registry: scopedRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["codex.session", "codex.weekly", "codex@11223344.session", "codex@11223344.weekly"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["codex.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        // First launch copies family placement and On Demand once.
        XCTAssertTrue(firstScopedLaunch.isMetricEnabled("codex@11223344.extra"))
        XCTAssertTrue(firstScopedLaunch.expandedMetricIDs.contains("codex@11223344.session"))

        // User intentionally disables all metrics on the scoped account AND moves all to Always Visible.
        for metric in ["session", "weekly", "extra"] {
            firstScopedLaunch.setMetricEnabled("codex@11223344.\(metric)", false)
        }
        let accountDivider = "codex@11223344::divider"
        XCTAssertTrue(firstScopedLaunch.applyMetricDividerOrder(
            ["codex@11223344.session", "codex@11223344.weekly", "codex@11223344.extra", accountDivider],
            dragged: "codex@11223344.session",
            dividerID: accountDivider,
            in: "codex@11223344"
        ))

        // Relaunch: neither cleared metrics nor On Demand flags may resurrect from `codex`.
        let relaunched = LayoutStore(
            registry: scopedRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["codex.session", "codex.weekly", "codex@11223344.session", "codex@11223344.weekly"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["codex.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        XCTAssertFalse(relaunched.isMetricEnabled("codex@11223344.session"))
        XCTAssertFalse(relaunched.isMetricEnabled("codex@11223344.weekly"))
        XCTAssertFalse(relaunched.isMetricEnabled("codex@11223344.extra"))
        XCTAssertFalse(relaunched.expandedMetricIDs.contains("codex@11223344.session"))
        XCTAssertFalse(relaunched.expandedMetricIDs.contains("codex@11223344.weekly"))
    }

    func testMigrateProviderIdentityRecordsBackupAndPreservesNonPinnableActivePins() {
        let defaults = makeDefaults("MigrateBackupAndNonPinnablePins")
        let codex = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
        let scoped = Provider(id: "codex@aabbccdd", displayName: "Codex Work", icon: .providerMark("codex"))
        let sample = WidgetData(title: "Note", icon: codex.icon, kind: .percent, used: 10, limit: 100)
        let registry = WidgetRegistry(
            providers: [codex, scoped],
            descriptors: [
                WidgetDescriptor(id: "codex.session", providerID: "codex", metricLabel: "session", sample: sample, pinnable: true),
                WidgetDescriptor(id: "codex@aabbccdd.session", providerID: "codex@aabbccdd", metricLabel: "session", sample: sample, pinnable: true),
                WidgetDescriptor(id: "codex@aabbccdd.note", providerID: "codex@aabbccdd", metricLabel: "note", sample: sample, pinnable: false),
            ]
        )
        // Seed a dormant pin `codex.note` (from another build where `note` was pinnable) + active `codex.session`.
        defaults.set(try! JSONEncoder().encode([PlacedWidget(descriptorID: "codex.session")]), forKey: "layout")
        defaults.set(["codex.session", "codex.note"], forKey: "layout.menuBarPins")

        let store = LayoutStore(
            registry: registry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["codex.session"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: [],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        XCTAssertEqual(store.backupSnapshotCountForTesting, 0)
        XCTAssertTrue(store.migrateProviderIdentity(from: "codex", to: "codex@aabbccdd"))
        XCTAssertEqual(store.backupSnapshotCountForTesting, 1, "migrateProviderIdentity must record a preMigration backup")
        XCTAssertTrue(store.isPinned("codex@aabbccdd.session"))
        XCTAssertFalse(store.isPinned("codex@aabbccdd.note"), "non-pinnable active descriptor must stay out of active pins")

        let savedPins = Set(defaults.stringArray(forKey: "layout.menuBarPins") ?? [])
        XCTAssertTrue(savedPins.contains("codex@aabbccdd.session"))
        XCTAssertTrue(savedPins.contains("codex@aabbccdd.note"), "non-pinnable active pin must survive in preserved pins")
    }

    // MARK: - Helpers

    private func makeDefaults(_ name: String) -> UserDefaults {
        let suite = "OpenUsageTests.CustomizationDurability.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeRegistry(providers: [(String, [String])]) -> WidgetRegistry {
        let models = providers.map { id, _ in
            Provider(id: id, displayName: id, icon: .providerMark("claude"))
        }
        let descriptors = providers.flatMap { id, metrics -> [WidgetDescriptor] in
            let provider = Provider(id: id, displayName: id, icon: .providerMark("claude"))
            return metrics.map { metric in
                WidgetDescriptor(
                    id: "\(id).\(metric)",
                    providerID: id,
                    metricLabel: metric,
                    sample: WidgetData(
                        title: metric,
                        icon: provider.icon,
                        kind: .percent,
                        used: 20,
                        limit: 100
                    )
                )
            }
        }
        return WidgetRegistry(providers: models, descriptors: descriptors)
    }

    private func makeStores(defaults: UserDefaults) -> CustomizationStores {
        let providers = [
            Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude")),
            Provider(id: "zai", displayName: "Z.ai", icon: .providerMark("zai")),
        ]
        let registry = WidgetRegistry(providers: providers, descriptors: providers.flatMap { provider in
            [
                .percent(id: "\(provider.id).session", provider: provider, title: "Session"),
                .percent(id: "\(provider.id).weekly", provider: provider, title: "Weekly"),
            ] + WidgetDescriptor.spendTiles(provider: provider)
        })
        let enablement = ProviderEnablementStore(defaults: defaults)
        return .testing(
            registry: registry,
            layout: LayoutStore(registry: registry, defaults: defaults, isProviderEnabled: enablement.isEnabled),
            enablement: enablement,
            defaults: defaults
        )
    }
}
