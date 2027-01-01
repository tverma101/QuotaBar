import CryptoKit
import Foundation
import Synchronization

/// Caches Droid's Keychain encryption key in memory for the life of the process so scheduled
/// refreshes do not repeatedly query the macOS Keychain for the same secret. Invalidated whenever
/// opening an envelope fails (for example, if Droid rotates its key).
final class FactoryKeyCache: Sendable {
    private let value = Mutex<String?>(nil)

    func get() -> String? {
        value.withLock { $0 }
    }

    func set(_ key: String) {
        value.withLock { $0 = key }
    }

    func clear() {
        value.withLock { $0 = nil }
    }
}

struct FactoryAuthStore: Sendable {
    var files: any TextFileAccessing = LocalTextFileAccessor()
    var keychain: any KeychainAccessing = SecurityKeychainAccessor()
    var environment: any EnvironmentReading = QuotaBarEnvironmentReader()
    var keyCache: FactoryKeyCache = FactoryKeyCache()

    func login(allowInteraction: Bool? = nil) throws -> Login {
        let root = environment.value(for: "FACTORY_HOME").flatMap { $0.isEmpty ? nil : $0 } ?? "~/.factory"
        if let envelope = try read("\(root)/auth.v2.loginkeychain") {
            if let cached = keyCache.get() {
                if let login = try? Self.open(envelope, key: cached) {
                    return login
                }
                keyCache.clear()
            }
            let key: String?
            do {
                key = try keychain.readGenericPasswordForRefresh(
                    service: "Factory CLI", account: "auth-encryption-key-security-cli",
                    allowInteraction: allowInteraction
                )
            } catch KeychainError.interactionNotAllowed {
                throw FactoryUsageError.keychainPermission
            } catch KeychainError.readDeferred {
                throw FactoryUsageError.keychainPermission
            } catch {
                throw FactoryUsageError.credentials
            }
            guard let key else { throw FactoryUsageError.credentials }
            let login = try Self.open(envelope, key: key)
            keyCache.set(key)
            return login
        }
        if let envelope = try read("\(root)/auth.v2.file") {
            guard let key = try read("\(root)/auth.v2.key") else { throw FactoryUsageError.credentials }
            return try Self.open(envelope, key: key)
        }
        if let legacy = try read("\(root)/auth.json") {
            return try Self.decodeLogin(Data(legacy.utf8))
        }
        throw FactoryUsageError.signIn
    }

    private func read(_ path: String) throws -> String? {
        do {
            return try files.readTextIfPresent(path)
        } catch {
            throw FactoryUsageError.credentials
        }
    }

    private static func open(_ envelope: String, key: String) throws -> Login {
        let parts = envelope.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let iv = Data(base64Encoded: String(parts[0])), [12, 16].contains(iv.count),
              let tag = Data(base64Encoded: String(parts[1])), tag.count == 16,
              let ciphertext = Data(base64Encoded: String(parts[2])),
              let bytes = Data(base64Encoded: key.trimmingCharacters(in: .whitespacesAndNewlines)), bytes.count == 32,
              let nonce = try? AES.GCM.Nonce(data: iv),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag),
              let data = try? AES.GCM.open(box, using: SymmetricKey(data: bytes))
        else { throw FactoryUsageError.credentials }
        return try decodeLogin(data)
    }

    private static func decodeLogin(_ data: Data) throws -> Login {
        guard let login = try? JSONDecoder().decode(Login.self, from: data),
              !login.accessToken.isEmpty,
              login.accessToken.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw FactoryUsageError.credentials
        }
        return login
    }

    struct Login: Decodable, Sendable {
        let accessToken: String
        let organizationID: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case organizationID = "active_organization_id"
        }
    }
}

struct FactoryUsageClient: Sendable {
    var http: any HTTPClient = URLSessionHTTPClient()

    func usage(_ login: FactoryAuthStore.Login) async throws -> [MetricLine] {
        var headers = ["Authorization": "Bearer \(login.accessToken)", "Accept": "application/json"]
        if let organization = login.organizationID, !organization.isEmpty,
           organization.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) {
            headers["X-Factory-Org-Id"] = organization
        }
        let limits = try await send(HTTPRequest(
            method: "GET", url: URL(string: "https://api.factory.ai/api/billing/limits")!,
            headers: headers, logsErrorBody: false
        ))
        if limits.statusCode != 404 {
            let response = try decode(FactoryLimitsResponse.self, response: limits)
            if response.usesTokenRateLimitsBilling { return try response.lines() }
            guard response.hasActiveSubscription else { throw FactoryUsageError.noQuota }
        }

        let legacyURL = URL(string: "https://api.factory.ai/api/organization/subscription/usage")!
        headers["Content-Type"] = "application/json"
        let legacy = try await send(HTTPRequest(
            method: "POST", url: legacyURL, headers: headers,
            body: Data(#"{"useCache":true}"#.utf8), logsErrorBody: false
        ))
        let response = legacy.statusCode == 405
            ? try await send(HTTPRequest(method: "GET", url: legacyURL, headers: headers, logsErrorBody: false))
            : legacy
        return try decode(FactoryLegacyResponse.self, response: response).lines()
    }

    private func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        do {
            return try await http.send(request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw FactoryUsageError.network
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, response: HTTPResponse) throws -> T {
        if response.statusCode == 401 { throw FactoryUsageError.signIn }
        guard (200..<300).contains(response.statusCode) else { throw FactoryUsageError.http(response.statusCode) }
        guard let decoded = try? JSONDecoder().decode(type, from: response.body) else {
            throw FactoryUsageError.response
        }
        return decoded
    }
}

struct FactoryLimitsResponse: Decodable {
    let usesTokenRateLimitsBilling: Bool
    let hasActiveSubscription: Bool
    let limits: Limits?

    struct Limits: Decodable {
        let standard: Pool
    }

    struct Pool: Decodable {
        let fiveHour: Window?
        let weekly: Window?
        let monthly: Window?
    }

    struct Window: Decodable {
        let usedPercent: Double
        let windowEnd: String?
        let unlimited: Bool?
    }

    func lines() throws -> [MetricLine] {
        guard let standard = limits?.standard else { throw FactoryUsageError.response }
        let rows: [MetricLine] = try [("Session", standard.fiveHour, MetricPeriod.sessionMs),
                                      ("Weekly", standard.weekly, MetricPeriod.weekMs),
                                      ("Monthly", standard.monthly, MetricPeriod.monthMs)].compactMap { label, window, period in
            guard let window, window.unlimited != true else { return nil }
            // A provider can report over 100% once a window is exhausted; clamp like every other
            // percent mapper instead of failing the whole card. Non-finite stays unreadable.
            guard window.usedPercent.isFinite else { throw FactoryUsageError.response }
            let reset = window.windowEnd.flatMap(OpenUsageISO8601.date(from:))
            return .progress(label: label, used: ProviderParse.clampPercent(window.usedPercent), limit: 100, format: .percent,
                             resetsAt: reset, periodDurationMs: period)
        }
        guard !rows.isEmpty else { throw FactoryUsageError.noQuota }
        return rows
    }
}

struct FactoryLegacyResponse: Decodable {
    let usage: Usage

    struct Usage: Decodable {
        let startDate: Double?
        let endDate: Double?
        let standard: Bucket?
        let premium: Bucket?
    }

    struct Bucket: Decodable {
        let orgTotalTokensUsed: Double?
        let totalAllowance: Double
    }

    func lines() throws -> [MetricLine] {
        let reset = usage.endDate.map { Date(timeIntervalSince1970: $0 / 1_000) }
        let duration = usage.startDate.flatMap { start in usage.endDate.map { $0 - start } }.flatMap {
            $0 > 0 ? Int(exactly: $0.rounded(.towardZero)) : nil
        }
        let rows: [MetricLine] = try [("Standard", usage.standard), ("Premium", usage.premium)].compactMap { label, bucket in
            guard let bucket, bucket.totalAllowance > 0 else { return nil }
            guard let used = bucket.orgTotalTokensUsed, used >= 0 else { throw FactoryUsageError.response }
            return .progress(label: label, used: used, limit: bucket.totalAllowance, format: .count(suffix: "tokens"),
                             resetsAt: reset, periodDurationMs: duration)
        }
        guard !rows.isEmpty else { throw FactoryUsageError.noQuota }
        return rows
    }
}

enum FactoryUsageError: LocalizedError, CategorizedError {
    case signIn, keychainPermission, credentials, network, noQuota, response, http(Int)

    var errorCategory: ErrorCategory {
        switch self {
        case .signIn: .notLoggedIn
        case .keychainPermission, .credentials: .credentialAccess
        case .network: .network
        case .noQuota: .notAvailable
        case .response: .decoding
        case .http(let status): .http(status)
        }
    }

    var errorDescription: String? {
        switch self {
        case .signIn: "Sign in with Droid, then refresh this card."
        case .keychainPermission: "Click Refresh on this card to allow access to Droid's saved sign-in."
        case .credentials: "Droid's saved sign-in could not be read."
        case .network: "Could not reach Factory. Try again later."
        case .noQuota: "Factory did not report a quota for this account."
        case .response: "Factory returned an unreadable quota response."
        case .http(let status): "Factory quota request failed (HTTP \(status))."
        }
    }
}

@MainActor
final class FactoryProvider: ProviderRuntime {
    let provider = Provider(id: "factory", displayName: "Factory Droid", icon: .providerMark("factory"))
    private let auth: FactoryAuthStore
    private let client: FactoryUsageClient
    private let history: FactoryLocalHistory
    private let pricing: @Sendable () async -> ModelPricing
    private let now: @Sendable () -> Date

    private static let historyDescriptor = UsageHistoryDescriptor(
        scope: .machineLocal, estimatedCost: true,
        sourceNote: "From Factory Droid sessions saved on this Mac; dollar amounts are estimates"
    )

    init(
        auth: FactoryAuthStore = .init(),
        client: FactoryUsageClient = .init(),
        history: FactoryLocalHistory = .configured(),
        pricing: @escaping @Sendable () async -> ModelPricing = { ModelPricingStore.shared.current() },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.auth = auth
        self.client = client
        self.history = history
        self.pricing = pricing
        self.now = now
    }

    /// Only changed files are read, so there is little to hand to a worker.
    var usesAccountingWorker: Bool { false }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "factory.session", provider: provider, title: "Session", sessionStartSignal: .zeroUsage)
                .exportingLimit("session", unit: "percent").hidingWhenEmpty(),
            .percent(id: "factory.weekly", provider: provider, title: "Weekly")
                .exportingLimit("weekly", unit: "percent").hidingWhenEmpty(),
            .percent(id: "factory.monthly", provider: provider, title: "Monthly")
                .exportingLimit("monthly", unit: "percent").hidingWhenEmpty(),
            .boundedCount(id: "factory.standard", provider: provider, title: "Standard", limit: 100, suffix: "tokens")
                .exportingLimit("standard", unit: "tokens").hidingWhenEmpty(),
            .boundedCount(id: "factory.premium", provider: provider, title: "Premium", limit: 100, suffix: "tokens")
                .exportingLimit("premium", unit: "tokens").hidingWhenEmpty(),
            .usageTrend(provider: provider).exportingHistory(
                scope: .machineLocal, estimatedCost: true, sourceNote: Self.historyDescriptor.sourceNote
            )
        ] + WidgetDescriptor.spendTiles(provider: provider)
    }

    func hasLocalCredentials() async -> Bool {
        let auth = auth, history = history
        return await loadOffMainActor {
            history.hasLocalHistory() || (try? auth.login(allowInteraction: false)) != nil
        }
    }

    func refresh() async -> ProviderSnapshot {
        let scope = ProviderRefreshContext.scope
        let date = now()
        let history = history
        let hasHistory = await loadOffMainActor { history.hasLocalHistory() }

        var snapshot = ProviderSnapshot.make(provider: provider, plan: nil, lines: [], refreshedAt: date)
        if !scope.suppressesLiveQuota {
            snapshot = await quota(keepsLocalUsage: hasHistory)
            if snapshot.errorCategory != nil { return snapshot }
        }
        guard hasHistory, !scope.skipsLocalAccounting else { return snapshot }

        let pricing = await pricing()
        let scan = await loadOffMainActor { history.scan(now: date, pricing: pricing) }
        guard !Task.isCancelled else { return cancelledRefreshSnapshot(provider: provider) }
        snapshot = UsageHistorySnapshotRenderer.render(
            local: snapshot,
            history: ProviderUsageHistory(
                series: scan.usage.series, modelUsage: scan.usage.modelUsage,
                unknownModelsByDay: scan.usage.unknownModelsByDay, apiEstimateByDay: scan.usage.apiEstimateByDay,
                apiEstimateIncompleteDays: scan.usage.apiEstimateIncompleteDays,
                partialDays: scan.usage.unmeasuredUsageDays, estimatedCostDays: scan.usage.estimatedCostDays
            ),
            descriptor: Self.historyDescriptor, now: date, combined: false
        )
        snapshot.historyRefreshedAt = date
        if scan.isIncomplete {
            snapshot.historyWarning = "Some Factory sessions could not be read. QuotaBar will retry."
        }
        return snapshot
    }

    /// The live limits. With saved sessions to show, a failed request becomes a warning beside them.
    private func quota(keepsLocalUsage: Bool) async -> ProviderSnapshot {
        do {
            let auth = auth
            let login = try await loadOffMainActor { try auth.login() }
            let lines = try await client.usage(login)
            try Task.checkCancellation()
            return .make(provider: provider, plan: nil, lines: lines, refreshedAt: now(),
                         replacesPriorQuotaProgress: true)
        } catch {
            let clearsPriorQuota = switch error as? FactoryUsageError {
            case .signIn, .noQuota: true
            default: false
            }
            guard keepsLocalUsage, !Task.isCancelled, !(error is CancellationError) else {
                return .error(provider: provider, error: error, clearsPriorMenuBarQuotaState: clearsPriorQuota ? true : nil)
            }
            return .make(provider: provider, plan: nil, lines: [], refreshedAt: now(),
                         warning: error.localizedDescription,
                         clearsPriorMenuBarQuotaState: clearsPriorQuota ? true : nil)
        }
    }
}
