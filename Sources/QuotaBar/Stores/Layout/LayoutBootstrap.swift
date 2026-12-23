import Foundation

/// The owner-approved defaults and the legacy baseline used when an existing user has no seed marker.
struct LayoutDefaultSet {
    let metricIDs: [String]
    let migrationBaselineMetricIDs: [String]
    let pinnedMetricIDs: [String]
    let migrationBaselinePinnedMetricIDs: [String]
    let expandedMetricIDs: [String]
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

    let shouldPersistPlaced: Bool
    let shouldPersistPins: Bool
    let shouldPersistExpanded: Bool
    let shouldPersistExpandOnEnable: Bool
    let seededDefaultsToPersist: Set<String>?
    let seededAccountPinsToPersist: Set<String>?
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
        let savedPlaced = persistence.loadPlaced()?.filter { registry.descriptor(id: $0.descriptorID) != nil }
        let startingPlaced = savedPlaced ?? defaults.metricIDs
            .filter { registry.descriptor(id: $0) != nil }
            .map { PlacedWidget(descriptorID: $0) }
        let seededResult = seedNewDefaultMetrics(
            into: startingPlaced,
            persistence: persistence,
            hasStoredLayout: hasStoredLayout,
            registry: registry,
            defaults: defaults
        )

        let providerOrder = persistence.loadProviderOrder() ?? registry.providers.map(\.id)
        let metricOrderByProvider = persistence.loadMetricOrder().map {
            LayoutOrdering.normalizedMetricOrder($0, registry: registry)
        } ?? LayoutOrdering.defaultMetricOrder(registry: registry)

        // Keep the saved IDs until after account-pin migration. The first account can move from its
        // family ID (for example, `claude.session`) to an account-scoped ID (`claude@hash.session`);
        // once that happens the old family descriptor is absent from the registry, but its saved pin
        // still needs to migrate to the active account instead of being filtered out first.
        let savedPinIDs = Set(persistence.loadPins() ?? defaults.pinnedMetricIDs)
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
        var shouldPersistExpanded = false
        var expandedMetricIDs: Set<String>
        if let savedExpanded = persistence.loadExpandedMetrics() {
            expandedMetricIDs = Set(savedExpanded.filter { registry.descriptor(id: $0) != nil })
        } else if hasStoredLayout {
            expandedMetricIDs = []
        } else {
            expandedMetricIDs = Set(defaults.expandedMetricIDs.filter { registry.descriptor(id: $0) != nil })
            shouldPersistExpanded = true
        }

        let expandedProviderIDs = Set(
            (persistence.loadExpandedProviders() ?? []).filter { registry.provider(id: $0) != nil }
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
        let loadedSeededExpandOnEnable = persistence.loadSeededExpandOnEnable()
        let previouslyOfferedExpandOnEnable: Set<String>
        var seededExpandOnEnable: Set<String>
        var shouldPersistSeededExpandOnEnable = false
        if let loadedSeededExpandOnEnable {
            previouslyOfferedExpandOnEnable = Set(
                LayoutOrdering.knownMetricIDs(loadedSeededExpandOnEnable, registry: registry)
            )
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
            ? (savedOnEnable ?? defaults.expandedMetricIDs)
            : (savedOnEnable ?? [])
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
        let promotedQueuedIDs = Set(savedOnEnable ?? []).intersection(newlyAlwaysShown)

        return LayoutInitialState(
            placed: seededResult.placed,
            providerOrder: providerOrder,
            metricOrderByProvider: metricOrderByProvider,
            pinnedMetricIDs: pinnedMetricIDs,
            expandedMetricIDs: expandedMetricIDs,
            expandedProviderIDs: expandedProviderIDs,
            defaultExpandedOnEnableIDs: defaultExpandedOnEnableIDs,
            menuBarStyle: persistence.loadMenuBarStyle(),
            shouldPersistPlaced: seededResult.shouldPersistPlaced,
            shouldPersistPins: accountPinMigration.shouldPersistPins || defaultPinSeed.shouldPersistPins
                || didTrimPins,
            shouldPersistExpanded: shouldPersistExpanded,
            shouldPersistExpandOnEnable: savedOnEnable == nil || !promotedQueuedIDs.isEmpty
                || seededNewExpandOnEnable,
            seededDefaultsToPersist: seededResult.shouldPersistSeededDefaults
                ? seededResult.seededDefaults
                : nil,
            seededAccountPinsToPersist: accountPinMigration.seededAccountPinsToPersist,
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
            seededDefaults = Set(LayoutOrdering.knownMetricIDs(saved, registry: registry))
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
enum LayoutOrdering {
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
}
