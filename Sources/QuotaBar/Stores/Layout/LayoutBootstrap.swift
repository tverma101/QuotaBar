import Foundation

/// The owner-approved defaults and the legacy baseline used when an existing user has no seed marker.
struct LayoutDefaultSet {
    let metricIDs: [String]
    let migrationBaselineMetricIDs: [String]
    let pinnedMetricIDs: [String]
    let migrationBaselinePinnedMetricIDs: [String]
    let expandedMetricIDs: [String]
}

/// Saved customizations for providers, accounts, or metrics not currently registered in
/// `WidgetRegistry` (for example: an account card temporarily absent from discovery, a deferred
/// inventory reload, or a metric only present in another build). Kept out of active UI and caps
/// while absent, and merged back on every save so customizations survive intact when those
/// providers or metrics return.
struct PreservedLayoutState: Equatable {
    var placed: [PlacedWidget] = []
    /// Full saved metric orders for absent providers, and for registered providers whose saved
    /// order contains dormant (temporarily unregistered) metric IDs.
    var metricOrderByProvider: [String: [String]] = [:]
    var pinnedMetricIDs: Set<String> = []
    var expandedMetricIDs: Set<String> = []
    var expandOnEnableIDs: Set<String> = []
    var expandedProviderIDs: Set<String> = []
    var explicitlyEnabledMetricIDs: Set<String> = []

    mutating func removeProvider(_ providerID: String) {
        let prefix = "\(providerID)."
        placed.removeAll { $0.descriptorID.hasPrefix(prefix) }
        metricOrderByProvider.removeValue(forKey: providerID)
        pinnedMetricIDs = pinnedMetricIDs.filter { !$0.hasPrefix(prefix) }
        expandedMetricIDs = expandedMetricIDs.filter { !$0.hasPrefix(prefix) }
        expandOnEnableIDs = expandOnEnableIDs.filter { !$0.hasPrefix(prefix) }
        expandedProviderIDs.remove(providerID)
        explicitlyEnabledMetricIDs = explicitlyEnabledMetricIDs.filter { !$0.hasPrefix(prefix) }
    }
}

/// Everything `LayoutStore` needs at the end of startup, plus the small set of migration writes that
/// should be made after its stored properties are initialized.
struct LayoutInitialState {
    let placed: [PlacedWidget]
    let providerOrder: [String]
    let metricOrderByProvider: [String: [String]]
    let pinnedMetricIDs: Set<String>
    let expandedMetricIDs: Set<String>
    let expandedProviderIDs: Set<String>
    let defaultExpandedOnEnableIDs: Set<String>
    let menuBarStyle: MenuBarStyle
    let preserved: PreservedLayoutState

    let shouldPersistPlaced: Bool
    let shouldPersistMetricOrder: Bool
    let shouldPersistPins: Bool
    let shouldPersistExpanded: Bool
    let shouldPersistExpandOnEnable: Bool
    let seededDefaultsToPersist: Set<String>?
    let seededAccountPinsToPersist: Set<String>?
    let seededAccountLayoutsToPersist: Set<String>?
    let seededDefaultPinsToPersist: Set<String>?
    let seededExpandOnEnableToPersist: Set<String>?
}

/// Loads a layout for a fresh install or an existing user. This keeps startup/default-upgrade policy in
/// one place and leaves `LayoutStore` responsible for live actions after initialization.
@MainActor
enum LayoutBootstrap {
    static func load(
        registry: WidgetRegistry,
        persistence: LayoutPersistence,
        defaults: LayoutDefaultSet
    ) -> LayoutInitialState {
        let hasStoredLayout = persistence.hasStoredLayout
        let retired = LayoutOrdering.retiredDescriptorIDs

        let rawPlaced = persistence.loadPlaced()
        let strippedRetiredPlaced = rawPlaced?.contains { retired.contains($0.descriptorID) } ?? false
        let sanitizedPlaced = rawPlaced?.filter { !retired.contains($0.descriptorID) }
        let savedPlaced = sanitizedPlaced?.filter { registry.descriptor(id: $0.descriptorID) != nil }
        var seenPreservedPlaced = Set<String>()
        let preservedPlaced = (sanitizedPlaced ?? []).filter { widget in
            registry.descriptor(id: widget.descriptorID) == nil
                && seenPreservedPlaced.insert(widget.descriptorID).inserted
        }
        var startingPlaced = savedPlaced ?? defaults.metricIDs
            .filter { registry.descriptor(id: $0) != nil }
            .map { PlacedWidget(descriptorID: $0) }
        // H8: Carry saved family placement (`claude.weekly`) onto a newly scoped account
        // (`claude@hash.weekly`) at most once per account (gated by `seededAccountLayouts`) so
        // explicitly clearing all metrics for an account never resurrects family placement on relaunch.
        let loadedSeededAccountLayouts = persistence.loadSeededAccountLayouts()
        var seededAccountLayouts = Set(loadedSeededAccountLayouts ?? [])
        var shouldPersistSeededAccountLayouts = false
        let accountsEligibleForFamilyLayoutCopy: Set<String> = Set(
            registry.providers.compactMap { provider in
                let family = ProviderAccountID.family(of: provider.id)
                guard provider.id != family, ProviderAccountID.families.contains(family),
                      !seededAccountLayouts.contains(provider.id)
                else { return nil }
                return provider.id
            }
        )
        var migratedAccountPlacement = false
        if let sanitizedPlaced {
            let savedIDs = Set(sanitizedPlaced.map(\.descriptorID))
            var startingIDs = Set(startingPlaced.map(\.descriptorID))
            for provider in registry.providers where accountsEligibleForFamilyLayoutCopy.contains(provider.id) {
                let accountDescriptors = registry.descriptors(for: provider.id)
                let hasSavedAccountPlacement = accountDescriptors.contains { savedIDs.contains($0.id) }
                let hasSavedFamilyPlacement = accountDescriptors.contains { descriptor in
                    familyMetricID(for: descriptor).map { savedIDs.contains($0) } ?? false
                }
                guard !hasSavedAccountPlacement, hasSavedFamilyPlacement else { continue }
                for descriptor in accountDescriptors {
                    guard let familyID = familyMetricID(for: descriptor),
                          savedIDs.contains(familyID),
                          startingIDs.insert(descriptor.id).inserted
                    else { continue }
                    startingPlaced.append(PlacedWidget(descriptorID: descriptor.id))
                    migratedAccountPlacement = true
                }
            }
        }
        let seededResult = seedNewDefaultMetrics(
            into: startingPlaced,
            persistence: persistence,
            hasStoredLayout: hasStoredLayout,
            registry: registry,
            defaults: defaults
        )

        let providerOrder = persistence.loadProviderOrder() ?? registry.providers.map(\.id)
        let rawMetricOrder = persistence.loadMetricOrder()
        let strippedRetiredMetricOrder = rawMetricOrder?.values.contains { ids in
            ids.contains { retired.contains($0) }
        } ?? false
        var sanitizedMetricOrder = rawMetricOrder?.mapValues { ids in
            ids.filter { !retired.contains($0) }
        }
        // H8: Carry family metric order onto a newly scoped account at most once per account.
        var migratedAccountMetricOrder = false
        if var orders = sanitizedMetricOrder {
            for provider in registry.providers where accountsEligibleForFamilyLayoutCopy.contains(provider.id) {
                let family = ProviderAccountID.family(of: provider.id)
                guard orders[provider.id] == nil,
                      let familyOrder = orders[family]
                else { continue }
                let prefix = family + "."
                orders[provider.id] = familyOrder.map { id in
                    id.hasPrefix(prefix) ? provider.id + String(id.dropFirst(family.count)) : id
                }
                migratedAccountMetricOrder = true
            }
            sanitizedMetricOrder = orders
        }
        let metricOrderByProvider = sanitizedMetricOrder.map {
            LayoutOrdering.normalizedMetricOrder($0, registry: registry)
        } ?? LayoutOrdering.defaultMetricOrder(registry: registry)
        var preservedMetricOrder: [String: [String]] = [:]
        if let sanitizedMetricOrder {
            for (providerID, savedIDs) in sanitizedMetricOrder {
                if registry.provider(id: providerID) == nil {
                    preservedMetricOrder[providerID] = savedIDs
                } else if savedIDs.contains(where: { registry.descriptor(id: $0) == nil }) {
                    preservedMetricOrder[providerID] = savedIDs
                }
            }
        }

        // Keep the saved IDs until after account-pin migration. The first account can move from its
        // family ID (for example, `claude.session`) to an account-scoped ID (`claude@hash.session`);
        // once that happens the old family descriptor is absent from the registry, but its saved pin
        // still needs to migrate to the active account instead of being filtered out first.
        let rawPins = persistence.loadPins()
        let strippedRetiredPins = rawPins?.contains { retired.contains($0) } ?? false
        let sanitizedRawPins = rawPins.map { Set($0).subtracting(retired) }
        let savedPinIDs = sanitizedRawPins ?? Set(defaults.pinnedMetricIDs)
        let preservedPinnedMetricIDs: Set<String> = sanitizedRawPins?.filter { registry.descriptor(id: $0) == nil } ?? []
        var pinnedMetricIDs = Set(savedPinIDs.filter { registry.descriptor(id: $0)?.pinnable == true })
        let accountPinMigration = migrateAccountPins(
            pinnedMetricIDs: pinnedMetricIDs,
            savedPinIDs: savedPinIDs,
            registry: registry,
            persistence: persistence
        )
        pinnedMetricIDs = accountPinMigration.pinnedMetricIDs
        let defaultPinSeed = seedNewDefaultPins(
            pinnedMetricIDs: pinnedMetricIDs,
            persistence: persistence,
            hasStoredLayout: hasStoredLayout,
            registry: registry,
            defaults: defaults
        )
        pinnedMetricIDs = defaultPinSeed.pinnedMetricIDs

        // Expanded membership is a fresh-install default only. Existing layouts that predate the feature
        // keep every familiar metric above the caret unless the user later moves one.
        let rawExpanded = persistence.loadExpandedMetrics()
        let strippedRetiredExpanded = rawExpanded?.contains { retired.contains($0) } ?? false
        let sanitizedExpanded = rawExpanded.map { Set($0).subtracting(retired) }
        let preservedExpandedMetricIDs: Set<String> = sanitizedExpanded?.filter { registry.descriptor(id: $0) == nil } ?? []
        var shouldPersistExpanded = strippedRetiredExpanded
        var expandedMetricIDs: Set<String>
        if let sanitizedExpanded {
            expandedMetricIDs = sanitizedExpanded.filter { registry.descriptor(id: $0) != nil }
            // H8: Carry saved family On Demand membership onto a newly scoped account at most once.
            for provider in registry.providers where accountsEligibleForFamilyLayoutCopy.contains(provider.id) {
                let descriptors = registry.descriptors(for: provider.id)
                let hasAccountExpanded = descriptors.contains { sanitizedExpanded.contains($0.id) }
                guard !hasAccountExpanded else { continue }
                for descriptor in descriptors {
                    if let familyID = familyMetricID(for: descriptor), sanitizedExpanded.contains(familyID) {
                        if expandedMetricIDs.insert(descriptor.id).inserted {
                            shouldPersistExpanded = true
                        }
                    }
                }
            }
        } else if hasStoredLayout {
            expandedMetricIDs = []
        } else {
            expandedMetricIDs = Set(defaults.expandedMetricIDs.filter { registry.descriptor(id: $0) != nil })
            shouldPersistExpanded = true
        }

        let rawExpandedProviders = persistence.loadExpandedProviders() ?? []
        let expandedProviderIDs = Set(
            rawExpandedProviders.filter { registry.provider(id: $0) != nil }
        )
        let preservedExpandedProviderIDs = Set(
            rawExpandedProviders.filter { registry.provider(id: $0) == nil }
        )

        // A newly-shipped default metric is new to an existing user, so it may safely start below the
        // caret when that is its declared default. Metrics they already had are never silently hidden.
        let newlyExpanded = Set(seededResult.newlyPlaced)
            .intersection(defaults.expandedMetricIDs)
            .filter { registry.descriptor(id: $0) != nil }
        if !newlyExpanded.isSubset(of: expandedMetricIDs) {
            expandedMetricIDs.formUnion(newlyExpanded)
            shouldPersistExpanded = true
        }

        // A formerly optional On Demand metric can later become an always-visible default. Its old
        // saved section was seeded before the user enabled it, so honor the new placement when the
        // metric is first auto-added without disturbing metrics the user already arranged.
        let newlyAlwaysShown = Set(seededResult.newlyPlaced).subtracting(defaults.expandedMetricIDs)
        if !expandedMetricIDs.isDisjoint(with: newlyAlwaysShown) {
            expandedMetricIDs.subtract(newlyAlwaysShown)
            shouldPersistExpanded = true
        }

        // Trim over-cap saved pins after expanded membership is loaded so the kept pins match the
        // order the menu-bar strip renders: always-visible pins first, then expanded (On Demand) pins.
        let cappedPins = pinsTrimmedToCap(
            pinnedMetricIDs,
            registry: registry,
            metricOrderByProvider: metricOrderByProvider,
            expandedMetricIDs: expandedMetricIDs
        )
        let didTrimPins = cappedPins != pinnedMetricIDs
        pinnedMetricIDs = cappedPins

        // Optional default-expanded metrics enter below the caret the first time they are enabled. The
        // saved queue wins so an explicit user move is not recreated on the next launch — but a metric
        // shipped after that queue was saved was never offered, so it joins the queue once. The seeded
        // marker records which default-expanded ids have been offered (the same one-time seeding the
        // default metrics and default pins already get); without it, a consumed entry and a brand-new
        // metric are indistinguishable in the saved queue.
        let placedIDs = Set(seededResult.placed.map(\.descriptorID))
        let expandedNow = expandedMetricIDs
        let isExpandOnEnableCandidate: (String) -> Bool = { [registry] id in
            registry.descriptor(id: id) != nil && !expandedNow.contains(id) && !placedIDs.contains(id)
        }
        let savedOnEnable = persistence.loadExpandOnEnable()
        let strippedRetiredOnEnable = savedOnEnable?.contains { retired.contains($0) } ?? false
        let sanitizedOnEnable = savedOnEnable?.filter { !retired.contains($0) }
        let preservedExpandOnEnableIDs = Set(
            (sanitizedOnEnable ?? []).filter { registry.descriptor(id: $0) == nil }
        )
        let loadedSeededExpandOnEnable = persistence.loadSeededExpandOnEnable()
        let previouslyOfferedExpandOnEnable: Set<String>
        var seededExpandOnEnable: Set<String>
        var shouldPersistSeededExpandOnEnable = false
        if let loadedSeededExpandOnEnable {
            // Keep previously offered IDs for temporarily absent providers/metrics so a user choice
            // is never re-seeded when they return; strip only permanently retired IDs.
            previouslyOfferedExpandOnEnable = Set(loadedSeededExpandOnEnable).subtracting(retired)
            seededExpandOnEnable = previouslyOfferedExpandOnEnable
            shouldPersistSeededExpandOnEnable = seededExpandOnEnable != Set(loadedSeededExpandOnEnable)
        } else {
            // Legacy layout predating the marker: every current default was already offered under the
            // saved-queue-wins rule, so nothing new is seeded this launch.
            previouslyOfferedExpandOnEnable = Set(
                LayoutOrdering.knownMetricIDs(defaults.expandedMetricIDs, registry: registry)
            )
            seededExpandOnEnable = previouslyOfferedExpandOnEnable
            shouldPersistSeededExpandOnEnable = true
        }
        let savedQueue = loadedSeededExpandOnEnable == nil
            ? (sanitizedOnEnable ?? defaults.expandedMetricIDs)
            : (sanitizedOnEnable ?? [])
        var defaultExpandedOnEnableIDs = Set(savedQueue.filter(isExpandOnEnableCandidate))
        var seededNewExpandOnEnable = false
        for id in LayoutOrdering.knownMetricIDs(defaults.expandedMetricIDs, registry: registry)
        where !previouslyOfferedExpandOnEnable.contains(id) {
            seededExpandOnEnable.insert(id)
            shouldPersistSeededExpandOnEnable = true
            if isExpandOnEnableCandidate(id) {
                defaultExpandedOnEnableIDs.insert(id)
                seededNewExpandOnEnable = true
            }
        }
        let promotedQueuedIDs = Set(sanitizedOnEnable ?? []).intersection(newlyAlwaysShown)

        let preserved = PreservedLayoutState(
            placed: preservedPlaced,
            metricOrderByProvider: preservedMetricOrder,
            pinnedMetricIDs: preservedPinnedMetricIDs,
            expandedMetricIDs: preservedExpandedMetricIDs,
            expandOnEnableIDs: preservedExpandOnEnableIDs,
            expandedProviderIDs: preservedExpandedProviderIDs,
            explicitlyEnabledMetricIDs: []
        )

        // Mark every active scoped account as having had its one-time family layout copy offered so
        // an intentionally cleared placement or all-Always-Visible state never resurrects on relaunch.
        if !accountsEligibleForFamilyLayoutCopy.isEmpty {
            seededAccountLayouts.formUnion(accountsEligibleForFamilyLayoutCopy)
            shouldPersistSeededAccountLayouts = true
        }

        return LayoutInitialState(
            placed: seededResult.placed,
            providerOrder: providerOrder,
            metricOrderByProvider: metricOrderByProvider,
            pinnedMetricIDs: pinnedMetricIDs,
            expandedMetricIDs: expandedMetricIDs,
            expandedProviderIDs: expandedProviderIDs,
            defaultExpandedOnEnableIDs: defaultExpandedOnEnableIDs,
            menuBarStyle: persistence.loadMenuBarStyle(),
            preserved: preserved,
            shouldPersistPlaced: seededResult.shouldPersistPlaced || strippedRetiredPlaced || migratedAccountPlacement,
            shouldPersistMetricOrder: strippedRetiredMetricOrder || migratedAccountMetricOrder,
            shouldPersistPins: accountPinMigration.shouldPersistPins || defaultPinSeed.shouldPersistPins
                || didTrimPins || strippedRetiredPins,
            shouldPersistExpanded: shouldPersistExpanded,
            shouldPersistExpandOnEnable: savedOnEnable == nil || !promotedQueuedIDs.isEmpty
                || seededNewExpandOnEnable || strippedRetiredOnEnable,
            seededDefaultsToPersist: seededResult.shouldPersistSeededDefaults
                ? seededResult.seededDefaults
                : nil,
            seededAccountPinsToPersist: accountPinMigration.seededAccountPinsToPersist,
            seededAccountLayoutsToPersist: shouldPersistSeededAccountLayouts ? seededAccountLayouts : nil,
            seededDefaultPinsToPersist: defaultPinSeed.seededDefaultPinsToPersist,
            seededExpandOnEnableToPersist: shouldPersistSeededExpandOnEnable
                ? seededExpandOnEnable
                : nil
        )
    }

    /// Ship a newly added default menu-bar pin to existing layouts once. A fresh install already pins
    /// the defaults (`loadPins() ?? defaults.pinnedMetricIDs`); an existing user's saved pins predate
    /// the new metric, so it joins them exactly one time and the marker records it — an explicit
    /// unpin is then an ordinary user choice and is never re-seeded.
    private static func seedNewDefaultPins(
        pinnedMetricIDs: Set<String>,
        persistence: LayoutPersistence,
        hasStoredLayout: Bool,
        registry: WidgetRegistry,
        defaults: LayoutDefaultSet
    ) -> DefaultPinSeedResult {
        let loaded = persistence.loadSeededDefaultPins()
        // Without a marker the user predates pin seeding entirely: every baseline pin was already
        // offered (a fresh install pinned it, an existing install saved or unpinned it), so the
        // marker starts there and only later default additions are seeded.
        let saved = Set(loaded ?? [])
        let previouslyOffered = saved.union(defaults.migrationBaselinePinnedMetricIDs)
        var seeded = previouslyOffered
        var shouldPersistSeeded = loaded == nil || saved != previouslyOffered
        var nextPins = pinnedMetricIDs
        var addedPin = false
        for id in defaults.pinnedMetricIDs {
            guard let descriptor = registry.descriptor(id: id), descriptor.pinnable else { continue }
            guard seeded.insert(id).inserted else { continue }
            shouldPersistSeeded = true
            // Account migration owns previously offered family pins. Seeding the same default
            // again under a scoped ID would bypass a family or account unpin.
            if let familyID = familyMetricID(for: descriptor), previouslyOffered.contains(familyID) {
                continue
            }
            if hasStoredLayout, insertAutomaticPin(descriptor, into: &nextPins, registry: registry) {
                addedPin = true
            }
        }
        return DefaultPinSeedResult(
            pinnedMetricIDs: nextPins,
            shouldPersistPins: addedPin,
            seededDefaultPinsToPersist: shouldPersistSeeded ? seeded : nil
        )
    }

    private struct DefaultPinSeedResult {
        let pinnedMetricIDs: Set<String>
        let shouldPersistPins: Bool
        let seededDefaultPinsToPersist: Set<String>?
    }

    private struct AccountPinMigrationResult {
        let pinnedMetricIDs: Set<String>
        let shouldPersistPins: Bool
        let seededAccountPinsToPersist: Set<String>?
    }

    /// Existing layouts store the original account's family ids (`codex.session`) as pins. When a
    /// second account is first discovered, its descriptors use the stable account id instead
    /// (`codex@hash.session`) and would otherwise render a bare fallback icon forever. Copy the family
    /// pin membership once for each new account-specific descriptor, then record that initialization so
    /// a later explicit unpin is respected. The same rule covers Claude's account cards for consistency.
    private static func migrateAccountPins(
        pinnedMetricIDs: Set<String>,
        savedPinIDs: Set<String>,
        registry: WidgetRegistry,
        persistence: LayoutPersistence
    ) -> AccountPinMigrationResult {
        var nextPins = pinnedMetricIDs
        let loadedSeeded = persistence.loadSeededAccountPins()
        var seeded = Set(loadedSeeded ?? [])
        var shouldPersistSeeded = persistence.hasStoredSeededAccountPins && loadedSeeded == nil
        var addedPin = false

        for provider in registry.providers {
            for descriptor in registry.descriptors(for: provider.id) {
                guard let familyDescriptorID = familyMetricID(for: descriptor) else { continue }
                // The old family descriptor may no longer be registered after the account's stable
                // ID changes. A saved family pin is enough evidence to migrate it to this account.
                guard registry.descriptor(id: familyDescriptorID) != nil
                        || savedPinIDs.contains(familyDescriptorID),
                      seeded.insert(descriptor.id).inserted
                else { continue }

                shouldPersistSeeded = true
                if savedPinIDs.contains(familyDescriptorID) &&
                    insertAutomaticPin(descriptor, into: &nextPins, registry: registry) {
                    addedPin = true
                }
            }
        }

        return AccountPinMigrationResult(
            pinnedMetricIDs: nextPins,
            shouldPersistPins: addedPin,
            seededAccountPinsToPersist: shouldPersistSeeded ? seeded : nil
        )
    }

    private static func familyMetricID(for descriptor: WidgetDescriptor) -> String? {
        let providerID = descriptor.providerID
        let family = ProviderAccountID.family(of: providerID)
        guard providerID != family, ProviderAccountID.families.contains(family),
              descriptor.id.hasPrefix(providerID + ".")
        else { return nil }
        return family + descriptor.id.dropFirst(providerID.count)
    }

    private static func insertAutomaticPin(
        _ descriptor: WidgetDescriptor,
        into pins: inout Set<String>,
        registry: WidgetRegistry
    ) -> Bool {
        guard descriptor.pinnable,
              pins.count(where: { registry.descriptor(id: $0)?.providerID == descriptor.providerID })
                < LayoutStore.maxPinsPerProvider
        else { return false }
        return pins.insert(descriptor.id).inserted
    }

    /// The per-provider star cap is a rendering constraint, and every live pin path enforces it — but
    /// saved pins load without going through `canPin`. A saved set over the cap (providers merged or
    /// a metric reassigned to another provider in an update, a lowered cap, damaged defaults) would
    /// render every excess value in the strip. Keep the first pins in the order the strip renders —
    /// always-visible pins in metric order, then expanded (On Demand) pins — and drop the rest.
    private static func pinsTrimmedToCap(
        _ pinnedMetricIDs: Set<String>,
        registry: WidgetRegistry,
        metricOrderByProvider: [String: [String]],
        expandedMetricIDs: Set<String>
    ) -> Set<String> {
        var trimmed = pinnedMetricIDs
        for provider in registry.providers {
            let ordered = metricOrderByProvider[provider.id]
                ?? registry.descriptors(for: provider.id).map(\.id)
            let pinned = ordered.filter { pinnedMetricIDs.contains($0) }
            let renderOrdered = pinned.filter { !expandedMetricIDs.contains($0) }
                + pinned.filter { expandedMetricIDs.contains($0) }
            var kept = 0
            for id in renderOrdered {
                kept += 1
                if kept > LayoutStore.maxPinsPerProvider {
                    trimmed.remove(id)
                }
            }
        }
        return trimmed
    }

    private struct SeededDefaultsResult {
        let placed: [PlacedWidget]
        let seededDefaults: Set<String>
        let shouldPersistPlaced: Bool
        let shouldPersistSeededDefaults: Bool
        let newlyPlaced: [String]
    }

    private static func seedNewDefaultMetrics(
        into placed: [PlacedWidget],
        persistence: LayoutPersistence,
        hasStoredLayout: Bool,
        registry: WidgetRegistry,
        defaults: LayoutDefaultSet
    ) -> SeededDefaultsResult {
        let knownDefaults = LayoutOrdering.knownMetricIDs(defaults.metricIDs, registry: registry)
        let knownDefaultSet = Set(knownDefaults)
        let hasStoredSeededDefaults = persistence.hasStoredSeededDefaults

        let seededDefaults: Set<String>
        var shouldPersistSeededDefaults = false
        if let saved = persistence.loadSeededDefaults() {
            // Keep previously offered IDs for temporarily absent providers/metrics so a metric the
            // user disabled stays off when that provider or build returns; strip only retired IDs.
            seededDefaults = Set(saved).subtracting(LayoutOrdering.retiredDescriptorIDs)
            shouldPersistSeededDefaults = seededDefaults != Set(saved)
        } else if hasStoredLayout {
            seededDefaults = Set(LayoutOrdering.knownMetricIDs(defaults.migrationBaselineMetricIDs, registry: registry))
            shouldPersistSeededDefaults = true
        } else {
            seededDefaults = knownDefaultSet
            shouldPersistSeededDefaults = true
        }

        let placedIDs = Set(placed.map(\.descriptorID))
        let toAdd = knownDefaults.filter { !seededDefaults.contains($0) && !placedIDs.contains($0) }
        let nextSeededDefaults = seededDefaults.union(knownDefaultSet)
        shouldPersistSeededDefaults = shouldPersistSeededDefaults
            || !hasStoredSeededDefaults
            || nextSeededDefaults != seededDefaults

        return SeededDefaultsResult(
            placed: placed + toAdd.map { PlacedWidget(descriptorID: $0) },
            seededDefaults: nextSeededDefaults,
            shouldPersistPlaced: !toAdd.isEmpty,
            shouldPersistSeededDefaults: shouldPersistSeededDefaults,
            newlyPlaced: toAdd
        )
    }
}

/// Pure ordering/default helpers shared by startup and live layout mutations.
/// Delegates core merge, subset reorder, and retired-descriptor rules to the shared Rust
/// `quotabar_engine::customization` module so macOS and Windows stay semantically identical.
enum LayoutOrdering {
    /// Descriptor IDs permanently retired from the app (single source of truth in Rust catalog).
    static var retiredDescriptorIDs: Set<String> {
        CustomizationEngine.retiredDescriptorIDs
    }

    static func knownMetricIDs(_ ids: [String], registry: WidgetRegistry) -> [String] {
        var seen = Set<String>()
        return ids.filter { id in
            guard registry.descriptor(id: id) != nil, !seen.contains(id) else { return false }
            seen.insert(id)
            return true
        }
    }

    static func defaultMetricOrder(registry: WidgetRegistry) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for provider in registry.providers {
            result[provider.id] = registry.descriptors(for: provider.id).map(\.id)
        }
        return result
    }

    static func normalizedMetricOrder(
        _ saved: [String: [String]],
        registry: WidgetRegistry
    ) -> [String: [String]] {
        var fallback = defaultMetricOrder(registry: registry)
        for provider in registry.providers {
            let valid = registry.descriptors(for: provider.id).map(\.id)
            if let savedIDs = saved[provider.id] {
                fallback[provider.id] = normalizedMetricIDs(savedIDs, validIDs: valid)
            }
        }
        return fallback
    }

    static func normalizedMetricIDs(_ saved: [String], validIDs: [String]) -> [String] {
        let validSet = Set(validIDs)
        var seen = Set<String>()
        var ordered = saved.filter { id in
            guard validSet.contains(id), !seen.contains(id) else { return false }
            seen.insert(id)
            return true
        }
        ordered.append(contentsOf: validIDs.filter { !seen.contains($0) })
        return ordered
    }

    /// Weaves IDs that were present in `previous` (for example: disabled metrics or temporarily
    /// unregistered providers/metrics) back into `ordered` at their prior relative positions.
    static func mergingPreservedIDs(into ordered: [String], previous: [String]) -> [String] {
        CustomizationEngine.mergePreservedIDs(ordered: ordered, previous: previous)
    }

    /// Reorders a visible subset (such as enabled providers on the dashboard) inside `fullOrder`
    /// while leaving disabled and dormant providers at their exact relative indices.
    static func reorderingSubsetPreservingRest(
        fullOrder: [String],
        reorderedSubset: [String]
    ) -> [String] {
        CustomizationEngine.reorderSubset(fullOrder: fullOrder, reorderedSubset: reorderedSubset)
    }
}
