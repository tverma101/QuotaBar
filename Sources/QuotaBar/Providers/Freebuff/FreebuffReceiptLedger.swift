import CoreFoundation
import Foundation

/// Reads QuotaBar's own receipt ledger (`~/.quotabar/provider-usage.sqlite3`) as a supplement to
/// the hosted history API.
///
/// The hosted API's receipt for a run trails the steps a local TPS feeder has already measured
/// while that run is still in flight. The ledger stores one receipt per measured step under
/// `runID:stepID`, so a run's measured output is the sum of its steps.
///
/// Only runs the hosted store already knows are eligible (the caller matches by exact run id),
/// so a ledger from another account or provider can never introduce new runs into this account's
/// totals; steps are matched by run id and different providers' totals are never added together. Only runs still in flight are extended: a finished run's hosted receipt is the
/// authoritative final measurement, and the ledger is not proven to be a superset of it. Each
/// run keeps the *larger* of the two in-flight measurements, never their sum.
struct FreebuffReceiptLedger: Sendable {
    private static let inFlightStatuses: Set<String> = ["queued", "running"]
    var sqlite: any SQLiteAccessing
    var path: String

    init(
        sqlite: any SQLiteAccessing = NativeSQLiteAccessor(allowsReadWriteFallback: false),
        path: String = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".quotabar/provider-usage.sqlite3").path
    ) {
        self.sqlite = sqlite
        self.path = path
    }

    /// Output tokens per run id, summed across that run's step receipts.
    func outputTokensByRun() throws -> [String: Int] {
        guard FileManager.default.fileExists(atPath: path) else { return [:] }
        // Group in SQL so the whole 15k-row ledger never crosses the bridge as per-row JSON.
        // `response_id` is `runID:stepID`; an id without a step keeps its whole text as the run.
        // A step recorded under two subscriptions of one provider is deduped by the inner max.
        // Steps are then summed per provider+run, and a run id seen under more than one provider
        // is skipped as ambiguous: different providers or accounts are never combined. Rows
        // outside the writer's own 1...10_000_000 integer contract are ignored.
        let sql = """
        SELECT COALESCE(json_group_array(json_object('run', run_id, 'tokens', tokens)), '[]') FROM (
          SELECT run_id, sum(provider_tokens) AS tokens FROM (
            SELECT provider_id, run_id, sum(tokens) AS provider_tokens FROM (
              SELECT provider_id,
                     substr(response_id, 1, instr(response_id || ':', ':') - 1) AS run_id,
                     max(output_tokens) AS tokens
              FROM receipts
              WHERE typeof(output_tokens) = 'integer' AND output_tokens BETWEEN 1 AND 10000000
              GROUP BY provider_id, response_id
            )
            GROUP BY provider_id, run_id
          )
          GROUP BY run_id
          HAVING count(*) = 1
        )
        """
        let text: String?
        do {
            text = try sqlite.queryValue(path: path, sql: sql)
        } catch let error as SQLiteError {
            // A fresh ledger with no receipts table simply has nothing to add.
            if case .queryFailed(let message) = error,
               message.localizedCaseInsensitiveContains("no such table") { return [:] }
            throw error
        }
        guard let text, let data = text.data(using: .utf8),
              let rows = (try JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        else { return [:] }
        var result: [String: Int] = [:]
        for row in rows {
            guard let run = row["run"] as? String, !run.isEmpty,
                  let tokens = row["tokens"] as? NSNumber, tokens.intValue > 0 else { continue }
            result[run] = tokens.intValue
        }
        return result
    }

    /// Extends each in-flight hosted receipt whose run the ledger measured further than the
    /// history API did. A finished run, a receipt with no usage object, or an already larger count
    /// is left byte-for-byte unchanged.
    func extending(_ receipts: [FreebuffUsageReceipt]) throws -> [FreebuffUsageReceipt] {
        guard !receipts.isEmpty else { return receipts }
        // A finished run is never extended, so skip the whole-ledger scan when nothing is eligible.
        let hasInFlightRun = receipts.contains { receipt in
            receipt.id.hasPrefix("cloud:")
                && receipt.runStatus.map(Self.inFlightStatuses.contains) == true
        }
        guard hasInFlightRun else { return receipts }
        let byRun = try outputTokensByRun()
        guard !byRun.isEmpty else { return receipts }
        return receipts.map { receipt in
            let prefix = "cloud:"
            guard receipt.id.hasPrefix(prefix),
                  let status = receipt.runStatus, Self.inFlightStatuses.contains(status),
                  let measured = byRun[String(receipt.id.dropFirst(prefix.count))],
                  var object = ProviderParse.jsonObject(Data(receipt.metricsJSON.utf8)),
                  var usage = object["usage"] as? [String: Any],
                  let reported = Self.count(usage["outputTokens"]),
                  measured > reported,
                  // The fold rejects reasoning beyond output; never build a receipt it would reject.
                  (Self.count(usage["reasoningOutputTokens"]) ?? 0) <= measured
            else { return receipt }
            // The fold always adds input + output, so an overflow is unsafe even when the
            // receipt reports no total of its own.
            if let input = Self.count(usage["inputTokens"]) {
                let (total, overflow) = input.addingReportingOverflow(measured)
                guard !overflow else { return receipt }
                if usage["totalTokens"] != nil { usage["totalTokens"] = total }
            }
            usage["outputTokens"] = measured
            object["usage"] = usage
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                  let json = String(data: data, encoding: .utf8) else { return receipt }
            var extended = receipt
            extended.metricsJSON = json
            return extended
        }
    }

    /// A JSON number, never a boolean (which bridges as `NSNumber` too).
    private static func count(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.intValue
    }
}
