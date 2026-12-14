import CryptoKit
import Foundation

/// Card-id helpers for the account-first model. The account occupying a family's default home when
/// first observed keeps the bare family id (`claude`, `codex`) as its permanent record id — that is
/// what makes existing installs migrate by doing nothing. Any later account of the same family mints
/// `family@<hash8>` from its identity key.
enum ProviderAccountID {
    /// The family ids that participate in the account-first model.
    static let families: Set<String> = ["claude", "codex"]

    /// `claude@ab12cd34` — a stable, non-reversible id derived from the account's identity key.
    static func make(family: String, identityKey: String) -> String {
        let digest = SHA256.hash(data: Data(identityKey.lowercased().utf8))
        let hash8 = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(family)@\(hash8)"
    }

    /// The family a card id belongs to: `claude@ab12cd34` → `claude`, bare ids map to themselves.
    static func family(of cardID: String) -> String {
        cardID.firstIndex(of: "@").map { String(cardID[..<$0]) } ?? cardID
    }
}

/// One place an account is signed in. "Default" is a badge on a source (`holdsDefaultSource`), never
/// a key: it marks who currently occupies the default home, and it never drives ids or sort order —
/// a swap re-points source edges, cards don't move.
struct ProviderAccountSource: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// The provider's standard home for this machine (`~/.claude`, `~/.codex`, env override).
        case defaultHome
        /// An additional account home explicitly supplied to QuotaBar. Today this is used by Codex
        /// multi-account discovery through `OPENUSAGE_CODEX_HOMES`; it carries no credential itself.
        case configuredHome
    }

    var kind: Kind
    /// Canonical home path the source was observed at.
    var anchor: String?
    var holdsDefaultSource: Bool
}

/// An account as the account-first model sees it: opaque identity key, stable record id minted at
/// creation, and the sources currently attaching to it.
struct ProviderAccountRecord: Codable, Equatable, Sendable {
    /// Stable id minted when the account is first seen; never re-derived. The first account observed
    /// at a family's default home gets the bare family id.
    var id: String
    var family: String
    var identityKey: String
    var label: String?
    var sources: [ProviderAccountSource]
    /// Set by a future "Remove Account…". A tombstoned account is never resurrected by rescans.
    var removedTombstone: Bool = false
    // An isolated CLI can set CLAUDE_CONFIG_DIR to its own registered folder without
    // ever signing into the shared session tree. Remember only independent logins.
    var hadSharedClaudeLogin: Bool? = nil

    var countsAsClaudeLogin: Bool {
        guard family == "claude", !removedTombstone else { return false }
        if hadSharedClaudeLogin == true || sources.isEmpty { return true }
        let folders = Set(sources.filter { $0.kind == .configuredHome }.compactMap(\.anchor))
        return sources.contains { source in
            source.kind == .defaultHome && !folders.contains(source.anchor ?? "")
        }
    }
}

/// The account-first registry (`openusage.providerAccounts.v1`). Reconciled at every launch from the
/// identities actually observed in provider homes. The registry is authoritative for stable card ids;
/// configured source paths are only edges to those verified identities, never account identities.
@MainActor
final class ProviderAccountsStore {
    static let storageKey = "openusage.providerAccounts.v1"

    private let storage: ProviderCacheStorage
    private(set) var records: [ProviderAccountRecord]

    init(defaults: UserDefaults = .standard, storageFile: URL? = nil) {
        let appDomain = defaults === UserDefaults.standard ? Bundle.main.bundleIdentifier : nil
        self.storage = ProviderCacheStorage(
            defaults: defaults, key: Self.storageKey,
            file: storageFile ?? appDomain.flatMap(Self.file(for:))
        )
        do {
            self.records = try Self.readRecords(from: storage)
        } catch {
            AppLog.error(.config, "provider-account records could not be read: \(error.localizedDescription)")
            self.records = []
        }
    }

    static func file(for domain: String) -> URL? {
        ProviderCacheStorage.file(for: domain, named: "provider-accounts")
    }

    /// One account observed this launch, before reconciliation assigns (or re-finds) its record id.
    struct Observation {
        var family: String
        var identityKey: String
        var label: String?
        var sources: [ProviderAccountSource]
    }

    /// Merges this launch's observations into the persisted set. An observation updates its account's
    /// label and observed sources, or creates the record; the first account of a family gets the bare
    /// family id, a later one mints `family@<hash8>`. Records never move or vanish here — an account
    /// that went unobserved is simply left as it was, except that a newly observed default-home holder
    /// takes the default badge off every sibling.
    @discardableResult
    func reconcile(with observations: [Observation]) -> [ProviderAccountRecord] {
        if storage.file == nil {
            reconcileLatest(with: observations)
        } else {
            PersistentStoreLock.withLock { reconcileLatest(with: observations) }
        }
        return records
    }

    private func reconcileLatest(with observations: [Observation]) {
        do {
            let saved = try Self.readRecords(from: storage)
            let updated = Self.reconciledRecords(saved, with: observations)
            if updated != saved {
                try storage.write(JSONEncoder().encode(updated))
            }
            records = updated
        } catch {
            AppLog.error(.config, "could not update provider-account records: \(error.localizedDescription)")
        }
    }

    private static func reconciledRecords(
        _ saved: [ProviderAccountRecord], with observations: [Observation]
    ) -> [ProviderAccountRecord] {
        var updated = saved

        for observation in observations {
            let index = updated.firstIndex {
                $0.family == observation.family && $0.identityKey == observation.identityKey
            }
            if let index {
                guard !updated[index].removedTombstone else { continue }
                var record = updated[index]
                record.label = observation.label ?? record.label
                let wasSharedLogin = record.countsAsClaudeLogin
                record.sources = observation.sources
                if wasSharedLogin && !record.countsAsClaudeLogin {
                    record.hadSharedClaudeLogin = true
                }
                updated[index] = record
            } else {
                updated.append(ProviderAccountRecord(
                    id: Self.availableID(for: observation, in: updated),
                    family: observation.family,
                    identityKey: observation.identityKey,
                    label: observation.label,
                    sources: observation.sources
                ))
            }

            // The default badge is exclusive per family: when this observation holds it, strip it
            // from every sibling record (the account that swapped out no longer answers the bare id).
            if observation.sources.contains(where: \.holdsDefaultSource) {
                for index in updated.indices
                where updated[index].family == observation.family
                    && updated[index].identityKey != observation.identityKey
                    && updated[index].sources.contains(where: \.holdsDefaultSource)
                {
                    updated[index].sources = updated[index].sources.map { source in
                        var source = source
                        source.holdsDefaultSource = false
                        return source
                    }
                }
            }
        }

        return updated
    }

    /// The record currently holding a family's default badge, if any.
    func defaultBadgeHolder(family: String) -> ProviderAccountRecord? {
        records.first { record in
            record.family == family
                && !record.removedTombstone
                && record.sources.contains(where: \.holdsDefaultSource)
        }
    }

    /// The bare family id when free (the migration-killing rule: the first account observed at the
    /// default home IS the existing card), else an identity-derived `family@<hash8>` id.
    private static func availableID(for observation: Observation, in records: [ProviderAccountRecord]) -> String {
        if !records.contains(where: { $0.id == observation.family }) { return observation.family }
        let derived = ProviderAccountID.make(family: observation.family, identityKey: observation.identityKey)
        guard records.contains(where: { $0.id == derived }) else { return derived }
        // A hash-prefix collision between two distinct identities of one family; salt until free.
        var attempt = 0
        while true {
            let salted = ProviderAccountID.make(
                family: observation.family,
                identityKey: "\(observation.identityKey)|\(attempt)"
            )
            if !records.contains(where: { $0.id == salted }) { return salted }
            attempt += 1
        }
    }

    private static func readRecords(from storage: ProviderCacheStorage) throws -> [ProviderAccountRecord] {
        guard let data = try storage.read() else { return [] }
        return try JSONDecoder().decode([ProviderAccountRecord].self, from: data)
    }
}
