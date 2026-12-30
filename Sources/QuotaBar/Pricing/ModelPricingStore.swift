import Foundation

/// Owns the app's model pricing data: bundled snapshots for offline first launch, on-disk caches in
/// Application Support, and hourly refreshes from the live feeds (OpenRouter, LiteLLM, models.dev,
/// and the QuotaBar pricing supplement on gh-pages). `current()` never blocks on the network — it serves
/// the freshest data on hand and revalidates in the background (stale-while-revalidate).
actor ModelPricingStore {
    static let shared = ModelPricingStore(
        remoteRefresh: { await ModelPricingStore.refreshViaRustEngine() },
        remoteDiscover: { names in await ModelPricingStore.discoverViaRustEngine(names: names) }
    )

    /// Refetch a source this long after its last success.
    private static let refreshInterval: TimeInterval = 60 * 60
    /// Retry a failed source after this long (keeps failure logs from repeating every provider pass).
    private static let failureRetryInterval: TimeInterval = 30 * 60
    /// OpenRouter accepts up to 1,000 models per page. Keep paging bounded if its pagination metadata
    /// becomes malformed or the endpoint unexpectedly reports an extreme model count.
    private static let openRouterPageLimit = 1_000
    private static let openRouterMaximumPages = 64

    enum SourceID: String, CaseIterable, Codable, Sendable {
        case openRouter = "openrouter"
        case litellm
        case modelsDev = "models_dev"
        case supplement
    }

    struct SourceState: Codable {
        var etag: String?
        var fetchedAt: Date?
        var failedAt: Date?
    }

    private let http: any HTTPClient
    private let cacheDirectory: URL
    /// When set, due catalogue refreshes run through this owner (the Rust pricing store in the
    /// app) and the shared disk cache is reloaded afterwards instead of fetching every feed again.
    private let remoteRefresh: (@Sendable () async -> Bool)?
    /// When set, unknown-model OpenRouter discovery runs through the same owner instead of a
    /// second Swift network download and state-file write.
    let remoteDiscover: (@Sendable (Set<String>) async -> Bool)?
    // `now`, `sourceURLs`, `loaded`, `pricing`, `refreshTask`, and the `loadIfNeeded`/`rebuildPricing`/
    // `fetch`/`cacheExists` helpers are internal rather than private because
    // `ModelPricingStore+Discovery.swift` is a separate file and Swift `private` is file-scoped.
    let now: @Sendable () -> Date
    let sourceURLs: [SourceID: URL]
    private let bundledData: @Sendable (String) -> Data?

    var loaded = false
    var pricing: ModelPricing = .empty
    var sourceStates: [SourceID: SourceState] = [:]
    var refreshTask: Task<Void, Never>?
    /// OpenRouter route-check state. The behavior lives in `ModelPricingStore+Discovery.swift`; an
    /// extension cannot add stored properties, so the actor owns the fields.
    let unresolvedSink = UnresolvedModelSink()
    /// Distinct names lacking an exact OpenRouter route, awaiting one coalesced catalog revalidation.
    /// Names are only a local hint that the public catalog may be stale; nothing is transmitted.
    var pendingUnknownModels: Set<String> = []
    /// Name -> earliest time a discovery round may attempt a fetch for it again.
    var unresolvedBackoff: [String: Date] = [:]
    /// Consecutive discovery attempts without an exact OpenRouter rate; drives the give-up cap in
    /// `backoff`.
    var unresolvedMissStreaks: [String: Int] = [:]
    var unresolvedDiscoveryTask: Task<Void, Never>?
    var unresolvedFlushTask: Task<Void, Never>?
    /// Bumped on every OpenRouter fetch attempt, so a discovery round can tell whether the hourly
    /// refresh it waited on already revalidated that source.
    var openRouterAttemptCount = 0
    var lastOpenRouterAttemptAt: Date?

    init(
        http: any HTTPClient = URLSessionHTTPClient(),
        cacheDirectory: URL? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        sourceURLs: [SourceID: URL] = ModelPricingStore.defaultSourceURLs,
        bundledData: @escaping @Sendable (String) -> Data? = ModelPricingStore.bundledResourceData,
        remoteRefresh: (@Sendable () async -> Bool)? = nil,
        remoteDiscover: (@Sendable (Set<String>) async -> Bool)? = nil
    ) {
        self.http = http
        self.cacheDirectory = cacheDirectory ?? Self.defaultCacheDirectory
        self.remoteRefresh = remoteRefresh
        self.remoteDiscover = remoteDiscover
        self.now = now
        self.sourceURLs = sourceURLs
        self.bundledData = bundledData
        unresolvedSink.setHandler { [weak self] in
            Task { await self?.runUnresolvedDiscoveryIfNeeded() }
        }
    }

    static let defaultSourceURLs: [SourceID: URL] = [
        .openRouter: URL(string: "https://openrouter.ai/api/v1/models")!,
        .litellm: URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!,
        .modelsDev: URL(string: "https://models.dev/api.json")!,
        .supplement: URL(string: "https://robinebers.github.io/openusage/pricing_supplement.json")!
    ]

    private static var defaultCacheDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuotaBar/pricing", isDirectory: true)
    }

    private static func bundledResourceData(_ resourceName: String) -> Data? {
        guard let url = Bundle.openUsageResources.url(forResource: resourceName, withExtension: "json") else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    /// Production owner of catalogue downloads: the Rust engine shares the same cache directory
    /// and `state.json` and feeds every Rust provider, so refreshing it here avoids a second set of
    /// four feed requests from the Swift store.
    private static func refreshViaRustEngine() async -> Bool {
        do {
            let status = try await RustEngine.pricingRefresh(background: false, maxSeconds: 30)
            return status["loaded"] as? Bool ?? false
        } catch {
            AppLog.warn("pricing", "Rust pricing refresh unavailable, keeping cached data: \(error.localizedDescription)")
            return false
        }
    }

    private static func discoverViaRustEngine(names: Set<String>) async -> Bool {
        do {
            let status = try await RustEngine.pricingReportUnknown(
                names: Array(names).sorted(),
                maxSeconds: 30
            )
            return status["loaded"] as? Bool ?? false
        } catch {
            AppLog.warn("pricing", "Rust pricing discovery unavailable, keeping cached data: \(error.localizedDescription)")
            return false
        }
    }

    /// Test seams: confirm the production shared store is wired to the single Rust refresher.
    func usesRemoteRefreshForTesting() -> Bool {
        remoteRefresh != nil
    }

    func usesRemoteDiscoveryForTesting() -> Bool {
        remoteDiscover != nil
    }

    /// The pricing snapshot to use for a scan/parse pass. Kicks a background refresh when any
    /// source is due; the refreshed data is picked up by the next call.
    func current() -> ModelPricing {
        loadIfNeeded()
        if refreshTask == nil, unresolvedDiscoveryTask == nil,
           SourceID.allCases.contains(where: { sourceURLs[$0] != nil && isDue($0) }) {
            let catalogsPresent = SourceID.allCases.allSatisfy { source in
                sourceURLs[source] == nil || cacheExists(source)
            }
            let skip = ProviderRefreshContext.skipModelCatalogRefresh && catalogsPresent
            if !skip {
                refreshTask = Task { await self.refreshDueSources() }
            }
        }
        scheduleUnresolvedDiscoveryIfQueued()
        return pricing
    }

    /// Runs any due fetches to completion — for tests and deterministic refresh points.
    func refreshNow() async {
        loadIfNeeded()
        if let unresolvedDiscoveryTask { await unresolvedDiscoveryTask.value }
        if refreshTask == nil {
            refreshTask = Task { await self.refreshDueSources() }
        }
        await refreshTask?.value
    }

    /// Drops model pricing memo entries and lazy fuzzy matching indices to relieve memory footprint.
    func clearCaches() {
        pricing.clearCaches()
    }

    // MARK: - Initial load (bundled + disk cache)

    func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        sourceStates = readSourceStates()
        if remoteDiscover != nil { unresolvedMissStreaks = readRemoteDiscoveryMisses() }
        rebuildPricing()
    }

    func rebuildPricing() {
        pricing = ModelPricing(
            supplement: loadSupplement(),
            primary: loadCatalog(.litellm, parse: PricingCatalogCodecs.catalogFromCompact),
            secondary: loadCatalog(.modelsDev, parse: PricingCatalogCodecs.catalogFromCompact),
            openRouter: loadCatalog(.openRouter, parse: PricingCatalogCodecs.catalogFromCompact),
            onOpenRouterRecheckModel: { [weak self] name in self?.unresolvedSink.record(name) }
        )
        // A fresh snapshot can report fallback-priced names again. Preserve their miss streaks so
        // unrelated hourly catalogue rebuilds cannot keep a model in discovery forever; an exact
        // OpenRouter route clears its own streak and pending work.
        pruneCompletedOpenRouterChecks()
    }

    /// Merged supplement: bundled is the base (ships new pins like mimo-v2.5), cached overlays
    /// on top per-key so a fresher feed still wins where it has data, but bundled-only models are
    /// never lost. The `updated_at` still gates which file is *considered* newer for expiry
    /// diagnostics, but freshness never hides a newly shipped model. This fixes the cached-with-
    /// datetime vs bundled date-only lexicographic trap (e.g. \"2026-08-19T10:51:18Z\" > \"2026-08-19\"
    /// shadowed the 13 new pins in the 2026-08-19 bundled file).
    private func loadSupplement() -> PricingSupplement {
        let cached = decodedCachedSupplement()
        let bundled = decodedBundledSupplement()
        switch (cached, bundled) {
        case (let cached?, let bundled?):
            // Prefer merged result: bundled base + cached overlay. For the `updatedAt` diagnostic,
            // keep the newer timestamp, but never drop bundled pricing keys that cached lacks.
            let merged = bundled.merging(cached)
            // If bundled is strictly newer (parsed as Date, not lex), still prefer bundled's
            // structure; otherwise the merged view is the most complete.
            if Self.isNewer(bundled.updatedAt, than: cached.updatedAt) {
                // Bundled is newer — but still overlay any cached keys that bundled doesn't have
                // (feedback-loop: cached could have hotfixes not yet in the bundle). Merge both ways
                // and let bundled win on conflicts.
                return cached.merging(bundled)
            }
            if Self.isNewer(cached.updatedAt, than: bundled.updatedAt),
               cached.retiredAliasPatternsAreAuthoritative {
                // A complete newer feed may intentionally restore an alias alongside an empty
                // retirement set. Keep bundled pricing-key tombstones, but let that complete alias
                // catalogue supersede the bundle's alias retirements.
                return merged.preservingRetirements(from: bundled, preserveAliasPatterns: false)
            }
            // A newer cache can still predate an explicit retirement in the bundle. Keep those
            // tombstones authoritative so stale shared keys cannot leak Cursor-only prices back
            // into provider-wide resolution.
            return merged.preservingRetirements(from: bundled)
        case (let cached?, nil):
            return cached
        case (nil, let bundled?):
            return bundled
        case (nil, nil):
            return PricingSupplement()
        }
    }

    /// Parsed-date comparison (handles both \"YYYY-MM-DD\" and \"YYYY-MM-DDTHH:MM:SSZ\").
    /// Falls back to lexicographic only when parsing fails. A missing date counts as oldest.
    private static func isNewer(_ lhs: String?, than rhs: String?) -> Bool {
        guard let lhs else { return false }
        guard let rhs else { return true }
        func normalizedDate(_ s: String) -> Date? {
            if let d = OpenUsageISO8601.date(from: s) { return d }
            // Bare date like \"2026-08-19\" — treat as midnight UTC.
            if s.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
                return OpenUsageISO8601.date(from: s + "T00:00:00Z")
            }
            return nil
        }
        if let lhsDate = normalizedDate(lhs),
           let rhsDate = normalizedDate(rhs) {
            return lhsDate > rhsDate
        }
        // Fallback for non-ISO shapes (should not happen) — lex order as last resort.
        return lhs > rhs
    }

    private func decodedCachedSupplement() -> PricingSupplement? {
        guard let data = readCache(.supplement) else { return nil }
        do {
            return try PricingSupplement.decode(from: data)
        } catch {
            AppLog.warn("pricing", "cached supplement unreadable, using bundled: \(error.localizedDescription)")
            return nil
        }
    }

    private func decodedBundledSupplement() -> PricingSupplement? {
        guard let data = bundledData("pricing_supplement") else {
            AppLog.error("pricing", "bundled pricing_supplement.json missing")
            return nil
        }
        do {
            return try PricingSupplement.decode(from: data)
        } catch {
            AppLog.error("pricing", "bundled pricing_supplement.json unreadable: \(error.localizedDescription)")
            return nil
        }
    }

    /// Keep entries found in either source, but let the newer snapshot/cache win on conflicts. Old
    /// cache-only entries remain available if the live feed drops a model.
    private func loadCatalog(_ source: SourceID, parse: (Data) throws -> PricingCatalog) -> PricingCatalog {
        var catalog = PricingCatalog()
        let resourceName: String?
        switch source {
        case .openRouter:
            resourceName = nil
        case .litellm:
            resourceName = "pricing_litellm_snapshot"
        case .modelsDev:
            resourceName = "pricing_models_dev_snapshot"
        case .supplement:
            resourceName = nil
        }
        if let resourceName {
            if let bundled = bundledData(resourceName) {
                do {
                    catalog = try PricingCatalogCodecs.catalogFromCompact(bundled)
                } catch {
                    AppLog.error("pricing", "bundled \(resourceName).json unreadable: \(error.localizedDescription)")
                }
            } else {
                AppLog.error("pricing", "bundled \(resourceName).json missing")
            }
        }
        if let cached = readCache(source) {
            do {
                catalog = Self.mergeCatalog(catalog, try parse(cached))
            } catch {
                let fallback = source == .openRouter ? "using other pricing sources" : "using bundled snapshot"
                AppLog.warn("pricing", "cached \(source.rawValue) catalog unreadable, \(fallback): \(error.localizedDescription)")
            }
        }
        return catalog
    }

    /// Older app versions wrote compact cache catalogs without `retrieved_at`; a dated bundle is
    /// therefore newer than those caches. When both timestamps are absent, preserve cached priority.
    private static func mergeCatalog(_ bundled: PricingCatalog, _ cached: PricingCatalog) -> PricingCatalog {
        if bundled.retrievedAt == nil && cached.retrievedAt == nil {
            return bundled.merging(cached)
        }
        if isNewer(cached.retrievedAt, than: bundled.retrievedAt) {
            return bundled.merging(cached)
        }
        return cached.merging(bundled)
    }

    // MARK: - Refresh

    private func isDue(_ source: SourceID) -> Bool {
        let state = sourceStates[source] ?? SourceState()
        // The state file outlives launches, so a stamp written while the clock was set forward can
        // sit in the future. A negative elapsed time must mean "expired", not "fresh forever", or
        // pricing never refreshes again until the wall clock catches up.
        if let failedAt = state.failedAt {
            let elapsed = now().timeIntervalSince(failedAt)
            if elapsed >= 0, elapsed < Self.failureRetryInterval { return false }
        }
        guard let fetchedAt = state.fetchedAt else { return true }
        let elapsed = now().timeIntervalSince(fetchedAt)
        return elapsed < 0 || elapsed >= Self.refreshInterval
    }

    private func refreshDueSources() async {
        defer { refreshTask = nil }
        let dueSources = SourceID.allCases.filter { isDue($0) }
        guard !dueSources.isEmpty else { return }
        if let remoteRefresh {
            let refreshed = await remoteRefresh()
            sourceStates = readSourceStates()
            if remoteDiscover != nil { unresolvedMissStreaks = readRemoteDiscoveryMisses() }
            rebuildPricing()
            // The Rust refresh may have just fetched OpenRouter; keep the discovery floor so an
            // unknown-model check does not immediately repeat that request from Swift.
            lastOpenRouterAttemptAt = now()
            if refreshed {
                AppLog.info("pricing", "pricing cache reloaded from Rust engine (\(pricing.openRouter.entries.count) OpenRouter, \(pricing.primary.entries.count) LiteLLM, \(pricing.secondary.entries.count) models.dev, \(pricing.supplement.pricing.count) supplement models)")
            }
            return
        }
        var changed = false
        for source in dueSources where sourceURLs[source] != nil {
            if await fetch(source) {
                changed = true
            }
        }
        if changed {
            rebuildPricing()
            AppLog.info("pricing", "pricing refreshed (\(pricing.openRouter.entries.count) OpenRouter, \(pricing.primary.entries.count) LiteLLM, \(pricing.secondary.entries.count) models.dev, \(pricing.supplement.pricing.count) supplement models)")
        }
        writeSourceStates()
    }

    /// Fetches one source and updates its cache file. Returns true when new data was stored.
    func fetch(_ source: SourceID) async -> Bool {
        guard let url = sourceURLs[source] else { return false }
        if source == .openRouter {
            return await fetchOpenRouterCatalog(from: url)
        }

        var state = sourceStates[source] ?? SourceState()
        var request = HTTPRequest(method: "GET", url: url, timeout: 30)
        if let etag = state.etag {
            request.headers["If-None-Match"] = etag
        }
        do {
            let response = try await http.send(request)
            switch response.statusCode {
            case 200:
                let fetchedAt = now()
                let cacheData = try validatedCacheData(
                    source,
                    body: response.body,
                    retrievedAt: OpenUsageISO8601.string(from: fetchedAt)
                )
                try writeCache(source, data: cacheData)
                state.etag = response.header("etag")
                state.fetchedAt = fetchedAt
                state.failedAt = nil
                sourceStates[source] = state
                return true
            case 304:
                state.fetchedAt = now()
                state.failedAt = nil
                sourceStates[source] = state
                return false
            default:
                throw PricingFetchError.httpStatus(response.statusCode)
            }
        } catch {
            state.failedAt = now()
            sourceStates[source] = state
            AppLog.warn("pricing", "\(source.rawValue) refresh failed, keeping cached data: \(error.localizedDescription)")
            return false
        }
    }

    /// Fetches every page before writing a new OpenRouter snapshot. A partial page sequence never
    /// replaces a previously complete catalog. The public response is small, and OpenRouter currently
    /// does not return an ETag, so requests are unconditional to keep later pages current as well.
    private func fetchOpenRouterCatalog(from baseURL: URL) async -> Bool {
        var state = sourceStates[.openRouter] ?? SourceState()
        openRouterAttemptCount += 1
        lastOpenRouterAttemptAt = now()

        do {
            var allModels: [[String: Any]] = []
            var expectedTotalCount: Int?
            var offset = 0
            var complete = false

            for pageIndex in 0..<Self.openRouterMaximumPages {
                let url = try openRouterPageURL(baseURL, offset: offset)
                let response = try await http.send(HTTPRequest(method: "GET", url: url, timeout: 30))
                if response.statusCode == 304, pageIndex == 0 {
                    state.fetchedAt = now()
                    state.failedAt = nil
                    sourceStates[.openRouter] = state
                    return false
                }
                guard response.statusCode == 200 else {
                    throw PricingFetchError.httpStatus(response.statusCode)
                }

                let page = try PricingCatalogCodecs.openRouterCatalogPage(from: response.body)
                guard page.models.count <= Self.openRouterPageLimit,
                      page.totalCount >= allModels.count + page.models.count,
                      expectedTotalCount == nil || expectedTotalCount == page.totalCount else {
                    throw PricingCodecError.incompleteModelList
                }
                expectedTotalCount = page.totalCount
                allModels.append(contentsOf: page.models)

                if allModels.count == page.totalCount {
                    guard page.nextOffset == nil else { throw PricingCodecError.incompleteModelList }
                    complete = true
                    break
                }

                guard allModels.count < page.totalCount,
                      let nextOffset = page.nextOffset,
                      nextOffset == offset + page.models.count,
                      nextOffset > offset else {
                    throw PricingCodecError.incompleteModelList
                }
                offset = nextOffset
            }

            guard complete, let expectedTotalCount, allModels.count == expectedTotalCount else {
                throw PricingCodecError.incompleteModelList
            }
            let completeFeed: [String: Any] = [
                "data": allModels,
                "total_count": expectedTotalCount,
                "links": ["next": NSNull()]
            ]
            let body = try JSONSerialization.data(withJSONObject: completeFeed)
            let fetchedAt = now()
            let cacheData = try validatedCacheData(
                .openRouter,
                body: body,
                retrievedAt: OpenUsageISO8601.string(from: fetchedAt)
            )
            try writeCache(.openRouter, data: cacheData)
            state.etag = nil
            state.fetchedAt = fetchedAt
            state.failedAt = nil
            sourceStates[.openRouter] = state
            return true
        } catch {
            state.failedAt = now()
            sourceStates[.openRouter] = state
            AppLog.warn("pricing", "openrouter refresh failed, keeping cached data: \(error.localizedDescription)")
            return false
        }
    }

    private func openRouterPageURL(_ baseURL: URL, offset: Int) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw PricingCodecError.incompleteModelList
        }
        var queryItems = components.queryItems ?? []
        queryItems.removeAll { $0.name == "limit" || $0.name == "offset" }
        queryItems.append(URLQueryItem(name: "limit", value: String(Self.openRouterPageLimit)))
        queryItems.append(URLQueryItem(name: "offset", value: String(offset)))
        components.queryItems = queryItems
        guard let url = components.url else { throw PricingCodecError.incompleteModelList }
        return url
    }

    /// Parses the fetched body (throwing on garbage so it never replaces a good cache) and returns
    /// the bytes to persist — compacted for the big catalogs, verbatim for the supplement.
    private func validatedCacheData(_ source: SourceID, body: Data, retrievedAt: String) throws -> Data {
        switch source {
        case .litellm:
            var catalog = try PricingCatalogCodecs.catalogFromLiteLLM(body)
            catalog.retrievedAt = retrievedAt
            return try PricingCatalogCodecs.compactData(from: catalog)
        case .modelsDev:
            var catalog = try PricingCatalogCodecs.catalogFromModelsDev(body)
            catalog.retrievedAt = retrievedAt
            return try PricingCatalogCodecs.compactData(from: catalog)
        case .openRouter:
            var catalog = try PricingCatalogCodecs.catalogFromOpenRouter(body)
            catalog.retrievedAt = retrievedAt
            return try PricingCatalogCodecs.compactData(from: catalog)
        case .supplement:
            _ = try PricingSupplement.decode(from: body)
            return body
        }
    }

    // MARK: - Disk cache

    private func cacheFile(_ source: SourceID) -> URL {
        cacheDirectory.appendingPathComponent("\(source.rawValue).json")
    }

    private var stateFile: URL {
        cacheDirectory.appendingPathComponent("state.json")
    }

    func cacheExists(_ source: SourceID) -> Bool {
        FileManager.default.fileExists(atPath: cacheFile(source).path)
    }

    /// True while `source` is inside its post-failure cool-off. Discovery honors this too, so a
    /// source that is down backs off for the full retry interval instead of being re-attempted by
    /// an unknown-model round.
    func failureRetryBlocked(_ source: SourceID) -> Bool {
        guard let failedAt = sourceStates[source]?.failedAt else { return false }
        let elapsed = now().timeIntervalSince(failedAt)
        return elapsed >= 0 && elapsed < Self.failureRetryInterval
    }

    private func readCache(_ source: SourceID) -> Data? {
        try? Data(contentsOf: cacheFile(source))
    }

    private func writeCache(_ source: SourceID, data: Data) throws {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try data.write(to: cacheFile(source), options: .atomic)
    }

    func readSourceStates() -> [SourceID: SourceState] {
        guard let data = try? Data(contentsOf: stateFile),
              let states = try? JSONDecoder().decode([SourceID: SourceState].self, from: data) else {
            return [:]
        }
        return states
    }

    /// Rust owns persisted miss accounting in production. Reading its atomically written file
    /// avoids guessing whether a remote call actually attempted OpenRouter (it may be rate-limited,
    /// cancelled, or join another process).
    func readRemoteDiscoveryMisses() -> [String: Int] {
        let file = cacheDirectory.appendingPathComponent("discovery_misses.json")
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [:] }
        defer { try? handle.close() }
        // Rust bounds this to 128 names of at most 200 UTF-8 bytes each; even escaped JSON fits.
        let limit = 256 * 1024
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              let misses = try? JSONDecoder().decode([String: Int].self, from: data),
              misses.count <= Self.maxTrackedUnknownModels * 2 else { return [:] }
        return misses.filter { name, count in
            name.utf8.count <= 200 && count > 0 && count <= Self.maxDiscoveryMissStreak
        }
    }

    func writeSourceStates() {
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(sourceStates)
            try data.write(to: stateFile, options: .atomic)
        } catch {
            AppLog.warn("pricing", "could not persist pricing fetch state: \(error.localizedDescription)")
        }
    }
}

private enum PricingFetchError: Error, LocalizedError {
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .httpStatus(let code): return "HTTP \(code)"
        }
    }
}
