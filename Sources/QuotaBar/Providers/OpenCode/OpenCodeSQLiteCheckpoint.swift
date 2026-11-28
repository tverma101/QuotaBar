import Foundation

/// What `OpenCodeSQLiteIncrementalRead` knows about one database's v2 `session_message` table after
/// a read: every assistant row, keyed by rowid, with the hosted usage it carried.
///
/// Non-hosted assistant rows are kept too (with no usage). The next read compares the table's row
/// count, rowid sum, and update-stamp sum with this copy, so every row has to be here for a
/// deleted, re-inserted, or back-dated row to show up as a mismatch.
struct OpenCodeSQLiteCheckpoint: Equatable, Sendable {
    typealias Row = OpenCodeUsageScanner.Row
    typealias ParsedRow = OpenCodeUsageScanner.ParsedRow

    /// One assistant row.
    struct Stored: Equatable, Sendable {
        var updatedMs: Int64
        /// Nil when the row is not a valid hosted-provider turn (the data query skips it).
        var hosted: Hosted?
    }

    /// A hosted-provider turn, whatever the window.
    struct Hosted: Equatable, Sendable {
        /// `time_created`; nil when it was not a number (the row is then always malformed).
        var createdMs: Double?
        /// The turn counts toward the Go monthly-cycle anchor: an `opencode-go` turn with a
        /// numeric recorded cost.
        var anchorsGo: Bool
        var parsed: ParsedRow
    }

    var path: String
    /// `.v2` or `.mixed`. A layout change rebuilds the checkpoint.
    var layout: OpenCodeDatabaseSchema
    /// `PRAGMA schema_version` at the read. Any table or index change rebuilds the checkpoint.
    var databaseSchemaVersion: Int64
    /// When the last complete (not incremental) read ran.
    var fullReadAt: Date
    /// The newest `time_updated` the read saw, capped at the read's own clock.
    var watermarkMs: Int64
    var rows: [Int64: Stored]

    func needsFullRead(at now: Date) -> Bool {
        let age = now.timeIntervalSince(fullReadAt)
        return age < 0 || age >= OpenCodeSQLiteIncrementalRead.fullReadInterval
    }

    /// The fingerprint the next read checks against the table.
    var fingerprint: OpenCodeSQLiteIncrementalRead.Fingerprint {
        var rowIDSum: Int64 = 0
        var stampSum: Int64 = 0
        for (rowID, stored) in rows {
            rowIDSum &+= rowID
            stampSum &+= stored.updatedMs % OpenCodeDatabaseSQL.stampModulus
        }
        return .init(count: Int64(rows.count), rowIDSum: rowIDSum, stampSum: stampSum)
    }
}

/// Persists `OpenCodeSQLiteCheckpoint`s so short-lived scan workers resume from the last read
/// instead of re-reading the whole message table. One small binary file per database, written
/// atomically; anything unreadable is ignored and the next read starts over.
struct OpenCodeSQLiteCheckpointStore: Sendable {
    let directory: URL

    private static let magic: UInt32 = 0x434f_4251 // "QBOC"
    private static let formatVersion: UInt32 = 1
    private static let maximumBytes = 128 * 1_024 * 1_024
    private static let diagnosticKey = "opencode.sqlite.checkpoint"

    /// Nil under tests, which pass their own directory when they want persistence.
    static let standard: OpenCodeSQLiteCheckpointStore? = LogFile.isRunningUnderTest
        ? nil
        : OpenCodeSQLiteCheckpointStore(directory: JSONLScanCachePaths.defaultDirectory)

    func url(for path: String) -> URL {
        directory.appendingPathComponent("opencode-sqlite-\(JSONLScanCachePaths.stableFingerprint(path)).bin")
    }

    func load(path: String) -> OpenCodeSQLiteCheckpoint? {
        guard let data = try? Data(contentsOf: url(for: path), options: .mappedIfSafe) else { return nil }
        guard data.count <= Self.maximumBytes, let checkpoint = Self.decode(data), checkpoint.path == path else {
            DiagnosticGate.logOnce(for: Self.diagnosticKey + ".decode") {
                AppLog.warn(LogTag.plugin("opencode"), "usage checkpoint was unreadable; reading the whole database")
            }
            return nil
        }
        return checkpoint
    }

    func save(_ checkpoint: OpenCodeSQLiteCheckpoint) {
        let url = url(for: checkpoint.path)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try Self.encode(checkpoint).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            DiagnosticGate.clearFailure(Self.diagnosticKey)
        } catch {
            DiagnosticGate.logOnce(for: Self.diagnosticKey) {
                AppLog.warn(LogTag.plugin("opencode"), "usage checkpoint could not be saved: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Codec

    private enum Kind {
        static let notHosted: UInt8 = 0
        static let noUsage: UInt8 = 1
        static let malformed: UInt8 = 2
        static let usage: UInt8 = 3
        static let mask: UInt8 = 0x0F
        static let anchorsGo: UInt8 = 0x10
        static let hasCreated: UInt8 = 0x20
        static let hasCost: UInt8 = 0x40
        static let tokenCountSaturated: UInt8 = 0x80
    }

    static func encode(_ checkpoint: OpenCodeSQLiteCheckpoint) -> Data {
        var strings: [String] = []
        var stringIndex: [String: Int] = [:]
        func intern(_ value: String) -> Int {
            if let index = stringIndex[value] { return index }
            stringIndex[value] = strings.count
            strings.append(value)
            return strings.count - 1
        }

        var body = LocalBinaryWriter(reservingCapacity: checkpoint.rows.count * 32)
        var previousRowID: Int64 = 0
        for rowID in checkpoint.rows.keys.sorted() {
            let stored = checkpoint.rows[rowID]!
            body.signedVarint(Int(rowID &- previousRowID))
            previousRowID = rowID
            body.signedVarint(Int(stored.updatedMs))
            guard let hosted = stored.hosted else {
                body.u8(Kind.notHosted)
                continue
            }
            var kind: UInt8
            switch hosted.parsed {
            case .noUsage: kind = Kind.noUsage
            case .malformed: kind = Kind.malformed
            case .usage(let row):
                kind = Kind.usage
                if row.cost != nil { kind |= Kind.hasCost }
                if row.tokenCountSaturated { kind |= Kind.tokenCountSaturated }
            }
            if hosted.anchorsGo { kind |= Kind.anchorsGo }
            if hosted.createdMs != nil { kind |= Kind.hasCreated }
            body.u8(kind)
            if let createdMs = hosted.createdMs { body.f64(createdMs) }
            if case .usage(let row) = hosted.parsed {
                if let cost = row.cost { body.f64(cost) }
                body.signedVarint(row.tokens)
                body.varint(UInt64(intern(row.model)))
                body.varint(UInt64(intern(row.providerID)))
            }
        }

        var out = LocalBinaryWriter(reservingCapacity: body.bytes.count + 256)
        out.u32(magic)
        out.u32(formatVersion)
        out.u32(OpenCodeSQLiteIncrementalRead.queryVersion)
        out.string(checkpoint.path)
        out.u8(checkpoint.layout == .mixed ? 2 : 1)
        out.i64(checkpoint.databaseSchemaVersion)
        out.date(checkpoint.fullReadAt)
        out.i64(checkpoint.watermarkMs)
        out.varint(UInt64(strings.count))
        for value in strings { out.string(value) }
        out.varint(UInt64(checkpoint.rows.count))
        out.append(body)
        out.appendChecksum()
        return out.data
    }

    static func decode(_ data: Data) -> OpenCodeSQLiteCheckpoint? {
        guard var reader = LocalBinaryReader(checksummed: data),
              reader.u32() == magic, reader.u32() == formatVersion,
              reader.u32() == OpenCodeSQLiteIncrementalRead.queryVersion,
              let path = reader.string(),
              let layoutTag = reader.u8(),
              let databaseSchemaVersion = reader.i64(),
              let fullReadAt = reader.date(),
              let watermarkMs = reader.i64(),
              let stringCount = reader.count()
        else { return nil }
        let layout: OpenCodeDatabaseSchema
        switch layoutTag {
        case 1: layout = .v2
        case 2: layout = .mixed
        default: return nil
        }
        var strings: [String] = []
        strings.reserveCapacity(stringCount)
        for _ in 0..<stringCount {
            guard let value = reader.string() else { return nil }
            strings.append(value)
        }
        func string() -> String? {
            guard let index = reader.varint(), index < UInt64(strings.count) else { return nil }
            return strings[Int(index)]
        }

        guard let rowCount = reader.count() else { return nil }
        var rows: [Int64: OpenCodeSQLiteCheckpoint.Stored] = [:]
        rows.reserveCapacity(rowCount)
        var rowID: Int64 = 0
        for _ in 0..<rowCount {
            guard let delta = reader.signedVarint(),
                  let updated = reader.signedVarint(),
                  let kind = reader.u8()
            else { return nil }
            rowID &+= Int64(delta)
            let base = kind & Kind.mask
            if base == Kind.notHosted {
                guard kind == Kind.notHosted else { return nil }
                rows[rowID] = .init(updatedMs: Int64(updated), hosted: nil)
                continue
            }
            var createdMs: Double?
            if kind & Kind.hasCreated != 0 {
                guard let value = reader.f64() else { return nil }
                createdMs = value
            }
            let parsed: OpenCodeSQLiteCheckpoint.ParsedRow
            switch base {
            case Kind.noUsage:
                parsed = .noUsage
            case Kind.malformed:
                parsed = .malformed
            case Kind.usage:
                guard let createdMs else { return nil }
                var cost: Double?
                if kind & Kind.hasCost != 0 {
                    guard let value = reader.f64() else { return nil }
                    cost = value
                }
                guard let tokens = reader.signedVarint(),
                      let model = string(),
                      let providerID = string()
                else { return nil }
                parsed = .usage(.init(
                    ms: createdMs,
                    cost: cost,
                    tokens: tokens,
                    tokenCountSaturated: kind & Kind.tokenCountSaturated != 0,
                    model: model,
                    providerID: providerID
                ))
            default:
                return nil
            }
            if base != Kind.usage, kind & (Kind.hasCost | Kind.tokenCountSaturated) != 0 { return nil }
            rows[rowID] = .init(
                updatedMs: Int64(updated),
                hosted: .init(createdMs: createdMs, anchorsGo: kind & Kind.anchorsGo != 0, parsed: parsed)
            )
        }
        guard reader.isAtEnd, rows.count == rowCount else { return nil }
        return OpenCodeSQLiteCheckpoint(
            path: path,
            layout: layout,
            databaseSchemaVersion: databaseSchemaVersion,
            fullReadAt: fullReadAt,
            watermarkMs: watermarkMs,
            rows: rows
        )
    }
}
