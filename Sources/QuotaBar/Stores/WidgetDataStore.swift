import Foundation
import Observation

/// A compact staleness hint for a provider's on-screen snapshot. `label` is a short, fixed word
/// ("Outdated") that stays narrow next to long plan names like "Super Grok Heavy", while the precise
/// age lives in `tooltip` ("Last updated 3h 12m ago"), revealed on hover.
struct StalenessHint: Equatable {
    let label: String
    let tooltip: String
}

/// Everything a provider section header renders, computed once per snapshot publish instead of
/// once per view body evaluation. Views read `WidgetDataStore.providerHeaderInfo`; the per-provider
/// accessor methods (`plan(for:)`, `headerNotice(for:)`, `stalenessHint(for:)`, …) remain the
/// source of truth the map is built from.
struct ProviderHeaderInfo: Equatable {
    /// `plan(for:)` — the provider's subscription label, if the latest snapshot carries one.
    var plan: String?
    /// `headerNotice(for:)` — the Provider Health notice: the hard refresh error if any, else the
    /// last-good snapshot's soft warning.
    var warningMessage: String?
    /// `stalenessHint(for:)` sampled at rebuild time. Ages between rebuilds; views needing the live
    /// value can still call `stalenessHint(for:)`.
    var stalenessHint: StalenessHint?
    /// `errorMessage(for:)` — the latest refresh failure, if any.
    var errorMessage: String?
    /// `errorCategory(for:)` — the error's telemetry/empty-state bucket.
    var errorCategory: ErrorCategory?
    /// Whether the provider was inside `refresh()` when the map was built. Kept current at the
    /// `refreshingProviderIDs` mutation sites between rebuilds.
    var isRefreshing: Bool
}

@MainActor
@Observable
final class WidgetDataStore {
    @ObservationIgnored private var currencyPrecisions: [String: Int] = [:]
    private let registry: WidgetRegistry
    private let presentedProviders: [Provider]
    private let providersByID: [String: ProviderRuntime]

    /// The display name of a registered provider, used by presentation-layer account pooling
    /// to label sibling cards without re-reading the registry.
    func displayName(for providerID: String) -> String? {
        providersByID[providerID]?.provider.displayName
    }

    func accountQuotaWindows(for providerID: String) -> [ProviderAccountQuotaWindow] {
        providersByID[providerID]?.accountQuotaWindows ?? []
    }

    func codexReloginHome(for providerID: String) -> String? {
        (providersByID[providerID] as? CodexProvider)?.reloginHome
    }

    func isClaudeHistoryOnly(providerID: String) -> Bool {
        (providersByID[providerID] as? ClaudeProvider)?.isHistoryOnly == true
    }

    func isCodexHistoryOnly(providerID: String) -> Bool {
        (providersByID[providerID] as? CodexProvider)?.isHistoryOnly == true
    }

    func codexReloginCredentialScope(for id: String) -> (home: String, expectedIdentity: String?, allowKeychain: Bool)? {
        guard let provider = providersByID[id] as? CodexProvider, let home = provider.reloginHome else { return nil }
        let keychainHomes = provider.rawConfig["keychainAuthHomes"] as? [String] ?? []
        return (home, provider.expectedIdentityKey, provider.allowsKeychainFallback || keychainHomes.contains(home))
    }
    private let cache: ProviderSnapshotCache
    private let defaults: UserDefaults
    /// Whether a provider is currently enabled. Injected so the store consults the single
    /// `ProviderEnablementStore` without owning it; defaults to "all enabled" for tests and previews.
    private let isProviderEnabled: @MainActor (String) -> Bool
    /// Whether a provider's local source feeds this process's scans. The CLI can limit which cards it
    /// refreshes without changing what those scans read; everywhere else this is `isProviderEnabled`.
    private let isHistorySourceEnabled: @MainActor (String) -> Bool
    /// Overridable for tests: the batched fold delegation point for accounting passes. Production
    /// always uses `EngineFoldBatchClient.shared`.
    var foldBatch: EngineFoldBatchClient
    /// The user's widget order (already enablement-filtered) that drives the menu-bar value. Injected
    /// so the store reads `LayoutStore.visiblePlaced` without owning it; defaults to registry order.
    private let orderedDescriptors: @MainActor () -> [WidgetDescriptor]
    /// Every placed metric in the user's widget order, including turned-off providers. Feeds the
    /// rendered display map, which stays a superset of the enabled set because the group layer
    /// (`LayoutStore.displayGroups`) decides which provider cards are actually shown.
    private let placedDescriptors: @MainActor () -> [WidgetDescriptor]
    /// Whether turned-off providers keep showing their last-known usage. Injected from
    /// `LayoutStore` (the setting's owner); defaults to on. Display only — refresh gating always
    /// goes through `isProviderEnabled`. Read by the published spend totals; the dashboard's card
    /// grouping reads `LayoutStore.displayGroups` directly.
    private let showsDisabledProviderUsage: @MainActor () -> Bool
    /// Provider IDs the user hid from the menu-bar strip ("Show in menu bar" off). A closed-panel
    /// strip pass has nothing to paint for them, so refreshing their live meters every tick is pure
    /// waste — injected from `LayoutStore` like `orderedDescriptors`; empty in tests that don't care.
    private let hiddenMenuBarProviderIDs: @MainActor () -> Set<String>
    /// Metric IDs currently pinned to the status-item strip. Injected from `LayoutStore`; empty in
    /// tests that don't care about menu-bar filtering (menuBar passes then refresh nothing unless
    /// notifications pull providers in).
    private let pinnedMetricIDs: @MainActor () -> Set<String>
    /// Clock for the failure-backoff window. Injected so tests can advance time deterministically.
    private let now: () -> Date
    /// Calendar used for spend windows; injected independently of the system calendar in tests.
    private let spendCalendar: () -> Calendar
    /// Monotonic clock for refresh durations, kept separate from wall time so a clock adjustment cannot
    /// produce a negative or wildly inflated provider timing. Tests inject exact ticks.
    private let monotonicNow: () -> TimeInterval
    private let slowProviderRefreshThreshold: TimeInterval
    /// See `defaultProviderRefreshTimeout`. Injected so tests can drive the deadline in milliseconds.
    private let providerRefreshTimeout: TimeInterval
    private let isOverSoftMemoryLimit: () -> Bool
    /// Quota-notification preferences (three independent triggers). Injected; `nil` disables
    /// notifications entirely (tests and previews that don't wire it).
    private let notificationSettings: (@MainActor () -> NotificationSettingsStore)?
    /// Card id → the identity that produced or currently owns the account-scoped snapshot. Launch
    /// discovery seeds this map; providers that detect an account switch during refresh update it.
    private var providerIdentityKeys: [String: String]
    /// Where a fired milestone is delivered: `(idPrefix, title, subtitle, body) -> Bool`. The Bool is
    /// whether it was actually delivered (authorized + scheduled); on false the caller leaves the
    /// milestone un-marked so it retries next pass. Injected so tests can record posts without a live
    /// notification center; defaults to the shared `AppNotifications`.
    private let postNotification: @MainActor (String, String, String, String) async -> Bool

    private static let meterStyleKey = "meterStyle"
    private static let resetDisplayModeKey = "resetDisplayMode"
    private static let alwaysShowPacingKey = "alwaysShowPacing"
    /// How long a provider that just failed is skipped before the loop will probe it again. A failed
    /// refresh isn't cached, so — unlike a success, which the snapshot cache gates for an interval —
    /// nothing else stops the loop from re-probing a broken provider (logged-out Devin/Grok especially)
    /// on every wake, spawning subprocesses and network calls in a tight loop. This negative-cache caps a
    /// failing provider to one probe per window. It bounds wake bursts while remaining no longer
    /// than the AC meter cadence; on battery, the next two-minute quota tick retries it. The manual
    /// `force` refresh (⌘R) always bypasses it.
    private static let failureRetryBackoff: TimeInterval = 60

    /// Provider-failure negative cache keyed by failure category. Credential-access and structurally
    /// invalid auth failures are deterministic: the failing probe spends a Keychain read and a process
    /// scan every minute for no new information, so those get a half-hour window instead of the
    /// one-minute transient cadence. Manual refresh always bypasses the backoff, and a success clears
    /// it immediately, so this never strands a genuinely-recovered provider.
    static func failureRetryBackoff(for category: ErrorCategory?) -> TimeInterval {
        switch category {
        case .credentialAccess, .notLoggedIn, .authInvalid:
            return 30 * 60
        default:
            return failureRetryBackoff
        }
    }
    static let defaultSlowProviderRefreshThreshold: TimeInterval = 10
    /// Hard deadline for a single provider's `refresh()` call. If the provider hasn't returned by then
    /// the refresh is cancelled, the spinner stops, and the failure is surfaced like any other error.
    ///
    /// This is a last-resort backstop for a provider that hangs (a subprocess that never exits, a
    /// credential read that blocks) — not a latency budget. It must therefore sit well above the sum of
    /// the per-request timeouts a healthy provider can legitimately spend, or a slow network would turn
    /// working providers into errors. The worst legitimate case is Cursor, whose probe is sequential:
    /// token refresh (15s) → usage (10s, plus a 401 refresh-and-retry of another 25s) → plan (10s) →
    /// usage summary (10s) → credits (10s) → usage CSV (30s), i.e. up to ~110s. Slowness short of the
    /// deadline is already reported separately by `slowProviderRefreshThreshold`.
    static let defaultProviderRefreshTimeout: TimeInterval = 120

    /// Backoff bounds for a forced caller waiting on an in-flight provider pass.
    ///
    /// This wait used to be `while inFlight { await Task.yield() }` — a bare re-enqueue on the
    /// MainActor's serial executor. Every waiter spun a full core for the whole wait, and the panel
    /// spawns one `refreshAll(force:)` per popover open, so twenty open/close cycles inside one slow
    /// provider's window left twenty tasks doing nothing but re-enqueueing. It inflated MainActor queue
    /// latency for every panel and menu-bar update, and nothing could cancel them. Sleeping with backoff
    /// keeps the wait responsive to completion while costing nothing when idle.
    private static let forceWaitInitialDelay: TimeInterval = 0.02
    private static let forceWaitMaxDelay: TimeInterval = 0.25
    /// Slack past the provider deadline before a forced waiter gives up. The in-flight pass is itself
    /// cancelled at `defaultProviderRefreshTimeout`, so this only has to cover the unwind.
    private static let forceWaitGrace: TimeInterval = 5

    private(set) var historyPresentationRevision: UInt64 = 0

    static let excludedRetainedHistoryKey = "quotabar.excludedRetainedUsage.v1"
    private let retiredSourceHistory: [RetainedProviderHistory]
    /// Usage saved for Grok Build accounts other than the one on the card. It changes on a sign-in switch.
    private var otherGrokBuildHistory: [RetainedProviderHistory] = []
    @ObservationIgnored private var grokBuildLocalHistory: GrokBuildLocalHistory?
    @ObservationIgnored private var grokBuildLocalHistoryData: Data?
    @ObservationIgnored private var grokBuildLocalAttemptAt: Date?
    var retainedHistory: [RetainedProviderHistory] { retiredSourceHistory + otherGrokBuildHistory }
    /// The legacy storage key also carries the reversible visibility preference for registered
    /// providers while they're turned off. It never removes a saved snapshot.
    private(set) var excludedRetainedHistoryIDs: Set<String>
    var removedProviderHistory: [RetainedProviderHistory] { retiredSourceHistory }

    /// Counted usage that has no card of its own. Earlier Grok Build accounts are part of the Grok Build card.
    var includedRetainedHistory: [RetainedProviderHistory] {
        retiredSourceHistory.filter { !excludedRetainedHistoryIDs.contains($0.id) }
    }

    func setRetainedHistoryIncluded(_ included: Bool, for providerID: String) {
        guard retainedHistory.contains(where: { $0.id == providerID }) else { return }
        setSavedUsageIncluded(included, for: providerID)
    }

    /// Change only visibility, not enablement, cache contents or refresh behavior. A stale
    /// Customize control cannot hide an enabled provider that changed state in the meantime.
    func setTurnedOffUsageIncluded(_ included: Bool, for providerID: String) {
        guard registry.provider(id: providerID) != nil, !isProviderEnabled(providerID),
              snapshots[providerID] != nil || excludedRetainedHistoryIDs.contains(providerID) else { return }
        setSavedUsageIncluded(included, for: providerID)
    }

    private func setSavedUsageIncluded(_ included: Bool, for providerID: String) {
        guard excludedRetainedHistoryIDs.contains(providerID) == included else { return }
        if included {
            excludedRetainedHistoryIDs.remove(providerID)
        } else {
            excludedRetainedHistoryIDs.insert(providerID)
        }
        defaults.set(excludedRetainedHistoryIDs.sorted(), forKey: Self.excludedRetainedHistoryKey)
        historyPresentationRevision &+= 1
        rebuildRenderedSnapshots()
    }

    func resetExcludedRetainedHistory() {
        guard !excludedRetainedHistoryIDs.isEmpty || defaults.object(forKey: Self.excludedRetainedHistoryKey) != nil else {
            return
        }
        excludedRetainedHistoryIDs.removeAll()
        defaults.removeObject(forKey: Self.excludedRetainedHistoryKey)
        historyPresentationRevision &+= 1
        rebuildRenderedSnapshots()
    }

    func migrateExcludedRetainedHistory(from oldID: String, to newID: String) {
        guard !oldID.isEmpty, !newID.isEmpty, oldID != newID else { return }
        guard excludedRetainedHistoryIDs.remove(oldID) != nil else { return }
        excludedRetainedHistoryIDs.insert(newID)
        defaults.set(excludedRetainedHistoryIDs.sorted(), forKey: Self.excludedRetainedHistoryKey)
        historyPresentationRevision &+= 1
        rebuildRenderedSnapshots()
    }

    /// Grok Build is one card whichever account is signed in: limits come from the current account,
    /// and usage covers every account. The stored snapshots stay separate per account.
    private func addingOtherGrokBuildUsage(to values: [String: ProviderSnapshot]) -> [String: ProviderSnapshot] {
        let id = GrokBuildAccountHistory.providerID
        let others = otherGrokBuildHistory.filter { !excludedRetainedHistoryIDs.contains($0.id) }
        // The machine-wide ledger cannot be attributed to a particular login. An excluded
        // account must never come back through that ledger, even after another sign-in switch.
        let accountExcluded = excludedRetainedHistoryIDs.contains { ProviderAccountID.family(of: $0) == id }
        let local = accountExcluded ? nil : grokBuildLocalHistory
        guard let latest = (others.map(\.refreshedAt) + [local?.refreshedAt].compactMap { $0 }).max(),
              let provider = registry.provider(id: id) else { return values }
        let card = values[id] ?? ProviderSnapshot(
            providerID: id, displayName: provider.displayName, lines: [], refreshedAt: latest
        )
        let renderDate = now()
        let saved = [card.usageHistory].compactMap { $0 } + others.map(\.usage)
        let usage = local?.filling(saved, now: renderDate)
            ?? UsageHistoryAggregator.combinedCardHistory(saved, now: renderDate)
        var result = values
        if let descriptor = registry.historyDescriptorsByProvider[id] {
            result[id] = UsageHistorySnapshotRenderer.render(
                local: card, history: usage, descriptor: descriptor, now: renderDate, combined: false
            )
        } else {
            result[id] = card
            result[id]?.usageHistory = usage
        }
        if let local, let current = result[id] {
            let refreshedAt = [current.historyRefreshedAt, local.refreshedAt].compactMap { $0 }.max()
            result[id]?.historyRefreshedAt = refreshedAt
        }
        return result
    }

    /// Switching accounts replaces the Grok Build card, but the earlier account's tokens still count.
    private func updateOtherGrokBuildHistory() {
        let id = GrokBuildAccountHistory.providerID
        guard registry.provider(id: id) != nil else { return }
        let shownIdentity = localSnapshots[id]?.usageHistory == nil ? nil : providerIdentityKeys[id]
        let histories = cache.otherGrokBuildHistories(shownIdentityKey: shownIdentity)
        let localData = cache.grokBuildLocalHistoryData()
        if localData != grokBuildLocalHistoryData {
            grokBuildLocalHistoryData = localData
            grokBuildLocalHistory = localData.flatMap(ProviderSnapshotCache.decodeGrokBuildLocalHistory)
            historyPresentationRevision &+= 1
        }
        guard histories != otherGrokBuildHistory else { return }
        otherGrokBuildHistory = histories
        historyPresentationRevision &+= 1
    }

    /// When Grok Build's local usage was last read, while its export is unavailable.
    var grokBuildFallback: (isNeeded: Bool, readAt: Date?, exportUnavailable: Bool) {
        let id = GrokBuildAccountHistory.providerID
        let unavailable = providerErrors[id] != nil || localSnapshots[id]?.historyWarning != nil
        let readAt = [grokBuildLocalHistory?.refreshedAt, grokBuildLocalAttemptAt].compactMap { $0 }.max()
        // A supplemental local ledger alongside a healthy export is normal. Treating it as a
        // failed export would force another full refresh on every cooldown.
        let waiting = grokBuildLocalHistory.map { $0.awaitingExport ?? true } ?? false
        return (unavailable || waiting, readAt, unavailable)
    }

    /// New local Grok Build usage should not wait out the backoff from its failed sign-in.
    func allowGrokBuildFallbackRefresh() {
        guard grokBuildFallback.isNeeded else { return }
        failureRetryAfter[FailureBackoffKey(providerID: GrokBuildAccountHistory.providerID, domain: .accounting)] = nil
    }

    /// Keep local usage out of the current account's snapshot, including after sign-in recovers.
    private func updateGrokBuildLocalHistory(from snapshot: ProviderSnapshot, local: ProviderUsageHistory?) {
        if !ProviderRefreshContext.scope.skipsLocalAccounting { grokBuildLocalAttemptAt = snapshot.refreshedAt }
        let exported = snapshot.usageHistory != nil && snapshot.historyWarning == nil && Self.errorMessage(in: snapshot) == nil
        let next: GrokBuildLocalHistory
        if let local {
            next = .recording(
                local, over: grokBuildLocalHistory, refreshedAt: snapshot.refreshedAt,
                now: now(), awaitingExport: !exported
            )
        } else if exported, var prior = grokBuildLocalHistory, prior.awaitingExport != false {
            prior.awaitingExport = false
            next = prior
        } else {
            return
        }
        guard next != grokBuildLocalHistory else { return }
        grokBuildLocalHistoryData = cache.storeGrokBuildLocalHistory(next)
        grokBuildLocalHistory = next
        historyPresentationRevision &+= 1
        invalidateMergedHistoryCache()
        rebuildRenderedSnapshots(changedProviderID: GrokBuildAccountHistory.providerID)
    }

    func historyAccountIdentity(for providerID: String) -> String? {
        providerIdentityKeys[providerID]
    }

    private func historyDidChange(
        previous: [String: ProviderSnapshot], current: [String: ProviderSnapshot]
    ) -> Bool {
        previous.contains { id, snapshot in snapshot.usageHistory != current[id]?.usageHistory }
            || current.contains { id, snapshot in previous[id] == nil && snapshot.usageHistory != nil }
    }

    /// The rendered state used by the API, menu bar, history, and dashboard.
    @ObservationIgnored private var renderedSnapshots: [String: ProviderSnapshot] = [:]
    @ObservationIgnored private var dashboardSnapshots: [String: DashboardProviderSnapshot] = [:]

    var snapshots: [String: ProviderSnapshot] {
        get {
            access(keyPath: \.snapshots)
            return renderedSnapshots
        }
        set {
            let historyChanged = historyDidChange(previous: renderedSnapshots, current: newValue)
            withMutation(keyPath: \.snapshots) { renderedSnapshots = newValue }
            if historyChanged { historyPresentationRevision &+= 1 }
            for (id, projection) in dashboardSnapshots {
                projection.update(newValue[id])
            }
        }
    }

    func dashboardSnapshot(for id: String) -> DashboardProviderSnapshot {
        if let projection = dashboardSnapshots[id] { return projection }
        let projection = DashboardProviderSnapshot(
            value: renderedSnapshots[id], isRefreshing: runningProviderRefreshScopes[id]?.isEmpty == false
        )
        dashboardSnapshots[id] = projection
        return projection
    }

    private struct SpendWindowCacheEntry {
        let history: ProviderUsageHistory
        let days: Set<String>
        let line: MetricLine?
    }
    @ObservationIgnored private var spendWindowCache: [String: SpendWindowCacheEntry] = [:]
    enum DashboardHistoryGroup: Hashable {
        case claude
        case codex

        var sourceNote: String {
            switch self {
            case .claude: "From the Claude sources shown on this card"
            case .codex: "From the Codex accounts shown on this card"
            }
        }
    }

    /// One merged snapshot per combined card. Changes to membership, histories, or the day
    /// invalidate the entry. Scrolling and sharing reuse it while the inputs match.
    private struct CombinedDashboardHistoryCacheEntry {
        let base: ProviderSnapshot
        let additionalProviderIDs: [String]
        let histories: [ProviderUsageHistory]
        let calendar: Calendar
        let day: Date
        let snapshot: ProviderSnapshot
    }
    @ObservationIgnored private var combinedDashboardHistoryCache: [DashboardHistoryGroup: CombinedDashboardHistoryCacheEntry] = [:]
    /// How many times a combined dashboard snapshot was recomputed.
    /// Deterministic test hook for the cache-hit contract above.
    @ObservationIgnored private(set) var combinedDashboardHistoryComputeCountForTesting = 0
    /// Each provider's history descriptor, keyed by provider ID — the classifying metadata the
    /// Usage History screen reuses (e.g. `estimatedCost`, which drives the lifetime hero's
    /// "(Est.)" mark).
    var historyDescriptorsByProvider: [String: UsageHistoryDescriptor] {
        registry.historyDescriptorsByProvider
    }
    /// Last-good snapshots produced on this Mac. These alone are cached and exported to iCloud, so a
    /// peer contribution can never echo back out and multiply on the next device.
    private(set) var localSnapshots: [String: ProviderSnapshot] = [:]
    var refreshingProviderIDs: Set<String> = []

    /// Header state for every provider, rebuilt inside `rebuildRenderedSnapshots` so views read a
    /// map instead of re-deriving plan / notice / staleness per render. Entries exist only for
    /// providers that rendered a snapshot or are mid-refresh; `isRefreshing` is also patched at the
    /// `refreshingProviderIDs` mutation sites between rebuilds.
    var providerHeaderInfo: [String: ProviderHeaderInfo] = [:]
    /// `data(for:)` resolved once per rebuild for every placed descriptor whose provider has a
    /// rendered snapshot, turned-off providers included (the group layer decides what is shown).
    /// `data(for:)` stays the resolver; views read this map instead of re-resolving every row per
    /// render. A missing key means no snapshot backs the descriptor — call `data(for:)` for the
    /// deterministic no-data value.
    var widgetDataByDescriptorID: [String: WidgetData] = [:]
    /// `TotalSpendAggregator.total` for every period, computed once per rebuild over the
    /// spend-capable provider set (registry order) with dormant providers folded from retained
    /// history. The Total Spend card reads this instead of folding per body evaluation.
    var totalSpendByPeriod: [TotalSpendPeriod: TotalSpend] = [:]
    /// `Self.stalenessThreshold` sampled once per rebuild: reading it hits IOPSCopyPowerSourcesInfo,
    /// so per-call use multiplies an IOKit syscall by provider × render. Falls back to the live
    /// computation when no rebuild has run yet.
    @ObservationIgnored private var renderedStalenessThreshold: TimeInterval?
    /// The local day the rendered snapshots were built under. Lets the periodic presentation check
    /// rebuild on day rollover even when the cached accounting itself did not change.
    @ObservationIgnored private var renderedDayKey: String?

    /// Global inputs the widget map was last resolved from. A provider-scoped refresh patches
    /// only that provider's widgets (plus live session countdowns) while these match; a layout,
    /// display-setting, or spend-calendar change forces the full widget rebuild on the next publish.
    private struct DerivedBuildInputs: Equatable {
        let placedDescriptorIDs: [String]
        let meterStyle: WidgetDisplayMode
        let resetDisplayMode: ResetDisplayMode
        let alwaysShowPacing: Bool
        let spendPeriods: SpendPeriodSettings
        let spendCalendar: Calendar
    }
    @ObservationIgnored private var derivedBuildInputs: DerivedBuildInputs?
    /// Running batches keyed by their complete execution policy, so a second caller asking for the same
    /// thing joins it instead of starting its own set of per-provider tasks. Manual action identity is
    /// part of the key: a new Refresh Now must not join work whose Keychain prompt budget it superseded.
    ///
    /// Keyed rather than a single slot: a non-forced batch (the periodic tick, a CodexRouter ledger wake)
    /// routinely overlaps a forced one (panel open), and it finishes first because it is nearly all cache
    /// hits. With one slot the fast batch's completion cleared the *forced* batch's registration while that
    /// batch was still running, so the next popover open saw an empty slot and re-fetched every provider
    /// — double API calls, double subprocesses, a second full parse of the JSONL corpus, and a spinner for
    /// the sum of both passes. Each batch now removes only its own entry.
    ///
    /// A forced caller must never be handed a menu-bar-scoped pass, and a memory-capped pass must not
    /// join an uncapped one. Different settings are not joined; per-provider waits serialize overlap.
    private struct RefreshBatchKey: Hashable {
        let force: Bool
        let bypassSnapshotCache: Bool
        let bypassFailureBackoff: Bool
        let scope: ProviderRefreshContext.Scope
        let manualActionID: UInt64?
        let maxConcurrentProviders: Int?
        /// A deferred-request resume covers only its own providers; it must not join a wider pass
        /// (a joiner would fold providers nobody asked for) nor let a wider caller join it.
        let onlyProviderIDs: Set<String>?
    }

    /// Quota requests and local history folds are independent work. A failure in one must not
    /// throttle the other, while the same work still gets a short negative-cache window.
    private enum FailureDomain: Hashable {
        case liveQuota
        case accounting
        case full

    }

    private struct FailureBackoffKey: Hashable {
        let providerID: String
        let domain: FailureDomain
    }

    private struct ProviderFailureState {
        let message: String
        let category: ErrorCategory?
        let order: UInt64
    }

    private struct ProviderFailureLogIdentity: Equatable {
        let message: String
        let category: ErrorCategory?
    }

    private var activeBatches: [RefreshBatchKey: Task<[String: RefreshOutcome], Never>] = [:]
    @ObservationIgnored var schedulesHistorySeparately = false
    /// Publication ownership is per provider. The Keychain gate retains a global action identity for
    /// prompt safety, but a targeted refresh must not invalidate unrelated cards in an older full pass.
    @ObservationIgnored private var providerRequestGenerations: [String: UInt64] = [:]
    @ObservationIgnored private var providerRefreshRequestOrders: [String: UInt64] = [:]
    @ObservationIgnored private var providerIdentityResolutionOrders: [String: UInt64] = [:]
    @ObservationIgnored private var latestManualActionByProvider: [String: UInt64] = [:]
    /// Manual actions issued before a provider was disabled must not become valid again if that card is
    /// re-enabled while a delayed phase-two request is still queued.
    @ObservationIgnored private var invalidatedManualActionsThrough: [String: UInt64] = [:]
    /// Handles for provider work currently awaited by any batch or direct card refresh. Disabling a
    /// card cancels its task so cancellation-aware scanners can stop instead of finishing work the user
    /// has just turned off.
    @ObservationIgnored private var activeProviderRefreshTasks: [String: [UUID: Task<RefreshOutcome, Never>]] = [:]
    @ObservationIgnored private var activeProviderRefreshTaskScopes: [String: [UUID: ProviderRefreshContext.Scope]] = [:]
    @ObservationIgnored private var activeProviderRefreshTaskBatchIDs: [String: [UUID: UUID]] = [:]
    /// Scopes currently inside `ProviderRuntime.refresh`, keyed by task ID. Meter refreshes may overlap
    /// a fold-only pass for the same enabled card so a slow local scan cannot hold subscription meters
    /// past their deadline. Other combinations remain serialized, except an explicit forced panel-meter
    /// retry uses the same safe overlap rule to keep the visible Retry action responsive.
    @ObservationIgnored private var runningProviderRefreshScopes: [String: [UUID: ProviderRefreshContext.Scope]] = [:]
    /// Refresh requests skipped behind an incompatible in-flight scope. They are emitted to the
    /// scheduler as soon as the provider can accept them, so a consumed timer/ledger/panel intent is
    /// retried promptly without repeatedly polling the provider.
    @ObservationIgnored private var deferredRefreshRequests: [String: Set<DeferredRefreshRequest>] = [:]
    /// Wall-clock time of the most recent live quota attempt or due scheduler check. The footer uses
    /// it for its live "Next update in …" countdown. Fold-only and early cache-hit passes do not
    /// advance it, so they cannot make the meter countdown appear fresh while the quota schedule is due.
    var lastQuotaRefreshAt: Date?
    private(set) var scheduledQuotaInterval = RefreshSetting.quotaInterval
    /// Sleep-aware monotonic time (`SleepAwareMonotonicClock`, i.e. `mach_continuous_time`) a
    /// provider actually attempted a live quota refresh. Sleep counts toward the quota deadline —
    /// `systemUptime` would exclude it and leave stale meters after wake. Early panel/trigger
    /// passes that only hit cache must not move the scheduler's deadline or claim the meters were
    /// refreshed.
    @ObservationIgnored private(set) var lastLiveQuotaRefreshContinuousTime: TimeInterval?

    /// Keeps the footer aligned with a due scheduler check when no provider was eligible or every
    /// selected provider was skipped/backed off. Early cache-hit passes must not call this.
    func markQuotaRefreshCheckCompleted(at date: Date = Date()) {
        lastQuotaRefreshAt = date
    }

    func setScheduledQuotaInterval(_ interval: TimeInterval) {
        if scheduledQuotaInterval != interval {
            scheduledQuotaInterval = interval
        }
    }
    /// Latest refresh error per provider (e.g. "Not logged in. Run `codex` to authenticate."). It is
    /// cleared when the work that failed succeeds again. The dashboard renders it as a warning
    /// indicator beside the provider name; the last good snapshot keeps displaying
    /// (stale-while-revalidate) instead of being replaced by dead "No data" rows.
    var providerErrors: [String: String] = [:]

    @ObservationIgnored private var providerFailureStates: [String: [FailureDomain: ProviderFailureState]] = [:]
    @ObservationIgnored private var nextProviderFailureOrder: UInt64 = 0

    /// The same persistent provider failure is logged once until recovery or a changed error. A forced
    /// retry may repeat transient diagnostics, but not credential-access or structurally invalid auth
    /// failures that another read cannot repair.
    @ObservationIgnored private var lastLoggedProviderFailure: [String: [FailureDomain: ProviderFailureLogIdentity]] = [:]

    /// Per-provider earliest next-probe time after a failure (see `failureRetryBackoff`). Not part of
    /// observable UI state, so it's excluded from `@Observable` tracking.
    @ObservationIgnored private var failureRetryAfter: [FailureBackoffKey: Date] = [:]

    /// Owns the quota pace-notification subsystem (dedup state, fire/deliver decision, trace). This store
    /// just gathers each pass's enabled bounded metrics and delegates.
    @ObservationIgnored private let notificationEvaluator = QuotaNotificationEvaluator()

    /// Telemetry hook wired by `AppContainer`. Invoked once per *real* provider fetch — `.refreshed` or
    /// `.failed` only, never the cache-hit/skip/backoff outcomes that the one-minute meter timer produces in
    /// bulk — so the recorder can roll daily usage and error counts up into one event per provider per
    /// day. `nil` (and so a no-op) in tests and previews. Not observable UI state.
    @ObservationIgnored var onRefreshOutcome: (@MainActor (String, RefreshOutcome, ErrorCategory?, Bool) -> Void)?
    @ObservationIgnored var onDeferredRefreshReady: (@MainActor (DeferredRefreshRequest) -> Void)?
    @ObservationIgnored var onDeferredRefreshesInvalidated: (@MainActor (Set<String>) -> Void)?
    /// Wired by `ICloudUsageSyncStore`; debounced there so a concurrent provider batch produces one file.
    @ObservationIgnored var onLocalHistoryChanged: (@MainActor () -> Void)?
    @ObservationIgnored private var peerHistoryDocuments: [UsageHistoryDocument] = []
    @ObservationIgnored private var periodicRenderTask: Task<Void, Never>?
    /// The merged daily fold is reused across quota-only refreshes. Its value arrays are shared with
    /// rendered snapshots through copy-on-write, while history, peer, enablement, and day changes
    /// explicitly invalidate it.
    @ObservationIgnored private var mergedHistoryCache: [String: ProviderUsageHistory]?
    @ObservationIgnored private var mergedHistoryCacheDayKey: String?
    @ObservationIgnored private var localHistoryRevision: UInt64 = 0

    /// Global meter style: whether every bounded tile (and the menu-bar value) renders as "used" or
    /// "left/remaining". Persisted so the choice survives relaunch; defaults to `.remaining`.
    var meterStyle: WidgetDisplayMode {
        didSet { defaults.set(meterStyle.rawValue, forKey: Self.meterStyleKey) }
    }

    /// Global reset-countdown format: relative ("Resets in 4d 17h") or absolute ("Resets tomorrow at
    /// 9:00 AM"). Persisted across relaunch; defaults to `.relative`. Toggled by clicking a reset label.
    var resetDisplayMode: ResetDisplayMode {
        didSet { defaults.set(resetDisplayMode.rawValue, forKey: Self.resetDisplayModeKey) }
    }

    /// Global "always show pacing" opt-in: when on, on-track rows surface their pace projection (the
    /// blue/healthy row gains its "~N% left at reset" copy + an even-pace tick, the amber tick switches
    /// to the same even-pace line). Persisted across relaunch; defaults to `false` (every row unchanged).
    var alwaysShowPacing: Bool {
        didSet { defaults.set(alwaysShowPacing, forKey: Self.alwaysShowPacingKey) }
    }

    var spendPeriods: SpendPeriodSettings {
        didSet {
            // Every editor (the card, Settings, profile import) writes here, so no period can repeat.
            let distinct = spendPeriods.withoutRepeats(replacing: oldValue)
            if distinct != spendPeriods { spendPeriods = distinct }
            spendWindowCache.removeAll(keepingCapacity: true)
            defaults.set(try? JSONEncoder().encode(spendPeriods), forKey: SpendPeriodSettings.key)
        }
    }

    /// Restores the Usage Display preferences (meter style, reset-time format, always-show-pacing) to
    /// their defaults — the Settings "Reset All Settings" path. Cached usage snapshots are data, not
    /// settings, and stay untouched.
    func resetDisplaySettings() {
        meterStyle = .remaining
        resetDisplayMode = .relative
        alwaysShowPacing = false
        spendPeriods = SpendPeriodSettings()
    }

    /// Rebuild the published derived state after a display-visibility preference changed. The
    /// preference itself lives on `LayoutStore`; `AppContainer` wires its change callback here so
    /// cached spend totals never describe the previous setting.
    func usageVisibilityDidChange() {
        rebuildDerivedViewState(now: now())
    }

    /// `keepingTiming` spares Token Speed's small timing caches. Routine cycles go over the app's own
    /// soft limit often, and dropping those caches frees little while forcing every timing file to be
    /// read again; only a request from macOS clears them.
    func unloadProviderCachesForMemoryPressure(keepingTiming: Bool = false) async {
        // Combined dashboard history is recomputable from the live snapshots.
        combinedDashboardHistoryCache.removeAll()
        // Providers served by the Rust engine keep their recomputable local-accounting caches there.
        // Unload them as one engine pass so account-scoped Claude/Codex cards share the same pressure
        // response without depending on which Swift wrapper the catalog constructed.
        await RustEngine.unloadCaches(keepingTiming: keepingTiming)
        // Callers relieve the malloc zone at the end of the chain so one free-list walk covers
        // every unload in the cycle.
    }

    init(
        registry: WidgetRegistry,
        providers: [ProviderRuntime],
        cache: ProviderSnapshotCache = ProviderSnapshotCache(),
        defaults: UserDefaults = .standard,
        isProviderEnabled: @escaping @MainActor (String) -> Bool = { _ in true },
        isHistorySourceEnabled: (@MainActor (String) -> Bool)? = nil,
        orderedDescriptors: (@MainActor () -> [WidgetDescriptor])? = nil,
        placedDescriptors: (@MainActor () -> [WidgetDescriptor])? = nil,
        showsDisabledProviderUsage: (@MainActor () -> Bool)? = nil,
        pinnedMetricIDs: (@MainActor () -> Set<String>)? = nil,
        hiddenMenuBarProviderIDs: (@MainActor () -> Set<String>)? = nil,
        now: @escaping () -> Date = Date.init,
        spendCalendar: @escaping () -> Calendar = { .current },
        monotonicNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        slowProviderRefreshThreshold: TimeInterval = WidgetDataStore.defaultSlowProviderRefreshThreshold,
        providerRefreshTimeout: TimeInterval = WidgetDataStore.defaultProviderRefreshTimeout,
        isOverSoftMemoryLimit: @escaping () -> Bool = { ProcessMemoryBudget.isOverSoftLimit },
        notificationSettings: (@MainActor () -> NotificationSettingsStore)? = nil,
        postNotification: (@MainActor (String, String, String, String) async -> Bool)? = nil,
        providerIdentityKeys: [String: String] = [:],
        savedAccountRecords: [ProviderAccountRecord] = [],
        backendOnlyProviderIDs: Set<String> = [],
        foldBatch: EngineFoldBatchClient? = nil
    ) {
        precondition(slowProviderRefreshThreshold >= 0)
        precondition(providerRefreshTimeout > 0)
        self.registry = registry
        let presentedProviders = registry.providers.filter { !backendOnlyProviderIDs.contains($0.id) }
        self.presentedProviders = presentedProviders
        self.providersByID = Dictionary(uniqueKeysWithValues: providers.map { ($0.provider.id, $0) })
        self.cache = cache
        self.defaults = defaults
        self.isProviderEnabled = isProviderEnabled
        self.isHistorySourceEnabled = isHistorySourceEnabled ?? isProviderEnabled
        self.orderedDescriptors = orderedDescriptors ?? { registry.descriptors }
        self.placedDescriptors = placedDescriptors ?? orderedDescriptors
            ?? { registry.descriptors.filter { isProviderEnabled($0.providerID) } }
        self.showsDisabledProviderUsage = showsDisabledProviderUsage ?? { true }
        self.pinnedMetricIDs = pinnedMetricIDs ?? { [] }
        self.hiddenMenuBarProviderIDs = hiddenMenuBarProviderIDs ?? { [] }
        self.now = now
        self.spendCalendar = spendCalendar
        self.monotonicNow = monotonicNow
        self.slowProviderRefreshThreshold = slowProviderRefreshThreshold
        self.providerRefreshTimeout = providerRefreshTimeout
        self.isOverSoftMemoryLimit = isOverSoftMemoryLimit
        self.notificationSettings = notificationSettings
        self.postNotification = postNotification
            ?? { idPrefix, title, subtitle, body in
                await AppNotifications.shared.post(idPrefix: idPrefix, title: title, subtitle: subtitle, body: body)
            }
        self.providerIdentityKeys = providerIdentityKeys
        self.excludedRetainedHistoryIDs = Set(defaults.stringArray(forKey: Self.excludedRetainedHistoryKey) ?? [])
        self.foldBatch = foldBatch ?? .shared
        self.meterStyle = defaults.enumValue(forKey: Self.meterStyleKey, default: .remaining)
        self.resetDisplayMode = defaults.enumValue(forKey: Self.resetDisplayModeKey, default: .relative)
        self.alwaysShowPacing = defaults.bool(forKey: Self.alwaysShowPacingKey)
        self.spendPeriods = defaults.data(forKey: SpendPeriodSettings.key).flatMap {
            try? JSONDecoder().decode(SpendPeriodSettings.self, from: $0)
        }?.withoutRepeats() ?? SpendPeriodSettings()
        // Stale-while-revalidate: load whatever was cached (expired included) so the menu bar and
        // dashboard show last-known values immediately at launch instead of "—"; the refresh loop
        // replaces them as soon as fresh data lands.
        //
        // Account swap guard: account-scoped rows only paint when their producer identity matches.
        // OpenCode and Antigravity quota belong to credentials, while their usage history is
        // machine-local. Account changes clear plan/progress but keep local history.
        let retentionDate = now()
        let lifetimeDayKeys = UsageHistoryWindow.lifetimeDayKeys(through: retentionDate)
        cache.compactHistories(lifetimeDayKeys: lifetimeDayKeys)
        // Backend-only accounts can keep their saved usage after their quota cards go away.
        let presentedIDs = presentedProviders.map(\.id)
        self.retiredSourceHistory = cache.retainedHistories(
            presentedIDs: Set(presentedIDs), accountRecords: savedAccountRecords,
            liveIdentityKeys: providerIdentityKeys
        )
        var loaded = cache.loadSnapshots(providerIDs: presentedIDs)
        for cardID in Array(loaded.keys) where cache.hasStaleAccountStamp(
            providerID: cardID,
            currentIdentityKey: providerIdentityKeys[cardID]
        ) {
            guard let snapshot = loaded[cardID] else { continue }
            AppLog.info(.cache, "stale account cache filtered for \(cardID)")
            if cardID == "opencode" || cardID == "antigravity" {
                loaded[cardID] = Self.snapshotByClearingQuotaState(snapshot)
            } else {
                loaded.removeValue(forKey: cardID)
            }
        }
        loaded = applyingBuildQuotaPolicy(to: loaded)
        self.localSnapshots = loaded
        updateOtherGrokBuildHistory()
        self.snapshots = Self.removingExpiredZCodePromotions(
            from: addingOtherGrokBuildUsage(to: loaded), through: retentionDate
        )
    }

    /// The app owns this presentation timer; the one-shot CLI and tests do not need an idle task.
    /// Its initial render publishes the derived maps, then only time-sensitive changes rebuild.
    func startPeriodicRenderRefresh() {
        guard periodicRenderTask == nil else { return }
        rebuildRenderedSnapshots()
        periodicRenderTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self else { return }
                self.refreshTimeSensitiveRendering()
            }
        }
    }

    deinit {
        periodicRenderTask?.cancel()
    }

    /// The first launch with accounting admission control can infer a recent pass from local
    /// cached history. Peer history and meter-only refreshes do not seed the budget.
    var latestLocalHistoryRefreshAt: Date? {
        localSnapshots.keys.compactMap(localHistoryRefreshAt(for:)).max()
    }

    func localHistoryRefreshAt(for providerID: String) -> Date? {
        guard let snapshot = localSnapshots[providerID], snapshot.usageHistory != nil,
              isProviderEnabled(providerID) else { return nil }
        return snapshot.historyRefreshedAt ?? snapshot.refreshedAt
    }

    var enabledHistoryScanProviderIDs: Set<String> {
        Set(registry.historyDescriptorsByProvider.keys.filter(isProviderEnabled))
    }

    /// An external background refresh can append or replace local usage data for any provider with
    /// a history descriptor. Drop those providers' session freshness so the next ordinary refresh
    /// recomputes their local history while unrelated cards continue to use their cache.
    func invalidateLocalAccountingFreshness() {
        let ids = providersByID.keys.filter {
            isProviderEnabled($0) && registry.historyDescriptorsByProvider[$0] != nil
        }
        cache.invalidateSessionFreshness(providerIDs: Array(ids))
        if !ids.isEmpty {
            AppLog.debug(.refresh, "local history cache invalidated (\(ids.count) cards) for background refresh")
        }
    }

    func hasEnabledProviderFamily(_ family: String) -> Bool {
        providersByID.keys.contains {
            ProviderAccountID.family(of: $0) == family && isProviderEnabled($0)
        }
    }

    func descriptor(id: String) -> WidgetDescriptor? {
        registry.descriptor(id: id)
    }

    /// Whether any pinned metric derives from a ledger append (Codex spend or OpenCode metrics).
    func closedPanelLedgerWakeAffectsVisibleMetrics() -> Bool {
        MenuBarRefreshFilter.closedPanelLedgerWakeAffectsVisibleMetrics(
            pinnedMetricIDs: pinnedMetricIDs(),
            descriptorForMetric: { [registry] id in registry.descriptor(id: id) }
        )
    }

    /// Whether the closed menu bar shows a number that comes from this provider's local history.
    func closedPanelHistoryIsVisible(family: String) -> Bool {
        MenuBarRefreshFilter.closedPanelHistoryIsVisible(
            family: family,
            pinnedMetricIDs: pinnedMetricIDs(),
            descriptorForMetric: { [registry] id in registry.descriptor(id: id) }
        )
    }

    /// Refresh every enabled provider, concurrently by default — one slow provider never delays the
    /// rest. Callers can cap the first pass with `maxConcurrentProviders` so a cold launch with large
    /// local indexes does not start every parser and network client at once; later periodic passes keep
    /// the normal overlap. Everything stays MainActor-isolated; the overlap happens at provider awaits,
    /// and the per-provider in-flight guard still prevents duplicate fetches. `force` bypasses the
    /// snapshot cache (the manual "refresh now" path); the periodic loop keeps honoring it.
    /// Runs one refresh batch, coalescing callers that asked for exactly the same work.
    ///
    /// The panel fires a forced full-scope batch on every popover open and never cancels the previous
    /// one, so a user opening and closing the panel repeatedly used to stack batches — each spawning a
    /// task per provider, each of which then hit the forced-wait path for any provider already in
    /// flight. A caller arriving while an identical batch runs now joins it, which yields the same
    /// result because the batch refreshes the same provider set.
    /// One refresh batch, coalescing callers that asked for exactly the same work.
    ///
    /// The panel fires a forced full-scope batch on every popover open and never cancels the previous
    /// one, so a user opening and closing the panel repeatedly used to stack batches — each spawning a
    /// task per provider, each of which then hit the forced-wait path for any provider already in
    /// flight. A caller arriving while an identical batch runs now joins it, which yields the same
    /// result because the batch refreshes the same provider set.
    ///
    /// A caller with a *different* force/cache/scope tuple is deliberately not joined: a forced caller
    /// must not be handed a menu-bar-scoped pass, and a scheduled history fold must not join a batch
    /// that is allowed to reuse its cached snapshot.
    func refreshAll(
        force: Bool = false,
        bypassSnapshotCache: Bool = false,
        bypassFailureBackoff: Bool = false,
        maxConcurrentProviders: Int? = nil,
        onlyProviderIDs: Set<String>? = nil
    ) async {
        _ = await refreshAllWithOutcomes(
            force: force,
            bypassSnapshotCache: bypassSnapshotCache,
            bypassFailureBackoff: bypassFailureBackoff,
            maxConcurrentProviders: maxConcurrentProviders,
            onlyProviderIDs: onlyProviderIDs
        )
    }

    func refreshAllWithOutcomes(
        force: Bool = false,
        bypassSnapshotCache: Bool = false,
        bypassFailureBackoff: Bool = false,
        maxConcurrentProviders: Int? = nil,
        onlyProviderIDs: Set<String>? = nil
    ) async -> [String: RefreshOutcome] {
        let scope = ProviderRefreshContext.scope
        let batchKey = RefreshBatchKey(
            force: force,
            bypassSnapshotCache: bypassSnapshotCache,
            bypassFailureBackoff: bypassFailureBackoff,
            scope: scope,
            manualActionID: ProviderRefreshContext.manualActionID,
            maxConcurrentProviders: maxConcurrentProviders.map { max(1, $0) },
            onlyProviderIDs: onlyProviderIDs
        )
        if let active = activeBatches[batchKey] {
            AppLog.debug(.refresh, "batch join (force=\(force), bypassCache=\(bypassSnapshotCache) already in flight)")
            // A joiner owns only its wait. Canceling it must not cancel the shared batch that the
            // original caller and other joiners still rely on.
            return await active.value
        }
        let batchID = UUID()
        let task = Task { [weak self] () -> [String: RefreshOutcome] in
            guard let self else { return [:] }
            return await self.runBatch(
                batchID: batchID,
                force: force,
                bypassSnapshotCache: bypassSnapshotCache,
                bypassFailureBackoff: bypassFailureBackoff,
                maxConcurrentProviders: maxConcurrentProviders,
                onlyProviderIDs: onlyProviderIDs
            )
        }
        activeBatches[batchKey] = task
        let outcomes = await withTaskCancellationHandler {
            await task.value
        } onCancel: { [weak self] in
            task.cancel()
            Task { @MainActor [weak self] in
                self?.cancelProviderRefreshes(batchID: batchID)
            }
        }
        // Remove only *this* batch's entry. `Task` is a value type, so there is no identity to compare;
        // but a same-key entry cannot have been replaced while this one ran, because a same-key caller
        // would have joined instead of starting a second. Removing a *different* key's entry here is
        // exactly the bug this map replaced, so the key is all that is needed.
        activeBatches[batchKey] = nil
        return outcomes
    }

    /// Log/batch-key label per scope. Distinct keys matter: a `.localAccounting` batch in flight
    /// must not absorb a `.full` request (it refreshes only the ledger-consuming
    /// families), and vice versa a `.full` batch legitimately subsumes a concurrent wake pass.
    /// The two panel phases get their own keys too, so a phase-1 meters batch can never join (or
    /// be joined by) a phase-2 fold batch.
    static func batchScopeLabel(_ scope: ProviderRefreshContext.Scope) -> String {
        switch scope {
        case .menuBar: return "menuBar"
        case .panelMeters: return "panelMeters"
        case .localAccounting: return "localAccounting"
        case .panelAccounting: return "panelAccounting"
        case .full: return "full"
        }
    }

    private func runBatch(
        batchID: UUID,
        force: Bool,
        bypassSnapshotCache: Bool,
        bypassFailureBackoff: Bool,
        maxConcurrentProviders: Int?,
        onlyProviderIDs: Set<String>? = nil
    ) async -> [String: RefreshOutcome] {
        // `Task {}` from MainActor context inherits the isolation (a task-group child can't capture
        // the non-Sendable store), so fire one task per provider in bounded groups, then await them all.
        let enabledIDs = registry.providers.map(\.id).filter { isProviderEnabled($0) }
        var providerIDs = Self.selectProviderIDsForRefresh(
            enabledProviderIDs: enabledIDs,
            scope: ProviderRefreshContext.scope,
            pinnedMetricIDs: pinnedMetricIDs(),
            providerIDForMetric: { [registry] id in registry.descriptor(id: id)?.providerID },
            orderedDescriptors: orderedDescriptors(),
            notificationsEnabled: notificationSettings?().anyEnabled ?? false,
            hiddenMenuBarProviderIDs: hiddenMenuBarProviderIDs()
        )
        // The panel fold phase only needs providers whose snapshot carries local accounting (the
        // history exporters). Pure-API providers such as OpenRouter have no local fold;
        // suppressing their quota fetch would just re-stamp an unchanged snapshot, and running
        // them here would double the API calls phase 1 already made.
        let separatesScheduledHistory = schedulesHistorySeparately && ProviderRefreshContext.manualActionID == nil
        if ProviderRefreshContext.scope == .panelAccounting {
            providerIDs = providerIDs.filter {
                registry.historyDescriptorsByProvider[$0] != nil
                    && (onlyProviderIDs != nil || separatesScheduledHistory
                        || providersByID[$0]?.panelMetersRefreshIncludesHistory != true)
            }
        }
        if ProviderRefreshContext.scope.skipsLocalAccounting, !force, separatesScheduledHistory {
            providerIDs.removeAll { providersByID[$0]?.panelMetersRefreshIncludesHistory == true }
        }
        if let onlyProviderIDs {
            providerIDs = providerIDs.filter { onlyProviderIDs.contains($0) }
        }
        if providerIDs.isEmpty {
            AppLog.info(.refresh, "batch skip (0 providers for scope=\(Self.batchScopeLabel(ProviderRefreshContext.scope)), force=\(force))")
            return [:]
        }
        // Capture request ownership before starting any provider task. A newer manual request can then
        // invalidate only the cards it actually covers, even while it waits for their current pass.
        var requestGenerations: [String: UInt64] = [:]
        for providerID in providerIDs {
            requestGenerations[providerID] = beginProviderRequest(
                providerID: providerID,
                manualActionID: ProviderRefreshContext.manualActionID
            )
        }
        let start = monotonicNow()
        AppLog.info(.refresh, "batch start (\(providerIDs.count) providers, force=\(force), scope=\(Self.batchScopeLabel(ProviderRefreshContext.scope)))")
        let startingHistoryRevision = localHistoryRevision
        var outcomes: [String: RefreshOutcome] = [:]
        outcomes.reserveCapacity(providerIDs.count)
        // One engine batch folds the whole provider set, so shared pricing/cache state and batch
        // scheduling are paid once per pass instead of once per provider. Providers the batch
        // can't cover fall back to their ordinary Rust-backed runtime inside performRefresh,
        // exactly as if batching never ran.
        //
        // Members whose snapshot cache is TTL-fresh are left out of the child entirely — they hit
        // the cache inside performRefresh as usual, so a full pass within the window pays
        // nothing. Members the pass forces or bypassed always fold (their cache is ignored anyway).
        var prefetchedFoldSnapshots: [String: ProviderSnapshot] = [:]
        var prefetchedFoldIdentityKeys: [String: String] = [:]
        var prefetchedFoldOrders: [String: UInt64] = [:]
        // In-process request orders allocated BEFORE the engine starts, alongside the cache orders.
        // A member's consuming pass runs after the child returns — possibly after a newer meter
        // pass already resolved that provider's identity — so it must present the pre-spawn order
        // or the older child result would win the identity fence it should lose.
        var prefetchedFoldRequestOrders: [String: UInt64] = [:]
        // Fold-scope reservations held under this batch's ID for the whole child + consumption
        // window, so meter passes may overlap the fold (the scopes are independent) while
        // conflicting fold/meter admissions still serialize. `runningProviderRefreshScopes` is
        // the real overlap ledger — not a UI-only pre-mark — so deferred-request emission sees
        // the same scopes the admission gate does. Members release their reservation as their
        // chunk task starts; this defer covers members a cancelled batch never scheduled.
        var foldReservations: Set<String> = []
        defer {
            for id in foldReservations {
                endRunningRefresh(batchID, providerID: id)
                emitReadyDeferredRefreshes(for: id)
            }
        }
        func startProviderRefresh(
            _ providerID: String, snapshot: ProviderSnapshot?, identityKey: String?
        ) -> (String, UUID, Task<RefreshOutcome, Never>) {
            let taskID = UUID()
            let requestGeneration = requestGenerations[providerID, default: 0]
            let refreshOrder = snapshot == nil ? nil : prefetchedFoldOrders[providerID]
            let requestOrder = snapshot == nil ? nil : prefetchedFoldRequestOrders[providerID]
            let task = Task { @MainActor [weak self] in
                guard let self else { return RefreshOutcome.skipped }
                // Release the reservation on the same actor turn as the real refresh admission.
                // This preserves the pre-spawn order while the child continues with sibling cards.
                if foldReservations.remove(providerID) != nil {
                    self.endRunningRefresh(batchID, providerID: providerID)
                }
                return await self.performRefresh(
                    providerID: providerID,
                    taskID: taskID,
                    requestGeneration: requestGeneration,
                    force: force,
                    bypassSnapshotCache: bypassSnapshotCache,
                    notifyHistoryChange: false,
                    bypassFailureBackoff: bypassFailureBackoff,
                    prefetchedFoldSnapshot: snapshot,
                    prefetchedFoldIdentityKey: identityKey,
                    prefetchedRefreshOrder: refreshOrder,
                    prefetchedFoldRequestOrder: requestOrder
                )
            }
            registerProviderRefreshTask(
                task, id: taskID, providerID: providerID,
                scope: ProviderRefreshContext.scope, batchID: batchID
            )
            return (providerID, taskID, task)
        }
        if ProviderRefreshContext.scope.suppressesLiveQuota, !providerIDs.isEmpty {
            let foldProviders = providerIDs.reduce(into: [String: Provider]()) { partial, id in
                if let runtime = providersByID[id], runtime.usesAccountingWorker {
                    partial[id] = runtime.provider
                }
            }
            // Both fold scopes map to the accounting failure domain only, so one key covers them.
            let prefetchTime = now()
            var staleIDs = foldProviders.keys.filter { id in
                // A provider already running local work must not also fold in the child: the
                // reservation model covers idle providers, and a redundant subprocess fold would
                // race the in-process pass's own publication.
                guard !refreshingProviderIDs.contains(id) else { return false }
                let retryAfter = failureRetryAfter[FailureBackoffKey(providerID: id, domain: .accounting)]
                guard force || bypassFailureBackoff || retryAfter.map({ $0 <= prefetchTime }) != false
                else { return false }
                return force || bypassSnapshotCache
                    || cache.hasStaleAccountStamp(providerID: id, currentIdentityKey: providerIdentityKeys[id])
                    || cache.snapshot(providerID: id, freshnessInterval: nil, includeMeterFreshness: false) == nil
            }
            staleIDs.sort()
            if !staleIDs.isEmpty {
                // Allocate the cache refresh orders BEFORE the engine starts, so a result arriving
                // 60s from now still loses to a newer write committed in between (the cross-process
                // fence reads this order). Allocating inside performRefresh after the child returns
                // would make every prefetched result look newer than any concurrent commit. The
                // in-process request orders are allocated here for the same reason: a meter pass
                // overlapping the engine window resolves identity under a later order, and the
                // child's older answer must still lose that fence when it is consumed.
                prefetchedFoldOrders = cache.beginRefreshOrders(providerIDs: staleIDs)
                staleIDs.removeAll { prefetchedFoldOrders[$0] == nil }
                for id in staleIDs {
                    prefetchedFoldRequestOrders[id] = nextProviderRefreshRequestOrder(id)
                }
                // Reserve each stale member under the fold scope for the engine window. Meter
                // passes overlap these reservations by design; a second fold or an ineligible
                // request defers against them exactly as it would against a running pass.
                foldReservations = Set(staleIDs)
                for id in foldReservations {
                    beginRunningRefresh(batchID, providerID: id, scope: ProviderRefreshContext.scope)
                }
                let staleProviders = staleIDs.reduce(into: [String: Provider]()) { $0[$1] = foldProviders[$1] }
                let engineConfigs = staleIDs.reduce(into: [String: EngineProviderConfig]()) { partial, id in
                    if let config = providersByID[id]?.engineConfig { partial[id] = config }
                }
                let fetched = await self.foldBatch.fetchFoldSnapshots(
                    providers: staleProviders,
                    engineConfigs: engineConfigs,
                    paced: ProviderRefreshContext.usesBackgroundAccountingBudget
                ) { providerID, snapshot, identityKey in
                    guard !Task.isCancelled, outcomes[providerID] == nil else { return }
                    let (_, taskID, task) = startProviderRefresh(
                        providerID, snapshot: snapshot, identityKey: identityKey
                    )
                    outcomes[providerID] = await task.value
                    unregisterProviderRefreshTask(taskID, providerID: providerID)
                }
                prefetchedFoldSnapshots = fetched.snapshots
                prefetchedFoldIdentityKeys = fetched.identityKeys
                AppLog.info(
                    .refresh,
                    "batched scan worker folded \(fetched.snapshots.count)/\(staleIDs.count) stale providers (of \(foldProviders.count) enabled)"
                )
            }
        }
        var concurrency = max(1, maxConcurrentProviders ?? providerIDs.count)
        var attemptedLiveQuota = false
        var pendingProviderIDs = providerIDs.filter { outcomes[$0] == nil }
        while !pendingProviderIDs.isEmpty {
            guard !Task.isCancelled else { break }
            // Re-check the budget before every chunk, not just once per pass. The per-provider unload
            // runs *after* a provider finishes, so a chunk that started under the limit can leave the
            // next one stacking on top of a much larger footprint. Dropping to one at a time here
            // caps the peak at a single provider's parse arrays instead of their sum.
            if isOverSoftMemoryLimit() {
                concurrency = 1
            }
            // Heavy local-log scans allocate their parse working set before the post-refresh unload.
            // Keep at most one such provider in flight even when the process is currently below its
            // soft limit; otherwise several large scans can cross the hard limit before it is sampled.
            // Most menu-bar meters skip those scans, but Hermes still reads its local database in a
            // meters-only scope, so serialize that provider while allowing scan-light quota APIs together.
            let serializedHeavyProviders = Self.heavyProvidersToSerialize(in: ProviderRefreshContext.scope)
            // Provider IDs may be account-scoped ("codex@…"); match on the family too or an
            // account card slips past the heavy-provider cap and doubles the parse peak.
            func isSerializedHeavy(_ providerID: String) -> Bool {
                serializedHeavyProviders.contains(providerID)
                    || serializedHeavyProviders.contains(ProviderAccountID.family(of: providerID))
            }
            var chunk: [String] = []
            var includesHeavyProvider = false
            while chunk.count < concurrency, !pendingProviderIDs.isEmpty {
                guard !Task.isCancelled else { break }
                guard let nextIndex = pendingProviderIDs.firstIndex(where: { providerID in
                    !isSerializedHeavy(providerID) || !includesHeavyProvider
                }) else { break }
                let providerID = pendingProviderIDs.remove(at: nextIndex)
                if isSerializedHeavy(providerID) {
                    includesHeavyProvider = true
                }
                chunk.append(providerID)
            }
            let tasks = chunk.map { providerID in
                startProviderRefresh(
                    providerID,
                    snapshot: prefetchedFoldSnapshots[providerID],
                    identityKey: prefetchedFoldIdentityKeys[providerID]
                )
            }
            for (providerID, taskID, task) in tasks {
                let outcome = await task.value
                outcomes[providerID] = outcome
                if !ProviderRefreshContext.scope.suppressesLiveQuota,
                   providersByID[providerID]?.panelMetersRefreshIncludesHistory != true,
                   outcome == .refreshed || outcome == .failed
                {
                    attemptedLiveQuota = true
                }
                unregisterProviderRefreshTask(taskID, providerID: providerID)
            }
        }

        let durationMs = durationMilliseconds(since: start)
        // Count THIS batch's actual outcomes, not the long-lived `providerErrors` map (which persists
        // across passes, so reading it would miscount cache hits and stale earlier failures).
        let refreshed = outcomes.values.count { $0 == .refreshed }
        let failed = outcomes.values.count { $0 == .failed }
        let cached = outcomes.values.count { $0 == .cacheHit }
        let backedOff = outcomes.values.count { $0 == .backedOff }
        let inFlight = outcomes.values.count { $0 == .inFlight }
        // Fold-only and cache-hit batches do not advance the quota timer or the popover countdown.
        // In particular, a meter pass just before TTL expiry must
        // not buy another full interval without making a live quota attempt.
        if !ProviderRefreshContext.scope.suppressesLiveQuota, attemptedLiveQuota {
            lastQuotaRefreshAt = Date()
            lastLiveQuotaRefreshContinuousTime = SleepAwareMonotonicClock.now()
        }
        if localHistoryRevision != startingHistoryRevision { onLocalHistoryChanged?() }
        AppLog.info(.refresh, "batch end (\(durationMs)ms, \(refreshed) ok / \(failed) failed / \(cached) cached / \(backedOff) backed off / \(inFlight) deferred)")
        return outcomes
    }

    /// Evaluate every visible, enabled metric for a quota pace milestone and post a notification for any
    /// that just crossed one. Driven from the periodic loop *after* `refreshAll`, so it catches pace
    /// worsening from time passing (not only from a fresh fetch). Deduped per metric per reset window by
    /// the evaluator's per-key state. No-data metrics never fire; bounded level-only metrics can fire
    /// Almost Out, but not pace-based milestones. A no-op when notifications are unconfigured
    /// (tests/previews) or all triggers are off.
    ///
    /// State for metrics not visited this pass (e.g. a provider the user just disabled, or a metric
    /// removed from the layout) is pruned, so re-enabling/re-adding starts fresh rather than carrying a
    /// stale "already fired" flag.
    func evaluateNotifications(now: Date = Date()) async {
        guard let settingsProvider = notificationSettings else { return }
        let settings = settingsProvider()
        let toggles = settings.toggles
        if !settings.anyEnabled {
            // Preserve the evaluator's pruning semantics while avoiding descriptor/data resolution on
            // every one-minute background tick when notifications are completely disabled.
            await notificationEvaluator.evaluate(
                metrics: [],
                toggles: toggles,
                now: now,
                providerName: { [providersByID] id in AccountNamePrivacySetting.displayName(for: providersByID[id]?.provider.displayName ?? id) },
                post: postNotification
            )
            return
        }
        // Gather this pass's enabled, bounded, visible metrics — unbounded rows and charts have no pace
        // story (their meterState never fires), so they're skipped here rather than occupying state.
        // Order is the layout order; the evaluator prunes state for anything not passed this pass.
        // Deliberate delta from the pre-extraction loop: the pass decides from this snapshot, taken
        // before the first delivery `await`, where the old inline loop re-read `data(for:)` between
        // deliveries — a mid-pass refresh no longer changes later metrics' inputs within one pass.
        let metrics = orderedDescriptors()
            .filter { isProviderEnabled($0.providerID) }
            .compactMap { descriptor -> QuotaNotificationEvaluator.Metric? in
                let data = data(for: descriptor)
                guard data.isBounded else { return nil }
                return QuotaNotificationEvaluator.Metric(
                    key: "\(descriptor.providerID).\(descriptor.id)",
                    providerID: descriptor.providerID,
                    data: data
                )
            }
        await notificationEvaluator.evaluate(
            metrics: metrics,
            toggles: toggles,
            now: now,
            providerName: { [providersByID] id in AccountNamePrivacySetting.displayName(for: providersByID[id]?.provider.displayName ?? id) },
            post: postNotification
        )
    }

    /// Picks the provider IDs a refresh pass should hit. `.full` and `.panelMeters` refresh every
    /// enabled provider (pinned first so the panel paints the strip quickly); `.panelMeters` is
    /// the dashboard-wide meters phase and must not be narrowed to pinned providers, or the
    /// dashboard's unpinned cards would wait for phase 2 to show meters. `.menuBar` only refreshes
    /// providers that power pinned strip meters, plus providers with visible bounded metrics when
    /// quota notifications are enabled. `.localAccounting` refreshes only the providers that fold
    /// local usage corpora (enabled Codex cards, plus OpenCode only while Codex is an enabled source)
    /// — the wake sources for that scope are CodexRouter ledger appends, so unrelated providers have
    /// nothing new to read. `.panelAccounting`
    /// selects every enabled provider; the store narrows it to history exporters, which only the
    /// registry knows.
    static func selectProviderIDsForRefresh(
        enabledProviderIDs: [String],
        scope: ProviderRefreshContext.Scope,
        pinnedMetricIDs: Set<String>,
        providerIDForMetric: (String) -> String?,
        orderedDescriptors: [WidgetDescriptor],
        notificationsEnabled: Bool,
        hiddenMenuBarProviderIDs: Set<String> = []
    ) -> [String] {
        let notificationRelevant = MenuBarRefreshFilter.notificationRelevantProviderIDs(
            descriptors: orderedDescriptors
        )
        switch scope {
        case .localAccounting:
            // This scope is driven by CodexRouter ledger appends. OpenCode only needs that wake while
            // at least one Codex card is enabled as a ledger source; otherwise an off Codex card's
            // writes would unnecessarily start OpenCode's unrelated local database fold.
            guard enabledProviderIDs.contains(where: { ProviderAccountID.family(of: $0) == "codex" }) else {
                return []
            }
            return enabledProviderIDs.filter {
                let family = ProviderAccountID.family(of: $0)
                return family == "codex" || family == "opencode"
            }
        case .full, .panelMeters, .panelAccounting:
            return MenuBarRefreshFilter.prioritize(
                providerIDs: enabledProviderIDs,
                pinnedMetricIDs: pinnedMetricIDs,
                providerIDForMetric: providerIDForMetric,
                notificationRelevantProviderIDs: notificationRelevant,
                notificationsEnabled: notificationsEnabled
            )
        case .menuBar:
            return MenuBarRefreshFilter.providerIDs(
                enabledProviderIDs: enabledProviderIDs,
                pinnedMetricIDs: pinnedMetricIDs,
                providerIDForMetric: providerIDForMetric,
                notificationRelevantProviderIDs: notificationRelevant,
                notificationsEnabled: notificationsEnabled,
                hiddenProviderIDs: hiddenMenuBarProviderIDs
            )
        }
    }

    /// What a single provider's refresh actually did this pass, so `refreshAll` can summarize the batch
    /// from real outcomes rather than cumulative error state. `.backedOff` is a probe deliberately skipped
    /// because the provider failed within the last `failureRetryBackoff` — distinct from `.skipped`
    /// (disabled / unknown / already in flight) so a wake-burst's suppression is visible in the logs.
    struct DeferredRefreshRequest: Hashable, Sendable {
        let providerID: String
        let scope: ProviderRefreshContext.Scope
        let bypassSnapshotCache: Bool
        let bypassFailureBackoff: Bool
        let requestGeneration: UInt64
        let manualActionID: UInt64?
        let credentialInteractionGate: CredentialInteractionGate?

        init(
            providerID: String,
            scope: ProviderRefreshContext.Scope,
            bypassSnapshotCache: Bool,
            bypassFailureBackoff: Bool,
            requestGeneration: UInt64,
            manualActionID: UInt64? = nil,
            credentialInteractionGate: CredentialInteractionGate? = nil
        ) {
            self.providerID = providerID
            self.scope = scope
            self.bypassSnapshotCache = bypassSnapshotCache
            self.bypassFailureBackoff = bypassFailureBackoff
            self.requestGeneration = requestGeneration
            self.manualActionID = manualActionID
            self.credentialInteractionGate = credentialInteractionGate
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.providerID == rhs.providerID
                && lhs.scope == rhs.scope
                && lhs.bypassSnapshotCache == rhs.bypassSnapshotCache
                && lhs.bypassFailureBackoff == rhs.bypassFailureBackoff
                && lhs.requestGeneration == rhs.requestGeneration
                && lhs.manualActionID == rhs.manualActionID
                && lhs.credentialInteractionGate === rhs.credentialInteractionGate
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(providerID)
            hasher.combine(scope)
            hasher.combine(bypassSnapshotCache)
            hasher.combine(bypassFailureBackoff)
            hasher.combine(requestGeneration)
            hasher.combine(manualActionID)
            hasher.combine(credentialInteractionGate.map { ObjectIdentifier($0) })
        }
    }

    enum RefreshOutcome: Sendable, Equatable { case refreshed, failed, cacheHit, skipped, inFlight, backedOff }

    @discardableResult
    func refresh(
        providerID: String,
        force: Bool = false,
        notifyHistoryChange: Bool = true,
        bypassSnapshotCache: Bool = false,
        bypassFailureBackoff: Bool = false
    ) async -> RefreshOutcome {
        guard isProviderEnabled(providerID) else { return .skipped }
        let requestGeneration = beginProviderRequest(
            providerID: providerID,
            manualActionID: ProviderRefreshContext.manualActionID
        )
        let taskID = UUID()
        let task: Task<RefreshOutcome, Never> = Task { @MainActor [weak self] in
            guard let self else { return RefreshOutcome.skipped }
            return await self.performRefresh(
                providerID: providerID,
                taskID: taskID,
                requestGeneration: requestGeneration,
                force: force,
                bypassSnapshotCache: bypassSnapshotCache,
                notifyHistoryChange: notifyHistoryChange,
                bypassFailureBackoff: bypassFailureBackoff
            )
        }
        registerProviderRefreshTask(
            task, id: taskID, providerID: providerID, scope: ProviderRefreshContext.scope
        )
        defer { unregisterProviderRefreshTask(taskID, providerID: providerID) }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Publish the live-status retry before starting the history fold.
    func retryLiveStatus(for providerID: String) async {
        let (outcome, manualActionID, interactionGate) = await withManualRefresh {
            let manualActionID = ProviderRefreshContext.manualActionID
            let interactionGate = ProviderRefreshContext.credentialInteractionGate
            let outcome = await withThrottledPanelMeters {
                await refresh(providerID: providerID, force: true)
            }
            return (outcome, manualActionID, interactionGate)
        }
        guard outcome == .refreshed || outcome == .failed else { return }
        _ = await refreshProviderHistoryAfterRetry(
            providerID: providerID, manualActionID: manualActionID, credentialInteractionGate: interactionGate
        )
    }

    /// Refresh just the provider's local usage history after a visible quota retry.
    /// The panel accounting phase is only meaningful for history exporters; running it against a
    /// pure API provider would repeat its live requests. Keep the retry's action identity so a newer
    /// manual refresh makes this delayed fold stale, and leave `force` off so conflicting work can
    /// defer this provider-local fold. The store still merges its partial result with any quota meters
    /// phase one recovered. Bypass the just-written failure backoff so a failed quota attempt can
    /// still leave useful local history.
    func refreshProviderHistoryAfterRetry(
        providerID: String,
        manualActionID: UInt64?,
        credentialInteractionGate: CredentialInteractionGate? = nil
    ) async -> RefreshOutcome {
        guard registry.historyDescriptorsByProvider[providerID] != nil,
              providersByID[providerID]?.panelMetersRefreshIncludesHistory != true
        else { return .skipped }
        return await ProviderRefreshContext.$scope.withValue(.panelAccounting) {
            await ProviderRefreshContext.$isManual.withValue(manualActionID != nil) {
                await ProviderRefreshContext.$credentialInteractionGate.withValue(
                    credentialInteractionGate
                ) {
                    await ProviderRefreshContext.$manualActionID.withValue(manualActionID) {
                        await ProviderRefreshContext.$accountingCPUInteractiveBudgetEnabled.withValue(true) {
                            await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(true) {
                                await refresh(
                                    providerID: providerID,
                                    force: false,
                                    bypassSnapshotCache: true,
                                    bypassFailureBackoff: true
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    /// Resume a visible retry's history fold after conflicting provider work has ended.
    /// Carry its original Keychain action through the scheduler wake so the delayed pass does not
    /// become a silent global accounting refresh.
    func resumeDeferredManualHistoryRetry(_ request: DeferredRefreshRequest) async -> RefreshOutcome {
        guard request.scope == .panelAccounting,
              let manualActionID = request.manualActionID,
              isProviderEnabled(request.providerID),
              isCurrentProviderRequest(
                  providerID: request.providerID,
                  generation: request.requestGeneration
              )
        else { return .skipped }
        return await refreshProviderHistoryAfterRetry(
            providerID: request.providerID,
            manualActionID: manualActionID,
            credentialInteractionGate: request.credentialInteractionGate
        )
    }

    private func registerProviderRefreshTask(
        _ task: Task<RefreshOutcome, Never>,
        id: UUID,
        providerID: String,
        scope: ProviderRefreshContext.Scope,
        batchID: UUID? = nil
    ) {
        activeProviderRefreshTasks[providerID, default: [:]][id] = task
        activeProviderRefreshTaskScopes[providerID, default: [:]][id] = scope
        if let batchID {
            activeProviderRefreshTaskBatchIDs[providerID, default: [:]][id] = batchID
        }
    }

    private func unregisterProviderRefreshTask(_ id: UUID, providerID: String) {
        activeProviderRefreshTasks[providerID]?[id] = nil
        activeProviderRefreshTaskScopes[providerID]?[id] = nil
        activeProviderRefreshTaskBatchIDs[providerID]?[id] = nil
        if activeProviderRefreshTasks[providerID]?.isEmpty == true {
            activeProviderRefreshTasks[providerID] = nil
            activeProviderRefreshTaskScopes[providerID] = nil
            activeProviderRefreshTaskBatchIDs[providerID] = nil
        }
        emitReadyDeferredRefreshes(for: providerID)
    }

    private func emitReadyDeferredRefreshes(for providerID: String) {
        guard let requests = deferredRefreshRequests[providerID], !requests.isEmpty else { return }
        let activeScopes = Array(runningProviderRefreshScopes[providerID, default: [:]].values)
        // Mirror the admission gate exactly: a resumed non-forced pass runs iff the provider is not
        // marked in flight, or its meter scope may overlap the running scopes. Fold reservations and
        // member passes hold real entries in `runningProviderRefreshScopes` for the whole fold
        // window, so a deferred meter request stays queued until the provider's last scope ends —
        // emitting on "no running scopes" alone would re-latch it into the instant re-defer spin
        // this check exists to prevent.
        let ready = requests.filter { request in
            !refreshingProviderIDs.contains(providerID)
                || (Self.mayOverlapMeterRefresh(request.scope, with: activeScopes)
                    && providersByID[providerID]?.panelMetersRefreshIncludesHistory != true)
        }
        guard !ready.isEmpty else { return }
        deferredRefreshRequests[providerID] = requests.subtracting(ready)
        if deferredRefreshRequests[providerID]?.isEmpty == true {
            deferredRefreshRequests[providerID] = nil
        }
        for request in ready {
            AppLog.debug(.refresh, "deferred refresh ready \(providerID) (scope=\(Self.batchScopeLabel(request.scope)))")
            onDeferredRefreshReady?(request)
        }
    }

    /// Cancels scheduler-owned accounting work when its loop shuts down. Meter tasks keep running so
    /// app teardown does not accidentally cancel an unrelated manual or visible-panel request.
    func cancelProviderRefreshes(scopes: [ProviderRefreshContext.Scope]) {
        for (providerID, tasks) in activeProviderRefreshTasks {
            for (id, task) in tasks where scopes.contains(activeProviderRefreshTaskScopes[providerID]?[id] ?? .full) {
                task.cancel()
            }
        }
    }

    /// A provider catalog replacement owns a new refresh store. Stop every request and batch that
    /// belongs to this instance before the replacement starts, so a retired manual refresh cannot
    /// keep making requests or trying interactive credential reads beside the new scheduler.
    func cancelActiveProviderRefreshesForCatalogReload() {
        for batch in activeBatches.values { batch.cancel() }
        for tasks in activeProviderRefreshTasks.values {
            for task in tasks.values { task.cancel() }
        }
        deferredRefreshRequests.removeAll()
    }

    private func cancelProviderRefreshes(batchID: UUID) {
        for (providerID, tasks) in activeProviderRefreshTasks {
            for (id, task) in tasks where activeProviderRefreshTaskBatchIDs[providerID]?[id] == batchID {
                task.cancel()
            }
        }
    }

    /// Returns a stable per-provider request generation. Two refreshes in one manual action share one
    /// generation; a later action advances it once for each provider it covers. A superseded action
    /// that reaches this store late receives a sentinel that cannot publish.
    private func nextProviderRefreshRequestOrder(_ providerID: String) -> UInt64 {
        let next = providerRefreshRequestOrders[providerID, default: 0] &+ 1
        providerRefreshRequestOrders[providerID] = next
        return next
    }

    private func beginProviderRequest(providerID: String, manualActionID: UInt64?) -> UInt64 {
        let current = providerRequestGenerations[providerID, default: 0]
        guard let manualActionID else { return current }
        if let invalidatedThrough = invalidatedManualActionsThrough[providerID],
           manualActionID <= invalidatedThrough
        {
            return UInt64.max
        }
        if let latestAction = latestManualActionByProvider[providerID] {
            if manualActionID == latestAction { return current }
            if manualActionID < latestAction { return UInt64.max }
        }
        latestManualActionByProvider[providerID] = manualActionID
        let next = current &+ 1
        providerRequestGenerations[providerID] = next
        return next
    }

    private func isCurrentProviderRequest(providerID: String, generation: UInt64) -> Bool {
        generation != UInt64.max && providerRequestGenerations[providerID, default: 0] == generation
    }

    /// A global manual action may supersede an unrelated provider's Keychain read. Retry that card
    /// once in a silent task if no newer request owns it; the old action cannot spend another prompt.
    private func scheduleSilentSupersessionRetry(
        providerID: String,
        requestGeneration: UInt64,
        scope: ProviderRefreshContext.Scope
    ) {
        guard isCurrentProviderRequest(providerID: providerID, generation: requestGeneration),
              isProviderEnabled(providerID)
        else { return }
        AppLog.debug(.refresh, "superseded manual action; scheduling silent retry for \(providerID)")
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self,
                  self.isCurrentProviderRequest(providerID: providerID, generation: requestGeneration),
                  self.isProviderEnabled(providerID)
            else { return }
            await ProviderRefreshContext.$scope.withValue(scope) {
                await ProviderRefreshContext.$isManual.withValue(false) {
                    await ProviderRefreshContext.$credentialInteractionGate.withValue(nil) {
                        await ProviderRefreshContext.$manualActionID.withValue(nil) {
                            await ProviderRefreshContext.$accountingCPUInteractiveBudgetEnabled.withValue(true) {
                                let foldOnly = scope.suppressesLiveQuota
                                let outcome = await self.refresh(
                                    providerID: providerID,
                                    force: !foldOnly,
                                    bypassSnapshotCache: foldOnly,
                                    bypassFailureBackoff: foldOnly
                                )
                                // A visible retry's first (meters) phase may have been cancelled when a
                                // newer manual action arrived for another card. Once its silent meters
                                // retry recovers this provider, perform the missing local fold too.
                                // A newer request for this same provider owns the generation and must win.
                                if scope == .panelMeters,
                                   outcome == .refreshed || outcome == .failed,
                                   self.isCurrentProviderRequest(
                                       providerID: providerID,
                                       generation: requestGeneration
                                   )
                                {
                                    _ = await self.refreshProviderHistoryAfterRetry(
                                        providerID: providerID,
                                        manualActionID: nil
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Registers one running scope for a provider — a member pass's own task ID, or a batch's fold
    /// reservation while its engine batch is in flight. Only writes `refreshingProviderIDs`
    /// when membership actually changes: `@Observable` publishes every write, and that set is a
    /// single slot the footer and health surfaces observe. Mounted dashboard cards read the provider header projection.
    private func beginRunningRefresh(_ id: UUID, providerID: String, scope: ProviderRefreshContext.Scope) {
        runningProviderRefreshScopes[providerID, default: [:]][id] = scope
        if !refreshingProviderIDs.contains(providerID) {
            refreshingProviderIDs.insert(providerID)
            // Write through to the card's slot only when one exists — never create one here, so
            // offscreen providers keep their lazy behavior.
            providerHeaderInfo[providerID]?.isRefreshing = true
            dashboardSnapshots[providerID]?.isRefreshing = true
        }
    }

    /// Releases one running scope. The provider leaves `refreshingProviderIDs` only when its last
    /// scope ends, so overlapping meter/fold work keeps the spinner (and the in-flight gate) alive
    /// until the final publication.
    private func endRunningRefresh(_ id: UUID, providerID: String) {
        guard runningProviderRefreshScopes[providerID]?.removeValue(forKey: id) != nil else { return }
        if runningProviderRefreshScopes[providerID]?.isEmpty == true {
            runningProviderRefreshScopes[providerID] = nil
            refreshingProviderIDs.remove(providerID)
            providerHeaderInfo[providerID]?.isRefreshing = false
            dashboardSnapshots[providerID]?.isRefreshing = false
        }
    }

    private func performRefresh(
        providerID: String,
        taskID: UUID,
        requestGeneration: UInt64,
        force: Bool,
        bypassSnapshotCache: Bool,
        notifyHistoryChange: Bool,
        bypassFailureBackoff: Bool = false,
        prefetchedFoldSnapshot: ProviderSnapshot? = nil,
        prefetchedFoldIdentityKey: String? = nil,
        prefetchedRefreshOrder: UInt64? = nil,
        prefetchedFoldRequestOrder: UInt64? = nil
    ) async -> RefreshOutcome {
        guard isProviderEnabled(providerID) else { return .skipped }
        let manualActionID = ProviderRefreshContext.manualActionID
        guard isCurrentProviderRequest(providerID: providerID, generation: requestGeneration) else {
            return .skipped
        }
        let requestOrder = prefetchedFoldRequestOrder ?? nextProviderRefreshRequestOrder(providerID)
        if let manualActionID,
           !KeychainPermissionGate.shared.isCurrentManualAction(manualActionID)
        {
            scheduleSilentSupersessionRetry(
                providerID: providerID,
                requestGeneration: requestGeneration,
                scope: ProviderRefreshContext.scope
            )
            return .skipped
        }
        // A TTL-fresh entry that provably belongs to another account (swap since it was written) must
        // not short-circuit the refresh — under persisted freshness (the one-shot CLI) it would copy
        // the previous account's snapshot back in. Treat it as a miss so the fetch overwrites it.
        let staleAccountStamp = cache.hasStaleAccountStamp(
            providerID: providerID,
            currentIdentityKey: providerIdentityKeys[providerID]
        )
        let freshnessInterval = ProviderRefreshContext.scope.skipsLocalAccounting
            ? RefreshSetting.quotaCacheInterval
            : nil
        if !force, !bypassSnapshotCache, !staleAccountStamp,
           let cachedSnapshot = cache.snapshot(
            providerID: providerID,
            freshnessInterval: freshnessInterval,
            includeMeterFreshness: !ProviderRefreshContext.scope.suppressesLiveQuota
        ) {
            var cached = cachedSnapshot
            if let history = cached.usageHistory {
                let compacted = history.retainingHistory(through: now())
                if compacted != history {
                    cached.usageHistory = compacted
                    cache.compactHistory(providerID: providerID, through: now())
                }
            }
            // A menu-bar merge re-stamps `refreshedAt` for the meters it computed, but its history
            // was only carried over from the last full pass. Honoring that stamp here would let
            // every menu-bar tick (one per TTL) keep vouching for history no pass ever recomputed —
            // the spend tiles and unknown-model warnings would go stale forever. A full pass
            // therefore treats carried history as stale and re-runs the provider; a menu-bar pass
            // keeps the hit (it skips the deferred work by design). `panelMeters` behaves like
            // `menuBar`: meters-only work, prior history carried.
            //
            // The panel's accounting phase additionally falls through when the cached snapshot
            // carries NO history at all (fresh install, newly enabled provider, a scan that has
            // never produced rows): otherwise it would cache-hit on the meters-only phase's write
            // and the first fold would never run. `.full` keeps its TTL contract — a fresh
            // snapshot with no history is legitimately fresh, because a full pass is the fold.
            let foldPhaseNeedsFirstFold = ProviderRefreshContext.scope == .panelAccounting
                && cached.usageHistory == nil
            if ProviderRefreshContext.scope.skipsLocalAccounting
                || (cached.carriesPriorHistory != true && !foldPhaseNeedsFirstFold) {
                // Skip the no-op write: `@Observable` doesn't compare values, so unconditionally
                // re-assigning an unchanged snapshot would re-render the menu-bar label every pass.
                AppLog.debug(.refresh, "cache hit \(providerID)")
                if localSnapshots[providerID] != cached {
                    if localSnapshots[providerID]?.usageHistory != cached.usageHistory {
                        localHistoryRevision &+= 1
                        invalidateMergedHistoryCache()
                    }
                    localSnapshots[providerID] = cached
                    rebuildRenderedSnapshots(changedProviderID: providerID)
                }
                return .cacheHit
            }
            AppLog.info(.refresh, "\(providerID) history carried from menu-bar merge — recompute in full pass")
        }
        if !force {
            let reason = bypassSnapshotCache ? "scheduled cache bypass" : "cache miss"
            AppLog.debug(.refresh, "\(reason) \(providerID)")
        }

        // A provider that just failed isn't cached, so nothing else stops the loop from re-probing it on
        // every wake. Map the requested scope to the work it actually performs: full failures share
        // backoff with their quota/accounting phases, and local-only providers such as Hermes use the
        // accounting domain even during `.panelMeters`.
        let scope = ProviderRefreshContext.scope
        let failureDomains = failureDomains(for: providerID, scope: scope)
        let failureBackoffKeys = failureDomains.map {
            FailureBackoffKey(providerID: providerID, domain: $0)
        }
        let checkTime = now()
        if !force, !bypassFailureBackoff,
           failureBackoffKeys.contains(where: { key in
               guard let retryAfter = failureRetryAfter[key] else { return false }
               return checkTime < retryAfter
           }) {
            AppLog.debug(.refresh, "backoff skip \(providerID) (failed <\(Int(Self.failureRetryBackoff))s ago)")
            return .backedOff
        }

        guard let provider = providersByID[providerID] else { return .skipped }
        // Skip if an in-flight refresh already owns this provider (e.g. the background timer racing the
        // first popover open), so we never fire duplicate network calls for the same provider.
        // Forced refreshes must not bail: wait for incompatible in-flight
        // work, then run the caller's requested scope. A forced panel-meter retry is the exception when
        // only fold-only work is active: meters skip local accounting and folds skip live quota, so this
        // uses the same safe overlap as an ordinary due meter pass. Otherwise a menuBar tick in flight at
        // open time would leave the panel on quota-only merge data and the cache TTL could block the next
        // full pass.
        if refreshingProviderIDs.contains(providerID) {
            let activeScopes = Array(runningProviderRefreshScopes[providerID, default: [:]].values)
            let requestedScope = ProviderRefreshContext.scope
            let canOverlapFold = Self.mayOverlapMeterRefresh(requestedScope, with: activeScopes)
                && providersByID[providerID]?.panelMetersRefreshIncludesHistory != true
            let canCommitPrefetchedFold = requestedScope.suppressesLiveQuota
                && prefetchedFoldSnapshot != nil
                && !activeScopes.isEmpty
                && activeScopes.allSatisfy(\.skipsLocalAccounting)
                && provider.panelMetersRefreshIncludesHistory != true
            if canCommitPrefetchedFold || (canOverlapFold && (!force || requestedScope == .panelMeters)) {
                AppLog.debug(.refresh, "overlapping independent quota and accounting work for \(providerID)")
            } else if !force {
                AppLog.debug(.refresh, "cache skip \(providerID) (already in flight)")
                if !ProviderRefreshContext.handlesAccountingRetryExternally {
                    deferredRefreshRequests[providerID, default: []].insert(DeferredRefreshRequest(
                        providerID: providerID,
                        scope: ProviderRefreshContext.scope,
                        bypassSnapshotCache: bypassSnapshotCache,
                        bypassFailureBackoff: bypassFailureBackoff,
                        requestGeneration: requestGeneration,
                        manualActionID: ProviderRefreshContext.manualActionID,
                        credentialInteractionGate: ProviderRefreshContext.credentialInteractionGate
                    ))
                }
                return .inFlight
            } else {
                AppLog.debug(.refresh, "force wait \(providerID) (already in flight)")
                // Bounded and sleeping. `Task.yield()` here was a hot spin on the MainActor, and the loop
                // had no deadline at all, so a waiter could outlive the pass it was waiting for.
                let waitDeadline = monotonicNow() + Self.defaultProviderRefreshTimeout + Self.forceWaitGrace
                var delay = Self.forceWaitInitialDelay
                while !runningProviderRefreshScopes[providerID, default: [:]].isEmpty {
                    guard !Task.isCancelled,
                          isProviderEnabled(providerID),
                          isCurrentProviderRequest(providerID: providerID, generation: requestGeneration)
                    else { return .skipped }
                    guard KeychainPermissionGate.shared.isCurrentManualAction(manualActionID) else {
                        scheduleSilentSupersessionRetry(
                            providerID: providerID,
                            requestGeneration: requestGeneration,
                            scope: ProviderRefreshContext.scope
                        )
                        return .skipped
                    }
                    if monotonicNow() >= waitDeadline {
                        AppLog.info(
                            .refresh,
                            "force wait gave up \(providerID) (still in flight past the deadline)"
                        )
                        return .skipped
                    }
                    // `try?` because cancellation throws here; the `isCancelled` check above acts on it.
                    try? await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(100))
                    delay = min(delay * 2, Self.forceWaitMaxDelay)
                }
            }
        }
        guard !Task.isCancelled,
              isProviderEnabled(providerID),
              isCurrentProviderRequest(providerID: providerID, generation: requestGeneration)
        else { return .skipped }
        guard KeychainPermissionGate.shared.isCurrentManualAction(manualActionID) else {
            scheduleSilentSupersessionRetry(
                providerID: providerID,
                requestGeneration: requestGeneration,
                scope: ProviderRefreshContext.scope
            )
            return .skipped
        }
        beginRunningRefresh(taskID, providerID: providerID, scope: ProviderRefreshContext.scope)
        defer { endRunningRefresh(taskID, providerID: providerID) }
        // App and CLI share persisted snapshots but have independent in-process request generations.
        // The cache order fences a slower result if a newer refresh starts in the other process.
        // A prefetched fold allocated its order before the engine batch started, so the fence
        // can still reject it in favor of a newer commit; only in-process passes allocate here.
        let cacheRefreshOrder = prefetchedRefreshOrder ?? cache.beginRefreshOrder(providerID: providerID)
        let start = monotonicNow()
        // A provider that never returns would otherwise hold the in-flight entry — and the spinner —
        // forever. Past the deadline, stop waiting and treat it as any other failed refresh.
        let cacheIdentityResult = ProviderCacheIdentityResult()
        var fetchedSnapshot: ProviderSnapshot? = nil
        if let prefetchedFoldSnapshot {
            // Batched engine batch fold already produced this provider's snapshot; treat it as the
            // runtime result (including its identity key, reported through the batch response).
            if let prefetchedFoldIdentityKey { cacheIdentityResult.set(prefetchedFoldIdentityKey) }
            fetchedSnapshot = prefetchedFoldSnapshot
        } else {
            fetchedSnapshot = await ProviderRefreshContext.$cacheIdentityResult.withValue(cacheIdentityResult) {
                await ProviderRefreshDeadline.snapshot(from: provider, timeout: providerRefreshTimeout)
            }
        }
        // The large snapshot fragment can be prepared off the actor without touching any cache
        // state. All ownership/identity decisions, the final merge/write, freshness mark and
        // in-memory publication remain one uninterrupted actor turn after this suspension.
        let localFallbackHistory = fetchedSnapshot?.localFallbackHistory
        fetchedSnapshot?.localFallbackHistory = nil
        var prepared: ProviderSnapshotJSON.PreparedFragment? = nil
        if let candidate = fetchedSnapshot, candidate.usageHistory != nil,
           Self.errorMessage(in: candidate) == nil, candidate.errorCategory != .cancelled,
           !Task.isCancelled, isProviderEnabled(providerID),
           isCurrentProviderRequest(providerID: providerID, generation: requestGeneration) {
            prepared = await cache.prepareSnapshotOffMain(candidate, retainingHistoryThrough: now())
        }
        guard !Task.isCancelled, isProviderEnabled(providerID),
              isCurrentProviderRequest(providerID: providerID, generation: requestGeneration)
        else {
            AppLog.debug(.refresh, "cancelled, disabled, or superseded provider request (\(providerID)); discarding stale result")
            return .skipped
        }
        if let cacheRefreshOrder,
           !cache.isCurrentRefresh(
            providerID: providerID,
            order: cacheRefreshOrder,
            scope: scope,
            hasHistoryDomain: registry.historyDescriptorsByProvider[providerID] != nil,
            panelMetersIncludesHistory: providersByID[providerID]?.panelMetersRefreshIncludesHistory == true
           )
        {
            AppLog.debug(.refresh, "superseded cross-process provider request (\(providerID))")
            return .skipped
        }
        // Antigravity's history is machine-local, so a fold-scope result can never prove which
        // Google account owns the cached quota. Ignore any identity it reports — including a key
        // forwarded by an older or misbehaving engine batch — and let only a live-quota scope move
        // the account stamp.
        if let identityKey = cacheIdentityResult.value,
           providerID != "antigravity" || !scope.suppressesLiveQuota
        {
            let lastIdentityOrder = providerIdentityResolutionOrders[providerID, default: 0]
            let currentIdentityKey = providerIdentityKeys[providerID]
            if requestOrder < lastIdentityOrder, currentIdentityKey != identityKey {
                AppLog.debug(.cache, "discarding stale account result for \(providerID)")
                if !ProviderRefreshContext.handlesAccountingRetryExternally,
                   !ProviderRefreshContext.scope.skipsLocalAccounting,
                   registry.historyDescriptorsByProvider[providerID] != nil
                {
                    deferredRefreshRequests[providerID, default: []].insert(DeferredRefreshRequest(
                        providerID: providerID,
                        scope: .panelAccounting,
                        bypassSnapshotCache: true,
                        bypassFailureBackoff: true,
                        requestGeneration: requestGeneration
                    ))
                }
                return .skipped
            }
            if requestOrder >= lastIdentityOrder {
                providerIdentityResolutionOrders[providerID] = requestOrder
            }
            guard updateProviderCacheIdentity(
                to: identityKey,
                providerID: providerID,
                notifyHistoryChange: notifyHistoryChange,
                refreshOrder: cacheRefreshOrder
            ) else { return .skipped }
        }
        guard var snapshot = fetchedSnapshot else {
            // A disabled provider's non-cooperative work can outlive the deadline after its task was
            // cancelled. Do not turn that cancellation into a timeout failure: the provider may have
            // been re-enabled in the meantime, and the stale task must not restore failure backoff.
            guard !Task.isCancelled, isProviderEnabled(providerID) else {
                AppLog.debug(.refresh, "cancelled or disabled \(providerID) refresh reached deadline; skipping")
                return .skipped
            }
            if let manualActionID,
               !KeychainPermissionGate.shared.isCurrentManualAction(manualActionID)
            {
                scheduleSilentSupersessionRetry(
                    providerID: providerID,
                    requestGeneration: requestGeneration,
                    scope: ProviderRefreshContext.scope
                )
                return .skipped
            }
            let message = "Refresh timed out after \(Int(providerRefreshTimeout))s"
            recordProviderFailure(message, category: .network, for: providerID, domains: failureDomains)
            let retryAfter = now().addingTimeInterval(Self.failureRetryBackoff)
            for key in failureBackoffKeys { failureRetryAfter[key] = retryAfter }
            AppLog.warn(.refresh, "\(providerID) timed out after \(Int(providerRefreshTimeout))s")
            onRefreshOutcome?(providerID, .failed, .network, force)
            return .failed
        }
        // A canceled refresh may still return if a provider's underlying work is non-throwing. Never
        // publish that potentially partial snapshot; keep the last-good state exactly as it was.
        guard !Task.isCancelled, isProviderEnabled(providerID) else {
            AppLog.debug(.refresh, "cancelled or disabled \(providerID) refresh; keeping last-good snapshot")
            return .skipped
        }
        if snapshot.errorCategory == .cancelled {
            if let manualActionID,
               !KeychainPermissionGate.shared.isCurrentManualAction(manualActionID)
            {
                scheduleSilentSupersessionRetry(
                    providerID: providerID,
                    requestGeneration: requestGeneration,
                    scope: ProviderRefreshContext.scope
                )
            }
            AppLog.debug(.refresh, "provider refresh cancelled (\(providerID)); keeping last-good snapshot")
            return .skipped
        }
        let durationMs = durationMilliseconds(since: start)
        if TimeInterval(durationMs) >= slowProviderRefreshThreshold * 1000 {
            AppLog.warn(
                .refresh,
                "\(providerID) slow refresh (\(durationMs)ms, threshold=\(Int(slowProviderRefreshThreshold * 1000))ms)"
            )
        }
        if providerID == GrokBuildAccountHistory.providerID {
            updateGrokBuildLocalHistory(from: snapshot, local: localFallbackHistory)
        }
        if let message = Self.errorMessage(in: snapshot) {
            // Failed refresh: surface the error but keep the last good snapshot on screen rather than
            // collapsing every row to "No data". A provider may explicitly invalidate quota state
            // when the failure proves that a prior subscription/credential no longer applies; keep
            // its spend history while dropping the stale plan and progress rows.
            if snapshot.clearsPriorMenuBarQuotaState == true,
               (!ProviderRefreshContext.scope.suppressesLiveQuota || snapshot.invalidatesQuotaIdentity == true)
            {
                // Quota and history have independent commit orders. A newer meter pass can supersede
                // this clear while this full result still carries the newest valid history.
                _ = clearPriorQuotaState(for: providerID, refreshOrder: cacheRefreshOrder)
            }
            guard mergeHistoryFromFailedRefresh(
                snapshot,
                providerID: providerID,
                notifyHistoryChange: notifyHistoryChange,
                refreshOrder: cacheRefreshOrder
            ) else { return .skipped }
            recordProviderFailure(
                message,
                category: snapshot.errorCategory,
                for: providerID,
                domains: failureDomains
            )
            // Negative-cache the failure so a wake burst can't re-probe this provider in a tight loop.
            let retryAfter = now().addingTimeInterval(Self.failureRetryBackoff(for: snapshot.errorCategory))
            for key in failureBackoffKeys { failureRetryAfter[key] = retryAfter }
            let failureIdentity = ProviderFailureLogIdentity(message: message, category: snapshot.errorCategory)
            let priorLoggedFailures = lastLoggedProviderFailure[providerID, default: [:]]
            if failureDomains.contains(where: { priorLoggedFailures[$0] != failureIdentity })
                || (force
                    && snapshot.errorCategory != .credentialAccess
                    && snapshot.errorCategory != .authInvalid
                    && snapshot.errorCategory != .notLoggedIn)
            {
                AppLog.warn(.refresh, "\(providerID) failed: \(message)")
                var loggedFailures = priorLoggedFailures
                for domain in failureDomains { loggedFailures[domain] = failureIdentity }
                lastLoggedProviderFailure[providerID] = loggedFailures
            }
            onRefreshOutcome?(providerID, .failed, snapshot.errorCategory, force)
            return .failed
        }
        clearProviderFailure(for: providerID, domains: failureDomains, clearAll: scope == .full)
        // Recovered: drop the matching backoff so that work resumes its normal cadence immediately.
        if scope == .full {
            clearFailureBackoff(for: providerID)
        } else {
            for key in failureBackoffKeys { failureRetryAfter[key] = nil }
        }
        if let history = snapshot.usageHistory {
            snapshot.usageHistory = history.retainingHistory(through: now())
        }
        // Keep the provider's raw result separate from this process's local composite. The cache
        // combines partial domains with the newest persisted snapshot under its cross-process lock.
        var snapshotForCache = snapshot
        // A provider can refresh its live limits successfully while its optional local log/CSV scan
        // produces no result. Keep only the last-good normalized history in that case; the new plan,
        // limits, warnings, and timestamp still win. A completed scan, even an empty one, is
        // reconciled with the saved daily totals inside the cache, so a source that deleted old data
        // cannot shrink them (see `ProviderUsageHistory.preservingRecordedUsage`).
        // Full-scope refreshes replace the snapshot. Menu-bar, panel-meter, and fold-only scopes
        // merge their partial result even when forced: `force` bypasses cache/in-flight policy, while
        // the scope still controls which parts of this snapshot were actually recomputed.
        if ProviderRefreshContext.scope != .full {
            // Meters-only pass: keep prior spend/token/chart lines and usageHistory so the panel
            // does not blank those rows between opens. Fresh meters still win on label collision;
            // omitted meters (incomplete localOnly pass) are preserved by the merge helper. A
            // fold-only pass (localAccounting / panelAccounting) is the mirror image: fresh
            // usageHistory, no live quota meters,
            // and the same helper recovers the meters from the prior snapshot.
            snapshot = snapshot.mergingMenuBarUpdate(over: localSnapshots[providerID])
            if ProviderRefreshContext.scope.suppressesLiveQuota,
               providerHasQuotaMetrics(providerID),
               !Self.hasQuotaProgress(snapshot.lines),
               !Self.hasQuotaProgress(localSnapshots[providerID]?.lines ?? [])
            {
                // A first-run fold has no prior meter stamp to carry. It must not make the failed
                // or skipped quota request look fresh just because local history completed.
                snapshot.quotaRefreshedAt = .distantPast
                snapshotForCache.quotaRefreshedAt = .distantPast
            }
        } else if snapshot.usageHistory == nil,
           let history = localSnapshots[providerID]?.usageHistory,
           let descriptor = registry.historyDescriptorsByProvider[providerID]
        {
            // Preserved, not computed this pass: a later full pass must re-run the scan rather than
            // trust this snapshot's freshness stamp (see `carriesPriorHistory`).
            snapshot.carriesPriorHistory = true
            snapshot.usageHistory = history
            snapshot.historyRefreshedAt = localSnapshots[providerID]?.historyRefreshedAt
                ?? localSnapshots[providerID]?.refreshedAt
            snapshot = UsageHistorySnapshotRenderer.render(
                local: snapshot,
                history: history,
                descriptor: descriptor,
                now: now(),
                combined: false
            )
            snapshotForCache = snapshot
            AppLog.debug(.refresh, "preserved last-good history for \(providerID) after scan miss")
        }
        let cacheWrite = cache.store(
            snapshotForCache,
            producedByIdentityKey: providerIdentityKeys[providerID],
            refreshOrder: cacheRefreshOrder,
            scope: scope,
            historyDescriptor: registry.historyDescriptorsByProvider[providerID],
            historySourceIDs: historySourceIDs(for: providerID),
            panelMetersIncludesHistory: providersByID[providerID]?.panelMetersRefreshIncludesHistory == true,
            now: now(),
            prepared: prepared
        )
        var persistedToBlob = true
        var historyChanged = false
        switch cacheWrite {
        case .stored(let persistedSnapshot):
            if let persistedSnapshot { snapshot = persistedSnapshot }
        case .unchanged(let persistedSnapshot):
            if let persistedSnapshot { snapshot = persistedSnapshot }
        case .superseded(let newerSnapshot):
            let historyChanged = localSnapshots[providerID]?.usageHistory != newerSnapshot?.usageHistory
            if let newerSnapshot {
                localSnapshots[providerID] = newerSnapshot
            } else {
                localSnapshots[providerID] = nil
            }
            if historyChanged {
                localHistoryRevision &+= 1
                invalidateMergedHistoryCache()
            }
            rebuildRenderedSnapshots(changedProviderID: providerID)
            if notifyHistoryChange, historyChanged { onLocalHistoryChanged?() }
            return .skipped
        case .unavailable:
            // The write could not be persisted (the shared lock or an encode failure). Keep the
            // in-memory copy aligned with the blob instead of adopting a value the blob never saw:
            // the store merges over its own copy while the cache merges over the persisted one, so
            // a divergent copy is folded over on the next pass and rolls the card back to older
            // data. Loud, because the fresh values are dropped until the next pass.
            persistedToBlob = false
            AppLog.error(
                .cache,
                "\(providerID) snapshot could not be persisted; keeping the last persisted values"
            )
        }
        if persistedToBlob {
            historyChanged = localSnapshots[providerID]?.usageHistory != snapshot.usageHistory
            localSnapshots[providerID] = snapshot
            if historyChanged {
                localHistoryRevision &+= 1
                invalidateMergedHistoryCache()
            }
        }
        rebuildRenderedSnapshots(changedProviderID: providerID)
        if notifyHistoryChange, historyChanged { onLocalHistoryChanged?() }
        if !persistedToBlob {
            recordProviderFailure("Refreshed usage couldn't be saved. Previous values are still shown.",
                                  category: .other, for: providerID, domains: failureDomains)
            let retryAfter = now().addingTimeInterval(Self.failureRetryBackoff)
            for key in failureBackoffKeys { failureRetryAfter[key] = retryAfter }
            onRefreshOutcome?(providerID, .failed, .other, force)
            return .failed
        }
        AppLog.info(.refresh, "\(providerID) ok (\(durationMs)ms)")
        onRefreshOutcome?(providerID, .refreshed, nil, force)
        return .refreshed
    }

    /// The inputs that decide which card a token lands on: sibling accounts for Claude and Codex, and
    /// the enabled gateway providers whose usage OpenCode would otherwise claim.
    private func historySourceIDs(for providerID: String) -> [String] {
        let family = ProviderAccountID.family(of: providerID)
        switch family {
        case "claude", "codex":
            return providersByID.keys.filter { ProviderAccountID.family(of: $0) == family }.sorted()
        case "opencode":
            let gatewayFamilies: Set<String> = ["claude", "codex", "hermes", "muse"]
            return providersByID.keys.filter {
                gatewayFamilies.contains(ProviderAccountID.family(of: $0)) && isHistorySourceEnabled($0)
            }.sorted()
        default:
            return []
        }
    }

    /// A provider can still produce useful local usage history while its quota API is unavailable.
    /// Merge that history into the last-good display without clearing the provider error or making
    /// preserved quota meters look freshly checked. A first-run history-only snapshot gets an old
    /// quota stamp so the next normal refresh still probes the live API.
    private func mergeHistoryFromFailedRefresh(
        _ failedSnapshot: ProviderSnapshot,
        providerID: String,
        notifyHistoryChange: Bool,
        refreshOrder: UInt64?
    ) -> Bool {
        guard let incomingHistory = failedSnapshot.usageHistory,
              let descriptor = registry.historyDescriptorsByProvider[providerID]
        else { return true }

        let previous = localSnapshots[providerID]
        let history = incomingHistory.retainingHistory(through: now())
        var updated = previous ?? ProviderSnapshot(
            providerID: failedSnapshot.providerID,
            displayName: failedSnapshot.displayName,
            lines: [],
            refreshedAt: failedSnapshot.refreshedAt
        )
        let hasPreviousQuota = Self.hasQuotaProgress(previous?.lines ?? [])
        let previousQuotaStamp = previous.map { $0.quotaRefreshedAt ?? $0.refreshedAt }
        updated.refreshedAt = failedSnapshot.refreshedAt
        updated.quotaRefreshedAt = hasPreviousQuota ? previousQuotaStamp : .distantPast
        updated.historyRefreshedAt = failedSnapshot.historyRefreshedAt ?? failedSnapshot.refreshedAt
        if failedSnapshot.usageHistory != nil || failedSnapshot.historyWarning != nil {
            updated.historyWarning = failedSnapshot.historyWarning
        }
        updated = UsageHistorySnapshotRenderer.render(
            local: updated,
            history: history,
            descriptor: descriptor,
            now: now(),
            combined: false
        )

        var historyOnly = ProviderSnapshot(
            providerID: failedSnapshot.providerID,
            displayName: failedSnapshot.displayName,
            lines: [],
            refreshedAt: failedSnapshot.refreshedAt,
            usageHistory: history,
            historyWarning: failedSnapshot.historyWarning
        )
        historyOnly = UsageHistorySnapshotRenderer.render(
            local: historyOnly,
            history: history,
            descriptor: descriptor,
            now: now(),
            combined: false
        )
        historyOnly.quotaRefreshedAt = .distantPast
        let cacheResult = cache.store(
            historyOnly,
            producedByIdentityKey: providerIdentityKeys[providerID],
            refreshOrder: refreshOrder,
            scope: .panelAccounting,
            historyDescriptor: descriptor,
            historySourceIDs: historySourceIDs(for: providerID),
            now: now()
        )
        var persistedToBlob = true
        var historyChanged = false
        switch cacheResult {
        case .stored(let persistedSnapshot):
            if let persistedSnapshot { updated = persistedSnapshot }
        case .unchanged(let persistedSnapshot):
            if let persistedSnapshot { updated = persistedSnapshot }
        case .superseded(let newerSnapshot):
            let historyChanged = previous?.usageHistory != newerSnapshot?.usageHistory
            localSnapshots[providerID] = newerSnapshot
            if historyChanged {
                localHistoryRevision &+= 1
                invalidateMergedHistoryCache()
            }
            rebuildRenderedSnapshots(changedProviderID: providerID)
            if notifyHistoryChange, historyChanged { onLocalHistoryChanged?() }
            return false
        case .unavailable:
            // Not persisted: keep the in-memory copy aligned with the blob (see `performRefresh`).
            persistedToBlob = false
            AppLog.error(
                .cache,
                "\(providerID) history could not be persisted; keeping the last persisted values"
            )
        }

        if persistedToBlob {
            historyChanged = previous?.usageHistory != updated.usageHistory
            localSnapshots[providerID] = updated
            if historyChanged {
                localHistoryRevision &+= 1
                invalidateMergedHistoryCache()
            }
        }
        rebuildRenderedSnapshots(changedProviderID: providerID)
        if notifyHistoryChange, historyChanged { onLocalHistoryChanged?() }
        return true
    }

    /// Provider IDs / families whose refresh parses large on-disk JSONL corpora. Internal so the
    /// engine batch can serialize them the same way the app serializes its own heavy providers.
    nonisolated static let heavyLocalLogProviders: Set<String> = [
        // Large on-disk corpora whose folds allocate real parse working sets: JSONL logs,
        // protobuf-over-SQLite receipt stores, multi-thousand-row usage CSVs.
        "claude", "codex", "opencode", "grok", "muse", "pi", "hermes", "freebuff",
        "cursor", "antigravity", "devin",
    ]

    private static func heavyProvidersToSerialize(in scope: ProviderRefreshContext.Scope) -> Set<String> {
        guard scope.skipsLocalAccounting else { return heavyLocalLogProviders }
        // HermesProvider always reads SQLite, and OpenCode may do a small SQLite window fallback when
        // its account API has no answer. Keep those local reads out of the same heavy-provider chunk.
        return ["hermes", "opencode"]
    }

    /// A due meter batch may run while local files are being folded for the same card. Providers already
    /// separate these scopes: meter passes skip local accounting, and fold-only passes skip quota APIs.
    /// Never overlap two meter passes or a full pass, which could duplicate API calls or publish stale
    /// quota data over a newer result.
    private static func mayOverlapMeterRefresh(
        _ requested: ProviderRefreshContext.Scope,
        with active: [ProviderRefreshContext.Scope]
    ) -> Bool {
        guard requested.skipsLocalAccounting, !active.isEmpty else { return false }
        switch requested {
        case .menuBar, .panelMeters:
            return active.allSatisfy(\.suppressesLiveQuota)
        case .localAccounting, .panelAccounting, .full:
            return false
        }
    }

    private func providerHasQuotaMetrics(_ providerID: String) -> Bool {
        registry.descriptors(for: providerID).contains { descriptor in
            descriptor.sample.limit != nil || !descriptor.limitResources.isEmpty
        }
    }

    private func failureDomains(
        for providerID: String,
        scope: ProviderRefreshContext.Scope
    ) -> [FailureDomain] {
        let includesHistoryInMeters = providersByID[providerID]?.panelMetersRefreshIncludesHistory == true
        let hasQuota = providerHasQuotaMetrics(providerID)
        let hasHistory = registry.historyDescriptorsByProvider[providerID] != nil
        switch scope {
        case .full:
            var domains: [FailureDomain] = []
            if hasQuota { domains.append(.liveQuota) }
            if hasHistory || includesHistoryInMeters { domains.append(.accounting) }
            return domains.isEmpty ? [.full] : domains
        case .menuBar, .panelMeters:
            var domains: [FailureDomain] = []
            if hasQuota { domains.append(.liveQuota) }
            if includesHistoryInMeters && (hasHistory || !hasQuota) { domains.append(.accounting) }
            return domains.isEmpty ? [.liveQuota] : domains
        case .localAccounting, .panelAccounting:
            return [.accounting]
        }
    }

    private func recordProviderFailure(
        _ message: String,
        category: ErrorCategory?,
        for providerID: String,
        domains: [FailureDomain]
    ) {
        for affectedDomain in domains {
            nextProviderFailureOrder &+= 1
            providerFailureStates[providerID, default: [:]][affectedDomain] = ProviderFailureState(
                message: message,
                category: category,
                order: nextProviderFailureOrder
            )
        }
        updateDisplayedProviderError(for: providerID)
    }

    private func clearProviderFailure(
        for providerID: String,
        domains: [FailureDomain],
        clearAll: Bool
    ) {
        if clearAll {
            providerFailureStates[providerID] = nil
        } else {
            // `.full` is the unattributable fallback bucket, not a distinct kind of failure: it is
            // only recorded for a provider whose scopes all resolve to nothing narrower. Any
            // successful pass proves at least part of such a provider works, so the catch-all error
            // must not outlive it — otherwise its error row and Retry affordance stay forever.
            for domain in domains + [.full] {
                providerFailureStates[providerID]?[domain] = nil
            }
            if providerFailureStates[providerID]?.isEmpty == true {
                providerFailureStates[providerID] = nil
            }
        }
        updateDisplayedProviderError(for: providerID)
        if clearAll {
            lastLoggedProviderFailure[providerID] = nil
        } else if var loggedFailures = lastLoggedProviderFailure[providerID] {
            for domain in domains + [.full] { loggedFailures[domain] = nil }
            lastLoggedProviderFailure[providerID] = loggedFailures.isEmpty ? nil : loggedFailures
            if providerErrors[providerID] == nil {
                lastLoggedProviderFailure[providerID] = nil
            }
        }
    }

    private func updateDisplayedProviderError(for providerID: String) {
        let latest = providerFailureStates[providerID]?.values.max { $0.order < $1.order }
        let message = latest?.message
        // `@Observable` publishes every write, even when the value did not change, and
        // `providerErrors` is read for every provider group — so a no-op assignment re-rendered the
        // whole dashboard on every successful refresh.
        if providerErrors[providerID] != message {
            providerErrors[providerID] = message
        }
    }


    private func durationMilliseconds(since start: TimeInterval) -> Int {
        max(0, Int((monotonicNow() - start) * 1000))
    }

    /// Clears a provider's failure backoff so the next pass probes it immediately. Called when the user
    /// re-enables a provider: the enablement wake exists to fetch promptly, so a stale backoff from a
    /// failure just before it was turned off must not suppress that fetch (the loop wouldn't otherwise
    /// retry until the 5-minute heartbeat). The periodic loop never calls this — only the user action does.
    func clearFailureBackoff(for providerID: String) {
        failureRetryAfter = failureRetryAfter.filter { $0.key.providerID != providerID }
    }

    /// Rebuild the in-memory union immediately after a provider toggle. Local cached data remains
    /// available to direct API reads, but disabled providers stop receiving peer contributions.
    func providerEnablementDidChange(changedProviderIDs: Set<String> = []) {
        invalidateMergedHistoryCache()
        rebuildRenderedSnapshots()
        let disabledProviderIDs = changedProviderIDs.filter { !isProviderEnabled($0) }
        let enabledProviderIDs = changedProviderIDs.filter { isProviderEnabled($0) }
        for providerID in disabledProviderIDs {
            if let latestAction = latestManualActionByProvider[providerID] {
                invalidatedManualActionsThrough[providerID] = max(
                    invalidatedManualActionsThrough[providerID] ?? latestAction,
                    latestAction
                )
            }
            providerRequestGenerations[providerID, default: 0] &+= 1
            deferredRefreshRequests[providerID] = nil
            activeProviderRefreshTasks[providerID]?.values.forEach { $0.cancel() }
        }
        if !disabledProviderIDs.isEmpty {
            onDeferredRefreshesInvalidated?(Set(disabledProviderIDs))
        }
        // A re-enable wake is meters-only. Drop the cache freshness stamp so a recent pre-disable
        // snapshot cannot short-circuit the prompt fetch and leave the provider blank or stale.
        cache.invalidateSessionFreshness(providerIDs: enabledProviderIDs.sorted())

        let codexPeerSetChanged = changedProviderIDs.contains {
            ProviderAccountID.family(of: $0) == "codex"
        }
        if codexPeerSetChanged {
            // An enabled Codex card may have captured a peer-home list before this toggle. Cancel
            // every active Codex scan so no task keeps walking a card that was just switched off;
            // the next pass rebuilds peer homes from current enablement and refreshes enabled cards.
            let codexProviderIDs = providersByID.keys.filter {
                ProviderAccountID.family(of: $0) == "codex"
            }
            for providerID in codexProviderIDs {
                activeProviderRefreshTasks[providerID]?.values.forEach { $0.cancel() }
            }
        }

        // Muse shares OpenCode's provider card and enablement ID, while keeping its own source-family
        // identity in usage rows. Toggling the card must invalidate OpenCode's cached fold too.
        let sourceFamilies: Set<String> = ["claude", "codex", "hermes", "muse", "opencode"]
        let changedSourceFamily = changedProviderIDs.contains {
            sourceFamilies.contains(ProviderAccountID.family(of: $0))
        }
        if changedSourceFamily {
            // OpenCode's spend fold consumes these source families. Cancel an in-flight fold so the
            // next pass uses the new source plan instead of finishing work for the old card selection.
            activeProviderRefreshTasks["opencode"]?.values.forEach { $0.cancel() }
            cache.invalidateSessionFreshness(providerIDs: ["opencode"])
        }
    }

    /// Replaces the downloaded peer set. A conflicted duplicate device file resolves to the newest
    /// valid document, and this Mac's own downloaded copy is excluded in favor of current memory.
    func setPeerHistoryDocuments(_ documents: [UsageHistoryDocument], ownDeviceID: String) {
        peerHistoryDocuments = UsageHistoryDocument.newestByDevice(documents)
            .filter { $0.deviceID != ownDeviceID }
        invalidateMergedHistoryCache()
        rebuildRenderedSnapshots()
    }

    func clearPeerHistoryDocuments() {
        guard !peerHistoryDocuments.isEmpty else { return }
        peerHistoryDocuments = []
        invalidateMergedHistoryCache()
        rebuildRenderedSnapshots()
    }

    func localHistoryDocument(deviceID: String, deviceName: String, updatedAt: Date = Date()) -> UsageHistoryDocument {
        var providers: [String: ProviderUsageHistory] = [:]
        var identities: [String: String] = [:]
        let hasMultipleClaudeCards = registry.providers.count {
            ProviderAccountID.family(of: $0.id) == "claude"
        } > 1
        let lifetimeDayKeys = UsageHistoryWindow.lifetimeDayKeys(through: updatedAt)
        for (providerID, descriptor) in registry.historyDescriptorsByProvider
        where descriptor.scope == .machineLocal && isProviderEnabled(providerID) {
            if let history = localSnapshots[providerID]?.usageHistory {
                let exportHistory = history.retainingHistory(lifetimeDayKeys: lifetimeDayKeys)
                if ProviderAccountID.family(of: providerID) == "claude" {
                    if let identity = providerIdentityKeys[providerID] {
                        identities[providerID] = identity.lowercased()
                    } else if hasMultipleClaudeCards || providerID != "claude" {
                        AppLog.warn(.config, "sync: omitting Claude history without account ownership")
                        continue
                    }
                }
                providers[providerID] = exportHistory
            }
        }
        let exportedClaudeIDs = providers.keys.filter {
            ProviderAccountID.family(of: $0) == "claude"
        }
        if let onlyClaudeID = exportedClaudeIDs.first,
           exportedClaudeIDs.count == 1, onlyClaudeID != "claude"
        {
            providers["claude"] = providers.removeValue(forKey: onlyClaudeID)
            identities["claude"] = identities.removeValue(forKey: onlyClaudeID)
        }
        let hasClaudeAccountCards = providers.keys.contains {
            ProviderAccountID.family(of: $0) == "claude" && $0 != "claude"
        }
        return UsageHistoryDocument(
            schema: hasClaudeAccountCards ? UsageHistoryDocument.accountSchema : UsageHistoryDocument.currentSchema,
            deviceID: deviceID,
            deviceName: deviceName,
            updatedAt: updatedAt,
            providers: providers,
            identities: identities.isEmpty ? nil : identities
        )
    }

    /// Rebuild only when a local-day window changes or a visible promotion expires.
    /// The normal idle check needs no directory scan and no provider refresh.
    func refreshTimeSensitiveRendering() {
        let checkDate = now()
        let dayRolled = renderedDayKey != nil
            && renderedDayKey != DailyUsageAccumulator.dayKey(from: checkDate)
        let promoExpired = snapshots != Self.removingExpiredZCodePromotions(
            from: snapshots, through: checkDate
        )
        if dayRolled || promoExpired {
            rebuildRenderedSnapshots()
        }
    }

    private func applyingBuildQuotaPolicy(
        to values: [String: ProviderSnapshot]
    ) -> [String: ProviderSnapshot] {
        var visible = values
        // `agy usage --json` never reports a plan, so limits saved with one came from an older or
        // private build's Google sign-in. Hide them until the first reading replaces them.
        if !GoogleTermsPolicy.allowsPrivateGoogleAccess,
           providersByID["antigravity"] is RustAntigravityProvider,
           let antigravity = visible["antigravity"], antigravity.plan != nil {
            visible["antigravity"] = Self.snapshotByClearingQuotaState(antigravity)
        }
        if let runtime = providersByID["freebuff"] as? FreebuffProvider,
           !runtime.permitsCachedQuota, let freebuff = visible["freebuff"] {
            var local = Self.snapshotByClearingQuotaState(freebuff)
            local.lines.removeAll { ["Hours Balance", "Monthly Spend", "Active Sessions"].contains($0.label) }
            local.activeSessions = []
            local.warning = FreebuffUsageError.liveAccessUnavailable.localizedDescription
            visible["freebuff"] = local
        }
        return visible
    }

    /// Recomputes `snapshots` from `localSnapshots` and the peer set, **assigning only when the result
    /// actually differs**.
    ///
    /// Assigning unconditionally is what made the dashboard feel like it was thrashing. The cache-hit path
    /// already compared before rebuilding, but the *success* path did not — so every successful provider
    /// refresh replaced the whole array even when the provider returned byte-identical data. In SwiftUI that
    /// invalidates the views holding it, which is why tapping a token-usage row opened its detail popover
    /// and the popover immediately closed itself: opening the panel fires a forced refresh, the refresh
    /// reassigned `snapshots`, and the popover the user had just opened was torn down and rebuilt. It
    /// looked like constant refreshing, and it re-triggered on every retry.
    ///
    /// The guard makes the whole family idempotent — one place, so every caller benefits and none can
    /// forget it. `ProviderSnapshot` is `Equatable`, so the comparison is cheap relative to the work this
    /// function has just done.
    private func rebuildRenderedSnapshots(changedProviderID: String? = nil) {
        let renderDate = now()
        updateOtherGrokBuildHistory()
        let policySnapshots = addingOtherGrokBuildUsage(to: applyingBuildQuotaPolicy(to: localSnapshots))
        let peerDocuments = peerHistoryDocuments
        guard !peerDocuments.isEmpty else {
            let rendered = Self.removingExpiredZCodePromotions(
                from: policySnapshots,
                through: renderDate
            )
            publishRenderedSnapshots(rendered, renderDate: renderDate, changedProviderID: changedProviderID)
            return
        }
        let renderDayKey = DailyUsageAccumulator.dayKey(from: renderDate)
        if mergedHistoryCacheDayKey != renderDayKey {
            invalidateMergedHistoryCache()
        }
        let enabledDescriptors = registry.historyDescriptorsByProvider.reduce(
            into: [String: UsageHistoryDescriptor]()
        ) { result, entry in
            if isProviderEnabled(entry.key) { result[entry.key] = entry.value }
        }
        let merged: [String: ProviderUsageHistory]
        if let mergedHistoryCache {
            merged = mergedHistoryCache
        } else {
            merged = UsageHistoryAggregator.merged(
                localSnapshots: policySnapshots,
                peerDocuments: peerDocuments,
                descriptors: enabledDescriptors,
                providerIdentityKeys: providerIdentityKeys,
                now: renderDate
            )
            mergedHistoryCache = merged
            mergedHistoryCacheDayKey = renderDayKey
        }
        var rendered = policySnapshots
        for (providerID, history) in merged {
            guard let descriptor = registry.historyDescriptorsByProvider[providerID],
                  let provider = registry.provider(id: providerID)
            else { continue }
            let local = policySnapshots[providerID] ?? ProviderSnapshot(
                providerID: providerID,
                displayName: provider.displayName,
                lines: [],
                refreshedAt: peerDocuments.map(\.updatedAt).max() ?? renderDate
            )
            rendered[providerID] = UsageHistorySnapshotRenderer.render(
                local: local,
                history: history,
                descriptor: descriptor,
                now: renderDate
            )
        }
        rendered = Self.removingExpiredZCodePromotions(from: rendered, through: renderDate)
        publishRenderedSnapshots(rendered, renderDate: renderDate, changedProviderID: changedProviderID)
    }

    /// Publishes a rendered snapshot map and the derived view state. A provider-scoped refresh
    /// that is the only snapshot change on the same local day patches that provider's widgets
    /// plus time-sensitive session countdowns, instead of resolving every provider's descriptors again.
    private func publishRenderedSnapshots(
        _ rendered: [String: ProviderSnapshot],
        renderDate: Date,
        changedProviderID: String?
    ) {
        let changedIDs = Self.changedProviderIDs(from: renderedSnapshots, to: rendered)
        if !changedIDs.isEmpty { snapshots = rendered }
        let incrementalID: String?
        if let changedProviderID,
           changedIDs == [changedProviderID],
           let renderedDayKey,
           renderedDayKey == DailyUsageAccumulator.dayKey(from: renderDate)
        {
            incrementalID = changedProviderID
        } else {
            incrementalID = nil
        }
        rebuildDerivedViewState(now: renderDate, changedProviderID: incrementalID)
    }

    private static func changedProviderIDs(
        from previous: [String: ProviderSnapshot],
        to current: [String: ProviderSnapshot]
    ) -> Set<String> {
        var changed = Set<String>()
        for (providerID, snapshot) in current where previous[providerID] != snapshot {
            changed.insert(providerID)
        }
        for providerID in previous.keys where current[providerID] == nil {
            changed.insert(providerID)
        }
        return changed
    }

    /// Rebuilds the published view-state maps (`providerHeaderInfo`, `widgetDataByDescriptorID`,
    /// `totalSpendByPeriod`) from the freshly rendered `snapshots`. Runs once per rebuild so views
    /// read memoized values instead of re-deriving them per render; each map is reassigned only when
    /// it actually changed, matching the `snapshots` write policy above. When `changedProviderID` is
    /// set and the global inputs are unchanged, only that provider's widget entries and time-sensitive
    /// session countdowns need resolving; headers, totals, and input changes still rebuild the full state.
    private func rebuildDerivedViewState(now renderDate: Date, changedProviderID: String? = nil) {
        renderedStalenessThreshold = Self.stalenessThreshold
        renderedDayKey = DailyUsageAccumulator.dayKey(from: renderDate)
        let placed = placedDescriptors()
        let inputs = DerivedBuildInputs(
            placedDescriptorIDs: placed.map(\.id),
            meterStyle: meterStyle,
            resetDisplayMode: resetDisplayMode,
            alwaysShowPacing: alwaysShowPacing,
            spendPeriods: spendPeriods,
            spendCalendar: spendCalendar()
        )
        let canPatchWidgets = changedProviderID != nil && derivedBuildInputs == inputs
        derivedBuildInputs = inputs

        var headers: [String: ProviderHeaderInfo] = [:]
        headers.reserveCapacity(snapshots.count)
        for providerID in snapshots.keys {
            headers[providerID] = headerInfo(for: providerID)
        }
        if providerHeaderInfo != headers { providerHeaderInfo = headers }

        // Display map: every placed metric that has a rendered snapshot, turned-off providers
        // included. Visibility is decided by the group layer (`LayoutStore.displayGroups`), so the
        // map must stay a superset in both setting states: consumers look rows up by descriptor id,
        // and toggling Show Turned-Off Providers must not leave a dormant card reading "No data"
        // until the next refresh. Extra dormant entries never leak into the menu bar or share cards.
        if let changedProviderID, canPatchWidgets {
            updateWidgetData(for: changedProviderID, placedDescriptors: placed)
        } else {
            var resolved: [String: WidgetData] = [:]
            for descriptor in placed where snapshots[descriptor.providerID] != nil {
                resolved[descriptor.id] = data(for: descriptor)
            }
            if widgetDataByDescriptorID != resolved { widgetDataByDescriptorID = resolved }
        }

        let spendCapableIDs = Set(registry.descriptors.filter(\.isSpendTile).map(\.providerID))
        let spendProviders = presentedProviders.filter {
            spendCapableIDs.contains($0.id)
                && ProviderUsageVisibility.includesProvider(
                    $0.id, showsDisabledProviderUsage: showsDisabledProviderUsage(),
                    excludedSavedUsageIDs: excludedRetainedHistoryIDs, isProviderEnabled: isProviderEnabled
                )
        } + includedRetainedHistory.map(\.provider)
        let dormantHistories = dormantUsageHistories(for: spendProviders.map(\.id))
        var totals: [TotalSpendPeriod: TotalSpend] = [:]
        for period in TotalSpendPeriod.allCases {
            totals[period] = TotalSpendAggregator.total(
                for: period,
                providers: spendProviders,
                snapshots: snapshots,
                dormantHistories: dormantHistories,
                now: renderDate
            )
        }
        if totalSpendByPeriod != totals { totalSpendByPeriod = totals }
    }

    /// Patches the widget map for one changed provider and any session countdowns, whose resolved
    /// expiries can change even when their provider's snapshot stays byte-identical.
    private func updateWidgetData(for providerID: String, placedDescriptors: [WidgetDescriptor]) {
        let placedIDs = Set(placedDescriptors.map(\.id))
        var resolved = widgetDataByDescriptorID
        var changed = false
        for descriptor in registry.descriptors {
            if descriptor.providerID != providerID {
                guard case .sessionCountdowns = descriptor.sample.trayStyle else { continue }
            }
            if snapshots[descriptor.providerID] != nil, placedIDs.contains(descriptor.id) {
                let value = data(for: descriptor)
                if resolved[descriptor.id] != value {
                    resolved[descriptor.id] = value
                    changed = true
                }
            } else if resolved.removeValue(forKey: descriptor.id) != nil {
                changed = true
            }
        }
        if changed { widgetDataByDescriptorID = resolved }
    }

    /// Drops a cached Z.ai promotional row once its expiry has passed — or when an older build
    /// saved only the display string and no machine-readable deadline — even when the live quota
    /// request that would normally retire it cannot run (for example when quota is unavailable,
    /// such as a Keychain-blocked meter pass). This is render-only — the stored snapshot keeps the
    /// row — and keys on the provider plus the "Expires …" detail the producer writes for promo
    /// deadlines, so ordinary reset countdowns and every other provider are unaffected.
    static func removingExpiredZCodePromotions(
        from values: [String: ProviderSnapshot], through date: Date
    ) -> [String: ProviderSnapshot] {
        guard var snapshot = values["zai"] else { return values }
        let visible = snapshot.lines.filter { line in
            guard case .progress(_, _, _, _, let expiry, _, _, let detail?) = line,
                  detail.hasPrefix("Expires ") else { return true }
            // Older builds saved only the display string. Wait for a fresh entitlement rather than showing it indefinitely.
            return expiry.map { $0 > date } ?? false
        }
        guard visible.count != snapshot.lines.count else { return values }
        snapshot.lines = visible
        var result = values
        result["zai"] = snapshot
        return result
    }


    private func invalidateMergedHistoryCache() {
        mergedHistoryCache = nil
        mergedHistoryCacheDayKey = nil
    }

    /// The provider's latest refresh error, or `nil` when its last refresh succeeded.
    func errorMessage(for providerID: String) -> String? {
        providerErrors[providerID]
    }

    /// macOS blocked the Grok Build sign-in, so a manual retry can show the permission dialog.
    /// The error category alone also covers unreadable credentials, which a permission cannot fix.
    var grokBuildNeedsKeychainAccess: Bool {
        errorMessage(for: "cursor") == CursorAuthError.credentialPermissionRequired.errorDescription
    }

    /// The category attached to the latest rendered provider failure. Views use this only for
    /// provider-specific empty-state presentation; the localized message remains the user-facing copy.
    func errorCategory(for providerID: String) -> ErrorCategory? {
        providerFailureStates[providerID]?.values.max { $0.order < $1.order }?.category
    }

    func codexLiveQuotaError(for providerID: String) -> String? {
        providerFailureStates[providerID]?[.liveQuota]?.message
    }

    /// A soft, non-blocking notice from the provider's latest *successful* snapshot (e.g. Claude's
    /// "Re-login for live usage" when the login lacks the `user:profile` scope). `nil` when there's no
    /// warning. After a *failed* refresh the store keeps the last good snapshot (so this warning can
    /// linger) while setting `providerErrors` — use `headerNotice(for:)` in Provider Health so a
    /// current hard error isn't masked by a stale soft warning.
    func warningMessage(for providerID: String) -> String? {
        guard let snapshot = snapshots[providerID] else { return nil }
        let warnings = [snapshot.warning, snapshot.historyWarning]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return warnings.isEmpty ? nil : warnings.joined(separator: " ")
    }

    /// The Provider Health notice: a hard refresh error takes precedence over a stale
    /// soft warning from the last successful snapshot. After a failed refresh the store keeps the last
    /// good snapshot (so `warningMessage` still returns its warning) while `errorMessage` holds the
    /// current failure — the error must win, or a stale "Re-login for live usage" warning would hide a
    /// real "Token expired" failure. When there's no error, the soft warning (if any) shows.
    func headerNotice(for providerID: String) -> String? {
        errorMessage(for: providerID) ?? warningMessage(for: providerID)
    }

    /// Live-computed `ProviderHeaderInfo` for providers the published `providerHeaderInfo` map does
    /// not cover (no snapshot yet). Views should read the map first and fall back to this — the map
    /// exists to keep these derivations off the per-render path.
    func headerInfo(for providerID: String) -> ProviderHeaderInfo {
        ProviderHeaderInfo(
            plan: plan(for: providerID),
            warningMessage: headerNotice(for: providerID),
            stalenessHint: stalenessHint(for: providerID),
            errorMessage: errorMessage(for: providerID),
            errorCategory: errorCategory(for: providerID),
            isRefreshing: refreshingProviderIDs.contains(providerID)
        )
    }

    /// Local history may succeed beside a failed quota read. Any explicit provider error remains a
    /// failure; the separate history merge retains those useful receipts without hiding the error.
    private static func errorMessage(in snapshot: ProviderSnapshot) -> String? {
        guard let line = snapshot.lines.first(where: \.isError) else { return nil }
        if case .badge(_, let text, _, _) = line { return text }
        return "Refresh failed"
    }

    private static func hasQuotaProgress(_ lines: [MetricLine]) -> Bool {
        lines.contains { line in
            if case .progress = line { return true }
            return false
        }
    }

    @discardableResult
    private func clearPriorQuotaState(for providerID: String, refreshOrder: UInt64? = nil) -> Bool {
        let previous = localSnapshots[providerID]
        if let previous {
            localSnapshots[providerID] = Self.snapshotByClearingQuotaState(previous)
        }
        let result = cache.clearQuotaState(providerID: providerID, refreshOrder: refreshOrder)
        switch result {
        case .stored(let persistedSnapshot):
            if let persistedSnapshot {
                localSnapshots[providerID] = persistedSnapshot
            } else if let previous {
                localSnapshots[providerID] = Self.snapshotByClearingQuotaState(previous)
            }
        case .unchanged(let persistedSnapshot):
            if let persistedSnapshot { localSnapshots[providerID] = persistedSnapshot }
        case .superseded(let newerSnapshot):
            localSnapshots[providerID] = newerSnapshot
            rebuildRenderedSnapshots(changedProviderID: providerID)
            return false
        case .unavailable:
            break
        }
        rebuildRenderedSnapshots(changedProviderID: providerID)
        return true
    }

    @discardableResult
    private func updateProviderCacheIdentity(
        to currentIdentityKey: String,
        providerID: String,
        notifyHistoryChange: Bool,
        refreshOrder: UInt64?
    ) -> Bool {
        guard providerIdentityKeys[providerID] != currentIdentityKey else { return true }

        if providerID == "cursor",
           providerIdentityKeys[providerID]?.hasPrefix(CursorAuthStore.unresolvedCacheIdentityPrefix) == true,
           !currentIdentityKey.hasPrefix(CursorAuthStore.unresolvedCacheIdentityPrefix),
           cache.producedByIdentityKey(providerID: providerID) == currentIdentityKey
        {
            // Launch withheld the cache while the account was unknown. The refresh now verified
            // the same account. Keep its disk snapshot so the scoped write can merge the history.
            // The cache repeats the identity check atomically when it merges.
            providerIdentityKeys[providerID] = currentIdentityKey
            return true
        }

        // Both read usage from this Mac's own databases, so an account change only affects quota.
        if providerID == "antigravity" || providerID == "opencode" {
            guard clearPriorQuotaState(for: providerID, refreshOrder: refreshOrder) else { return false }
            providerIdentityKeys[providerID] = currentIdentityKey
            AppLog.info(.cache, "account identity changed during refresh; cleared prior quota state for \(providerID)")
            return true
        }

        guard cache.removeSnapshot(providerID: providerID, refreshOrder: refreshOrder) else {
            return false
        }

        providerIdentityKeys[providerID] = currentIdentityKey
        let previous = localSnapshots.removeValue(forKey: providerID)
        let historyChanged = previous?.usageHistory != nil
        if historyChanged {
            localHistoryRevision &+= 1
            invalidateMergedHistoryCache()
        }
        AppLog.info(.cache, "account identity changed during refresh; cleared prior snapshot for \(providerID)")
        rebuildRenderedSnapshots(changedProviderID: providerID)
        if notifyHistoryChange, historyChanged { onLocalHistoryChanged?() }
        return true
    }

    /// Strip account-bound meters while retaining provider history stored on this Mac. Used at launch
    /// and by explicit catalog reloads for providers whose history is independent of quota identity.
    static func snapshotByClearingQuotaState(_ snapshot: ProviderSnapshot) -> ProviderSnapshot {
        var cleared = snapshot
        cleared.plan = nil
        cleared.accountQuotas = nil
        cleared.lines.removeAll { line in
            if case .progress = line { return true }
            return false
        }
        cleared.warning = nil
        cleared.clearsPriorMenuBarQuotaState = nil
        cleared.replacesPriorQuotaProgress = nil
        cleared.invalidatesQuotaIdentity = nil
        cleared.quotaRefreshedAt = nil
        return cleared
    }

    /// Discard quota rows before an account-scoped descriptor inventory is replaced. Local history
    /// stays cached; quotas from a rotated OpenCode key must never paint under its new identity.
    func invalidateQuotaStateForCatalogReload(providerID: String) {
        clearPriorQuotaState(for: providerID)
        cache.invalidateSessionFreshness(providerIDs: [providerID])
    }

    /// Drop account-bound quota rows before a persisted credential selection changes. The selection
    /// is not part of OpenCode's credential-inventory stamp, so clear synchronously and supersede
    /// in-flight work before the new preference is written.
    func invalidateQuotaStateForAccountSelectionChange(providerID: String) {
        providerRequestGenerations[providerID, default: 0] &+= 1
        deferredRefreshRequests[providerID] = nil
        activeProviderRefreshTasks[providerID]?.values.forEach { $0.cancel() }
        clearPriorQuotaState(for: providerID)
        cache.invalidateSessionFreshness(providerIDs: [providerID])
    }

    func data(for descriptor: WidgetDescriptor) -> WidgetData {
        data(for: descriptor, from: snapshots[descriptor.providerID])
    }

    func dashboardResetCredits(for providerID: String) -> WidgetData? {
        guard let descriptor = registry.descriptor(id: CodexAccountPool.resetMetricID(for: providerID)) else { return nil }
        let data = dashboardData(for: descriptor, in: dashboardSnapshot(for: providerID))
        return data.hasData ? data : nil
    }

    func combinedDashboardHistorySnapshot(
        for group: DashboardHistoryGroup, host: ProviderSnapshot?, additionalProviderIDs: [String]
    ) -> ProviderSnapshot? {
        guard !additionalProviderIDs.isEmpty else { return nil }
        let sources = additionalProviderIDs.compactMap { dashboardSnapshot(for: $0).value }
        let extra = sources.compactMap(\.usageHistory)
        guard !extra.isEmpty, let base = host ?? sources.first else { return nil }
        let date = now()
        // Merge order is part of the result (first-seen model spellings win), so the inputs are
        // kept in the exact order they are combined and compared in that order.
        let histories = [host?.usageHistory].compactMap { $0 } + extra
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: date)
        if let cached = combinedDashboardHistoryCache[group],
           cached.base == base,
           cached.additionalProviderIDs == additionalProviderIDs,
           cached.histories == histories,
           cached.calendar == calendar,
           cached.day == day {
            return cached.snapshot
        }
        let history = UsageHistoryAggregator.combinedCardHistory(histories, now: date)
        let snapshot = UsageHistorySnapshotRenderer.render(
            local: base, history: history,
            descriptor: .init(scope: .machineLocal, estimatedCost: true,
                              sourceNote: group.sourceNote),
            now: date, combined: false
        )
        combinedDashboardHistoryComputeCountForTesting += 1
        combinedDashboardHistoryCache[group] = CombinedDashboardHistoryCacheEntry(
            base: base,
            additionalProviderIDs: additionalProviderIDs,
            histories: histories,
            calendar: calendar,
            day: day,
            snapshot: snapshot
        )
        return snapshot
    }

    func dashboardData(
        for descriptor: WidgetDescriptor, in projection: DashboardProviderSnapshot, history: ProviderSnapshot? = nil,
        cardPeriod: CardPeriod? = nil
    ) -> WidgetData {
        if let history, descriptor.isSpendTile || descriptor.historyResource != nil {
            return data(for: descriptor, from: history, cardPeriod: cardPeriod)
        }
        let snapshot = projection.value
        if case .sessionCountdowns = descriptor.sample.trayStyle {
            return data(for: descriptor, from: snapshot)
        }
        let selection = cardPeriod?.selection
            ?? (descriptor.isSpendTile ? spendPeriods.selection(for: descriptor) : nil)
        let window = selection.flatMap { spendHistoryWindow(selection: $0, snapshot: snapshot) }
        let key = DashboardMetricCache.Key(
            source: window == nil ? .line(selection?.legacyLineLabel ?? descriptor.metricLabel) : .history,
            selection: selection,
            window: window.map { .init(now: $0.day, calendar: $0.calendar) },
            meterStyle: meterStyle,
            resetDisplayMode: resetDisplayMode,
            alwaysShowPacing: alwaysShowPacing,
            isProviderEnabled: isProviderEnabled(descriptor.providerID)
        )
        // A card's own period and the saved one are asked for side by side, so each keeps its own entry.
        return projection.metrics.data(for: cardPeriod == nil ? descriptor.id : "\(descriptor.id)#card", key: key) {
            data(for: descriptor, from: snapshot, cardPeriod: cardPeriod)
        }
    }

    private func data(
        for descriptor: WidgetDescriptor, from snapshot: ProviderSnapshot?, cardPeriod: CardPeriod? = nil
    ) -> WidgetData {
        let selection = cardPeriod?.selection
            ?? (descriptor.isSpendTile ? spendPeriods.selection(for: descriptor) : nil)
        let line: MetricLine?
        if let selection {
            line = spendLine(for: descriptor, selection: selection, snapshot: snapshot)
        } else {
            line = snapshot?.line(label: descriptor.metricLabel)
        }
        var result: WidgetData
        if let line, let data = resolve(line, descriptor: descriptor) {
            result = data
        } else {
            // No real metric line backs this placed tile, so the sample's numbers are placeholders.
            // Flag it as no-data; the tile renders "No data" instead of inventing usage.
            result = descriptor.sample
            result.hasData = false
        }
        if let selection { result.title = selection.title }
        if let snapshot, ProviderAccountID.family(of: descriptor.providerID) == "codex",
           result.boundedDetail != nil {
            let quotedAt = snapshot.quotaRefreshedAt ?? snapshot.refreshedAt
            result.boundedDetailExpiresAt = codexLiveQuotaError(for: descriptor.providerID) == nil
                ? WidgetData.quotaComparisonExpiry(quotedAt: quotedAt, resetsAt: result.resetsAt)
                : .distantPast
        }

        if case .sessionCountdowns(let metricLabel) = descriptor.sample.trayStyle {
            // Read only explicit session expiries. Cached daily spend is not session activity.
            if case .values(_, _, _, let expiries, _, _) = snapshot?.line(label: metricLabel) {
                let currentNow = now()
                result.traySessionExpiriesAt = expiries.filter { $0 > currentNow }
                result.activeSessions = (snapshot?.activeSessions ?? []).filter { $0.expiresAt > currentNow }
            } else {
                result.traySessionExpiriesAt = []
                result.activeSessions = []
            }
        }

        // Single global choke point: dashboard/share rows and menu-bar values all funnel through here,
        // so stamping the mode once makes them follow the global setting. Inert for unbounded rows
        // (limit == nil), whose displayed value ignores displayMode.
        result.displayMode = meterStyle
        result.resetDisplayMode = resetDisplayMode
        result.alwaysShowPacing = alwaysShowPacing
        result.allowsLiveActions = isProviderEnabled(descriptor.providerID)
        return result
    }

    private func spendLine(
        for descriptor: WidgetDescriptor,
        selection: SpendPeriodSettings.Selection,
        snapshot: ProviderSnapshot?
    ) -> MetricLine? {
        guard let snapshot else { return nil }
        guard let window = spendHistoryWindow(selection: selection, snapshot: snapshot) else {
            // A turned-off provider's spend tiles are frozen at its last refresh, so they must
            // never be presented as the current period. Total Spend already refuses them; the
            // card has to as well, or "Today $12" can describe a day weeks ago.
            guard isProviderEnabled(snapshot.providerID) else { return nil }
            return selection.legacyLineLabel.flatMap { snapshot.line(label: $0) }
        }
        guard let history = snapshot.usageHistory else { return nil }
        let days = selection.dayKeys(through: window.day, calendar: window.calendar)
        let cacheKey = "\(descriptor.id)#\(selection.title)"
        if let cached = spendWindowCache[cacheKey], cached.days == days, cached.history == history {
            return cached.line
        }
        let metadata = historyDescriptorsByProvider[descriptor.providerID]
        let sourceNote = snapshot.line(label: "Last 30 Days").flatMap { line -> String? in
            guard case .values(_, _, _, _, _, let modelBreakdown) = line else { return nil }
            return modelBreakdown?.sourceNote
        } ?? metadata?.sourceNote
        let line = SpendTileMapper.windowUsageLine(
            label: selection.title, usage: history.series, windowKeys: days,
            estimated: metadata?.estimatedCost ?? true,
            unknownModelsByDay: history.unknownModelsByDay,
            modelUsage: history.modelUsage,
            modelSourceNote: sourceNote,
            partialDays: history.partialDays ?? [],
            estimatedCostDays: history.estimatedCostDays
        )
        spendWindowCache[cacheKey] = SpendWindowCacheEntry(history: history, days: days, line: line)
        return line
    }

    private func spendHistoryWindow(
        selection: SpendPeriodSettings.Selection, snapshot: ProviderSnapshot?
    ) -> (day: Date, calendar: Calendar)? {
        guard let snapshot, snapshot.usageHistory != nil else { return nil }
        let calendar = spendCalendar()
        let window = (day: calendar.startOfDay(for: now()), calendar: calendar)
        let stamp = snapshot.historyRefreshedAt ?? snapshot.refreshedAt
        // A turned-off provider never refreshes, so its saved history is always re-windowed; the
        // same-day shortcut only trusts a stamp from a provider that could still update it.
        if isProviderEnabled(snapshot.providerID),
           selection.legacyLineLabel != nil,
           window.calendar.isDate(stamp, inSameDayAs: window.day) {
            return nil
        }
        return window
    }

    /// Why a card's period has no amount: nothing was used, or today's history has not been read in full.
    /// Nil when the provider keeps no daily history, so the card can't offer the period at all.
    func emptyPeriod(_ period: CardPeriod, in snapshot: ProviderSnapshot?) -> WidgetData.EmptyPeriod? {
        guard let snapshot, let history = snapshot.usageHistory else { return nil }
        let calendar = spendCalendar()
        let date = now()
        guard calendar.isDate(snapshot.historyRefreshedAt ?? snapshot.refreshedAt, inSameDayAs: date) else {
            return .unread
        }
        let days = period.selection.dayKeys(through: date, calendar: calendar)
        let isDoubtful = !days.isDisjoint(with: history.partialDays ?? []) || history.series.daily.contains { entry in
            guard let day = SpendTileMapper.dayKey(fromUsageDate: entry.date), days.contains(day) else { return false }
            return entry.totalTokens > 0 || !entry.costIsComplete
        }
        return isDoubtful ? .unread : .noUsage
    }

    /// Saved history for unavailable and turned-off providers, keyed by provider ID.
    ///
    /// Disabling a provider stops its refreshes and hides its menu bar metrics; it deliberately keeps the
    /// already-computed history on disk, because the same records should still count as usage that
    /// happened. The card re-windows that history for the selected period instead of trusting the
    /// frozen spend tiles, which still describe the day they were last computed.
    ///
    /// Every requested provider that is off gets an entry, even when no history is retained yet: the
    /// key's presence is what tells the aggregator "this provider is dormant, do not read its frozen
    /// tiles". A missing entry would let a turned-off provider's stale "Today" tile count as today.
    func dormantUsageHistories(for providerIDs: [String]) -> [String: ProviderUsageHistory] {
        var result: [String: ProviderUsageHistory] = [:]
        result.reserveCapacity(providerIDs.count)
        for history in includedRetainedHistory where providerIDs.contains(history.id) {
            result[history.id] = history.usage
        }
        for providerID in providerIDs where result[providerID] == nil && !isProviderEnabled(providerID) {
            result[providerID] = snapshots[providerID]?.usageHistory ?? ProviderUsageHistory(
                series: DailyUsageSeries(daily: [])
            )
        }
        return result
    }

    /// The plan label for a provider's latest snapshot. `nil` until a snapshot exists or when the
    /// provider doesn't expose a plan. Provider section headers render this beside the provider name.
    func plan(for providerID: String) -> String? {
        snapshots[providerID]?.plan
    }

    /// How long a displayed snapshot may age before the header calls it out. A healthy provider's
    /// snapshot resets to ~0 on every successful pass and only brushes one interval just before the next
    /// one, so the threshold sits at two intervals: it fires only when a refresh has actually been missed
    /// — a refresh loop that keeps failing, or a long-suspended background timer — never on the normal
    /// per-cycle aging, which would flicker a hint on healthy providers.
    /// Derived from the *slowest* cadence the refresh loop can legally sleep at, not the panel-open one.
    ///
    /// Live quota meters update every minute on AC and every two minutes on battery / Low Power Mode;
    /// full-detail snapshots still use the five-minute cadence. The threshold follows the slower of
    /// those schedules so a healthy provider does not show a false amber "Outdated" on panel open.
    static var stalenessThreshold: TimeInterval {
        max(RefreshSetting.interval, RefreshSetting.backgroundInterval) * 2
    }

    /// A compact "Outdated" hint for the oldest visible data domain. Fresh quota responses must not hide
    /// carried history, and a fresh history fold must not make carried quota appear current.
    func stalenessHint(for providerID: String) -> StalenessHint? {
        stalenessHint(from: snapshots[providerID])
    }

    func stalenessHint(from snapshot: ProviderSnapshot?) -> StalenessHint? {
        guard let snapshot else { return nil }
        let quotaThreshold = renderedStalenessThreshold ?? Self.stalenessThreshold
        var domains: [(stamp: Date, threshold: TimeInterval)] = []
        if Self.hasQuotaProgress(snapshot.lines) {
            domains.append((snapshot.quotaRefreshedAt ?? snapshot.refreshedAt, quotaThreshold))
        }
        if snapshot.usageHistory != nil {
            // Allow a normal maintenance fold time to complete before flagging its history.
            let threshold = RefreshSetting.backgroundHistoryInterval + RefreshSetting.interval
            domains.append((snapshot.historyRefreshedAt ?? snapshot.refreshedAt, threshold))
        }
        if domains.isEmpty {
            domains.append((snapshot.refreshedAt, quotaThreshold))
        }
        let currentTime = now()
        let oldestOverdueAge = domains.lazy
            .map { (age: currentTime.timeIntervalSince($0.stamp), threshold: $0.threshold) }
            .filter { $0.age >= $0.threshold }
            .map { $0.age }
            .max()
        guard let oldestOverdueAge, let duration = Formatters.compactDuration(oldestOverdueAge) else { return nil }
        return StalenessHint(label: "Outdated", tooltip: "Last updated \(duration) ago")
    }

    private func resolve(_ line: MetricLine, descriptor: WidgetDescriptor) -> WidgetData? {
        switch line {
        case .progress(_, let used, let limit, let format, let resetsAt, let periodDurationMs, _, let detail):
            // A percent meter is a bounded 0...100 domain; sanitize an out-of-range sample (a provider
            // reporting a negative or >100 utilization) here, at the single construction choke point
            // every provider funnels through, so no surface — headline, flip tooltip, menu bar — can
            // render "-5%" or "105%". For percent the limit is always 100, so clamping `used` also
            // keeps the meter's spent verdict intact (>=100 still reads "Limit reached"). Non-percent
            // meters keep their raw `used`: a dollar/count overage (used > limit) is real and is
            // conveyed by the meter's spent state rather than hidden.
            let normalizedUsed = format == .percent ? ProviderParse.clampPercent(used) : used
            var result = WidgetData(
                title: (descriptor.id == "zai.weekendBuild" && !line.label.isEmpty) ? line.label : descriptor.sample.title,
                icon: descriptor.sample.icon,
                kind: format.metricKind,
                used: normalizedUsed,
                limit: limit,
                countSuffix: format.countSuffix,
                valuePrefix: descriptor.sample.valuePrefix,
                resetsAt: resetsAt,
                periodDurationMs: periodDurationMs,
                limitNoun: descriptor.sample.limitNoun,
                infoNote: descriptor.sample.infoNote
            )
            result.currencyCode = format.currencyCode
            if let code = format.currencyCode {
                if let digits = currencyPrecisions[code] {
                    result.currencyFractionDigits = digits
                } else {
                    let formatter = NumberFormatter()
                    formatter.locale = Locale(identifier: "en_US")
                    formatter.numberStyle = .currency
                    formatter.currencyCode = code
                    let digits = formatter.maximumFractionDigits
                    if currencyPrecisions.count < 16 { currencyPrecisions[code] = digits }
                    result.currencyFractionDigits = digits
                }
            }
            // Descriptor opt-in (session-window meters read "Not started" when unused); the fresh
            // `.progress` result doesn't start from the sample, so carry the signal explicitly.
            result.sessionStartSignal = descriptor.sample.sessionStartSignal
            // Same reason: a timer segment is a descriptor opt-in, and `.progress` rebuilds the row.
            result.trayStyle = descriptor.sample.trayStyle
            result.showsFractionalPercentAtEdges = descriptor.sample.showsFractionalPercentAtEdges
            result.boundedDetail = detail
            return result
        case .text:
            // Text lines carry provider notices for the local API; no dashboard descriptor consumes
            // them. Numeric widgets use typed progress/values lines and must never parse display text.
            return nil
        case .values(_, let values, _, let expiriesAt, let unknownModels, let modelBreakdown):
            // The number is carried raw — no regex re-parse. Presentation (title, icon, selection,
            // trailing word) comes from the descriptor's sample; the live numbers come from the line.
            var data = descriptor.sample
            data.values = values
            // A `.values` line is unbounded by definition (see `MetricLine`), so it never renders as a
            // meter even when the descriptor template carries a placeholder limit — e.g. Claude's
            // `claude.extra` is `boundedDollars` for its capped `.progress` case but feeds an uncapped
            // `.values` row when there's no monthly cap.
            data.limit = nil
            // Optional expiry instants (Codex rate-limit-reset credits): surfaced in the row's hover
            // tooltip (see `expiryTooltip`), with the row re-rendering on the clock tick so they stay live.
            data.expiriesAt = expiriesAt
            // Retain pricing coverage details for the value tooltip when there is no breakdown.
            data.unknownModels = unknownModels
            data.modelBreakdown = modelBreakdown
            // A tile whose selection finds no value (e.g. a cost-only tile on a day the scanner couldn't
            // price) has nothing real to show — render "No data" rather than a misleading $0.00 / 0.
            data.hasData = !data.selectedValues.isEmpty
            return data
        case .badge(_, let text, _, let subtitle):
            var data = descriptor.sample
            data.valueTextOverride = text
            data.subtitleOverride = subtitle
            return data
        case .chart(_, let points, let note):
            // Presentation (title, icon) from the sample; the live per-day points from the line. No
            // points means the source was read but had no usable day — render "No data", not an empty
            // axis (and so descriptor template data never leaks onto the dashboard).
            var data = descriptor.sample
            data.isChart = true
            data.chartPoints = points
            data.chartNote = note
            data.hasData = !points.isEmpty
            return data
        }
    }

}
