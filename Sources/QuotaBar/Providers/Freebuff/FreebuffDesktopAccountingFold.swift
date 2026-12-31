import CoreFoundation
import Foundation

extension FreebuffDesktopUsageScanner {
    /// One assistant or mission-manager usage event reduced to what the fold needs. Its JSON is
    /// parsed once, when the database changes, instead of on every fold. Codable so the derived
    /// rows survive in the per-database disk record (see `FreebuffDesktopTurnPersistence`).
    struct DerivedTurn: Codable {
        var id: String
        var timestampMs: Double
        /// `nil` when the receipt carries no usage object at all.
        var usage: DerivedUsage?
        /// The model the receipt named, or the thread's saved selection.
        var savedModel: String?
        /// Whether the model came from the receipt rather than the thread's saved selection.
        var fromReceipt: Bool
        var partial: Bool
        /// The hosted run's terminal status, when known. Optional so older persisted turns decode.
        var runStatus: String?

        /// A partial turn is an actionable gap only when a hosted COMPLETED live run lost or incompletely
        /// reported its receipt (a retry might still recover it). Failed/cancelled runs, imported legacy
        /// history, and local Desktop turns (abort/interrupt/no-metrics facts the SDK never retries) are
        /// explained: the day stays an honest lower bound but raises no warning.
        var isUnexplainedPartial: Bool {
            guard partial, runStatus == "completed", id.hasPrefix("cloud:") else { return false }
            // Imported legacy history arrives as `cloud:import-…` and carries no token metrics by design.
            return !id.hasPrefix("cloud:import-") && !id.hasPrefix("import-")
        }
    }

    /// The counts of one receipt. `invalid` keeps "the field was there but was not a number" apart
    /// from "the field was not there", because the two are reported differently.
    enum Count: Codable, Equatable {
        case absent
        case value(Int)
        case invalid
    }

    enum DerivedUsage: Codable {
        case counts(input: Count, output: Count, cached: Count, reasoning: Count, reportedTotal: Count)
    }

    static func fold(
        hostedReceipts: [FreebuffUsageReceipt], records: [FreebuffDesktopTurnPersistence.Record],
        parseMetrics: @Sendable (String) -> [String: Any]?, now: Date, calendar: Calendar,
        pricing: ModelPricing, modelIdentity: inout FreebuffModelIdentity
    ) throws -> (Scan, Date?) {
        var hostedUnreadableRows = 0
        let hosted = hostedReceipts.compactMap { receipt -> DerivedTurn? in
            if let turn = Self.deriveTurn(receipt.scannerRow, parseMetrics: parseMetrics) { return turn }
            hostedUnreadableRows += 1
            return nil
        }
        let turnsByDatabase = [hosted] + records.map(\.rows)
        let unreadableRows = records.reduce(0) { $0 + $1.unreadableRows } + hostedUnreadableRows
        var accumulator = DailyUsageAccumulator()
        var partialDays: Set<String> = []
        var unexplainedPartialDays: Set<String> = []
        var seen: Set<String> = []
        var nextFutureTimestamp: Date?
        for databaseTurns in turnsByDatabase {
            for turn in databaseTurns {
                try Task.checkCancellation()
                guard !seen.contains(turn.id) else { continue }
                let date = Date(timeIntervalSince1970: turn.timestampMs / 1000)
                guard date <= now else {
                    if nextFutureTimestamp.map({ date < $0 }) ?? true { nextFutureTimestamp = date }
                    continue
                }
                let day = DailyUsageAccumulator.dayKey(from: date, calendar: calendar)
                if turn.partial {
                    partialDays.insert(day)
                    if turn.isUnexplainedPartial { unexplainedPartialDays.insert(day) }
                }
                guard let usage = turn.usage else { continue }
                // A hosted placeholder must not hide a measured older Desktop copy.
                seen.insert(turn.id)
                guard case .counts(let inputCount, let outputCount, let cachedCount,
                                  let reasoningCount, let reportedTotal) = usage else { continue }
                let input = try Self.required(inputCount)
                let output = try Self.required(outputCount)
                let sum = input.addingReportingOverflow(output)
                guard !sum.overflow else { throw FreebuffUsageError.localHistoryUnreadable }
                let total = sum.partialValue
                switch reportedTotal {
                case .absent: break
                case .value(let reported): if reported != total { throw FreebuffUsageError.localHistoryUnreadable }
                case .invalid: throw FreebuffUsageError.localHistoryUnreadable
                }
                guard total > 0 else { continue }
                let cached = try Self.optional(cachedCount)
                let reasoning = try Self.optional(reasoningCount)
                guard cached <= input, reasoning <= output else { throw FreebuffUsageError.localHistoryUnreadable }
                let saved = turn.savedModel
                let identity = saved.map { modelIdentity.resolve($0, pricing: pricing) }
                let route = identity?.route
                let displayName = identity?.displayName
                let legacyWithoutIdentity = displayName == nil && !turn.fromReceipt
                    && !turn.id.hasPrefix("cloud:")
                    && (saved == nil || saved?.hasPrefix("m-") == true || saved?.hasPrefix("fbm1.") == true)
                let model = legacyWithoutIdentity ? FreebuffModelIdentity.olderUsageName : displayName
                    ?? saved.flatMap { (turn.fromReceipt || $0.contains("/")) && !$0.hasPrefix("fbm1.") ? $0 : nil }
                    ?? ModelUsageEntry.unattributedModelName
                // A turn aggregates multiple requests, so do not apply single-request context tiers.
                // Cached input is already in input; reasoning is already in output.
                let cost = route.flatMap { pricing.resolve(model: $0) }?.costDollars(
                    for: TokenBreakdown(input: input - cached, cacheRead: cached, output: output),
                    at: date,
                    applyLongContextRates: false
                )
                accumulator.add(day: day, tokens: total, cost: cost, model: model,
                                canonical: identity?.group, costIsComplete: cost != nil,
                                at: date, calendar: calendar)
                if let cost {
                    accumulator.markEstimatedCost(day: day)
                    accumulator.addApiEstimate(day: day, cost: cost)
                } else if legacyWithoutIdentity {
                    // A retired/missing label on older local records is an explained history gap,
                    // not an actionable pricing failure. Preserve tokens and the lower-bound cost.
                    accumulator.addNamedUnpricedModel(day: day, model: model)
                } else if displayName == nil {
                    // A raw receipt slug nothing names and unattributed streams stay unknown: the app
                    // genuinely cannot tell what served them, so the warning stays honest.
                    accumulator.addUnknownModel(day: day, model: model)
                } else {
                    // The catalog names the model but no public route prices it — an explained gap,
                    // not an unknown model. Tokens count; no warning triangle.
                    accumulator.addNamedUnpricedModel(day: day, model: model)
                }
            }
        }
        if unreadableRows > 0 {
            DiagnosticGate.logOnce(for: "auth.freebuff.history.unreadable-rows") {
                AppLog.warn(
                    LogTag.auth("freebuff"),
                    "\(unreadableRows) history row(s) had no identifier, timestamp, or readable metrics and were skipped"
                )
            }
        }
        let result = Scan(usage: accumulator.build(), partialDays: partialDays, unexplainedPartialDays: unexplainedPartialDays)
        return (result, nextFutureTimestamp)
    }

    // MARK: - Derivation

    /// Reduce the rows SQLite returned to the numbers the fold needs.
    ///
    /// The payload is decoded as `[[String: Any]]` rather than `[[String: String]]` because a JSON
    /// `null` — which is what a NULL column becomes — fails the whole array cast instead of just the
    /// one row that carries it.
    static func deriveTurns(
        from data: Data,
        parseMetrics: @Sendable (String) -> [String: Any]?,
        previous: FreebuffDesktopTurnPersistence.Record?,
        revision: [Revision],
        projection: Data,
        sqlFingerprint: String? = nil
    ) throws -> FreebuffDesktopTurnPersistence.Record {
        guard let decoded = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw FreebuffUsageError.localHistoryUnreadable
        }
        let cached = previous.map { record in
            Dictionary(zip(record.receipts, record.rows), uniquingKeysWith: { first, _ in first })
        } ?? [:]
        var rows: [DerivedTurn] = []
        var receipts: [Data] = []
        rows.reserveCapacity(decoded.count)
        receipts.reserveCapacity(decoded.count)
        var unreadable = 0
        for row in decoded {
            try Task.checkCancellation()
            let fingerprint = FreebuffDesktopAccountingCache.receipt(
                id: text(row["id"]), timestamp: text(row["timestamp"]), metrics: text(row["metrics"]),
                selectedModel: text(row["selectedModel"]), runStatus: text(row["runStatus"])
            )
            // Value fingerprints cover the entire accounting input, including fields that may be
            // edited in place. Only rows in the new projection survive, so deletes are exact too.
            guard let turn = cached[fingerprint] ?? deriveTurn(row, parseMetrics: parseMetrics) else {
                unreadable += 1
                continue
            }
            rows.append(turn)
            receipts.append(fingerprint)
        }
        return FreebuffDesktopTurnPersistence.Record(schema: FreebuffDesktopTurnPersistence.schema, revision: revision, rows: rows,
                          unreadableRows: unreadable, projection: projection, receipts: receipts,
                          sqlFingerprint: sqlFingerprint)
    }

    private static func deriveTurn(
        _ row: [String: Any],
        parseMetrics: @Sendable (String) -> [String: Any]?
    ) -> DerivedTurn? {
        let id = text(row["id"])
        guard !id.isEmpty, let stamp = Double(text(row["timestamp"])), stamp.isFinite else { return nil }
        // Unparseable metrics make this row unreadable, not the whole history: callers count and
        // log skipped rows, matching a missing identifier or timestamp above.
        guard let metrics = parseMetrics(text(row["metrics"])) else { return nil }
        let usage = metrics["usage"] as? [String: Any]
        let recordedModel = (usage?["model"] as? String)?.nilIfEmpty
        let savedModel = recordedModel ?? text(row["selectedModel"]).nilIfEmpty
        var derived = DerivedTurn(
            id: id,
            timestampMs: stamp,
            usage: nil,
            savedModel: savedModel,
            fromReceipt: recordedModel != nil,
            partial: usage == nil || metrics["usageIncomplete"] as? Bool == true,
            runStatus: text(row["runStatus"]).nilIfEmpty
        )
        if let usage {
            derived.usage = .counts(
                input: count(usage["inputTokens"]),
                output: count(usage["outputTokens"]),
                cached: count(usage["cachedInputTokens"]),
                reasoning: count(usage["reasoningOutputTokens"]),
                reportedTotal: count(usage["totalTokens"])
            )
        }
        return derived
    }

    /// A column's text, with a JSON null (or a non-string) read as empty.
    private static func text(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        return (value as? String) ?? ""
    }

    /// A required count: absent and invalid are both "no usable number".
    private static func count(_ value: Any?) -> Count {
        guard let value else { return .absent }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0,
              number.doubleValue < Double(Int.max),
              number.doubleValue.rounded(.towardZero) == number.doubleValue
        else { return .invalid }
        return .value(number.intValue)
    }

    /// A count the receipt must carry.
    private static func required(_ count: Count) throws -> Int {
        switch count {
        case .value(let value): return value
        case .absent, .invalid: throw FreebuffUsageError.localHistoryUnreadable
        }
    }

    /// An optional count: absent counts as zero, invalid is a broken receipt.
    private static func optional(_ count: Count) throws -> Int {
        switch count {
        case .absent: return 0
        case .value(let value): return value
        case .invalid: throw FreebuffUsageError.localHistoryUnreadable
        }
    }
}
