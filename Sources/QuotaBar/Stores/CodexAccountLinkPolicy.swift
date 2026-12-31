import Foundation

/// QuotaBar's subscription visibility policy. The account registry keeps the stable identity so a
/// rediscovered credential cannot recreate a removed link or inherit another account's settings.
@MainActor
struct CodexAccountLinkPolicy {
    nonisolated static let freeRetentionDays = 30
    static let keyPrefix = "quotabar.codexAccountLinks.v1."

    enum Mode: String, Codable {
        case automatic
        case linkOnly = "link-only"
    }

    enum State: String, Codable {
        case dashboard
        case linkOnly = "link-only"
        case removed
    }

    struct Status: Codable {
        let mode: Mode
        let state: State
        let freeSince: Date?
        let expiresAt: Date?
    }

    private struct Observation: Codable {
        let measuredAt: Date
        let freeSince: Date?
    }

    let defaults: UserDefaults

    func backendOnlyIDs(
        for identities: [String: String], readingCache cache: ProviderSnapshotCache? = nil, now: Date = Date()
    ) -> Set<String> {
        var hidden = Set(identities.keys.filter { id in
            guard ProviderAccountID.family(of: id) == "codex", let identity = identities[id] else { return false }
            return status(identity: identity, now: now).state != .dashboard
        })
        // Read-only callers can hide a verified Free snapshot before the running app adopts it.
        if let cache {
            for (id, snapshot) in verifiedSnapshots(identities: identities, cache: cache) {
                guard let identity = identities[id], snapshot.errorCategory == nil, snapshot.warning == nil,
                      snapshot.plan?.caseInsensitiveCompare("free") == .orderedSame,
                      (snapshot.quotaRefreshedAt ?? snapshot.refreshedAt) > (observation(identity)?.measuredAt ?? .distantPast)
                else { continue }
                hidden.insert(id)
            }
        }
        return hidden
    }

    func seedFromCache(identities: [String: String], cache: ProviderSnapshotCache, now: Date = Date()) {
        for (id, snapshot) in verifiedSnapshots(identities: identities, cache: cache) {
            guard let identity = identities[id] else { continue }
            observe(snapshot, identity: identity, now: now)
        }
    }

    private func verifiedSnapshots(
        identities: [String: String], cache: ProviderSnapshotCache
    ) -> [String: ProviderSnapshot] {
        let ids = identities.keys.filter { ProviderAccountID.family(of: $0) == "codex" }
        return cache.loadSnapshots(providerIDs: ids).filter { id, _ in
            guard let identity = identities[id] else { return false }
            return !cache.hasStaleAccountStamp(providerID: id, currentIdentityKey: identity)
        }
    }

    func status(identity: String, now: Date = Date()) -> Status {
        let mode = defaults.string(forKey: key("mode", identity)).flatMap(Mode.init(rawValue:)) ?? .automatic
        guard let firstFree = observation(identity)?.freeSince else {
            return .init(mode: mode, state: mode == .automatic ? .dashboard : .linkOnly,
                         freeSince: nil, expiresAt: nil)
        }
        let since = max(firstFree, restoredAt(identity) ?? firstFree)
        let expiry = since.addingTimeInterval(TimeInterval(Self.freeRetentionDays) * 86_400)
        return .init(mode: mode, state: now >= expiry ? .removed : .linkOnly, freeSince: since, expiresAt: expiry)
    }

    func setMode(_ mode: Mode, identity: String) {
        defaults.set(mode.rawValue, forKey: key("mode", identity))
    }

    func restore(identity: String, now: Date = Date()) {
        defaults.set(now, forKey: key("restored", identity))
    }

    func shouldProbe(identity: String, now: Date) -> Bool {
        guard status(identity: identity, now: now).state == .linkOnly else { return false }
        let measured = observation(identity)?.measuredAt ?? .distantPast
        return restoredAt(identity).map { $0 > measured } == true || now.timeIntervalSince(measured) >= 6 * 3_600
    }

    /// Only verified quota responses can classify or release a Free link. A missing plan,
    /// older snapshot, or failed credential read leaves the previous observation in place.
    @discardableResult
    func observe(_ snapshot: ProviderSnapshot, identity: String, now: Date = Date()) -> Bool {
        guard snapshot.errorCategory == nil, snapshot.warning == nil,
              let plan = snapshot.plan?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !plan.isEmpty, plan != "unknown" else { return false }
        let measured = snapshot.quotaRefreshedAt ?? snapshot.refreshedAt
        let previous = observation(identity)
        guard measured > (previous?.measuredAt ?? .distantPast),
              measured <= now.addingTimeInterval(300) else { return false }
        let before = status(identity: identity, now: now).state
        let freeSince = plan == "free" ? (previous?.freeSince ?? now) : nil
        do {
            let data = try JSONEncoder().encode(Observation(measuredAt: measured, freeSince: freeSince))
            defaults.set(data, forKey: key("plan", identity))
        } catch {
            AppLog.error(.config, "Could not save Codex subscription visibility: \(error.localizedDescription)")
            return false
        }
        return before != status(identity: identity, now: now).state
    }

    func resetAll() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.keyPrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    private func observation(_ identity: String) -> Observation? {
        let storageKey = key("plan", identity)
        guard let data = defaults.data(forKey: storageKey) else {
            if defaults.object(forKey: storageKey) != nil {
                AppLog.error(.config, "Codex subscription visibility record had wrong type; ignoring corrupt value")
            }
            return nil
        }
        do {
            return try JSONDecoder().decode(Observation.self, from: data)
        } catch {
            AppLog.error(.config, "Codex subscription visibility record failed to decode: \(error.localizedDescription)")
            return nil
        }
    }

    private func restoredAt(_ identity: String) -> Date? {
        defaults.object(forKey: key("restored", identity)) as? Date
    }

    private func key(_ component: String, _ identity: String) -> String {
        let accountKey = JSONLScanCachePaths.stableFingerprint(identity.lowercased())
        return "\(Self.keyPrefix)\(accountKey).\(component)"
    }
}
