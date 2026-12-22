import SwiftUI
import Observation

/// Mutable layout: which widgets are enabled, provider order, and each provider's metric order.
/// `placed` is the enabled set (with stable widget ids); `metricOrderByProvider` is the user's custom order.
@MainActor
@Observable
final class LayoutStore {
    // Swift's private access is file-scoped. Members shared with `LayoutStore+Customization.swift`
    // stay module-internal below; implementation details used only here remain private.
    var placed: [PlacedWidget] {
        didSet { invalidateDerivedCaches() }
    }

    /// In-popover navigation (screen, Customize master/detail, screen-switch slide). Its own store so
    /// screen routing isn't tangled with layout state; the `screen`/`isEditing`/`customizeProviderID`/
    /// `screenSlide*` surface below forwards to it, so existing call sites are unchanged. Private so the
    /// forwarding surface stays the ONLY spelling — two live paths to the same state invites drift.
    private let navigation = PopoverNavigationStore()

    /// Which in-popover screen is showing. Drives the footer buttons, the Esc handler, and the
    /// popover-closed reset alike.
    var screen: PopoverScreen {
        get { navigation.screen }
        set {
            finishEditingBeforePresenting(newValue)
            navigation.screen = newValue
        }
    }
    /// A compact, temporary provider-order screen opened by dragging a dashboard header.
    var isProviderReorderMode = false

    func showProviderReorder() {
        customizeProviderID = nil
        isProviderReorderMode = true
        screen = .customize
    }
    /// The screen being left plus a per-switch counter, for DashboardView's horizontal slide.
    var configurationReturnRoute: PopoverNavigationStore.ReturnRoute { navigation.returnRoute }

    func restoreConfigurationReturnRoute(_ route: PopoverNavigationStore.ReturnRoute) {
        navigation.restoreReturnRoute(route)
    }

    var screenSlideFrom: PopoverScreen { navigation.screenSlideFrom }
    var screenSlideID: Int { navigation.screenSlideID }
    /// Whether the Customize screen is showing — a bridge over `screen` for edit-mode call sites.
    var isEditing: Bool {
        get { navigation.isEditing }
        set { screen = newValue ? .customize : .dashboard }
    }
    /// The provider whose Customize detail (L2) is showing (nil shows the L1 list).
    var customizeProviderID: String? {
        get { navigation.customizeProviderID }
        set {
            if newValue != navigation.customizeProviderID { endCoalescedEdit() }
            navigation.customizeProviderID = newValue
        }
    }
    var settingsPage: SettingsPage? {
        get { navigation.settingsPage }
        set { navigation.settingsPage = newValue }
    }

    func openMenuBarMetrics() {
        finishEditingBeforePresenting(.settings)
        navigation.openMenuBarMetrics()
    }

    /// One Back step: out of a detail page first, then to the report the user came from. Returns
    /// `false` on the dashboard, where there is nowhere to go back to.
    @discardableResult
    func navigateBack() -> Bool {
        if navigation.popDetail() {
            endCoalescedEdit()
            return true
        }
        guard screen != .dashboard else { return false }
        screen = navigation.backScreen
        return true
    }

    func toggleSettings() {
        screen = screen == .settings ? navigation.backScreen : .settings
    }

    /// Close-path navigation reset (no screen-slide morph). See `PopoverNavigationStore.resetForPopoverClose`.
    func resetForPopoverClose() {
        endCoalescedEdit()
        isProviderReorderMode = false
        navigation.resetForPopoverClose()
    }
    /// Cold-open presentation without a screen-slide morph. See `PopoverNavigationStore.presentWithoutSlide`.
    func presentWithoutSlide(_ screen: PopoverScreen) {
        finishEditingBeforePresenting(screen)
        navigation.presentWithoutSlide(screen)
    }

    private func finishEditingBeforePresenting(_ screen: PopoverScreen) {
        if screen != navigation.screen { endCoalescedEdit() }
        if screen != .customize { isProviderReorderMode = false }
    }
    /// Placed widget being drag-reordered (transient). `PlacedWidget.id`, never persisted.
    var draggingID: UUID?
    /// Persisted provider display order (provider IDs). Drives both the dashboard groups and the
    /// Customize sections, so the user can drag whole providers into the order they want.
    var providerOrder: [String] {
        didSet { invalidateDerivedCaches() }
    }
    /// Persisted metric order within each provider. Toggle switches do not mutate this, so turning a metric on
    /// or off never makes rows jump around in Customize.
    var metricOrderByProvider: [String: [String]] {
        didSet { invalidateDerivedCaches() }
    }

    /// Descriptor ids pinned to the menu bar. Membership only — display order is derived from the
    /// provider + metric order above, so pins follow the same sequence shown in Customize. Capped via
    /// `canPin` to at most `maxPinsPerProvider` per provider (the strip stacks a provider's values in pairs).
    private(set) var pinnedMetricIDs: Set<String> {
        didSet { invalidateDerivedCaches() }
    }

    /// Provider/account IDs hidden from the menu-bar strip, including their icon and pinned values.
    /// Missing IDs are visible by default, so new providers and accounts appear automatically.
    private(set) var hiddenMenuBarProviderIDs: Set<String>

    private(set) var suppressCodexMenuBar: Bool

    var showsMenuBarUsage: Bool {
        didSet { persistence.saveShowsMenuBarUsage(showsMenuBarUsage) }
    }

    /// Whether turned-off providers keep their dashboard cards (with last-known data), their slice of
    /// Total Spend, and their Usage History. They are still never refreshed — this only governs what
    /// is shown. Persisted; defaults to on so disabling a provider doesn't erase the usage it recorded.
    var showsDisabledProviderUsage: Bool {
        didSet {
            guard showsDisabledProviderUsage != oldValue else { return }
            persistence.saveShowsDisabledProviderUsage(showsDisabledProviderUsage)
            invalidateDerivedCaches()
            onShowsDisabledProviderUsageChange?()
        }
    }

    /// Called after `showsDisabledProviderUsage` changes. `WidgetDataStore` caches derived spend
    /// totals that depend on it; `AppContainer` wires this seam to rebuild them.
    @ObservationIgnored var onShowsDisabledProviderUsageChange: (@MainActor () -> Void)?

    var effectiveHiddenMenuBarProviderIDs: Set<String> {
        guard showsMenuBarUsage else { return Set(registry.providers.map(\.id)) }
        guard suppressCodexMenuBar else { return hiddenMenuBarProviderIDs }
        return hiddenMenuBarProviderIDs.union(registry.providers.lazy.map(\.id).filter {
            ProviderAccountID.family(of: $0) == "codex"
        })
    }

    func setSuppressCodexMenuBar(_ value: Bool) {
        guard value != suppressCodexMenuBar else { return }
        suppressCodexMenuBar = value
        persistence.saveSuppressCodexMenuBar(value)
    }

    /// Descriptor ids that sit below the per-provider "Shown on expand" divider: the dashboard hides
    /// them behind a caret until the user taps it, and Customize lists them under the divider.
    /// Membership only — the sequence within each section follows the provider's metric order, like
    /// pins. A metric keeps its membership while disabled, so re-enabling restores its section.
    var expandedMetricIDs: Set<String> {
        didSet { invalidateDerivedCaches() }
    }

    /// Provider IDs whose dashboard cards are currently opened with their expanded metrics visible.
    /// Unlike hover and drag state, this is a user preference: if someone likes Codex open, it should
    /// stay open across popover closes and app restarts.
    private(set) var expandedProviderIDs: Set<String>

    /// The three transient popover pills, each an auto-clearing `TransientNotice` (was three copy-pasted
    /// value+trigger+clearTask machines). The public `pinLimitNotice`/`shareConfirmation`/
    /// `customizationNotice` surface below forwards to these, so call sites are unchanged.
    private let pinNotice = TransientNotice<String?>(clearedValue: nil, timeout: .seconds(3))
    private let shareNotice = TransientNotice<Bool>(clearedValue: false, timeout: .seconds(2.5))
    private let customizeNotice = TransientNotice<CustomizationNoticeContent?>(clearedValue: nil, timeout: .seconds(2.5))

    /// Transient explanation for a denied pin attempt; the popover footer renders it in place of the pin
    /// counter. Set by `notePinDenied`, auto-cleared a few seconds later.
    var pinLimitNotice: String? { pinNotice.value }
    /// Bumped on every denied pin click so the footer notice plays its deny shake each time.
    var pinNoticeShakeTrigger: Int { pinNotice.trigger }

    /// Transient "Copied to clipboard" confirmation for the floating pill above the footer.
    var shareConfirmation: Bool { shareNotice.value }
    /// Bumped on every successful share so the pill replays its pop-in even on a repeat copy.
    var shareConfirmationTrigger: Int { shareNotice.trigger }

    /// Transient in-Customize notice (e.g. "Starred for menu bar", or the orange cap denial).
    var customizationNotice: String? { customizeNotice.value?.message }
    /// The notice's tone: `.positive` (green checkmark) or `.notice` (orange denial). Falls back to
    /// `.positive` once cleared (tone is only read while `customizationNotice` is non-nil, so the
    /// snap-back is unobservable — message and tone now clear atomically, which the old split state
    /// machine couldn't guarantee).
    var customizationNoticeTone: CustomizationNoticeTone { customizeNotice.value?.tone ?? .positive }
    /// Bumped on every present so the pill replays its pop-in even when the same notice repeats.
    var customizationNoticeTrigger: Int { customizeNotice.trigger }

    /// Bounded, app-wide undo stack for layout customization (remove/add a metric, reorder metrics or
    /// providers, pin/unpin, move across the expand caret). UI-only state (not persisted): undo is a
    /// within-session affordance, so a relaunch starts fresh. Each entry is a pre-change `LayoutSnapshot`;
    /// `undo()` pops and restores one.
    private var undoHistory = LayoutUndoHistory()
    /// True while `undo()` is replaying a snapshot, so the mutations it triggers don't push themselves
    /// back onto the stack (an undo must not be recorded as a new, separately-undoable action).
    private var isApplyingUndo = false
    /// Snapshot taken when a coalesced edit opened, or `nil` when no such scope is open.
    ///
    /// A drag is not one action. `reorderDragGesture` fires its `reorder` action on every `onChanged`
    /// that clears the next row's 20% threshold, and each of those is a `recordingUndoStep`, so dragging
    /// a row four positions recorded four undo entries and the user had to press ⌘Z four times to get
    /// back. The 40-deep stack also filled up ~8 gestures into a normal editing session, silently
    /// discarding older history.
    private var coalescedEditStart: LayoutSnapshot?

    /// Menu-bar display style (Text strip vs. compact Bars). Persisted; defaults to `.text`.
    var menuBarStyle: MenuBarStyle {
        didSet { persistence.saveMenuBarStyle(menuBarStyle) }
    }

    let registry: WidgetRegistry
    private let persistence: LayoutPersistence
    private let defaultMetricIDs: [String]
    private let defaultPinnedMetricIDs: [String]
    private let defaultExpandedMetricIDs: [String]
    var defaultExpandedOnEnableIDs: Set<String>
    /// Metrics the user turned on by hand, as opposed to ones seeded from `DefaultLayout.metricIDs`.
    ///
    /// A conditional row (`WidgetDescriptor.hidesWhenEmpty`) hides itself while it has no data —
    /// "Extra Usage" on a plan without extra usage is noise, not information. But hiding a row the
    /// user deliberately switched on would silently undo their choice, so an explicit opt-in
    /// outranks the data and the row stays visible.
    ///
    /// This has to be remembered separately because a seeded default and a hand-enabled metric are
    /// indistinguishable in `placed` alone: after `setMetricEnabled(id, true)` both look the same.
    private(set) var explicitlyEnabledMetricIDs: Set<String> {
        didSet { invalidateDerivedCaches() }
    }
    let isProviderEnabled: @MainActor (String) -> Bool
    /// The reorder bundle a provider belongs to (nil moves alone). Codex accounts share one while
    /// Combine Accounts on Dashboard is on; see `ProviderBundles`.
    let providerBundleKey: (String) -> String?

    // MARK: - Derived caches

    /// Memoized results for the whole-layout derived collections in `LayoutStore+Customization`
    /// (`visiblePlaced`, `displayGroups`, the spend-capable sets, `pinnedGroups`,
    /// `customizeGroups`, `customizeProviderRows`). Those used to recompute their
    /// providers × widgets scans on every access — several times per dashboard render and once
    /// per drag frame. `@ObservationIgnored` so a cache write during a view-body read cannot
    /// retrigger the very observation that read it.
    struct DerivedCaches {
        /// The enabled-provider set the cached values were built against, `nil` before the first
        /// derived read. Provider enablement lives behind the `isProviderEnabled` closure —
        /// `ProviderEnablementStore` owns the state, so no `didSet` here can see its writes. Each
        /// access instead re-derives this signature (one `isProviderEnabled` call per registered
        /// provider) and a mismatch drops every cache. That read also reaches through the closure
        /// into the enablement store's own observable state, so views keep the same invalidation
        /// dependency they had when every collection computed `isProviderEnabled` inline.
        var enabledProviderIDs: Set<String>?
        var visiblePlaced: [PlacedWidget]?
        var displayGroups: [ProviderGroup]?
        var spendCapableProviders: [Provider]?
        var dormantSpendCapableProviders: [Provider]?
        var pinnedGroups: [ProviderMetrics]?
        var customizeGroups: [ProviderMetrics]?
        var customizeProviderRows: [ProviderRow]?
    }
    @ObservationIgnored var derivedCaches = DerivedCaches()

    /// Drop every memoized derived collection. Fired by the `didSet` of each stored input
    /// (`placed`, `providerOrder`, `metricOrderByProvider`, `expandedMetricIDs`,
    /// `pinnedMetricIDs`, `explicitlyEnabledMetricIDs`) so a single funnel can't miss a mutator.
    func invalidateDerivedCaches() {
        derivedCaches = DerivedCaches()
    }

    /// The enablement owner's side of the invalidation contract: `ProviderEnablementStore`'s
    /// `onChange`/`didChangeNotification` wiring (in AppContainer) can call this when the enabled
    /// set flips. The per-access signature check already guarantees correctness, so this is a
    /// seam for an eager push rather than the mechanism that keeps caches fresh.
    func providerEnablementDidChange() {
        invalidateDerivedCaches()
    }

    /// Serve `keyPath` from the derived cache, rebuilding on a miss. The enablement signature is
    /// rechecked on every access — cheap against the scans these replace — so a provider toggle
    /// still lands even though no property observer can see it.
    func derived<T>(_ keyPath: WritableKeyPath<DerivedCaches, T?>, build: () -> T) -> T {
        let enabled = Set(registry.providers.map(\.id).filter { isProviderEnabled($0) })
        if enabled != derivedCaches.enabledProviderIDs {
            invalidateDerivedCaches()
            derivedCaches.enabledProviderIDs = enabled
        }
        if let cached = derivedCaches[keyPath: keyPath] { return cached }
        let value = build()
        derivedCaches[keyPath: keyPath] = value
        return value
    }

    init(
        registry: WidgetRegistry,
        defaults: UserDefaults = .standard,
        storageKey: String = "openusage.layout.v1",
        defaultMetricIDs: [String] = DefaultLayout.metricIDs,
        migrationBaselineMetricIDs: [String] = DefaultLayout.migrationBaselineMetricIDs,
        defaultPinnedMetricIDs: [String] = DefaultLayout.pinnedMetricIDs,
        migrationBaselinePinnedMetricIDs: [String] = DefaultLayout.migrationBaselinePinnedMetricIDs,
        defaultExpandedMetricIDs: [String] = DefaultLayout.expandedMetricIDs,
        isProviderEnabled: @escaping @MainActor (String) -> Bool = { _ in true }
    ) {
        self.registry = registry
        self.providerBundleKey = { CodexAccountPoolSetting.bundleKey(for: $0, defaults: defaults) }
        let persistence = LayoutPersistence(defaults: defaults, storageKey: storageKey)
        self.persistence = persistence
        self.defaultMetricIDs = defaultMetricIDs
        self.defaultPinnedMetricIDs = defaultPinnedMetricIDs
        self.defaultExpandedMetricIDs = defaultExpandedMetricIDs
        self.isProviderEnabled = isProviderEnabled

        let initial = LayoutBootstrap.load(
            registry: registry,
            persistence: persistence,
            defaults: LayoutDefaultSet(
                metricIDs: defaultMetricIDs,
                migrationBaselineMetricIDs: migrationBaselineMetricIDs,
                pinnedMetricIDs: defaultPinnedMetricIDs,
                migrationBaselinePinnedMetricIDs: migrationBaselinePinnedMetricIDs,
                expandedMetricIDs: defaultExpandedMetricIDs
            )
        )
        placed = initial.placed
        providerOrder = initial.providerOrder
        metricOrderByProvider = initial.metricOrderByProvider
        pinnedMetricIDs = initial.pinnedMetricIDs
        hiddenMenuBarProviderIDs = persistence.loadHiddenMenuBarProviderIDs()
        suppressCodexMenuBar = persistence.loadSuppressCodexMenuBar()
        showsMenuBarUsage = persistence.loadShowsMenuBarUsage()
        showsDisabledProviderUsage = persistence.loadShowsDisabledProviderUsage()
        expandedMetricIDs = initial.expandedMetricIDs
        expandedProviderIDs = initial.expandedProviderIDs
        defaultExpandedOnEnableIDs = initial.defaultExpandedOnEnableIDs
        // Filtered through the registry, like every other persisted id set here (pins, expanded metrics,
        // expanded providers). This one was loaded raw, so a descriptor id that a later version renamed or
        // removed stayed in the blob forever: the set grew without bound across upgrades, and an id that
        // ever reappeared would silently re-arm the opt-in for a row the user had never chosen. The stale
        // entry is also unreachable from Customize, because that switch reads `placed` rather than the
        // opt-in, so nothing could clear it.
        let hadStoredMetricOptIns = persistence.hasStoredExplicitlyEnabledMetrics
        let savedExplicitlyEnabled = persistence.loadExplicitlyEnabledMetrics()
        let inferredLegacyOptIns: Set<String>
        if hadStoredMetricOptIns || !persistence.hasStoredLayout {
            inferredLegacyOptIns = []
        } else {
            // Before explicit opt-ins had their own key, a saved optional row outside the historical
            // default set is evidence that the user added it in Customize. Recover those choices once.
            // Rows that were themselves historical defaults are ambiguous in the old layout and stay
            // unmarked; treating every placed default as manual would revive the empty rows this filter
            // is meant to remove.
            let historicalDefaults = Set(
                persistence.loadSeededDefaults() ?? migrationBaselineMetricIDs
            )
            inferredLegacyOptIns = Set(
                (persistence.loadPlaced() ?? []).map(\.descriptorID).filter { id in
                    guard !historicalDefaults.contains(id),
                          let descriptor = registry.descriptor(id: id)
                    else { return false }
                    return descriptor.hidesWhenEmpty
                }
            )
        }
        let loadedExplicitlyEnabled = savedExplicitlyEnabled.union(inferredLegacyOptIns)
        explicitlyEnabledMetricIDs = loadedExplicitlyEnabled.filter { registry.descriptor(id: $0) != nil }
        menuBarStyle = initial.menuBarStyle

        // Write the pruned set back so the blob cannot keep accumulating dead ids.
        if !hadStoredMetricOptIns || explicitlyEnabledMetricIDs != savedExplicitlyEnabled {
            persistExplicitlyEnabledMetrics()
        }
        // Prune deprecated redundant zai.zcodeTokens if present in saved placements
        if placed.contains(where: { $0.descriptorID == "zai.zcodeTokens" }) {
            placed.removeAll { $0.descriptorID == "zai.zcodeTokens" }
            persist()
        }
        if expandedMetricIDs.contains("zai.zcodeTokens") {
            expandedMetricIDs.remove("zai.zcodeTokens")
            persistExpanded()
        }
        defaultExpandedOnEnableIDs.remove("zai.zcodeTokens")
        if initial.shouldPersistExpandOnEnable {
            persistExpandOnEnable()
        }
        if initial.shouldPersistExpanded { persistExpanded() }
        if let seededDefaults = initial.seededDefaultsToPersist { persistSeededDefaults(seededDefaults) }
        if initial.shouldPersistPins { persistPins() }
        if let seededAccountPins = initial.seededAccountPinsToPersist {
            persistSeededAccountPins(seededAccountPins)
        }
        if let seededDefaultPins = initial.seededDefaultPinsToPersist {
            persistence.saveSeededDefaultPins(seededDefaultPins)
        }
        if let seededExpandOnEnable = initial.seededExpandOnEnableToPersist {
            persistence.saveSeededExpandOnEnable(seededExpandOnEnable)
        }
        syncPlacedOrder(persistChanges: initial.shouldPersistPlaced)
    }

    func isProviderExpanded(_ providerID: String) -> Bool {
        expandedProviderIDs.contains(providerID)
    }

    @discardableResult
    func setProviderExpanded(_ expanded: Bool, for providerID: String) -> Bool {
        guard registry.provider(id: providerID) != nil else { return false }
        guard expandedProviderIDs.contains(providerID) != expanded else { return false }
        if expanded {
            expandedProviderIDs.insert(providerID)
        } else {
            expandedProviderIDs.remove(providerID)
        }
        persistExpandedProviders()
        return true
    }

    // MARK: - Customize mutations

    func metricHideDenial(_ descriptorID: String) -> String? {
        guard let providerID = registry.descriptor(id: descriptorID)?.providerID,
              isMetricEnabled(descriptorID), !expandedMetricIDs.contains(descriptorID) else { return nil }
        let remaining = registry.descriptors(for: providerID).map(\.id)
            .filter { $0 != descriptorID && isMetricEnabled($0) }
        guard !remaining.isEmpty, remaining.allSatisfy(expandedMetricIDs.contains) else { return nil }
        return "Move another metric to Always Visible before hiding this one."
    }

    /// Toggle a metric on (add to the placed list) or off (remove it).
    func setMetricEnabled(_ descriptorID: String, _ enabled: Bool) {
        if !enabled, let reason = metricHideDenial(descriptorID) {
            presentCustomizationNotice(reason, tone: .notice)
            return
        }
        recordingUndoStep {
            if enabled {
                guard let descriptor = registry.descriptor(id: descriptorID) else { return }
                let wasExpanded = expandedMetricIDs.contains(descriptorID)
                let defaultsToExpanded = defaultExpandedOnEnableIDs.remove(descriptorID) != nil
                if defaultsToExpanded {
                    expandedMetricIDs.insert(descriptorID)
                    persistExpandOnEnable()
                }
                // A first enabled metric must actually be Always Visible in the saved layout,
                // not just drawn above the disclosure by the legacy rendering fallback.
                if !isMetricEnabled(descriptorID), expandedMetricIDs.contains(descriptorID),
                   !registry.descriptors(for: descriptor.providerID).contains(where: {
                       isMetricEnabled($0.id) && !expandedMetricIDs.contains($0.id)
                   }) {
                    expandedMetricIDs.remove(descriptorID)
                    presentCustomizationNotice("The first enabled metric is Always Visible.", tone: .notice)
                }
                if wasExpanded != expandedMetricIDs.contains(descriptorID) { persistExpanded() }
                // Remember the opt-in so a `hidesWhenEmpty` row stays visible without data.
                if explicitlyEnabledMetricIDs.insert(descriptorID).inserted {
                    persistExplicitlyEnabledMetrics()
                }
                add(descriptorID)
            } else if let widget = placed.first(where: { $0.descriptorID == descriptorID }) {
                if explicitlyEnabledMetricIDs.remove(descriptorID) != nil {
                    persistExplicitlyEnabledMetrics()
                }
                remove(widget.id)
            }
        }
    }

    /// Whether a `hidesWhenEmpty` row should be drawn: always when the user asked for it, otherwise
    /// only once it has something to show. Callers apply this as a presentation filter so Customize
    /// still lists the row, menu-bar pins keep working, and quota alerts keep firing off the
    /// underlying data regardless of whether the row is on screen.
    func showsRow(_ descriptor: WidgetDescriptor, hasData: Bool) -> Bool {
        guard descriptor.hidesWhenEmpty, !hasData else { return true }
        return explicitlyEnabledMetricIDs.contains(descriptor.id)
    }

    // MARK: - Undo (#603)

    /// Whether there's at least one customization step to walk back. Drives the Customize Undo button's
    /// presence and the app-wide ⌘Z handler's no-op guard.
    var canUndo: Bool { !isCoalescedEditOpen && undoHistory.canUndo }

    /// How many steps are currently on the undo stack. Exposed so tests can assert that an action
    /// consumed exactly one slot (or none), which `canUndo` alone cannot show.
    var undoDepthForTesting: Int { undoHistory.snapshots.count }

    /// A snapshot of the current undoable layout state.
    private func currentSnapshot() -> LayoutSnapshot {
        LayoutSnapshot(
            placed: placed,
            providerOrder: providerOrder,
            metricOrderByProvider: metricOrderByProvider,
            pinnedMetricIDs: pinnedMetricIDs,
            expandedMetricIDs: expandedMetricIDs,
            defaultExpandedOnEnableIDs: defaultExpandedOnEnableIDs,
            explicitlyEnabledMetricIDs: explicitlyEnabledMetricIDs
        )
    }

    /// Run a user-facing layout mutation, recording one undo step for it. Snapshots state before the
    /// change and pushes that snapshot only if the change actually altered the layout — so a no-op
    /// action (toggling an already-on metric, dropping a row back where it started) doesn't pollute the
    /// stack with empty steps. Re-entrant calls (a mutation built from smaller ones) and undo replay
    /// itself coalesce into the single outer step via `isApplyingUndo`.
    func recordingUndoStep<T>(_ body: () -> T) -> T {
        // Already inside an undoable scope (or replaying an undo): just run — the outer scope owns the
        // single recorded step, and undo must never record itself.
        guard !isApplyingUndo else { return body() }
        // Inside a coalesced edit (a drag, say): the scope opened by `beginCoalescedEdit` owns the single
        // recorded step, so intermediate positions must not each push one. The mutation still happens, and
        // it still writes through — only the history entry is deferred to `endCoalescedEdit`.
        if coalescedEditStart != nil {
            isApplyingUndo = true
            defer { isApplyingUndo = false }
            return body()
        }
        let before = currentSnapshot()
        isApplyingUndo = true
        defer { isApplyingUndo = false }
        let result = body()
        if currentSnapshot() != before {
            undoHistory.record(before)
        }
        return result
    }

    /// Opens a scope in which any number of mutations record as one undo entry.
    ///
    /// For gestures that produce many intermediate states in one continuous user action. Pair every
    /// `beginCoalescedEdit` with `endCoalescedEdit` — including on cancellation — or the scope stays
    /// open and swallows later undo steps.
    ///
    /// Re-entrant: a nested `begin` is ignored, and `end` only closes a scope that is actually open, so a
    /// drag that cancels a nested mutation cannot close the outer scope early.
    func beginCoalescedEdit() {
        guard !isApplyingUndo, coalescedEditStart == nil else { return }
        coalescedEditStart = currentSnapshot()
    }

    /// Closes the scope opened by `beginCoalescedEdit`, recording one entry if anything actually changed.
    /// A drag that ended where it started records nothing, so it does not consume a stack slot.
    func endCoalescedEdit() {
        guard let before = coalescedEditStart else { return }
        coalescedEditStart = nil
        if currentSnapshot() != before {
            undoHistory.record(before)
        }
    }

    /// Whether a coalesced scope is open. For `undo`/`redo` to refuse while a drag is mid-flight, where
    /// the recorded history does not yet describe the current layout.
    var isCoalescedEditOpen: Bool { coalescedEditStart != nil }

    /// Walk back the most recent customization step, restoring the layout to its state just before that
    /// action. A no-op (returns `false`) when there's nothing to undo. Repeated calls step further back.
    /// Available app-wide (dashboard context menus and Customize alike), not just on one screen.
    @discardableResult
    func undo() -> Bool {
        // Refuse mid-gesture. The recorded history does not describe the current layout while a coalesced
        // scope is open — the entry for this very drag is only pushed when it closes — so popping here
        // would restore a snapshot from before an unrelated earlier step and silently discard the work
        // done since. The gesture closes its own scope on `onEnded`, after which undo behaves normally.
        guard !isCoalescedEditOpen else { return false }
        guard let snapshot = undoHistory.popLast() else { return false }
        isApplyingUndo = true
        defer { isApplyingUndo = false }
        restore(snapshot)
        return true
    }

    /// Restore every undoable field from a snapshot and persist the result. Called by `undo()`.
    /// Provider card expand/collapse (`expandedProviderIDs`) is deliberately excluded: it's transient
    /// view state, not a layout edit, so undo must not rewind caret toggles done between steps.
    private func restore(_ snapshot: LayoutSnapshot) {
        cancelDrag()
        placed = snapshot.placed
        providerOrder = snapshot.providerOrder
        metricOrderByProvider = snapshot.metricOrderByProvider
        pinnedMetricIDs = snapshot.pinnedMetricIDs
        expandedMetricIDs = snapshot.expandedMetricIDs
        defaultExpandedOnEnableIDs = snapshot.defaultExpandedOnEnableIDs
        explicitlyEnabledMetricIDs = snapshot.explicitlyEnabledMetricIDs
        persist()
        persistExplicitlyEnabledMetrics()
        persistProviderOrder()
        persistMetricOrder()
        persistPins()
        persistExpanded()
        persistExpandOnEnable()
    }

    // MARK: - Menu bar pins

    /// Per-provider cap is a rendering constraint — the Text strip stacks a provider's values two to a
    /// column, so a third would not fit the menu bar height.
    static let maxPinsPerProvider = 2

    func isPinned(_ descriptorID: String) -> Bool { pinnedMetricIDs.contains(descriptorID) }

    func pinnedCount(forProvider providerID: String) -> Int {
        pinnedMetricIDs.count { registry.descriptor(id: $0)?.providerID == providerID }
    }

    /// Whether `descriptorID` can be newly pinned without breaking a cap. Already-pinned ids return
    /// `true`, so the toggle stays active for unpinning.
    func canPin(_ descriptorID: String) -> Bool {
        if pinnedMetricIDs.contains(descriptorID) { return true }
        guard let descriptor = registry.descriptor(id: descriptorID), descriptor.pinnable else { return false }
        if pinnedCount(forProvider: descriptor.providerID) >= Self.maxPinsPerProvider { return false }
        return true
    }

    /// Why `descriptorID` can't be pinned right now, or `nil` when it can. The single source for the
    /// pin button's tooltip and the denied-click feedback, so both always state the same rule.
    func pinDenialReason(_ descriptorID: String) -> String? {
        guard !canPin(descriptorID) else { return nil }
        if let providerID = registry.descriptor(id: descriptorID)?.providerID,
           pinnedCount(forProvider: providerID) >= Self.maxPinsPerProvider {
            return "Up to \(Self.maxPinsPerProvider) stars per provider"
        }
        return nil
    }

    /// Record a denied pin attempt so the footer can explain the cap (shown for a few seconds,
    /// with a deny shake on every attempt).
    func notePinDenied(_ descriptorID: String) {
        guard let reason = pinDenialReason(descriptorID) else { return }
        pinNotice.present(reason)
    }

    /// Record a successful "Share Screenshot" copy so the floating "Copied to clipboard" pill can
    /// confirm it. Shown for a couple of seconds then cleared — the success-side counterpart to
    /// `notePinDenied`'s transient denial notice, with the same lifecycle.
    func presentShareConfirmation() {
        shareNotice.present(true)
    }

    /// Clear any showing "Copied to clipboard" confirmation and cancel its auto-clear task. Called when
    /// the popover closes so a pill mid-countdown can't reappear stale on the next open — the timer is
    /// otherwise the only clearer, and the layout store outlives the popover.
    func clearShareConfirmation() {
        shareNotice.clear()
    }

    /// Show a transient in-Customize pill (the floating confirmation above the Customize content).
    /// `tone` picks the green success style or the orange denial style. Auto-clears after a couple of
    /// seconds; also cleared on popover close via `clearCustomizationNotice`.
    func presentCustomizationNotice(_ message: String, tone: CustomizationNoticeTone = .positive) {
        customizeNotice.present(CustomizationNoticeContent(message: message, tone: tone))
    }

    /// Clear any showing Customize pill and cancel its auto-clear task. Called when the popover closes
    /// so a pill mid-countdown can't reappear stale on the next open.
    func clearCustomizationNotice() {
        customizeNotice.clear()
    }

    /// Pin or unpin a metric for the menu bar. Pinning is a no-op when it would exceed a cap, so callers
    /// can gate the control on `canPin` and trust this never over-pins. Undoable like the other layout
    /// actions — the no-op guards mean a denied or redundant pin records no step.
    func setPinned(_ pinned: Bool, for descriptorID: String) {
        recordingUndoStep {
            if pinned {
                guard canPin(descriptorID), registry.descriptor(id: descriptorID) != nil else { return }
                guard pinnedMetricIDs.insert(descriptorID).inserted else { return }
            } else {
                guard pinnedMetricIDs.remove(descriptorID) != nil else { return }
            }
            persistPins()
        }
    }

    func togglePin(_ descriptorID: String) {
        setPinned(!isPinned(descriptorID), for: descriptorID)
    }

    func isMenuBarProviderVisible(for providerID: String) -> Bool {
        !hiddenMenuBarProviderIDs.contains(providerID)
    }

    func setMenuBarProviderVisible(_ visible: Bool, for providerID: String) {
        guard registry.provider(id: providerID) != nil else { return }
        let changed: Bool
        if visible {
            changed = hiddenMenuBarProviderIDs.remove(providerID) != nil
        } else {
            changed = hiddenMenuBarProviderIDs.insert(providerID).inserted
        }
        guard changed else { return }
        persistence.saveHiddenMenuBarProviderIDs(hiddenMenuBarProviderIDs)
    }

    func persistPins() {
        persistence.savePins(pinnedMetricIDs)
    }

    func persistExpanded() {
        persistence.saveExpandedMetrics(expandedMetricIDs)
    }

    func persistExpandOnEnable() {
        persistence.saveExpandOnEnable(defaultExpandedOnEnableIDs)
    }

    private func persistExpandedProviders() {
        persistence.saveExpandedProviders(expandedProviderIDs)
    }

    private func persistExplicitlyEnabledMetrics() {
        persistence.saveExplicitlyEnabledMetrics(explicitlyEnabledMetricIDs)
    }

    // MARK: - Mutations

    func add(_ descriptorID: String) {
        guard registry.descriptor(id: descriptorID) != nil else { return }
        guard !placed.contains(where: { $0.descriptorID == descriptorID }) else { return }
        cancelDrag()
        placed.append(PlacedWidget(descriptorID: descriptorID))
        syncPlacedOrder()
    }

    func remove(_ id: UUID) {
        guard let index = placed.firstIndex(where: { $0.id == id }) else { return }
        cancelDrag()
        placed.remove(at: index)
        persist()
    }

    func resetToDefault() {
        cancelDrag()
        // Reset is its own deliberate action, not an undoable layout edit; the recorded snapshots
        // describe the pre-reset layout, so the undo stack is dropped wholesale here.
        undoHistory.clear()
        placed = defaultMetricIDs
            .filter { registry.descriptor(id: $0) != nil }
            .map { PlacedWidget(descriptorID: $0) }
        providerOrder = registry.providers.map(\.id)
        persistProviderOrder()
        metricOrderByProvider = LayoutOrdering.defaultMetricOrder(registry: registry)
        persistMetricOrder()
        pinnedMetricIDs = Set(defaultPinnedMetricIDs.filter { registry.descriptor(id: $0) != nil })
        persistPins()
        hiddenMenuBarProviderIDs = []
        persistence.saveHiddenMenuBarProviderIDs(hiddenMenuBarProviderIDs)
        setSuppressCodexMenuBar(false)
        showsMenuBarUsage = true
        showsDisabledProviderUsage = true
        expandedMetricIDs = Set(defaultExpandedMetricIDs.filter { registry.descriptor(id: $0) != nil })
        defaultExpandedOnEnableIDs = []
        // Hand-enabled metrics are part of what "reset to default" means. Leaving them behind makes a
        // default-on conditional row render permanently as an empty "— / No data" row, and the opt-in
        // would be unreachable from Customize: the switch reads `placed`, which no longer holds the row.
        explicitlyEnabledMetricIDs = []
        persistExpanded()
        persistExpandOnEnable()
        persistExplicitlyEnabledMetrics()
        expandedProviderIDs = []
        persistExpandedProviders()
        persistSeededDefaults(Set(LayoutOrdering.knownMetricIDs(defaultMetricIDs, registry: registry)))
        persist()
    }

    /// Reset a single provider's customization to default — its enabled metrics, metric order, pins,
    /// and expanded (caret) membership — while leaving every other provider, and the overall provider
    /// order, untouched. The per-provider counterpart to `resetToDefault` ("Reset all providers"): same
    /// per-provider effect, scoped to one `providerID` instead of the whole layout. No-op for an
    /// unknown provider.
    func resetProvider(_ providerID: String) {
        guard registry.provider(id: providerID) != nil else { return }
        cancelDrag()
        // A reset is its own action, not an undoable edit. Snapshots are whole-layout, so there's no
        // per-provider trim to do — clear the stack so undo can't restore into the pre-reset layout.
        undoHistory.clear()

        // This provider's descriptor universe — the membership sets below are all scoped to it.
        let owned = Set(registry.descriptors(for: providerID).map(\.id))
        func defaults(_ ids: [String]) -> [String] {
            ids.filter { owned.contains($0) && registry.descriptor(id: $0) != nil }
        }

        // Enabled metrics: drop this provider's placed widgets, re-seed its default-on set. Other
        // providers' widgets keep their identity and position; `syncPlacedOrder` re-sorts the whole
        // list by provider + metric order at the end.
        placed = placed.filter { !owned.contains($0.descriptorID) }
            + defaults(defaultMetricIDs).map { PlacedWidget(descriptorID: $0) }

        // Metric order back to registry order for this provider only.
        metricOrderByProvider[providerID] = registry.descriptors(for: providerID).map(\.id)
        persistMetricOrder()

        // Pins, expanded membership, and the default-expanded-on-enable carry: swap this provider's
        // entries for its defaults, leaving the rest of each set intact.
        pinnedMetricIDs.subtract(owned)
        pinnedMetricIDs.formUnion(defaults(defaultPinnedMetricIDs))
        persistPins()

        expandedMetricIDs.subtract(owned)
        expandedMetricIDs.formUnion(defaults(defaultExpandedMetricIDs))
        defaultExpandedOnEnableIDs.subtract(owned)
        // Same treatment: a per-provider reset returns that provider to its defaults, so a
        // hand-enabled opt-in inside it should not outlive the reset.
        explicitlyEnabledMetricIDs.subtract(owned)
        persistExpanded()
        persistExpandOnEnable()
        persistExplicitlyEnabledMetrics()

        // Default is a collapsed card.
        if expandedProviderIDs.remove(providerID) != nil {
            persistExpandedProviders()
        }

        syncPlacedOrder() // persists `placed`
    }

    func cancelDrag() {
        draggingID = nil
    }

    func persist() {
        persistence.savePlaced(placed)
    }

    func persistProviderOrder() {
        persistence.saveProviderOrder(providerOrder)
    }

    func persistMetricOrder() {
        persistence.saveMetricOrder(metricOrderByProvider)
    }

    private func persistSeededDefaults(_ ids: Set<String>) {
        persistence.saveSeededDefaults(ids)
    }

    private func persistSeededAccountPins(_ ids: Set<String>) {
        persistence.saveSeededAccountPins(ids)
    }

    func metricOrder(for providerID: String) -> [String] {
        let valid = registry.descriptors(for: providerID).map(\.id)
        let saved = metricOrderByProvider[providerID] ?? []
        return LayoutOrdering.normalizedMetricIDs(saved, validIDs: valid)
    }

    func syncPlacedOrder(persistChanges: Bool = true) {
        let byDescriptor = Dictionary(
            placed.map { ($0.descriptorID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var ordered: [PlacedWidget] = []
        for providerID in orderedProviderIDs() {
            ordered.append(contentsOf: metricOrder(for: providerID).compactMap { byDescriptor[$0] })
        }
        let orderedIDs = Set(ordered.map(\.id))
        ordered.append(contentsOf: placed.filter { !orderedIDs.contains($0.id) })
        // Only republish when the order actually changed. `placed` is observable and drives the
        // dashboard grouping and the refresh loop's provider selection, so a no-op layout change
        // re-rendered every layout observer for nothing. The persist still runs: the *set* of
        // widgets may have changed even when the order did not.
        if ordered != placed {
            placed = ordered
        }
        if persistChanges { persist() }
    }

}
