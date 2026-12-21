import Foundation

struct ScanWorkerFoldError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

private struct ScanWorkerSchemaError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

/// Spawns the app's own executable as a short-lived scan-worker child (see `ScanWorkerCommand`)
/// for a provider's fold-only refresh, so the JSONL parse churn settles into the child's heap —
/// which dies with the process — instead of the menu-bar app's.
///
/// A worker that cannot spawn can fall back to the in-process scan. Unsupported responses
/// and worker timeouts surface as provider errors, keeping the last good history without
/// repeating an expensive scan. A batched fold pays account discovery and startup once.
/// `QUOTABAR_DISABLE_SCAN_WORKER=1` turns the worker off entirely.
/// Manual credential-interactive folds stay in-process because their one-dialog Keychain
/// allowance belongs to the process that handles the manual action.
///
/// The child stops collecting before its deadline so completed providers can publish.
///
/// The child and anything it starts share one CPU budget, enforced from this side (`ScanCPUGovernor`).
@MainActor
final class ScanWorkerClient {
    static let shared = ScanWorkerClient()

    private let runner: any ProcessRunning
    /// Slightly below the provider refresh deadline so the client can still report a timeout
    /// snapshot before the store's own deadline machinery fires.
    private let timeout: TimeInterval
    /// Test hook: overrides the bundle-derived worker executable (nil = derive from the bundle).
    private let executableURLOverride: URL?
    private var lastSpawnFailureLogAt: Date?

    init(
        runner: any ProcessRunning = SystemProcessRunner(),
        timeout: TimeInterval = 110,
        executableURLOverride: URL? = nil
    ) {
        self.runner = runner
        self.timeout = timeout
        self.executableURLOverride = executableURLOverride
    }

    /// The child runs only when this process is the installed app bundle: the worker entry point
    /// lives in the signed app executable (for its Keychain identity), and tests plus bare
    /// `swift run` binaries have no such bundle to spawn.
    private var workerExecutableURL: URL? {
        guard !ScanWorkerCommand.isRunningInProcess else { return nil }
        guard ProcessInfo.processInfo.environment["QUOTABAR_IN_SCAN_WORKER"] == nil else { return nil }
        guard ProcessInfo.processInfo.environment["QUOTABAR_DISABLE_SCAN_WORKER"] == nil else { return nil }
        // A visible retry owns a process-local manual action ID and one shared Keychain-dialog
        // budget. Those objects cannot cross the process boundary, so an interactive fold stays
        // in-process rather than silently losing its credential prompt or opening a second one.
        guard !ProviderRefreshContext.isManual, ProviderRefreshContext.credentialInteractionGate == nil else { return nil }
        if let executableURLOverride { return executableURLOverride }
        guard Bundle.main.bundleURL.pathExtension == "app",
              let executableURL = Bundle.main.executableURL
        else { return nil }
        return executableURL
    }

    var isAvailable: Bool { workerExecutableURL != nil }

    /// Every scan process is limited from here, whichever scanners run inside it.
    private func limitedRunner(paced: Bool) -> any ProcessRunning {
        runner.limited(to: paced ? .background : .interactive)
    }

    nonisolated private static func childEnvironment(providerIDs: [String]) -> [String: String] {
        var overrides = ["QUOTABAR_IN_SCAN_WORKER": "1"]
        if providerIDs == ["muse"] {
            overrides.merge(MuseHistoryEnvironment.workerOverrides(from: QuotaBarEnvironmentReader())) { _, inherited in
                inherited
            }
        }
        return overrides
    }

    /// Run the provider's fold-only refresh in a child. Returns the child's snapshot on success,
    /// an error snapshot when the child reported a refresh failure (the caller surfaces it like
    /// any failed refresh — no rescan), or the fallback snapshot's result when the worker is
    /// unavailable or failed benignly.
    func foldOnlySnapshot(
        provider: Provider,
        inProcessFallback: @MainActor () async -> ProviderSnapshot
    ) async -> ProviderSnapshot {
        guard let executableURL = workerExecutableURL, !Task.isCancelled else {
            return await inProcessFallback()
        }
        let scope = ProviderRefreshContext.scope
        let paced = ProviderRefreshContext.usesBackgroundAccountingBudget
        let scopeArgument: String
        switch scope {
        case .localAccounting: scopeArgument = "local-accounting"
        case .panelAccounting: scopeArgument = "panel-accounting"
        default:
            // Only fold-only scopes delegate; meter and full scopes keep their in-process paths.
            return await inProcessFallback()
        }
        let arguments = [
            "--scan-worker",
            "--providers", provider.id,
            "--scope", scopeArgument,
            "--return-only",
        ] + (paced ? ["--paced"] : [])
          + (ProviderRefreshContext.skipModelCatalogRefresh ? ["--skip-model-catalog-refresh"] : [])
        do {
            // The runner blocks its calling thread for the child's whole lifetime; keep that wait
            // off the main actor (see `loadOffMainActor`).
            let runner = limitedRunner(paced: paced)
            let result = try await loadOffMainActor { [timeout] in
                try runner.run(
                    executable: executableURL.path,
                    arguments: arguments,
                    // Merged over the inherited environment by the runner; the flag makes the
                    // child's own fold paths run their scanners in-process.
                    environment: Self.childEnvironment(providerIDs: [provider.id]),
                    timeout: timeout
                )
            }
            guard result.succeeded, !result.stdout.isEmpty else {
                // The child's last stderr line is diagnostic detail for the log only; the card
                // shows the same short retry wording as an in-process engine failure.
                let detail = result.stderr.split(separator: "\n").last
                    .map(String.init) ?? "scan worker exited with status \(result.exitCode)"
                AppLog.warn(.refresh, "scan worker failed for \(provider.id): \(detail)")
                return ProviderSnapshot.error(
                    provider: provider,
                    error: ScanWorkerFoldError(
                        message: "QuotaBar couldn't refresh \(provider.displayName). Try again later."
                    ),
                    clearsPriorMenuBarQuotaState: false
                )
            }
            let response = try await loadOffMainActor { try Self.decodeResponse(Data(result.stdout.utf8)) }
            try Task.checkCancellation()
            if let identityKey = response.identityKeys[provider.id] {
                ProviderRefreshContext.cacheIdentityResult?.set(identityKey)
            }
            if let error = response.errors[provider.id] {
                // Fold-only failures never clear quota state: the store's merge recovers the meters
                // from the prior snapshot, exactly like an in-process fold failure.
                return ProviderSnapshot.error(
                    provider: provider,
                    error: ScanWorkerFoldError(message: error),
                    clearsPriorMenuBarQuotaState: false
                )
            }
            if let snapshot = response.snapshots[provider.id] {
                if snapshot.errorCategory == .cancelled {
                    // The child asked to skip (e.g. an account inventory it cannot resolve). The
                    // in-process path re-checks the same conditions, so a rare divergence costs one
                    // heavy pass instead of stalling the provider's history.
                    AppLog.info(.refresh, "scan worker skipped \(provider.id); folding in-process")
                    return await inProcessFallback()
                }
                return snapshot
            }
            AppLog.warn(.refresh, "scan worker returned no snapshot for \(provider.id)")
            return await inProcessFallback()
        } catch ProcessRunnerError.timedOut {
            AppLog.warn(.refresh, "scan worker timed out for \(provider.id) after \(Int(timeout))s")
            return ProviderSnapshot.error(
                provider: provider,
                error: ScanWorkerFoldError(message: "Refresh timed out after \(Int(timeout))s"),
                clearsPriorMenuBarQuotaState: false
            )
        } catch let error as ScanWorkerSchemaError {
            AppLog.warn(.refresh, "Unreadable scan worker response for \(provider.id): \(error.localizedDescription)")
            return Self.badResponse(for: provider)
        } catch {
            guard !Task.isCancelled else { return await inProcessFallback() }
            logSpawnFailureOnce(providerID: provider.id, message: error.localizedDescription)
            return await inProcessFallback()
        }
    }

    /// The outcome of delegating a whole fold batch to one child. `snapshots` contains one entry
    /// per provider that produced a usable answer (including child-reported failures, which come
    /// back as error snapshots — exactly like single-provider folds); providers absent from the
    /// map — and absent from `errors` — must fall back to the in-process fold.
    struct FoldBatchResult {
        var snapshots: [String: ProviderSnapshot] = [:]
        var identityKeys: [String: String] = [:]
    }

    /// Fold every requested provider in ONE child process. Used by the accounting pass so account
    /// discovery, the login shell, Keychain metadata queries, and process startup are paid once
    /// per pass instead of once per provider. Spawn failures fall back in-process; timeouts and
    /// unreadable response envelopes return per-provider errors.
    func fetchFoldSnapshots(
        providers: [String: Provider],
        paced: Bool,
        onSnapshot: @MainActor (String, ProviderSnapshot, String?) async -> Void = { _, _, _ in }
    ) async -> FoldBatchResult {
        var result = FoldBatchResult()
        guard let executableURL = workerExecutableURL, !Task.isCancelled, !providers.isEmpty else {
            return result
        }
        let scopeArgument: String
        switch ProviderRefreshContext.scope {
        case .localAccounting: scopeArgument = "local-accounting"
        case .panelAccounting: scopeArgument = "panel-accounting"
        default: return result
        }
        let providerIDs = providers.keys.sorted()
        let arguments = [
            "--scan-worker",
            "--providers", providerIDs.joined(separator: ","),
            "--scope", scopeArgument,
            "--return-only", "--stream-results",
        ] + (paced ? ["--paced"] : [])
          + (ProviderRefreshContext.skipModelCatalogRefresh ? ["--skip-model-catalog-refresh"] : [])
        let (lines, continuation) = AsyncStream<Data>.makeStream()
        let runner = limitedRunner(paced: paced)
        let timeout = ScanWorkerCommand.batchProcessTimeout(paced: paced)
        let worker = Task {
            defer { continuation.finish() }
            return try await loadOffMainActor {
                try runner.run(
                    executable: executableURL.path,
                    arguments: arguments,
                    environment: Self.childEnvironment(providerIDs: providerIDs),
                    timeout: timeout,
                    onStdoutLine: { line in continuation.yield(line) }
                )
            }
        }
        func fillUnfinished(with message: String) {
            for (id, provider) in providers where result.snapshots[id] == nil {
                result.snapshots[id] = Self.failedSnapshot(for: provider, message: message)
            }
        }
        /// Worker-exit failures carry raw child stderr, which stays in the log; each unfinished
        /// provider shows the short retry wording naming its own card.
        func fillUnfinishedAfterWorkerFailure() {
            for (id, provider) in providers where result.snapshots[id] == nil {
                result.snapshots[id] = Self.failedSnapshot(
                    for: provider,
                    message: "QuotaBar couldn't refresh \(provider.displayName). Try again later."
                )
            }
        }
        do {
            try await withTaskCancellationHandler {
                var foundResponse = false
                var invalidResponse: String?
                for await line in lines {
                    try Task.checkCancellation()
                    guard !line.isEmpty else { continue }
                    let response: ScanWorkerCommand.Response
                    do {
                        response = try await loadOffMainActor { try Self.decodeResponse(line) }
                    } catch {
                        invalidResponse = error.localizedDescription
                        continue
                    }
                    foundResponse = true
                    for id in Set(response.snapshots.keys).union(response.errors.keys) {
                        guard let provider = providers[id], result.snapshots[id] == nil else { continue }
                        let snapshot: ProviderSnapshot
                        if let message = response.errors[id] {
                            snapshot = Self.failedSnapshot(for: provider, message: message)
                        } else {
                            // A cancelled member stays absent so its runtime can recheck the source.
                            guard let value = response.snapshots[id], value.providerID == id,
                                  value.errorCategory != .cancelled else { continue }
                            snapshot = value
                        }
                        let identity = response.identityKeys[id]
                        result.snapshots[id] = snapshot
                        result.identityKeys[id] = identity
                        await onSnapshot(id, snapshot, identity)
                    }
                }
                let runResult = try await worker.value
                try Task.checkCancellation()
                if let invalidResponse { throw ScanWorkerSchemaError(reason: invalidResponse) }
                if !runResult.succeeded || !foundResponse {
                    let message = runResult.stderr.split(separator: "\n").last.map(String.init)
                        ?? (runResult.succeeded ? "The scan worker returned no response."
                            : "The scan worker exited with status \(runResult.exitCode).")
                    AppLog.warn(.refresh, "batched scan worker failed for \(providerIDs.joined(separator: ",")): \(message)")
                    fillUnfinishedAfterWorkerFailure()
                }
            } onCancel: {
                worker.cancel()
            }
            return result
        } catch ProcessRunnerError.timedOut {
            let seconds = Int(timeout)
            AppLog.warn(.refresh, "batched scan worker timed out after \(seconds)s for \(providerIDs.joined(separator: ","))")
            fillUnfinished(with: "Refresh timed out after \(seconds)s")
            return result
        } catch let error as ScanWorkerSchemaError {
            AppLog.warn(.refresh, "Unreadable batched scan worker response: \(error.localizedDescription)")
            fillUnfinished(with: "The scan worker returned an unsupported response.")
            return result
        } catch {
            guard !Task.isCancelled else { return FoldBatchResult() }
            logSpawnFailureOnce(providerID: providerIDs.first ?? "?", message: error.localizedDescription)
            return result
        }
    }

    private nonisolated static func decodeResponse(_ payload: Data) throws -> ScanWorkerCommand.Response {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let response: ScanWorkerCommand.Response
        do {
            response = try decoder.decode(ScanWorkerCommand.Response.self, from: payload)
        } catch {
            throw ScanWorkerSchemaError(reason: error.localizedDescription)
        }
        guard response.schema == ScanWorkerCommand.schemaName else {
            throw ScanWorkerSchemaError(reason: "unsupported response version")
        }
        return response
    }

    private static func badResponse(for provider: Provider) -> ProviderSnapshot {
        failedSnapshot(for: provider, message: "The scan worker returned an unsupported response.")
    }

    private static func failedSnapshot(for provider: Provider, message: String) -> ProviderSnapshot {
        ProviderSnapshot.error(
            provider: provider,
            error: ScanWorkerFoldError(message: message),
            clearsPriorMenuBarQuotaState: false
        )
    }

    /// Spawn failures are environmental (missing binary, exec failure); log them once per session
    /// rather than once per fold pass, and let the in-process path keep the app working.
    private func logSpawnFailureOnce(providerID: String, message: String) {
        let now = Date()
        if let lastSpawnFailureLogAt, now.timeIntervalSince(lastSpawnFailureLogAt) < 300 { return }
        lastSpawnFailureLogAt = now
        AppLog.warn(.refresh, "scan worker unavailable for \(providerID); folding in-process: \(message)")
    }
}
