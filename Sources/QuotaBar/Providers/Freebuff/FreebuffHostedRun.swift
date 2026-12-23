import Foundation

/// One hosted run's server metadata, exactly as listed. Stored verbatim so a later listing can be
/// compared field-for-field (`previous?.run != run`) just as the old JSON cache compared it.
struct FreebuffHostedRun: Codable, Equatable, Sendable {
    var id: String
    var chatId: String
    var status: String
    var model: String?
    var agent: String?
    var createdAt: String
    var finishedAt: String?

    var isActive: Bool { ["queued", "running"].contains(status) }
    var isFreebuff: Bool { (agent == nil || agent == "codebuff") && model?.hasPrefix("byok:") != true }
}

/// A run plus the receipt measured from its events. This is the old JSON cache's `CachedRun`
/// shape, kept field-for-field so legacy caches migrate without interpretation.
struct FreebuffHostedCachedRun: Codable, Equatable, Sendable {
    var run: FreebuffHostedRun
    var cursor: String?
    var receipt: FreebuffUsageReceipt?
    /// Replay older cached streams once: those versions could discard usage on a sparse patch.
    var metricsVersion: Int?
    var retryAfter: Date?

    func needsReceiptRefresh(now: Date, metricsVersion: Int) -> Bool {
        self.metricsVersion != metricsVersion || retryAfter.map { now >= $0 } == true
    }
}

/// The pre-SQLite JSON cache (`freebuff-hosted-usage-v1.json`), decoded only to migrate it into
/// the store or to serve its receipts as the last-good fallback when the store is unreadable.
/// `chats`/`runs` tolerate absence so a truncated-but-parseable legacy file still yields its runs.
struct FreebuffHostedLegacyCache: Codable, Equatable, Sendable {
    var accountKey: String
    var windowVersion: Int?
    var chats: [String: String] = [:]
    var runs: [String: FreebuffHostedCachedRun] = [:]

    private enum CodingKeys: String, CodingKey { case accountKey, windowVersion, chats, runs }

    init(accountKey: String, windowVersion: Int? = nil, chats: [String: String] = [:],
         runs: [String: FreebuffHostedCachedRun] = [:]) {
        self.accountKey = accountKey
        self.windowVersion = windowVersion
        self.chats = chats
        self.runs = runs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accountKey = try container.decode(String.self, forKey: .accountKey)
        windowVersion = try container.decodeIfPresent(Int.self, forKey: .windowVersion)
        chats = try container.decodeIfPresent([String: String].self, forKey: .chats) ?? [:]
        runs = try container.decodeIfPresent([String: FreebuffHostedCachedRun].self, forKey: .runs) ?? [:]
    }
}

extension FreebuffHostedCachedRun {
    /// The `VALUES` tuple for this run under `account` at `generation`, shared by upsert and
    /// migration inserts (both name the same column list).
    func valuesSQL(account: String, generation: Int64) -> String {
        func lit(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
        }
        func lit(_ value: String?) -> String { value.map(lit) ?? "NULL" }
        func real(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "NULL" }
            return String(value)
        }
        let eventMs: String
        if let date = OpenUsageISO8601.date(from: run.finishedAt ?? run.createdAt) {
            eventMs = String(Int64((date.timeIntervalSince1970 * 1_000).rounded()))
        } else if let receipt {
            eventMs = real(receipt.timestampMs)
        } else {
            eventMs = "NULL"
        }
        return """
            (\(lit(account)), \(lit(run.id)), \(lit(run.chatId)), \(lit(run.status)), \(lit(run.model)),
             \(lit(run.agent)), \(lit(run.createdAt)), \(lit(run.finishedAt)), \(eventMs), \(lit(cursor)),
             \(metricsVersion.map(String.init) ?? "NULL"),
             \(real(retryAfter.map { $0.timeIntervalSince1970 * 1_000 })),
             \(lit(receipt?.metricsJSON)), \(real(receipt?.timestampMs)), \(generation))
            """
    }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
