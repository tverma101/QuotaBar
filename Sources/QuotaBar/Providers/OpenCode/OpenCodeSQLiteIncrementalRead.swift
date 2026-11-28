import Foundation

/// Reads an OpenCode 2 database's hosted usage without re-reading the whole message table.
///
/// The full data query reads every assistant turn's JSON on every pass. On an active OpenCode
/// install that is hundreds of megabytes, and each background pass runs in a fresh scan worker, so
/// none of it was reused. OpenCode stamps `time_updated` on every write to a `session_message` row,
/// so this read keeps a checkpoint of every assistant row and asks SQLite only for rows updated at
/// or after the last read's newest stamp (minus a margin).
///
/// Before trusting the checkpoint, each read compares three totals over every assistant row with
/// the checkpoint's copy: the row count, the rowid sum, and the update-stamp sum. A deleted row
/// (a revert, a deleted session), a row inserted with an old stamp (an imported or migrated
/// session), or a re-inserted row moves at least one of them, and the read then starts over from
/// the whole table. So does any schema change, a checkpoint older than a day, a clock that moved
/// backwards, or a layout change.
///
/// Only the v2 table is checkpointed. In a mid-migration (mixed) store the remaining v1 rows are
/// re-read in full on every pass, as before; OpenCode 2 no longer writes to that table.
enum OpenCodeSQLiteIncrementalRead {
    typealias Row = OpenCodeUsageScanner.Row

    /// Change it whenever `OpenCodeDatabaseSQL.incrementalSQL` or the row parsing changes, so older
    /// checkpoints are rebuilt rather than mixed with rows read by different rules.
    static let queryVersion: UInt32 = 1
    /// A complete read at least this often, so nothing a fingerprint cannot see survives long.
    static let fullReadInterval: TimeInterval = 24 * 60 * 60
    /// Rows stamped this long before the watermark are read again: it covers a write stamped just
    /// before one read and committed just after it, and small clock adjustments.
    static let watermarkMarginMs: Int64 = 15 * 60 * 1_000

    struct Fingerprint: Equatable, Sendable {
        var count: Int64
        var rowIDSum: Int64
        var stampSum: Int64
    }

    struct Result {
        /// Hosted usage rows inside the window, oldest first. Nil when a row carries malformed
        /// accounting values (the caller rejects the database, as the full query did).
        var rows: [Row]?
        /// The earliest Go usage in the whole history, across both tables.
        var anchorMs: Double?
        /// Whether this read had to re-read the whole table.
        var readWholeTable: Bool
    }

    enum ReadError: LocalizedError {
        case malformedOutput
        case inconsistentSnapshot

        var errorDescription: String? {
            switch self {
            case .malformedOutput: "incremental usage query returned an unexpected result"
            case .inconsistentSnapshot: "incremental usage query returned an inconsistent snapshot"
            }
        }
    }

    static func read(
        sqlite: SQLiteAccessing,
        path: String,
        schema: OpenCodeDatabaseSchema,
        cutoffMs: Int,
        maximumTimestampMs: Double,
        now: Date,
        store: OpenCodeSQLiteCheckpointStore
    ) throws -> Result {
        let nowMs = Int64((now.timeIntervalSince1970 * 1_000).rounded(.down))
        var prior = store.load(path: path)
        if let checkpoint = prior,
           checkpoint.layout != schema
            || checkpoint.needsFullRead(at: now)
            || nowMs < checkpoint.watermarkMs - watermarkMarginMs {
            prior = nil
        }

        var checkpoint: OpenCodeSQLiteCheckpoint?
        var output: Output?
        if let prior {
            let incremental = try query(
                sqlite: sqlite, path: path, schema: schema,
                changedSinceMs: prior.watermarkMs - watermarkMarginMs, cutoffMs: cutoffMs
            )
            output = incremental
            checkpoint = merge(incremental, into: prior, path: path, layout: schema, now: now, nowMs: nowMs)
        }
        let readWholeTable = checkpoint == nil
        if checkpoint == nil {
            let full = try query(sqlite: sqlite, path: path, schema: schema, changedSinceMs: nil, cutoffMs: cutoffMs)
            output = full
            // Every part of one statement reads the same snapshot, so a whole-table read that does
            // not add up means the output itself is wrong.
            guard let rebuilt = merge(full, into: nil, path: path, layout: schema, now: now, nowMs: nowMs) else {
                throw ReadError.inconsistentSnapshot
            }
            checkpoint = rebuilt
        }
        guard let checkpoint, let output else { throw ReadError.inconsistentSnapshot }
        if checkpoint != prior {
            store.save(checkpoint)
        }

        var result = materialize(checkpoint, cutoffMs: cutoffMs, maximumTimestampMs: maximumTimestampMs)
        result.readWholeTable = readWholeTable
        if let legacyAnchorMs = output.legacyAnchorMs {
            result.anchorMs = Swift.min(result.anchorMs ?? legacyAnchorMs, legacyAnchorMs)
        }
        if let legacyRows = output.legacyRows, result.rows != nil {
            guard let parsed = OpenCodeUsageScanner.parseRows(legacyRows, maximumTimestampMs: maximumTimestampMs) else {
                result.rows = nil
                return result
            }
            result.rows?.append(contentsOf: parsed)
        }
        return result
    }

    /// Hosted rows inside the window, oldest first (the full query's index order), and the v2 part
    /// of the Go anchor.
    static func materialize(
        _ checkpoint: OpenCodeSQLiteCheckpoint,
        cutoffMs: Int,
        maximumTimestampMs: Double
    ) -> Result {
        let cutoff = Double(cutoffMs)
        var anchorMs: Double?
        var usage: [(rowID: Int64, row: Row)] = []
        usage.reserveCapacity(checkpoint.rows.count)
        var malformed = false
        for (rowID, stored) in checkpoint.rows {
            guard let hosted = stored.hosted else { continue }
            if hosted.anchorsGo, let createdMs = hosted.createdMs {
                anchorMs = Swift.min(anchorMs ?? createdMs, createdMs)
            }
            if let createdMs = hosted.createdMs, createdMs < cutoff { continue }
            switch hosted.parsed {
            case .malformed:
                malformed = true
            case .noUsage:
                continue
            case .usage(let row):
                if row.ms > maximumTimestampMs {
                    malformed = true
                } else {
                    usage.append((rowID, row))
                }
            }
        }
        guard !malformed else { return Result(rows: nil, anchorMs: anchorMs, readWholeTable: false) }
        usage.sort { $0.row.ms != $1.row.ms ? $0.row.ms < $1.row.ms : $0.rowID < $1.rowID }
        return Result(rows: usage.map(\.row), anchorMs: anchorMs, readWholeTable: false)
    }

    // MARK: - Query

    struct Output {
        var databaseSchemaVersion: Int64
        var fingerprint: Fingerprint
        var maxUpdatedMs: Int64?
        var changed: [(rowID: Int64, updatedMs: Int64)]
        var hosted: [Int64: OpenCodeSQLiteCheckpoint.Hosted]
        /// The v1 rows' data payload (mixed layouts only).
        var legacyRows: String?
        var legacyAnchorMs: Double?
    }

    private static func query(
        sqlite: SQLiteAccessing,
        path: String,
        schema: OpenCodeDatabaseSchema,
        changedSinceMs: Int64?,
        cutoffMs: Int
    ) throws -> Output {
        let sql = OpenCodeDatabaseSQL.incrementalSQL(schema: schema, changedSinceMs: changedSinceMs, cutoffMs: cutoffMs)
        guard let text = try sqlite.queryValue(path: path, sql: sql),
              let output = parse(text, mixed: schema == .mixed)
        else { throw ReadError.malformedOutput }
        return output
    }

    static func parse(_ text: String, mixed: Bool) -> Output? {
        let parts = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard parts.count == (mixed ? 5 : 3),
              let schemaVersion = Int64(parts[0].trimmingCharacters(in: .whitespaces)),
              let stats = json(parts[1]) as? [Any], stats.count == 5,
              let count = int64(stats[0]), let rowIDSum = int64(stats[1]), let stampSum = int64(stats[2]),
              let changedEntries = stats[4] as? [Any],
              let hostedEntries = json(parts[2]) as? [Any]
        else { return nil }
        let maxUpdatedMs: Int64?
        if stats[3] is NSNull {
            maxUpdatedMs = nil
        } else {
            guard let value = int64(stats[3]) else { return nil }
            maxUpdatedMs = value
        }

        var changed: [(rowID: Int64, updatedMs: Int64)] = []
        changed.reserveCapacity(changedEntries.count)
        for entry in changedEntries {
            guard let pair = entry as? [Any], pair.count == 2,
                  let rowID = int64(pair[0]), let updatedMs = int64(pair[1])
            else { return nil }
            changed.append((rowID, updatedMs))
        }

        var hosted: [Int64: OpenCodeSQLiteCheckpoint.Hosted] = [:]
        hosted.reserveCapacity(hostedEntries.count)
        for element in hostedEntries {
            guard let entry = element as? [Any], entry.count == 7,
                  let rowID = int64(entry[5]),
                  let anchors = int64(entry[6])
            else { return nil }
            hosted[rowID] = .init(
                createdMs: ProviderParse.number(entry[0]),
                anchorsGo: anchors != 0,
                parsed: OpenCodeUsageScanner.parseRow(entry)
            )
        }

        var output = Output(
            databaseSchemaVersion: schemaVersion,
            fingerprint: .init(count: count, rowIDSum: rowIDSum, stampSum: stampSum),
            maxUpdatedMs: maxUpdatedMs,
            changed: changed,
            hosted: hosted
        )
        if mixed {
            output.legacyRows = String(parts[3])
            let anchorText = parts[4].trimmingCharacters(in: .whitespaces)
            if anchorText != "null" {
                guard let anchor = Double(anchorText) else { return nil }
                output.legacyAnchorMs = anchor
            }
        }
        return output
    }

    /// Applies `output` to `prior` (or starts from nothing). Nil when the result does not match the
    /// table's fingerprint, or the schema changed since `prior`.
    private static func merge(
        _ output: Output,
        into prior: OpenCodeSQLiteCheckpoint?,
        path: String,
        layout: OpenCodeDatabaseSchema,
        now: Date,
        nowMs: Int64
    ) -> OpenCodeSQLiteCheckpoint? {
        if let prior, prior.databaseSchemaVersion != output.databaseSchemaVersion { return nil }
        var rows = prior?.rows ?? [:]
        var placedHosted = 0
        for (rowID, updatedMs) in output.changed {
            let hosted = output.hosted[rowID]
            if hosted != nil { placedHosted += 1 }
            rows[rowID] = .init(updatedMs: updatedMs, hosted: hosted)
        }
        // A hosted row is always one of the changed rows of the same statement.
        guard placedHosted == output.hosted.count else { return nil }
        let checkpoint = OpenCodeSQLiteCheckpoint(
            path: path,
            layout: layout,
            databaseSchemaVersion: output.databaseSchemaVersion,
            fullReadAt: prior?.fullReadAt ?? now,
            watermarkMs: Swift.min(output.maxUpdatedMs ?? 0, nowMs),
            rows: rows
        )
        guard checkpoint.fingerprint == output.fingerprint else { return nil }
        return checkpoint
    }

    private static func json(_ text: Substring) -> Any? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func int64(_ value: Any) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded(.towardZero) == double else { return nil }
        return number.int64Value
    }
}
