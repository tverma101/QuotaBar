import Foundation
import Observation

/// One server-identified Codex rate-limit reset credit. Never identify a credit by expiry alone:
/// several credits can share an expiry, so the identifier is the only safe redemption target.
struct CodexResetCredit: Hashable, Sendable {
    let id: String
    let expiresAt: Date
    /// True only for the same credit/request after an earlier consume may have been sent.
    /// A replay can confirm `already_redeemed` even when the credit vanished from the list.
    var isRetry: Bool = false
}

/// Account-isolated scheduler for *opt-in* redemption of expiring Codex reset credits.
/// Each account gets its own worker and its own idempotency records; it never spends an
/// unexpired credit early, nor attempts to redeem after its expiry.
@MainActor
@Observable
final class CodexAutoResetCoordinator {
    static let enabledKey = "codexAutoRedeemExpiringResets"
    /// Redeem five minutes before expiry. A thin (seconds-scale) window lets a sleep/wake slip or
    /// a slow endpoint consume the whole redemption opportunity; five minutes leaves room for the
    /// retry budget and a delayed wake while staying well inside the credit's lifetime.
    static let leadTime: TimeInterval = 300
    static let wakeNotification = Notification.Name("QuotaBar.CodexResetWake")
    private static let patrolInterval: TimeInterval = 300
    private static let retryInterval: TimeInterval = 15
    private static let maximumAttempts = 5
    private static let storageKey = "codexAutoRedeemAttempts.v3"

    /// The unregistered default Codex card still has a launch-time verified account identity.
    /// Never borrow that identity for another provider card or an unattributed default card.
    static func verifiedIdentity(
        providerID: String,
        expectedIdentityKey: String?,
        defaultCodexIdentity: String?
    ) -> String? {
        if let expectedIdentityKey { return expectedIdentityKey }
        return providerID == "codex" ? defaultCodexIdentity : nil
    }

    struct Account {
        var availableCredits: @MainActor () async -> [CodexResetCredit]?
        var claim: @MainActor (CodexResetCredit, String, @escaping @MainActor () -> Bool) async -> ResetClaimOutcome
    }

    private enum Result: String, Codable {
        case pending, success, noCredit, nothingToReset, exhausted
        var isTerminal: Bool { self != .pending }
    }

    private struct Attempt: Codable {
        var requestID: String
        var attempts: Int
        var lastAttemptAt: Date?
        var result: Result
        var expiry: Date
        var creditID: String
        var accountID: String
        /// Crash-safe write intent recorded before the consume call. Legacy v3 records predate
        /// this bit, so their positive attempt count remains the conservative replay signal.
        var mayHavePosted: Bool? = nil
        var needsReplay: Bool { mayHavePosted ?? (attempts > 0) }
    }

    private let accounts: [String: Account]
    /// A provider slot may be reused by a different ChatGPT login after restarting.
    /// Persisted redemption requests must be bound to the verified *account*, not the slot.
    private let verifiedAccountIdentityByProviderID: [String: String]
    /// The number of verified Codex accounts eligible for this global opt-in.
    var monitoredAccountCount: Int { accounts.count }
    var attentionAccountCount: Int {
        accounts.keys.filter { status(for: $0, enabled: true).needsAttention }.count
    }
    private let defaults: UserDefaults
    private let now: () -> Date
    private let wakeCenter: NotificationCenter
    private let observeSystemEvents: Bool
    /// User-facing status for accounts that could not check/redeem an expiring credit.
    private(set) var lastErrorByAccount: [String: String] = [:]
    private var attempts: [String: Attempt]
    private var lastKnownCredits: [String: [CodexResetCredit]] = [:]
    private var hasCheckedAccounts: Set<String> = []
    @ObservationIgnored private var inFlight: Set<String> = []
    /// Consecutive credit-lookup failures per account, used to back off a dead endpoint. Without
    /// this, an offline Mac retried every account every 15 s indefinitely, which is both network
    /// churn and a log storm that hides the real failure.
    @ObservationIgnored private var creditLookupFailures: [String: Int] = [:]
    @ObservationIgnored private var workers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var systemWakeSource: CodexAutoResetWakeSource?

    init(
        accounts: [String: Account],
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        verifiedAccountIdentityByProviderID: [String: String] = [:],
        wakeCenter: NotificationCenter = .default,
        observeSystemEvents: Bool = false
    ) {
        self.accounts = accounts
        self.verifiedAccountIdentityByProviderID = verifiedAccountIdentityByProviderID.compactMapValues {
            CodexAuthStore.normalizedIdentityKey($0)
        }
        self.defaults = defaults
        self.now = now
        self.wakeCenter = wakeCenter
        self.observeSystemEvents = observeSystemEvents
        if let saved = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: Attempt].self, from: saved) {
            attempts = decoded
        } else {
            attempts = [:]
        }
        let cutoff = now().addingTimeInterval(-86_400)
        attempts = attempts.filter { $0.value.expiry >= cutoff }
        // Previously observed deadlines remain useful during an offline restart. They never
        // authorize a new POST: availableCredits and claimAuto still perform live validation.
        for accountID in accounts.keys {
            let owner = attemptOwner(for: accountID)
            lastKnownCredits[accountID] = attempts.values.filter {
                $0.accountID == owner && $0.result == .pending
            }.map { CodexResetCredit(id: $0.creditID, expiresAt: $0.expiry) }
        }
    }

    convenience init(
        services: [String: CodexResetClaimService],
        verifiedAccountIdentityByProviderID: [String: String],
        defaults: UserDefaults = .standard
    ) {
        // Fail closed for an unknown identity: no automatic provider API writes.
        let verifiedServices = services.filter {
            CodexAuthStore.normalizedIdentityKey(verifiedAccountIdentityByProviderID[$0.key]) != nil
        }
        self.init(accounts: verifiedServices.mapValues { service in
            Account(
                availableCredits: { await service.availableCredits() },
                claim: { credit, requestID, isEnabled in
                    await service.claimAuto(credit: credit, redeemRequestID: requestID, canRedeem: isEnabled)
                }
            )
        }, defaults: defaults, verifiedAccountIdentityByProviderID: verifiedAccountIdentityByProviderID,
           observeSystemEvents: true)
    }

    func start() {
        guard workers.isEmpty else { return }
        if observeSystemEvents, defaults.bool(forKey: Self.enabledKey), !accounts.isEmpty {
            systemWakeSource = CodexAutoResetWakeSource(center: wakeCenter)
        }
        for accountID in accounts.keys {
            // Subscribe before the first check so a wake/reconnect during GET/POST is buffered.
            let signal = RefreshWakeSignal(name: Self.wakeNotification, center: wakeCenter)
            workers[accountID] = Task { [weak self] in
                while !Task.isCancelled {
                    let delay: TimeInterval
                    do {
                        guard let owner = self else { return }
                        delay = await owner.runOnce(for: accountID)
                    }
                    if Task.isCancelled { return }
                    await signal.waitForWake(timeout: max(1, delay))
                }
            }
        }
    }

    func stop() {
        workers.values.forEach { $0.cancel() }
        workers.removeAll()
        systemWakeSource = nil
    }

    /// The Settings toggle calls this so enabling auto-reset starts an immediate live check,
    /// rather than waiting out the previous account's five-minute idle sleep.
    func restart() {
        stop()
        start()
    }

    func resetToDefaults() {
        defaults.removeObject(forKey: Self.enabledKey)
        restart()
    }

    /// Visible account-scoped state, derived from live checks rather than the dashboard's cached count.
    func status(for accountID: String, enabled: Bool) -> CodexAutoResetStatus {
        guard enabled else { return .off }
        guard accounts[accountID] != nil else { return .unverified }
        // One captured instant for the whole evaluation. Calling `now()` at each comparison could
        // straddle an expiry boundary and report `scheduled` and `windowPassed` for the same credit.
        let current = now()
        let owner = attemptOwner(for: accountID)
        // `noCredit` is a definitive server answer (the credit was already gone), not an
        // unconfirmed redemption — only pending/uncertain and exhausted records count here.
        let windowPassed = attempts.values.contains {
            $0.accountID == owner && $0.result != .success && $0.result != .nothingToReset
                && $0.result != .noCredit && $0.expiry <= current
                && $0.expiry > current.addingTimeInterval(-86_400)
        }
        if let error = lastErrorByAccount[accountID] {
            return .attention(error + (windowPassed
                ? ". A previously seen credit's expiry has passed; automatic use is unconfirmed." : ""))
        }
        guard let credits = lastKnownCredits[accountID], !credits.isEmpty || hasCheckedAccounts.contains(accountID)
        else { return .checking }
        let retries = attempts.values.filter {
            $0.accountID == owner && $0.result == .pending && $0.needsReplay && $0.expiry > current
        }.map { CodexResetCredit(id: $0.creditID, expiresAt: $0.expiry, isRetry: true) }
        let next = (credits + retries).filter {
            $0.expiresAt > current
                && attempts[Self.key(accountID: owner, creditID: $0.id)]?.result.isTerminal != true
        }.map { credit in
            let trigger = credit.expiresAt.addingTimeInterval(-Self.leadTime)
            guard let prior = attempts[Self.key(accountID: owner, creditID: credit.id)]?.lastAttemptAt else {
                return trigger
            }
            return max(trigger, prior.addingTimeInterval(Self.retryInterval))
        }.min()
        if windowPassed { return .windowPassed(nextAttempt: next) }
        guard let next else { return .monitoring }
        return next <= current ? .due : .scheduled(next)
    }

    deinit { workers.values.forEach { $0.cancel() } }

    /// Performs exactly one account's live GET and (when due) at most one targeted POST.
    /// Returns a bounded next-check delay so large account counts do not cause a poll storm.
    @discardableResult
    func runOnce(for accountID: String) async -> TimeInterval {
        // Settings changes wake workers through `restart()`. When off, don't wake every
        // five seconds forever (and don't touch the network).
        guard defaults.bool(forKey: Self.enabledKey) else { return 3_600 }
        guard let account = accounts[accountID] else { return Self.patrolInterval }
        let ledgerAccountID = attemptOwner(for: accountID)
        let listed = await account.availableCredits()
        guard !Task.isCancelled, defaults.bool(forKey: Self.enabledKey) else { return 5 }
        guard let credits = listed else {
            let close = lastKnownCredits[accountID]?.contains {
                $0.expiresAt > now() && $0.expiresAt.timeIntervalSince(now()) <= Self.leadTime
            } ?? false
            if lastErrorByAccount[accountID] == nil {
                AppLog.warn(LogTag.plugin("codex"), "auto reset: credit lookup unavailable for \(accountID)")
                lastErrorByAccount[accountID] = "Could not check reset credits"
            }
            let failures = (creditLookupFailures[accountID] ?? 0) + 1
            creditLookupFailures[accountID] = failures
            // Exponential backoff capped at the normal patrol cadence: 15 s, 30 s, 60 s, … 300 s.
            // A credit that is about to expire still gets the short retry, because missing that
            // deadline is the one case where waiting is worse than the extra request.
            let exponent = Double(min(failures - 1, 5))
            let backoff = min(Self.patrolInterval, Self.retryInterval * pow(2, exponent))
            return close ? 10 : backoff
        }
        creditLookupFailures[accountID] = nil
        hasCheckedAccounts.insert(accountID)
        lastKnownCredits[accountID] = credits
        // Retain observed expiries even before their first attempt, account-bound and bounded
        // by the existing retention cutoff. Updates from the live list replace unsent deadlines.
        var changed = false
        let cutoff = now().addingTimeInterval(-86_400)
        let retained = attempts.filter { $0.value.expiry >= cutoff }
        if retained.count != attempts.count { attempts = retained; changed = true }
        for credit in credits {
            let key = Self.key(accountID: ledgerAccountID, creditID: credit.id)
            if var record = attempts[key] {
                if record.result == .pending, !record.needsReplay, record.expiry != credit.expiresAt {
                    record.expiry = credit.expiresAt
                    attempts[key] = record
                    changed = true
                }
            } else {
                attempts[key] = Attempt(requestID: UUID().uuidString, attempts: 0, lastAttemptAt: nil,
                    result: .pending, expiry: credit.expiresAt, creditID: credit.id, accountID: ledgerAccountID)
                changed = true
            }
        }
        if changed { _ = persist() }
        // A successful lookup is the point where stale redemption errors can age out. Keep them
        // while an attempted pending/exhausted credit is still inside its live redemption window;
        // once expiry passes, the 24-hour ledger retention itself drives the windowPassed state.
        let lookupCurrent = now()
        let hasLiveAttemptedCredit = attempts.values.contains {
            $0.accountID == ledgerAccountID && $0.attempts > 0
                && ($0.result == .pending || $0.result == .exhausted)
                && $0.expiry > lookupCurrent
        }
        if !hasLiveAttemptedCredit, let error = lastErrorByAccount[accountID],
           error != "Could not check reset credits" {
            lastErrorByAccount[accountID] = nil
        }
        // Clear stale lookup failures after a successful read.
        if lastErrorByAccount[accountID] == "Could not check reset credits" {
            lastErrorByAccount[accountID] = nil
        }
        guard !Task.isCancelled, defaults.bool(forKey: Self.enabledKey) else { return 5 }

        let current = now()
        // In the lost-response case the server may already have removed the credit from GET.
        // Keep the original UUID + exact credit ID eligible for a bounded idempotent replay.
        let outstanding = attempts.values.compactMap { record -> CodexResetCredit? in
            guard record.accountID == ledgerAccountID, record.result == .pending,
                  record.needsReplay, record.expiry > current else { return nil }
            return CodexResetCredit(id: record.creditID, expiresAt: record.expiry, isRetry: true)
        }
        // Live listed credits take precedence when the same credit is still present.
        let liveIDs = Set(credits.map(\.id))
        let candidates = credits + outstanding.filter { !liveIDs.contains($0.id) }
        // Choose the earliest *actionable* credit, not just the earliest expiry. If one credit
        // failed and is cooling down for 15 s, a different due-now credit must not starve.
        let eligible = candidates.filter { candidate in
            Self.secondsUntilTrigger(expiresAt: candidate.expiresAt, now: current) != nil
                && attempts[Self.key(accountID: ledgerAccountID, creditID: candidate.id)]?.result.isTerminal != true
        }
        func readyAt(_ credit: CodexResetCredit) -> Date {
            let trigger = credit.expiresAt.addingTimeInterval(-Self.leadTime)
            guard let prior = attempts[Self.key(accountID: ledgerAccountID, creditID: credit.id)]?.lastAttemptAt else {
                return trigger
            }
            return max(trigger, prior.addingTimeInterval(Self.retryInterval))
        }
        guard let credit = eligible.min(by: {
            let a = readyAt($0), b = readyAt($1)
            return a == b ? $0.id < $1.id : a < b
        }) else { return Self.patrolInterval }
        let delay = readyAt(credit).timeIntervalSince(now())
        if delay > 0 { return min(Self.patrolInterval, delay) }

        let key = Self.key(accountID: ledgerAccountID, creditID: credit.id)
        // Actor reentrancy: another caller can arrive while the first POST is suspended.
        // Claim ownership before the first await and release it on every return path.
        guard inFlight.insert(key).inserted else { return 1 }
        defer { inFlight.remove(key) }
        var record = attempts[key] ?? Attempt(
            requestID: UUID().uuidString, attempts: 0, lastAttemptAt: nil,
            result: .pending, expiry: credit.expiresAt,
            creditID: credit.id, accountID: ledgerAccountID
        )
        guard !record.result.isTerminal else { return Self.patrolInterval }
        if let lastAttempt = record.lastAttemptAt {
            let wait = Self.retryInterval - now().timeIntervalSince(lastAttempt)
            if wait > 0 { return min(max(1, wait), max(1, credit.expiresAt.timeIntervalSince(now()))) }
        }
        if record.attempts >= Self.maximumAttempts {
            record.result = .exhausted
            attempts[key] = record
            _ = persist()
            lastErrorByAccount[accountID] = "Reset redemption retries exhausted"
            AppLog.error(LogTag.plugin("codex"), "auto reset: claim retries exhausted for \(accountID)")
            return 1
        }
        guard !Task.isCancelled, defaults.bool(forKey: Self.enabledKey), now() < credit.expiresAt else {
            return 5
        }

        // Record the exact (account, credit, request UUID) *before* issuing the irreversible POST.
        // mayHavePosted is conservative crash intent: if the process dies after the flush, replay
        // the same UUID rather than treating the credit as a never-attempted fresh redemption.
        let previous = record
        record.attempts += 1
        record.lastAttemptAt = now()
        record.mayHavePosted = true
        attempts[key] = record
        guard persist() else {
            attempts[key] = previous
            lastErrorByAccount[accountID] = "Could not save reset request state"
            AppLog.error(LogTag.plugin("codex"), "auto reset: state persistence failed; refusing POST")
            return 10
        }
        // First attempt performs a fresh GET and matches the explicit ID before POST.
        // Later retries preserve the same UUID and may replay without a matching credit in
        // the list; the backend's idempotency ledger is authoritative for lost responses.
        let claimedCredit = CodexResetCredit(
            id: credit.id, expiresAt: credit.expiresAt, isRetry: previous.needsReplay
        )
        let outcome = await account.claim(claimedCredit, record.requestID) { [defaults] in
            defaults.bool(forKey: Self.enabledKey) && !Task.isCancelled
        }
        switch outcome {
        case .success:
            record.result = .success
            lastErrorByAccount[accountID] = nil
        case .noCredit:
            record.result = .noCredit
            lastErrorByAccount[accountID] = nil
        case .cancelled:
            // Cancellation before the consume POST restores the exact prior ledger entry,
            // including any cooldown belonging to an earlier uncertain attempt.
            record = previous
        case .preflightFailed:
            // Nothing could have been posted, so this must not become a replay that bypasses the
            // live match. Keep the bounded attempt and cooldown, but restore the prior post intent.
            record.mayHavePosted = previous.needsReplay
            if record.attempts >= Self.maximumAttempts { record.result = .exhausted }
            lastErrorByAccount[accountID] = "Could not verify reset credit"
            AppLog.error(LogTag.plugin("codex"), "auto reset: pre-claim verification failed for \(accountID)")
        case .nothingToReset:
            record.result = .nothingToReset
            lastErrorByAccount[accountID] = nil
        case .credentialAccess:
            record.mayHavePosted = previous.needsReplay
            if record.attempts >= Self.maximumAttempts { record.result = .exhausted }
            lastErrorByAccount[accountID] = "Couldn't access Codex credentials"
            AppLog.error(LogTag.plugin("codex"), "auto reset: credential access failed for \(accountID)")
        case .failed:
            if record.attempts >= Self.maximumAttempts { record.result = .exhausted }
            lastErrorByAccount[accountID] = "Could not redeem expiring reset"
            AppLog.error(LogTag.plugin("codex"), "auto reset: claim failed for \(accountID)")
        }
        attempts[key] = record
        _ = persist()
        guard outcome != .cancelled, record.result == .pending else { return 1 }
        let finished = now()
        let next = eligible.filter { $0.expiresAt > finished }.map(readyAt).min()
        return min(Self.retryInterval, max(1, next?.timeIntervalSince(finished) ?? Self.retryInterval))
    }

    /// Positive means wait; zero means the target time has arrived; nil means already expired.
    static func secondsUntilTrigger(expiresAt: Date, now: Date) -> TimeInterval? {
        let remaining = expiresAt.timeIntervalSince(now)
        guard remaining > 0 else { return nil }
        return max(0, remaining - leadTime)
    }

    /// Old unscoped v3 attempts remain on disk until expiration but are never replayed
    /// against a newly selected account. Reattribution without the old identity is unsafe.
    private func attemptOwner(for providerID: String) -> String {
        guard let identity = verifiedAccountIdentityByProviderID[providerID] else {
            // Tests can inject isolated accounts without production identity wiring.
            return providerID
        }
        return "verified:\(providerID.utf8.count):\(providerID)\(identity.utf8.count):\(identity)"
    }

    private static func key(accountID: String, creditID: String) -> String {
        // Length-delimited keys avoid aliasing ("a|bc", "a|b|c") across accounts/credits.
        "\(accountID.utf8.count):\(accountID)\(creditID)"
    }

    @discardableResult
    private func persist() -> Bool {
        do {
            let data = try JSONEncoder().encode(attempts)
            defaults.set(data, forKey: Self.storageKey)
            // This is an irreversible provider API write, not a preference update. Refuse
            // the POST unless the idempotency key could be flushed to persistent defaults.
            return defaults.synchronize() && defaults.data(forKey: Self.storageKey) == data
        } catch {
            AppLog.error(LogTag.plugin("codex"), "auto reset: could not serialize redemption state")
            return false
        }
    }
}
