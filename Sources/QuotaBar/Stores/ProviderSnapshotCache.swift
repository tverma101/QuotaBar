import Foundation
import os

/// Counts the whole-blob work a cache instance does, so a regression test can assert that a refresh
/// pass reuses the decoded mirror instead of re-parsing the payload for every provider.
final class ProviderSnapshotCacheMetrics: @unchecked Sendable {
    private struct Counters {
        var reads = 0
        var decodes = 0
        var writes = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: Counters())

    /// Whole-payload reads from `UserDefaults`.
    var reads: Int { state.withLock { $0.reads } }
    /// Whole-payload JSON decodes performed.
    var decodes: Int { state.withLock { $0.decodes } }
    /// Whole-payload writes performed.
    var writes: Int { state.withLock { $0.writes } }

    func recordRead() { state.withLock { $0.reads += 1 } }
    func recordDecode() { state.withLock { $0.decodes += 1 } }
    func recordWrite() { state.withLock { $0.writes += 1 } }
}

struct ProviderSnapshotCache {
    private static let processStoreLock = NSLock()

    private struct Payload: Codable {
        var snapshots: [String: ProviderSnapshot]
        /// Card id → the account identity key that produced the stored snapshot. A sidecar map rather
        /// than a field on `ProviderSnapshot` because that model is serialized verbatim to the local
        /// HTTP API (`LocalUsageAPI`) — the stamp is cache bookkeeping, not wire data. Absent for
        /// providers without an account identity. Claude/Codex/Cursor use their account identity;
        /// OpenCode uses a complete fingerprint of its distinct Go credential inventory.
        var producedByIdentityKeys: [String: String]
        /// Cross-process refresh ordering. `issued` orders work when it starts; `stored` fences late
        /// completions and removal/clear mutations. Missing maps decode as empty for older payloads.
        var issuedRefreshOrders: [String: UInt64]
        var storedRefreshOrders: [String: UInt64]
        /// A refresh only supersedes data in the domain it actually wrote. Meter and history scopes
        /// can overlap without fencing the other domain's still-running result.
        var storedQuotaOrders: [String: UInt64]
        var storedHistoryOrders: [String: UInt64]
        /// Written `true` by native-source builds. A blob recorded before the native switch (or by
        /// a build without the marker) still holds T3/agy-sourced Antigravity rows, so decoding it
        /// drops that provider's snapshot and stamp rather than rendering foreign-source data.
        var antigravityUsesNativeSources = true

        private enum CodingKeys: String, CodingKey {
            case snapshots
            case producedByIdentityKeys
            case issuedRefreshOrders
            case storedRefreshOrders
            case storedQuotaOrders
            case storedHistoryOrders
            case antigravityUsesNativeSources
        }

        init(
            snapshots: [String: ProviderSnapshot],
            producedByIdentityKeys: [String: String],
            issuedRefreshOrders: [String: UInt64] = [:],
            storedRefreshOrders: [String: UInt64] = [:],
            storedQuotaOrders: [String: UInt64] = [:],
            storedHistoryOrders: [String: UInt64] = [:]
        ) {
            self.snapshots = snapshots
            self.producedByIdentityKeys = producedByIdentityKeys
            self.issuedRefreshOrders = issuedRefreshOrders
            self.storedRefreshOrders = storedRefreshOrders
            self.storedQuotaOrders = storedQuotaOrders
            self.storedHistoryOrders = storedHistoryOrders
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            snapshots = try values.decode([String: ProviderSnapshot].self, forKey: .snapshots)
            producedByIdentityKeys = try values.decodeIfPresent(
                [String: String].self,
                forKey: .producedByIdentityKeys
            ) ?? [:]
            issuedRefreshOrders = try values.decodeIfPresent(
                [String: UInt64].self,
                forKey: .issuedRefreshOrders
            ) ?? [:]
            storedRefreshOrders = try values.decodeIfPresent(
                [String: UInt64].self,
                forKey: .storedRefreshOrders
            ) ?? [:]
            storedQuotaOrders = try values.decodeIfPresent(
                [String: UInt64].self,
                forKey: .storedQuotaOrders
            ) ?? [:]
            storedHistoryOrders = try values.decodeIfPresent(
                [String: UInt64].self,
                forKey: .storedHistoryOrders
            ) ?? [:]
            // Pre-native-source payloads carried T3/agy-derived Antigravity rows; drop that provider's
            // snapshot and identity stamp before any read or merge sees them. Other providers are
            // untouched — only Antigravity's source changed.
            if try values.decodeIfPresent(Bool.self, forKey: .antigravityUsesNativeSources) != true {
                snapshots.removeValue(forKey: "antigravity")
                producedByIdentityKeys.removeValue(forKey: "antigravity")
            }
        }
    }

    enum StoreResult {
        case stored(ProviderSnapshot?)
        case superseded(ProviderSnapshot?)
        case unchanged(ProviderSnapshot?)
        case unavailable
    }

    /// In-memory mirror of the persisted blob. Reads (`snapshot`, `loadSnapshots`) and *every write
    /// path* (`store`, `beginRefreshOrder`, `isCurrentRefresh`, the compaction and removal helpers)
    /// resolve the payload through it instead of re-decoding the whole all-providers JSON from
    /// `UserDefaults` on every call — a refresh pass otherwise paid O(N) full decodes (plus O(N)
    /// encodes) per pass on the MainActor. The mirror is rebuilt only when the blob's bytes change,
    /// i.e. when another process wrote. Lock-backed so the value-type cache memoizes across calls
    /// and stays safe to share.
    private let memo = OSAllocatedUnfairLock<Payload?>(initialState: nil)

    /// The raw persisted bytes the mirror in `memo` was built from, or the bytes last written.
    ///
    /// The memo made this cache fast but made it *self-contained*, and the blob is shared: the app and
    /// `quotabar-cli` are separate processes writing the same `UserDefaults` domain. `store` merged into
    /// the memo, so a write rewrote the whole blob from a snapshot of state frozen at first read — and
    /// silently destroyed every entry another process had added since. Reproduced: the CLI wrote
    /// `claude = 95%`, the app's next pass stored `cursor` only, and the blob came back with `claude =
    /// 80%`. The lost value carried a *recent* `refreshedAt`, so it was then served as TTL-fresh.
    ///
    /// Comparing raw bytes is the cheap half of the fix: reading the blob and memcmp-ing it costs a
    /// buffer copy, not a full JSON decode of every provider's snapshot. A full re-decode on every
    /// `store` — the obvious correct alternative — is the O(N) cost `memo` exists to avoid.
    private let persistedBytes = OSAllocatedUnfairLock<Data?>(initialState: nil)

    /// Provider IDs whose snapshot was written by `store` *during this cache instance's lifetime* (i.e.
    /// this running session). The freshness gate (`snapshot(providerID:)`) trusts a snapshot only when
    /// its provider is in here — so a snapshot loaded from disk on launch is shown (via `loadSnapshots`)
    /// but never counts as fresh, forcing one refresh on the first post-launch pass. Lock-backed for the
    /// same reason as `memo`: the value-type cache shares it across copies and stays safe. See #697.
    private let sessionWrites = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    /// Deferred-write state for `beginDeferredWrites`/`flushDeferredWrites`. While a batch is open,
    /// mutation methods keep updating the in-memory mirror under the per-call lock but skip the
    /// whole-payload encode + `UserDefaults` write; `flushDeferredWrites` persists once. A foreign
    /// process's write is still detected by the byte-compare in `loadPayload` — which overlays the
    /// deferred providers' entries onto the newer blob instead of silently dropping either side,
    /// so the cross-process fence (issued/stored orders) is preserved exactly.
    private struct DeferredWriteState {
        var depth = 0
        var dirtyProviderIDs: Set<String> = []
    }
    private let deferWrites = OSAllocatedUnfairLock(initialState: DeferredWriteState())

    /// Coalesce a multi-provider refresh batch into one blob write. Pair every call with
    /// `flushDeferredWrites` (e.g. via `defer`); nesting is depth-counted so overlapping batches
    /// share one final flush.
    func beginDeferredWrites() {
        deferWrites.withLock { $0.depth += 1 }
    }

    /// Persist the deferred mirror once. Runs under the same process+flock lock as a normal write,
    /// and merges any foreign write that landed while the batch ran (see `loadPayload`).
    func flushDeferredWrites() {
        let flushNow = deferWrites.withLock { state -> Bool in
            guard state.depth > 0 else { return false }
            state.depth -= 1
            return state.depth == 0 && !state.dirtyProviderIDs.isEmpty
        }
        guard flushNow else {
            deferWrites.withLock { if $0.depth == 0 { $0.dirtyProviderIDs = [] } }
            return
        }
        deferWrites.withLock { $0.dirtyProviderIDs = [] }
        _ = withPersistentStoreLock {
            // `loadPayload` merges deferred entries onto a foreign write before returning.
            _ = save(loadPayload())
        }
    }

    /// Record that a mutation method touched `providerID` inside a deferred batch, so a foreign
    /// write can be overlaid and the flush knows there is work to persist.
    private func markDeferredDirty(providerIDs: some Sequence<String>) {
        let ids = Array(providerIDs)
        deferWrites.withLock {
            if $0.depth > 0 { $0.dirtyProviderIDs.formUnion(ids) }
        }
    }

    private let userDefaults: UserDefaults
    private let storageKey: String
    /// The process-shared refresh-order allocator. It lives in its own small key so that allocating
    /// an order never rewrites the snapshot blob.
    private let orderAllocator: RefreshOrderAllocator
    /// Optional test instrumentation. `nil` in production.
    private let metrics: ProviderSnapshotCacheMetrics?
    /// A snapshot written this session stays fresh for exactly one refresh interval, then expires so the
    /// periodic loop refetches on schedule. A snapshot loaded from a *previous* session (off disk) is never
    /// fresh regardless of its `refreshedAt` — see `sessionWrites`. Tests inject a fixed TTL for a
    /// deterministic freshness window.
    private let ttl: TimeInterval
    /// The menu-bar app deliberately refreshes once per launch, even when its persisted snapshot is
    /// young. A one-shot reader has no meaningful session, so it opts into timestamp-only freshness.
    private let allowsPersistedFreshness: Bool
    private let now: () -> Date
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(
        userDefaults: UserDefaults = .standard,
        // v3: spend / Codex credits / rate-limit-resets rows moved from `.text` (a parsed display string)
        // to `.values` (raw numbers). Bumping the key drops pre-upgrade caches so the new `.values`-based
        // widgets never try to resolve a stale `.text` line — which would misread the fused string
        // (tokens tile showing the dollar amount, combined dropping tokens) until the first refresh.
        // v4/v5: `.values` rows gained Codex reset-credit expiry data — v4 carried a single `resetsAt`,
        // v5 replaced it with an `expiriesAt` list (one per available credit, shown in the row's
        // tooltip). Old payloads decode cleanly (the absent key → empty list), but the bump refetches
        // once so the expiries show immediately on upgrade instead of after the cached snapshot expires.
        // v6: `.values` rows gained `unknownModels` (Cursor spend tiles list the unpriced models behind a
        // warning triangle). Same story — old payloads decode with an empty list, the bump just refetches
        // once so the warning shows immediately instead of after the cached snapshot expires.
        // v7: spend `.values` rows gained `modelBreakdown` for the per-model hover panel. Old payloads
        // decode cleanly without it, but the bump fetches fresh snapshots so hover panels appear right away.
        // v8: provider snapshots gained normalized daily history for iCloud aggregation. Refetch on
        // upgrade so enabling sync can publish a complete first document immediately.
        // v9: entries gained a `producedByIdentityKeys` sidecar (which account produced each snapshot),
        // so a launch after an account swap at the same home can discard previous-account values instead
        // of painting them under the new account's card. Refetch on upgrade so every retained entry
        // carries a stamp from its first write.
        storageKey: String = "openusage.providerSnapshots.v9",
        ttl: TimeInterval = RefreshSetting.interval,
        allowsPersistedFreshness: Bool = false,
        now: @escaping () -> Date = Date.init,
        metrics: ProviderSnapshotCacheMetrics? = nil
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.orderAllocator = RefreshOrderAllocator(
            defaults: userDefaults,
            key: "\(storageKey).issuedRefreshOrders"
        )
        self.metrics = metrics
        self.ttl = ttl
        self.allowsPersistedFreshness = allowsPersistedFreshness
        self.now = now
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    /// Every stored snapshot for the given providers, including expired ones. Display uses this
    /// (stale-while-revalidate: last-known values keep showing while a refresh runs); refresh gating
    /// still goes through the TTL-checked `snapshot(providerID:)`.
    func loadSnapshots(providerIDs: [String]) -> [String: ProviderSnapshot] {
        let providerIDSet = Set(providerIDs)
        let loaded = loadPayload().snapshots.filter { providerID, _ in
            providerIDSet.contains(providerID)
        }
        AppLog.debug(.cache, "loaded \(loaded.count) snapshots from disk")
        return loaded
    }

    /// Trim persisted usage history without treating the old provider values as freshly fetched.
    /// Startup uses one bulk rewrite so years of stale model detail do not remain in the shared
    /// UserDefaults blob or get re-decoded on every later launch.
    func compactHistories(lifetimeDayKeys: Set<String>, detailDayKeys: Set<String>) {
        withPersistentStoreLock {
            // The app and CLI share one UserDefaults blob. Re-read it while holding the process lock
            // so compaction cannot erase a provider another process stored after our last read.
            var payload = loadPayload()
            var changed = false
            for providerID in Array(payload.snapshots.keys) {
                guard var snapshot = payload.snapshots[providerID],
                      let history = snapshot.usageHistory
                else { continue }
                let compacted = history.retainingHistory(
                    lifetimeDayKeys: lifetimeDayKeys,
                    detailDayKeys: detailDayKeys
                )
                guard compacted != history else { continue }
                snapshot.usageHistory = compacted
                payload.snapshots[providerID] = snapshot
                changed = true
            }
            if changed {
                markDeferredDirty(providerIDs: Array(payload.snapshots.keys))
                save(payload)
            }
        }
    }

    /// Allocate a process-shared sequence before provider work starts. A later request gets a larger
    /// value even when the earlier request takes longer to finish.
    ///
    /// The counter lives outside the snapshot blob: bumping it used to re-encode and rewrite the whole
    /// payload, doubling the write volume of every refresh pass. It is still process-shared, so the
    /// cross-process fence keeps working.
    func beginRefreshOrder(providerID: String) -> UInt64? {
        beginRefreshOrders(providerIDs: [providerID])[providerID]
    }

    /// Reserve one order per provider under a single blob read / map encode / map write. A batch
    /// (the engine's fold reservations) otherwise paid the whole round trip per provider.
    func beginRefreshOrders(providerIDs: [String]) -> [String: UInt64] {
        guard !providerIDs.isEmpty else { return [:] }
        var orders: [String: UInt64] = [:]
        let locked = withPersistentStoreLock {
            let payload = loadPayload()
            // Stay ahead of every order the blob already committed, so a cleared allocator key cannot
            // hand out an order the cross-process fence would reject.
            let floors = providerIDs.reduce(into: [String: UInt64]()) {
                $0[$1] = Self.committedOrder(providerID: $1, payload: payload)
            }
            orders = orderAllocator.reserve(floors: floors)
            for providerID in floors.keys where orders[providerID] == nil {
                AppLog.warn(.cache, "refresh order unavailable for \(providerID)")
            }
        }
        return locked ? orders : [:]
    }

    /// Discard provider results older than a committed write in a domain they update. An in-flight
    /// newer request does not fence useful data if that request later fails; the final write repeats
    /// this check under the same lock to close the commit race.
    func isCurrentRefresh(
        providerID: String,
        order: UInt64,
        scope: ProviderRefreshContext.Scope,
        hasHistoryDomain: Bool,
        panelMetersIncludesHistory: Bool = false
    ) -> Bool {
        var current = true
        let locked = withPersistentStoreLock {
            let payload = loadPayload()
            let quotaCurrent = scope.refreshesQuotaDomain
                && order >= payload.storedQuotaOrders[providerID, default: 0]
            let historyCurrent = hasHistoryDomain
                && scope.refreshesHistoryDomain(panelMetersIncludesHistory: panelMetersIncludesHistory)
                && order >= payload.storedHistoryOrders[providerID, default: 0]
            current = quotaCurrent || historyCurrent
        }
        return locked ? current : true
    }

    /// Compact the newest persisted history in place. This is maintenance, not a provider refresh,
    /// so it must not replace the entry from a process-local snapshot or change its freshness stamp.
    func compactHistory(providerID: String, through date: Date) {
        withPersistentStoreLock {
            var payload = loadPayload()
            guard var snapshot = payload.snapshots[providerID],
                  let history = snapshot.usageHistory
            else { return }
            let compacted = history.retainingHistory(through: date)
            guard compacted != history else { return }
            snapshot.usageHistory = compacted
            payload.snapshots[providerID] = snapshot
            markDeferredDirty(providerIDs: [providerID])
            _ = save(payload)
        }
    }

    func snapshot(
        providerID: String,
        freshnessInterval: TimeInterval? = nil,
        includeMeterFreshness: Bool = true
    ) -> ProviderSnapshot? {
        let snapshot = loadPayload().snapshots[providerID]
        guard let snapshot else { return nil }
        // Freshness has two requirements, and disk age alone is not enough: the snapshot must have been
        // written *this session* AND still be within TTL. A snapshot served from a previous session's
        // persisted blob is shown for instant paint but never gates a refresh, so every launch refetches
        // promptly instead of waiting out the previous session's remaining interval (#697).
        let writtenThisSession = sessionWrites.withLock { $0.contains(providerID) }
        // Age reads the OLDER of the wall stamp and the meters' own stamp. Fold-only passes
        // (`.localAccounting` / `.panelAccounting`) write a fresh `refreshedAt` while carrying
        // meters recovered from the previous snapshot; gating on `refreshedAt` alone let a
        // closed-panel ledger wake (one per routed turn) keep a snapshot whose meters the live
        // API had not answered in hours TTL-fresh forever, so panel-open passes cache-hit and
        // the subscription usage meters never updated. `quotaRefreshedAt` is nil on legacy
        // payloads and falls back to `refreshedAt` (today's behavior).
        let meterStamp = snapshot.quotaRefreshedAt ?? snapshot.refreshedAt
        // Meter-only callers ask about quota freshness. Full and fold callers ask whether the
        // whole snapshot is fresh, so stale history must still trigger a new accounting pass there.
        let historyStamp: Date
        if snapshot.usageHistory != nil || snapshot.historyWarning != nil {
            historyStamp = snapshot.historyRefreshedAt
                ?? (snapshot.historyWarning == nil ? snapshot.refreshedAt : .distantPast)
        } else {
            historyStamp = snapshot.refreshedAt
        }
        let freshnessStamp: Date
        if freshnessInterval != nil {
            freshnessStamp = meterStamp
        } else if includeMeterFreshness {
            freshnessStamp = min(snapshot.refreshedAt, min(meterStamp, historyStamp))
        } else {
            // Fold-only passes do not refresh quota. Their freshness question is only whether the
            // history domain is current; otherwise recovered meter stamps older than the accounting
            // TTL retrigger the accounting phase forever while the panel is open.
            freshnessStamp = min(snapshot.refreshedAt, historyStamp)
        }
        let age = now().timeIntervalSince(freshnessStamp)
        let trusted = allowsPersistedFreshness || writtenThisSession
        let effectiveTTL = freshnessInterval ?? ttl
        // A stamp in the future (clock corrected backwards, or a snapshot restored from another
        // Mac) yields a negative age. Treating that as fresh suppressed every refresh for as long
        // as the skew lasted, leaving the card on data that could no longer be trusted.
        let fresh = trusted && age >= 0 && age < effectiveTTL
        let reason = !trusted ? "stale (not written this session)"
            : fresh ? "fresh" : "stale"
        AppLog.debug(.cache, "\(providerID) staleness \(Int(age))s vs ttl \(Int(effectiveTTL))s -> \(reason)")
        return fresh ? snapshot : nil
    }

    /// `producedByIdentityKey` is the account identity that produced this snapshot (the card's identity
    /// at write time); `nil` for providers without account identity, or when the identity is unresolved.
    @discardableResult
    func store(
        _ snapshot: ProviderSnapshot,
        producedByIdentityKey: String? = nil,
        refreshOrder: UInt64? = nil,
        scope: ProviderRefreshContext.Scope? = nil,
        historyDescriptor: UsageHistoryDescriptor? = nil,
        panelMetersIncludesHistory: Bool = false,
        now: Date = Date()
    ) -> StoreResult {
        guard !snapshot.lines.contains(where: \.isError) else {
            AppLog.debug(.cache, "skip write \(snapshot.providerID) (error snapshot)")
            return .unavailable
        }
        AppLog.debug(.cache, "write \(snapshot.providerID)")
        var result: StoreResult = .unavailable
        var hideQuotaInResult = false
        let locked = withPersistentStoreLock {
            var payload = loadPayload()
            let providerID = snapshot.providerID
            // Antigravity folds are history-only and machine-local: they must never rewrite the
            // quota stamp, even when this process resolved a different (or no) launch identity.
            // Keeping the persisted stamp also pins the merge to the identityMatches path, so a
            // fold cannot trip the account-switch quota clear.
            let preservesQuotaIdentity = providerID == "antigravity" && scope?.suppressesLiveQuota == true
            let existingIdentityKey = payload.producedByIdentityKeys[providerID]
            let storedIdentityKey = preservesQuotaIdentity ? existingIdentityKey : producedByIdentityKey
            hideQuotaInResult = preservesQuotaIdentity && existingIdentityKey != producedByIdentityKey
            // A refresh order is normally allocated before the provider work starts, so this write can
            // be fenced against a newer result. When that allocation failed (the shared lock could
            // not be taken) the snapshot must still be persisted: refusing it silently dropped the
            // provider's fresh meters, plan and history while the store kept showing them. Fall back
            // to the order the blob already committed, so the cross-process fence still rejects
            // older results and the write does not advance the fence.
            let committed = Self.committedOrder(providerID: providerID, payload: payload)
            let effectiveOrder = refreshOrder ?? committed
            if refreshOrder == nil, scope != nil {
                AppLog.warn(
                    .cache,
                    "\(providerID) refreshed without a cross-process order; persisting against the committed order \(committed)"
                )
            }
            let quotaOrder = payload.storedQuotaOrders[providerID, default: 0]
            let historyOrder = payload.storedHistoryOrders[providerID, default: 0]
            let quotaCandidate = scope?.refreshesQuotaDomain ?? true
            let historyCandidate: Bool
            if let scope {
                historyCandidate = scope.refreshesHistoryDomain(
                    panelMetersIncludesHistory: panelMetersIncludesHistory
                )
                    && (historyDescriptor != nil)
                    && snapshot.usageHistory != nil
                    && snapshot.carriesPriorHistory != true
            } else {
                historyCandidate = true
            }
            let quotaAccepted = quotaCandidate
                && (effectiveOrder >= quotaOrder)
            let historyAccepted = historyCandidate
                && (effectiveOrder >= historyOrder)
            let hasFreshDomain = quotaAccepted || historyAccepted
            if !hasFreshDomain {
                if quotaCandidate || historyCandidate {
                    result = .superseded(payload.snapshots[providerID])
                } else if let historyWarning = snapshot.historyWarning {
                    let latestIssuedOrder = max(
                        payload.issuedRefreshOrders[providerID, default: 0],
                        orderAllocator.issuedOrder(providerID: providerID, floor: 0)
                    )
                    guard refreshOrder.map({ $0 >= latestIssuedOrder }) ?? true else {
                        result = .superseded(payload.snapshots[providerID])
                        return
                    }
                    var warningSnapshot = payload.snapshots[providerID] ?? snapshot
                    guard warningSnapshot.historyWarning != historyWarning else {
                        result = .unchanged(warningSnapshot)
                        return
                    }
                    warningSnapshot.historyWarning = historyWarning
                    if payload.snapshots[providerID] == nil {
                        // A warning-only first fold has no evidence that either data domain is fresh.
                        warningSnapshot.quotaRefreshedAt = .distantPast
                        warningSnapshot.historyRefreshedAt = .distantPast
                        warningSnapshot.refreshedAt = .distantPast
                        payload.producedByIdentityKeys[providerID] = storedIdentityKey
                    }
                    payload.snapshots[providerID] = warningSnapshot
                    markDeferredDirty(providerIDs: [providerID])
                    result = save(payload) ? .stored(warningSnapshot) : .unavailable
                } else {
                    // A completed fold with no history is not authoritative. Preserve the previous
                    // snapshot without making it fresh or fencing an older successful history scan.
                    result = .unchanged(payload.snapshots[providerID])
                }
                return
            }

            var storedSnapshot = snapshot
            let identityMatches = existingIdentityKey == storedIdentityKey
            if let scope, identityMatches {
                storedSnapshot = Self.merge(
                    snapshot,
                    over: payload.snapshots[providerID],
                    scope: scope,
                    updateQuota: quotaAccepted,
                    updateHistory: historyAccepted,
                    historyDescriptor: historyDescriptor,
                    panelMetersIncludesHistory: panelMetersIncludesHistory,
                    now: now
                )
            } else if let scope, providerID == "antigravity", let previous = payload.snapshots[providerID] {
                // Antigravity quota belongs to the Google account, but its conversation database is
                // machine-local. An account switch clears plan/meters and can safely carry the local
                // history into the newly attributed snapshot.
                storedSnapshot = Self.merge(
                    snapshot,
                    over: Self.clearingQuotaState(previous),
                    scope: scope,
                    updateQuota: quotaAccepted,
                    updateHistory: historyAccepted,
                    historyDescriptor: historyDescriptor,
                    panelMetersIncludesHistory: panelMetersIncludesHistory,
                    now: now
                )
            }
            payload.snapshots[providerID] = storedSnapshot
            // Stamp (or clear) the producing account alongside the entry. A nil identity must clear
            // any prior stamp rather than falsely bless an unattributable snapshot at next launch.
            payload.producedByIdentityKeys[providerID] = storedIdentityKey
            if let refreshOrder {
                payload.issuedRefreshOrders[providerID] = max(
                    payload.issuedRefreshOrders[providerID, default: 0],
                    refreshOrder
                )
                payload.storedRefreshOrders[providerID] = max(
                    payload.storedRefreshOrders[providerID, default: 0],
                    refreshOrder
                )
                if quotaAccepted { payload.storedQuotaOrders[providerID] = refreshOrder }
                if historyAccepted { payload.storedHistoryOrders[providerID] = refreshOrder }
            }
            markDeferredDirty(providerIDs: [providerID])
            result = save(payload) ? .stored(storedSnapshot) : .unavailable
        }
        guard locked else { return .unavailable }
        // Mark this provider as written this session only after the shared payload write completed.
        if case .stored = result {
            sessionWrites.withLock { _ = $0.insert(snapshot.providerID) }
        }
        // The persisted payload keeps the stamped quota intact — the merge above never touched it.
        // Only this caller's view is masked: an Antigravity fold cannot verify that the cached
        // meters belong to the identity this process would stamp, so it is handed local history
        // alone until a live quota response re-attributes or clears the meters for real.
        guard hideQuotaInResult else { return result }
        func historyOnly(_ snapshot: ProviderSnapshot?) -> ProviderSnapshot? {
            guard let snapshot else { return nil }
            var result = Self.clearingQuotaState(snapshot)
            result.quotaRefreshedAt = .distantPast
            return result
        }
        switch result {
        case .stored(let snapshot):
            return .stored(historyOnly(snapshot))
        case .unchanged(let snapshot):
            return .unchanged(historyOnly(snapshot))
        case .superseded(let snapshot):
            return .superseded(historyOnly(snapshot))
        case .unavailable:
            return .unavailable
        }
    }

    private static func merge(
        _ incoming: ProviderSnapshot,
        over previous: ProviderSnapshot?,
        scope: ProviderRefreshContext.Scope,
        updateQuota: Bool,
        updateHistory: Bool,
        historyDescriptor: UsageHistoryDescriptor?,
        panelMetersIncludesHistory: Bool,
        now: Date
    ) -> ProviderSnapshot {
        guard let previous else {
            var initial = incoming
            initial.replacesPriorQuotaProgress = nil
            if !updateQuota {
                initial.plan = nil
                initial.lines.removeAll { if case .progress = $0 { return true }; return false }
                initial.warning = nil
                // WidgetDataStore stamps this as stale when the provider declares quota meters.
                // Preserve that decision: a history-only provider must not get an artificial stale
                // meter stamp, since cache freshness falls back to `refreshedAt` when this is nil.
            }
            if !updateHistory {
                initial.usageHistory = nil
                initial.carriesPriorHistory = nil
                initial.historyRefreshedAt = nil
            }
            return initial
        }

        if !scope.isFull {
            if panelMetersIncludesHistory && !updateHistory {
                // Hermes's meter pass is also its history pass. Those rows share one computation and
                // cannot be safely refreshed independently if a newer fold has already committed.
                return previous
            }
            var merged = scope.refreshesQuotaDomain && updateQuota
                ? incoming.mergingMenuBarUpdate(over: previous)
                : previous
            if updateHistory, let history = incoming.usageHistory, let historyDescriptor {
                merged = renderingHistory(
                    history,
                    from: incoming,
                    over: merged,
                    descriptor: historyDescriptor,
                    now: now
                )
            } else if let history = previous.usageHistory {
                if let historyDescriptor {
                    merged = renderingHistory(
                        history,
                        from: previous,
                        over: merged,
                        descriptor: historyDescriptor,
                        now: now
                    )
                } else {
                    merged.usageHistory = history
                    merged.historyRefreshedAt = previous.historyRefreshedAt ?? previous.refreshedAt
                }
                // The incoming non-full result carried this history forward; the renderer copies
                // the source marker, so set it after rendering just as the full-scope merge does.
                // Without this marker, panel-accounting refreshes can cache-hit forever after a
                // meters-only pass re-stamps the quota domain.
                merged.carriesPriorHistory = true
                // Re-rendering preserved history uses its original stamp. A successful quota update
                // must retain its own newer stamp so meter-only cache hits do not refetch immediately.
                if updateQuota { merged.refreshedAt = incoming.refreshedAt }
            } else if !updateHistory {
                merged.usageHistory = nil
                merged.carriesPriorHistory = nil
            }
            if incoming.historyWarning != nil {
                merged.historyWarning = incoming.historyWarning
            } else if updateHistory, incoming.usageHistory != nil {
                merged.historyWarning = nil
            }
            return merged
        }

        var merged = updateQuota
            ? incoming.preservingOmittedQuotaProgress(over: previous)
            : previous
        if updateHistory, let history = incoming.usageHistory, let historyDescriptor {
            merged = renderingHistory(
                history,
                from: incoming,
                over: merged,
                descriptor: historyDescriptor,
                now: now
            )
        } else if let history = previous.usageHistory {
            if let historyDescriptor {
                merged = renderingHistory(
                    history,
                    from: previous,
                    over: merged,
                    descriptor: historyDescriptor,
                    now: now
                )
            } else {
                merged.usageHistory = history
                merged.historyRefreshedAt = previous.historyRefreshedAt ?? previous.refreshedAt
            }
            merged.carriesPriorHistory = true
            // The preserved history keeps its own stamp. A successful full quota refresh still
            // owns the snapshot-level stamp and must not roll it back to the older history scan.
            if updateQuota { merged.refreshedAt = incoming.refreshedAt }
        }
        if incoming.historyWarning != nil {
            merged.historyWarning = incoming.historyWarning
        } else if updateHistory, incoming.usageHistory != nil {
            merged.historyWarning = nil
        }
        return merged
    }

    private static func renderingHistory(
        _ history: ProviderUsageHistory,
        from source: ProviderSnapshot,
        over base: ProviderSnapshot,
        descriptor: UsageHistoryDescriptor,
        now: Date
    ) -> ProviderSnapshot {
        var merged = base
        merged.refreshedAt = source.refreshedAt
        merged = UsageHistorySnapshotRenderer.render(
            local: merged,
            history: history,
            descriptor: descriptor,
            now: now,
            combined: false
        )
        merged.carriesPriorHistory = source.carriesPriorHistory
        merged.historyRefreshedAt = source.historyRefreshedAt ?? source.refreshedAt
        if source.usageHistory != nil || source.historyWarning != nil {
            merged.historyWarning = source.historyWarning
        }
        return merged
    }

    /// Remove a provider snapshot and its account stamp after the provider proves a different account
    /// is active. Keeping the old row on disk would let a later unresolved startup repaint it.
    @discardableResult
    func removeSnapshot(providerID: String, refreshOrder: UInt64? = nil) -> Bool {
        var didStore = false
        var accepted = false
        let stored = withPersistentStoreLock {
            var payload = loadPayload()
            let newestOrder = max(
                payload.issuedRefreshOrders[providerID, default: 0],
                payload.storedRefreshOrders[providerID, default: 0],
                orderAllocator.issuedOrder(providerID: providerID, floor: 0)
            )
            let newestCommittedDomainOrder = max(
                payload.storedQuotaOrders[providerID, default: 0],
                payload.storedHistoryOrders[providerID, default: 0]
            )
            if let refreshOrder, refreshOrder < newestCommittedDomainOrder { return }
            let order = refreshOrder ?? Self.nextOrder(after: newestOrder)
            payload.snapshots.removeValue(forKey: providerID)
            payload.producedByIdentityKeys.removeValue(forKey: providerID)
            payload.issuedRefreshOrders[providerID] = max(
                payload.issuedRefreshOrders[providerID, default: 0], order
            )
            payload.storedRefreshOrders[providerID] = max(
                payload.storedRefreshOrders[providerID, default: 0], order
            )
            payload.storedQuotaOrders[providerID] = order
            payload.storedHistoryOrders[providerID] = order
            accepted = true
            markDeferredDirty(providerIDs: [providerID])
            didStore = save(payload)
        }
        guard stored, didStore, accepted else { return false }
        sessionWrites.withLock { _ = $0.remove(providerID) }
        return true
    }

    /// Clear account-bound quota values from the latest persisted snapshot while retaining its local
    /// history. A standalone invalidation gets a fresh order and fences any older in-flight refresh.
    @discardableResult
    func clearQuotaState(providerID: String, refreshOrder: UInt64? = nil) -> StoreResult {
        var result: StoreResult = .unavailable
        let locked = withPersistentStoreLock {
            var payload = loadPayload()
            let newestOrder = max(
                payload.issuedRefreshOrders[providerID, default: 0],
                payload.storedRefreshOrders[providerID, default: 0],
                orderAllocator.issuedOrder(providerID: providerID, floor: 0)
            )
            let newestQuotaOrder = payload.storedQuotaOrders[providerID, default: 0]
            if let refreshOrder, refreshOrder < newestQuotaOrder {
                result = .superseded(payload.snapshots[providerID])
                return
            }
            let order = refreshOrder ?? Self.nextOrder(after: newestOrder)
            let cleared = payload.snapshots[providerID].map(Self.clearingQuotaState)
            if let cleared { payload.snapshots[providerID] = cleared }
            payload.issuedRefreshOrders[providerID] = max(
                payload.issuedRefreshOrders[providerID, default: 0], order
            )
            payload.storedRefreshOrders[providerID] = max(
                payload.storedRefreshOrders[providerID, default: 0], order
            )
            payload.storedQuotaOrders[providerID] = order
            markDeferredDirty(providerIDs: [providerID])
            result = save(payload) ? .stored(cleared) : .unavailable
        }
        guard locked else { return .unavailable }
        if case .stored = result {
            sessionWrites.withLock { _ = $0.remove(providerID) }
        }
        return result
    }

    private static func nextOrder(after current: UInt64) -> UInt64 {
        current == UInt64.max ? current : current + 1
    }

    /// The highest order the blob has committed for a provider. A write that carries no order of its
    /// own falls back to it, so it never has to be dropped and never advances the fence.
    private static func committedOrder(providerID: String, payload: Payload) -> UInt64 {
        max(
            payload.issuedRefreshOrders[providerID, default: 0],
            payload.storedRefreshOrders[providerID, default: 0],
            payload.storedQuotaOrders[providerID, default: 0],
            payload.storedHistoryOrders[providerID, default: 0]
        )
    }

    private static func clearingQuotaState(_ snapshot: ProviderSnapshot) -> ProviderSnapshot {
        var cleared = snapshot
        cleared.plan = nil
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

    /// The account identity stamped when this provider's entry was stored, or `nil` when the entry is
    /// absent or was written without one. Launch filtering compares this against the card's current
    /// identity before showing a cached snapshot for an account-aware card (see `WidgetDataStore.init`).
    func producedByIdentityKey(providerID: String) -> String? {
        loadPayload().producedByIdentityKeys[providerID]
    }

    /// Whether this provider's stored entry cannot be attributed to `currentIdentityKey`: the entry
    /// exists, the card's current identity is known, and the stamp is missing or names another
    /// account. Every read path must reject its stale quota data — the launch paint filter
    /// (`WidgetDataStore.init`), the refresh cache-hit gate (`WidgetDataStore.refresh`), and the
    /// one-shot CLI's persisted-freshness reads (`UsageReader`) — or a swap at the same home would
    /// serve the previous account's data. OpenCode retains only its machine-local history. `false`
    /// when the identity is unresolved (`nil`): an
    /// unverifiable entry keeps painting exactly as it did before account stamps existed.
    func hasStaleAccountStamp(providerID: String, currentIdentityKey: String?) -> Bool {
        guard let currentIdentityKey else { return false }
        let payload = loadPayload()
        guard payload.snapshots[providerID] != nil else { return false }
        return payload.producedByIdentityKeys[providerID] != currentIdentityKey
    }

    /// Drop this-session freshness for the given provider IDs so the next `snapshot(providerID:)`
    /// miss forces a refetch without deleting the last-good persisted blob (launch paint / SWR).
    /// Used when CodexRouter's ledger appends while the panel is open — otherwise the 5-minute
    /// snapshot TTL would swallow the wake and leave Today / charts stale until the timer fires.
    func invalidateSessionFreshness(providerIDs: [String]) {
        guard !providerIDs.isEmpty else { return }
        let ids = providerIDs
        sessionWrites.withLock { writes in
            for id in ids {
                writes.remove(id)
            }
        }
    }

    /// The persisted payload, decoded at most once per observed version of the blob.
    ///
    /// The blob is shared with `quotabar-cli`, so the bytes on disk are compared with the ones the
    /// mirror was built from before the mirror is trusted: an unchanged blob means no other process
    /// wrote, and the mirror is still current. A changed blob is decoded again, so a write from the
    /// other process is never overwritten by a stale mirror.
    private func loadPayload() -> Payload {
        metrics?.recordRead()
        let currentBytes = userDefaults.data(forKey: storageKey)
        let knownBytes = persistedBytes.withLock { $0 }
        // Only trust the mirror if the blob on disk is byte-identical to what produced it. Any
        // difference means another process wrote, so the mirror is stale and must be rebuilt.
        if currentBytes == knownBytes, let mirror = memo.withLock({ $0 }) { return mirror }
        // Decode the exact bytes observed above. Re-reading UserDefaults here could pair one writer's
        // blob with another writer's byte stamp and bless a stale mirror as current.
        var loaded = decodeStoredPayload(currentBytes)
        // Another process wrote while this one holds deferred (unflushed) mutations. Overlay our
        // pending providers onto the foreign blob rather than dropping either side's entries — the
        // same merge the deferred flush would have committed had no interleaving write landed.
        let pending = deferWrites.withLock { $0.dirtyProviderIDs }
        if !pending.isEmpty, let mirror = memo.withLock({ $0 }) {
            for providerID in pending {
                loaded.snapshots[providerID] = mirror.snapshots[providerID]
                loaded.producedByIdentityKeys[providerID] = mirror.producedByIdentityKeys[providerID]
                loaded.issuedRefreshOrders[providerID] = max(
                    loaded.issuedRefreshOrders[providerID, default: 0],
                    mirror.issuedRefreshOrders[providerID, default: 0]
                )
                loaded.storedRefreshOrders[providerID] = max(
                    loaded.storedRefreshOrders[providerID, default: 0],
                    mirror.storedRefreshOrders[providerID, default: 0]
                )
                loaded.storedQuotaOrders[providerID] = max(
                    loaded.storedQuotaOrders[providerID, default: 0],
                    mirror.storedQuotaOrders[providerID, default: 0]
                )
                loaded.storedHistoryOrders[providerID] = max(
                    loaded.storedHistoryOrders[providerID, default: 0],
                    mirror.storedHistoryOrders[providerID, default: 0]
                )
            }
        }
        let result = loaded
        memo.withLock { $0 = result }
        persistedBytes.withLock { $0 = currentBytes }
        return result
    }

    private func decodeStoredPayload(_ data: Data?) -> Payload {
        // No stored data is the legitimate first-launch / cleared-cache case — recover to empty
        // silently. Data present but undecodable is a real problem (post-upgrade schema drift, a
        // half-written blob, a manual `defaults` edit): fail loudly, then recover to empty. A silent
        // drop here empties ALL providers' caches at once and feeds the refresh storm. Mirrors the
        // loud `save` path above. Runs at most once per observed blob version (then memoized).
        guard let data else {
            return Payload(snapshots: [:], producedByIdentityKeys: [:])
        }
        do {
            metrics?.recordDecode()
            return try decoder.decode(Payload.self, from: data)
        } catch {
            AppLog.warn(.cache, "cache decode failed, dropping stored snapshots: \(error.localizedDescription)")
            return Payload(snapshots: [:], producedByIdentityKeys: [:])
        }
    }

    @discardableResult
    private func save(_ payload: Payload) -> Bool {
        // Deferred batch: mirror the mutation now, encode + write once at flush.
        if deferWrites.withLock({ $0.depth }) > 0 {
            memo.withLock { $0 = payload }
            return true
        }
        do {
            let data = try encoder.encode(payload)
            metrics?.recordWrite()
            userDefaults.set(data, forKey: storageKey)
            memo.withLock { $0 = payload }
            persistedBytes.withLock { $0 = data }
            return true
        } catch {
            AppLog.warn(.cache, "encode failed, snapshot not persisted: \(error.localizedDescription)")
            return false
        }
    }

    /// UserDefaults has no atomic read–modify–write operation. The app and `quotabar-cli` both store a
    /// whole-provider payload, so serialize their writes and merge from the newest blob under one
    /// kernel lock. A failed lock acquisition skips the write instead of risking another process's
    /// last-good snapshots.
    @discardableResult
    private func withPersistentStoreLock(_ body: () -> Void) -> Bool {
        Self.processStoreLock.lock()
        defer { Self.processStoreLock.unlock() }
        return PersistentStoreLock.withLock(body)
    }
}
