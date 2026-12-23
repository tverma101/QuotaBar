import Foundation

/// Runs inside the signed app executable (same entry pattern as `HeadlessDiagnosticCommand`),
/// before SwiftUI/AppKit starts, so the parent menu-bar app can delegate the heavy local
/// accounting folds to a short-lived child process. The child process's parse working set — the
/// JSONSerialization churn that interleaves fragmentation into the app's heap — dies with the
/// process instead of settling into the menu-bar app's footprint.
///
/// The child runs the requested providers' fold-only refresh in its requested narrow scope (no
/// live quota APIs, local corpora only), flushes pending cache writes, and emits the refreshed snapshots as
/// JSON on stdout. `--return-only` skips the child's own snapshot store: the calling store already
/// owns the refresh order, so only the parent publishes provider snapshots for delegated folds.
/// Shared scan/parse caches remain safe to write — cross-process safety there is carried by the
/// existing flock layers (`PersistentStoreLock`, `JSONLScanCacheWriter`).
///
/// The parent sets `QUOTABAR_IN_SCAN_WORKER=1` in the child's environment; the providers' fold
/// paths consult it and run their scanners in-process here rather than spawning another child.
public enum ScanWorkerCommand {
    static let schemaName = "quotabar.scan-worker.v1"
    /// A background pass spends most of its time paused, so its limits are longer. They only stop a
    /// stuck scan: every scan keeps what it has read and continues on the next pass.
    nonisolated static func batchProcessTimeout(paced: Bool) -> TimeInterval { paced ? 900 : 300 }
    /// Leave time to cancel the last fold, flush scan caches and encode completed results.
    private static func batchCollectionBudget(paced: Bool) -> Duration { .seconds(paced ? 840 : 260) }
    @MainActor
    static func providerTimeout(paced: Bool) -> TimeInterval {
        paced ? 300 : WidgetDataStore.defaultProviderRefreshTimeout
    }

    struct Options: Equatable, Sendable {
        struct InvalidArguments: LocalizedError {
            var errorDescription: String? {
                "Usage: QuotaBar --scan-worker --providers <id[,id...]> [--scope local-accounting|panel-accounting] [--paced] [--return-only] [--stream-results] [--skip-model-catalog-refresh]"
            }
        }
        var providerIDs: [String] = []
        var scope: ProviderRefreshContext.Scope = .panelAccounting
        var paced = false
        var returnOnly = false
        var streamResults = false
        var skipModelCatalogRefresh = false

        static func parse(_ arguments: [String]) throws -> Options {
            var options = Options()
            var index = 0
            while index < arguments.count {
                let argument = arguments[index]
                switch argument {
                case "--scan-worker":
                    break
                case "--paced":
                    options.paced = true
                case "--return-only":
                    options.returnOnly = true
                case "--stream-results":
                    options.streamResults = true
                case "--skip-model-catalog-refresh":
                    options.skipModelCatalogRefresh = true
                case "--providers":
                    index += 1
                    guard index < arguments.count else { throw InvalidArguments() }
                    let ids = arguments[index].split(separator: ",", omittingEmptySubsequences: false)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    guard !ids.isEmpty, ids.allSatisfy({ !$0.isEmpty }) else { throw InvalidArguments() }
                    var seen: Set<String> = []
                    options.providerIDs = ids.filter { seen.insert($0).inserted }
                case "--scope":
                    index += 1
                    guard index < arguments.count else { throw InvalidArguments() }
                    switch arguments[index] {
                    case "local-accounting": options.scope = .localAccounting
                    case "panel-accounting": options.scope = .panelAccounting
                    default: throw InvalidArguments()
                    }
                default:
                    throw InvalidArguments()
                }
                index += 1
            }
            guard !options.providerIDs.isEmpty, !options.streamResults || options.returnOnly
            else { throw InvalidArguments() }
            return options
        }
    }

    /// The one-shot result for the requested providers. Snapshot payloads are the same Codable
    /// format the snapshot cache persists, so no boundary type needs a second encoding.
    struct Response: Codable, Sendable {
        private enum CodingKeys: String, CodingKey { case schema, snapshots, errors, identityKeys }
        private struct ProviderKey: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init?(intValue: Int) { return nil }
            init(stringValue: String) { self.stringValue = stringValue }
        }

        var schema: String
        var snapshots: [String: ProviderSnapshot]
        var errors: [String: String]
        var identityKeys: [String: String]

        init(schema: String, snapshots: [String: ProviderSnapshot], errors: [String: String], identityKeys: [String: String]) {
            self.schema = schema
            self.snapshots = snapshots
            self.errors = errors
            self.identityKeys = identityKeys
        }

        init(from decoder: Decoder) throws {
            let envelope = try decoder.container(keyedBy: CodingKeys.self)
            schema = try envelope.decode(String.self, forKey: .schema)
            let members = try envelope.nestedContainer(keyedBy: ProviderKey.self, forKey: .snapshots)
            let failures = try envelope.nestedContainer(keyedBy: ProviderKey.self, forKey: .errors)
            let identities = try envelope.nestedContainer(keyedBy: ProviderKey.self, forKey: .identityKeys)
            snapshots = [:]
            errors = [:]
            identityKeys = [:]
            for key in members.allKeys {
                if let snapshot = try? members.decode(ProviderSnapshot.self, forKey: key),
                   snapshot.providerID == key.stringValue {
                    snapshots[key.stringValue] = snapshot
                } else {
                    errors[key.stringValue] = "The scan worker returned an unreadable or unsupported provider snapshot."
                }
            }
            for key in identities.allKeys {
                if let identity = try? identities.decode(String.self, forKey: key) {
                    identityKeys[key.stringValue] = identity
                } else {
                    errors[key.stringValue] = "The scan worker could not verify the provider account."
                }
            }
            for key in failures.allKeys {
                if let message = try? failures.decode(String.self, forKey: key) {
                    errors[key.stringValue] = message
                } else {
                    errors[key.stringValue] = "The scan worker reported an unsupported provider error."
                    identityKeys[key.stringValue] = nil
                }
            }
            for key in members.allKeys where snapshots[key.stringValue] == nil {
                identityKeys[key.stringValue] = nil
            }
        }
    }

    /// Process-wide flag set as soon as `ScanWorkerCommand.run` starts so even direct
    /// `--scan-worker` invocations (without `QUOTABAR_IN_SCAN_WORKER=1`) never spawn a nested
    /// scan-worker child process.
    private final class ActiveState: @unchecked Sendable {
        private let lock = NSLock()
        private var active = false

        var isActive: Bool {
            lock.lock()
            defer { lock.unlock() }
            return active
        }

        func markActive() {
            lock.lock()
            active = true
            lock.unlock()
        }
    }

    private static let activeState = ActiveState()
    static var isRunningInProcess: Bool { activeState.isActive }

    @MainActor
    public static func run(arguments: [String], defaultsDomain: String) async -> Int32 {
        activeState.markActive()
        ScanWorkerOrphanGuard.install()
        do {
            var options = try Options.parse(arguments)
            let batchDeadline: ContinuousClock.Instant? = options.returnOnly && options.providerIDs.count > 1
                ? .now + batchCollectionBudget(paced: options.paced)
                : nil
            let defaults = try HeadlessDiagnosticCommand.settingsDefaults(domain: defaultsDomain)
            let requestedProviderIDs = Set(options.providerIDs)
            let assembly = try await HeadlessProviderAssembly.assemble(
                defaults: defaults,
                settingsDomainName: defaultsDomain,
                // Force only the exact requested cards on top of saved enablement, never their
                // whole families: this child folds nothing else, and a family force would switch
                // on disabled Claude/Codex sibling cards in the catalog's OpenCode gateway
                // config, folding accounts the parent never asked for. Saved-enabled siblings
                // still count there as ordinary enabled dependencies.
                forceEnabledFamilies: [],
                forceEnabledProviderIDs: requestedProviderIDs,
                // This one-shot child folds only the requested cards: their identity probes
                // resolve now, and any other provider's credential read stays deferred instead
                // of being paid by every spawn.
                identityKeyProviderIDs: requestedProviderIDs
            )
            let knownIDs = Set(assembly.registry.providers.map(\.id))
            let unavailableIDs = options.providerIDs.filter { !knownIDs.contains($0) }
            options.providerIDs.removeAll { !knownIDs.contains($0) }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var outputError: (any Error)?
            let publish: ((Response) -> Void)? = options.streamResults ? { member in
                guard outputError == nil else { return }
                do { try writeResponse(member, encoder: encoder) }
                catch { outputError = error }
            } : nil
            var response: Response
            if options.returnOnly {
                response = await Self.collectUnpublishedSnapshots(
                    options: options,
                    providers: assembly.providers,
                    batchDeadline: batchDeadline,
                    defaultIdentityKey: { await assembly.providerIdentityKey(for: $0) },
                    publish: publish
                )
            } else {
                let cache = ProviderSnapshotCache(userDefaults: defaults, allowsPersistedFreshness: true)
                // Assembly deferred every per-provider identity probe: resolve only the cards this
                // child was asked to fold so a narrow batch pays only its own credential reads.
                var providerIdentityKeys = assembly.providerIdentityKeys
                for providerID in options.providerIDs {
                    // Antigravity history is machine-local; a fold cannot resolve the quota
                    // account. Stamp the unresolved sentinel rather than probing Keychain: the
                    // store treats a missing key as "no fence", so nil would leave a stale stamped
                    // entry unfenced while the sentinel keeps the read-side protection.
                    providerIdentityKeys[providerID] = providerID == "antigravity"
                        ? AntigravityAuthStore.unresolvedCacheIdentityKey
                        : await assembly.providerIdentityKey(for: providerID)
                }
                let enablement = ProviderEnablementStore(defaults: defaults)
                let dataStore = WidgetDataStore(
                    registry: assembly.registry,
                    providers: assembly.providers,
                    cache: cache,
                    defaults: defaults,
                    // Same exact-card selection as the catalog predicate above: requested cards
                    // run even when saved off, saved-on siblings remain ordinary dependencies,
                    // and unrequested disabled siblings stay off.
                    isProviderEnabled: { id in
                        HeadlessProviderAssembly.catalogIsEnabled(
                            id,
                            savedIsEnabled: enablement.isEnabled(id),
                            forcedFamilies: [],
                            forcedProviderIDs: requestedProviderIDs
                        )
                    },
                    providerIdentityKeys: providerIdentityKeys
                )
                // Fold-only scope: local corpora recompute, no live quota APIs. Closed-panel background
                // passes run paced: one scanner at a time on the background CPU budget. The model
                // catalog policy is carried over the process boundary so the worker preserves the
                // accounting scope's pricing semantics.
                await ProviderRefreshContext.$scope.withValue(options.scope) {
                    await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(options.paced) {
                        await ProviderRefreshContext.$skipModelCatalogRefresh.withValue(options.skipModelCatalogRefresh) {
                            for providerID in options.providerIDs {
                                _ = await dataStore.refresh(
                                    providerID: providerID,
                                    force: true,
                                    bypassSnapshotCache: true
                                )
                            }
                        }
                    }
                }
                response = Response(
                    schema: schemaName,
                    snapshots: options.providerIDs.reduce(into: [:]) { partial, id in
                        guard let snapshot = dataStore.snapshots[id] else { return }
                        // The standalone fold is explicitly history-only: even a snapshot stamped
                        // with the matching unresolved sentinel may carry quota a prior live
                        // request measured, so the response redacts it without touching disk.
                        partial[id] = id == "antigravity"
                            ? WidgetDataStore.snapshotByClearingQuotaState(snapshot)
                            : snapshot
                    },
                    errors: options.providerIDs.reduce(into: [:]) { partial, id in
                        if let error = dataStore.providerErrors[id] { partial[id] = error }
                    },
                    identityKeys: options.providerIDs.reduce(into: [:]) { partial, id in
                        // Antigravity's fold can never prove which Google account owns the cached
                        // quota, so the worker must not advertise one in either mode.
                        guard id != "antigravity" else { return }
                        if let key = providerIdentityKeys[id] { partial[id] = key }
                    }
                )
            }
            for providerID in unavailableIDs {
                response.errors[providerID] = "Unknown provider: \(providerID)"
            }
            if let outputError { throw outputError }
            // A one-shot process has no run loop to outlive the scan caches' debounced writes;
            // drain them before the results (and their cache inputs) are reported.
            await PersistentJSONLScanCaches.flushPendingWrites()
            // The engine revalidates pricing on detached threads (hourly catalog refresh and
            // unknown-model discovery) whose completion this short-lived process would otherwise
            // never survive: every worker could restart the same download and exit before it
            // lands. Skip this entirely for Swift-only workers (Freebuff / Muse), which never
            // initialize the Rust engine or touch Rust pricing.
            let swiftOnlyWorkerFamilies: Set<String> = ["freebuff", "muse"]
            let needsRustPricingJoin = options.providerIDs.contains {
                !swiftOnlyWorkerFamilies.contains(ProviderAccountID.family(of: $0))
            }
            if needsRustPricingJoin {
                _ = try? await RustEngine.pricingRefresh(
                    background: false,
                    maxSeconds: 30,
                    joinOnly: options.skipModelCatalogRefresh
                )
            }
            try writeResponse(response, encoder: encoder)
            return 0
        } catch {
            FileHandle.standardError.write(Data("quotabar: \(error.localizedDescription)\n".utf8))
            if error is Options.InvalidArguments { return 2 }
            return 4
        }
    }

    private static func writeResponse(_ response: Response, encoder: JSONEncoder) throws {
        var data = try encoder.encode(response)
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    /// The calling store already owns the refresh order. Do not open a second snapshot transaction
    /// in its child: that newer write would fence off the result the parent is waiting for.
    @MainActor
    static func collectUnpublishedSnapshots(
        options: Options,
        providers: [ProviderRuntime],
        defaultIdentityKeys: [String: String]
    ) async -> Response {
        await collectUnpublishedSnapshots(
            options: options,
            providers: providers,
            defaultIdentityKey: { defaultIdentityKeys[$0] }
        )
    }

    /// `defaultIdentityKey` resolves a provider's launch identity on demand: the fold usually
    /// reports its own observed identity first, so the credential probe behind the default is
    /// paid only when a provider finished without reporting one.
    @MainActor
    static func collectUnpublishedSnapshots(
        options: Options,
        providers: [ProviderRuntime],
        batchDeadline: ContinuousClock.Instant? = nil,
        defaultIdentityKey: (String) async -> String?,
        publish: ((Response) -> Void)? = nil
    ) async -> Response {
        let byID = Dictionary(uniqueKeysWithValues: providers.map { ($0.provider.id, $0) })
        var response = Response(schema: schemaName, snapshots: [:], errors: [:], identityKeys: [:])
        let orderedProviders = options.providerIDs.compactMap { byID[$0] }
        func isHeavy(_ provider: ProviderRuntime) -> Bool {
            WidgetDataStore.heavyLocalLogProviders.contains(ProviderAccountID.family(of: provider.provider.id))
                || WidgetDataStore.heavyLocalLogProviders.contains(provider.provider.id)
        }
        let light = orderedProviders.filter { !isHeavy($0) }
        let heavy = orderedProviders.filter { isHeavy($0) }
        // Cursor's history export waits for the remote CSV. Let local history publish first.
        let localHeavy = heavy.filter { $0.provider.id != "cursor" }
        let exportHeavy = heavy.filter { $0.provider.id == "cursor" }
        func record(_ result: (String, ProviderSnapshot?, String?)) async {
            let (id, snapshot, identity) = result
            var member = Response(schema: schemaName, snapshots: [:], errors: [:], identityKeys: [:])
            if let snapshot {
                member.snapshots[id] = snapshot
                // Antigravity history is machine-local; a fold cannot resolve the quota account.
                if id != "antigravity" {
                    if let identity {
                        member.identityKeys[id] = identity
                    } else {
                        member.identityKeys[id] = await defaultIdentityKey(id)
                    }
                }
            } else {
                member.errors[id] = "Accounting refresh timed out"
            }
            if let publish {
                publish(member)
            } else {
                response.snapshots[id] = member.snapshots[id]
                response.identityKeys[id] = member.identityKeys[id]
                response.errors[id] = member.errors[id]
            }
        }

        if options.paced {
            // Paced background passes inherit the engine batch's serialized light-member policy.
            // Running several scanners at once would multiply CPU use even when each one is small.
            for provider in light {
                guard !Task.isCancelled else { break }
                await record(await fold(provider, options: options, batchDeadline: batchDeadline))
            }
        } else {
            await withTaskGroup(of: (String, ProviderSnapshot?, String?).self) { group in
                for provider in light {
                    let work = FoldWork(provider: provider)
                    group.addTask { await work.run(options: options, batchDeadline: batchDeadline) }
                }
                for await result in group { await record(result) }
            }
        }
        for provider in localHeavy + exportHeavy {
            guard !Task.isCancelled else { break }
            await record(await fold(provider, options: options, batchDeadline: batchDeadline))
        }
        return response
    }

    @MainActor
    private final class FoldWork {
        let provider: ProviderRuntime

        init(provider: ProviderRuntime) {
            self.provider = provider
        }

        func run(
            options: Options,
            batchDeadline: ContinuousClock.Instant?
        ) async -> (String, ProviderSnapshot?, String?) {
            await ScanWorkerCommand.fold(provider, options: options, batchDeadline: batchDeadline)
        }
    }

    @MainActor
    private static func fold(
        _ provider: ProviderRuntime,
        options: Options,
        batchDeadline: ContinuousClock.Instant?
    ) async -> (String, ProviderSnapshot?, String?) {
        let perProviderLimit = providerTimeout(paced: options.paced)
        let timeout: TimeInterval
        if let batchDeadline {
            let budget = ContinuousClock.now.duration(to: batchDeadline)
            guard budget > .zero else { return (provider.provider.id, nil, nil) }
            let parts = budget.components
            timeout = min(perProviderLimit, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        } else {
            timeout = perProviderLimit
        }
        let identity = ProviderCacheIdentityResult()
        let snapshot = await ProviderRefreshContext.$scope.withValue(options.scope) {
            await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(options.paced) {
                await ProviderRefreshContext.$cacheIdentityResult.withValue(identity) {
                    // The parent serializes its catalog policy explicitly; the child preserves the
                    // accounting scope's pricing semantics across the process boundary.
                    await ProviderRefreshContext.$skipModelCatalogRefresh.withValue(options.skipModelCatalogRefresh) {
                        await ProviderRefreshDeadline.snapshot(
                            from: provider, timeout: timeout
                        )
                    }
                }
            }
        }
        return (provider.provider.id, snapshot, identity.value)
    }
}
