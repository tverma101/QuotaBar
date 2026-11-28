import Foundation

/// What `DevinSessionUsageReader` knows about the session database after a read: the newest copy
/// of every metered call up to `maxRowID`, plus what the next read needs to prove that prefix is
/// still intact.
struct DevinSessionUsageCheckpoint: Equatable, Sendable {
    typealias Entry = DevinTranscriptUsageScanner.Entry

    /// One file's identity: inode, modification time, and size. The write-ahead log gets its own
    /// stamp so an un-checkpointed append still counts as a change.
    struct FileStamp: Equatable, Sendable {
        var inode: UInt64
        var modifiedNanoseconds: Int64
        var size: Int64
    }

    /// The newest copy of one call. A copy with no tokens is kept so an older metered copy of the
    /// same request cannot come back on a later merge.
    struct Call: Equatable, Sendable {
        var entry: Entry
    }

    /// `[database, wal]` stamps the read matched, or empty when the files moved during the read.
    var revision: [FileStamp?]
    var databaseInode: UInt64
    var schemaVersion: Int64
    var maxRowID: Int64
    /// `count(*)` of `message_nodes` in the read's snapshot — every row at or below `maxRowID`.
    var rowCount: Int64
    /// When the last complete (not incremental) read ran.
    var fullReadAt: Date
    var calls: [String: Call]

    func needsFullRead(at now: Date) -> Bool {
        let age = now.timeIntervalSince(fullReadAt)
        return age < 0 || age >= DevinSessionUsageReader.fullReadInterval
    }

    /// Calls with tokens, oldest first. A fixed order keeps the folded cost sums identical from one
    /// process to the next (dictionary order is randomized per process).
    var meteredEntries: [Entry] {
        var metered: [(key: String, entry: Entry)] = []
        metered.reserveCapacity(calls.count)
        for (key, call) in calls where call.entry.tokens.totalTokens > 0 {
            metered.append((key, call.entry))
        }
        metered.sort {
            $0.entry.timestamp != $1.entry.timestamp ? $0.entry.timestamp < $1.entry.timestamp : $0.key < $1.key
        }
        return metered.map(\.entry)
    }
}

/// Persists one `DevinSessionUsageCheckpoint` so short-lived scan workers resume from the last
/// read instead of re-extracting the whole database. The file is a small binary record written
/// atomically; anything unreadable is ignored and the next read starts over.
struct DevinSessionUsageCheckpointStore: Sendable {
    let url: URL
    private static let magic: UInt32 = 0x5142_4456 // "QBDV"
    private static let formatVersion: UInt32 = 2
    private static let maximumBytes = 64 * 1_024 * 1_024
    private static let diagnosticKey = "devin.sessions.checkpoint"

    init(url: URL) {
        self.url = url
    }

    /// The checkpoint file for `database`, under QuotaBar's scan-cache directory. Nil under tests,
    /// which pass their own directory when they want persistence.
    static func standard(for database: URL) -> DevinSessionUsageCheckpointStore? {
        guard !LogFile.isRunningUnderTest else { return nil }
        return located(in: JSONLScanCachePaths.defaultDirectory, for: database)
    }

    static func located(in directory: URL, for database: URL) -> DevinSessionUsageCheckpointStore {
        let identity = database.resolvingSymlinksInPath().standardizedFileURL.path
        return DevinSessionUsageCheckpointStore(url: directory.appendingPathComponent(
            "devin-sessions-\(JSONLScanCachePaths.stableFingerprint(identity)).bin"
        ))
    }

    func load() -> DevinSessionUsageCheckpoint? {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            DiagnosticGate.logOnce(for: Self.diagnosticKey + ".read") {
                AppLog.warn(LogTag.plugin("devin"), "session usage checkpoint could not be read: \(error.localizedDescription)")
            }
            return nil
        }
        guard data.count <= Self.maximumBytes, let checkpoint = Self.decode(data) else {
            DiagnosticGate.logOnce(for: Self.diagnosticKey + ".decode") {
                AppLog.warn(LogTag.plugin("devin"), "session usage checkpoint was unreadable; rebuilding it")
            }
            return nil
        }
        return checkpoint
    }

    func save(_ checkpoint: DevinSessionUsageCheckpoint) {
        let data = Self.encode(checkpoint)
        guard data.count <= Self.maximumBytes else {
            DiagnosticGate.logOnce(for: Self.diagnosticKey + ".size") {
                AppLog.warn(LogTag.plugin("devin"), "session usage checkpoint is too large to save; each pass reads the database again")
            }
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            DiagnosticGate.clearFailure(Self.diagnosticKey + ".write")
        } catch {
            DiagnosticGate.logOnce(for: Self.diagnosticKey + ".write") {
                AppLog.warn(LogTag.plugin("devin"), "session usage checkpoint could not be saved: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Binary codec

    static func encode(_ checkpoint: DevinSessionUsageCheckpoint) -> Data {
        var writer = LocalBinaryWriter(reservingCapacity: 64 + checkpoint.calls.count * 64)
        writer.u32(magic)
        writer.u32(formatVersion)
        writer.u8(UInt8(checkpoint.revision.count))
        for stamp in checkpoint.revision {
            guard let stamp else { writer.u8(0); continue }
            writer.u8(1)
            writer.u64(stamp.inode)
            writer.i64(stamp.modifiedNanoseconds)
            writer.i64(stamp.size)
        }
        writer.u64(checkpoint.databaseInode)
        writer.i64(checkpoint.schemaVersion)
        writer.i64(checkpoint.maxRowID)
        writer.i64(checkpoint.rowCount)
        writer.date(checkpoint.fullReadAt)

        var modelIndex: [String: Int] = [:]
        var models: [String] = []
        for call in checkpoint.calls.values where modelIndex[call.entry.model] == nil {
            modelIndex[call.entry.model] = models.count
            models.append(call.entry.model)
        }
        writer.varint(UInt64(models.count))
        for model in models { writer.string(model) }

        writer.varint(UInt64(checkpoint.calls.count))
        for (key, call) in checkpoint.calls {
            let entry = call.entry
            writer.string(key)
            writer.date(entry.timestamp)
            writer.varint(UInt64(modelIndex[entry.model] ?? 0))
            writer.signedVarint(entry.tokens.input)
            writer.signedVarint(entry.tokens.cacheWrite5m)
            writer.signedVarint(entry.tokens.cacheWrite1h)
            writer.signedVarint(entry.tokens.cacheRead)
            writer.signedVarint(entry.tokens.output)
            writer.bool(entry.tokens.isFast)
        }
        writer.appendChecksum()
        return writer.data
    }

    static func decode(_ data: Data) -> DevinSessionUsageCheckpoint? {
        guard var reader = LocalBinaryReader(checksummed: data),
              reader.u32() == magic, reader.u32() == formatVersion,
              let stampCount = reader.u8(), stampCount <= 2
        else { return nil }
        var revision: [DevinSessionUsageCheckpoint.FileStamp?] = []
        for _ in 0..<stampCount {
            guard let present = reader.bool() else { return nil }
            guard present else { revision.append(nil); continue }
            guard let inode = reader.u64(), let modified = reader.i64(), let size = reader.i64() else { return nil }
            revision.append(.init(inode: inode, modifiedNanoseconds: modified, size: size))
        }
        guard let databaseInode = reader.u64(),
              let schemaVersion = reader.i64(),
              let maxRowID = reader.i64(),
              let rowCount = reader.i64(),
              let fullReadAt = reader.date(),
              let modelCount = reader.count()
        else { return nil }
        var models: [String] = []
        models.reserveCapacity(modelCount)
        for _ in 0..<modelCount {
            guard let model = reader.string() else { return nil }
            models.append(model)
        }
        guard let callCount = reader.count() else { return nil }
        var calls: [String: DevinSessionUsageCheckpoint.Call] = [:]
        calls.reserveCapacity(callCount)
        for _ in 0..<callCount {
            guard let key = reader.string(),
                  let timestamp = reader.date(),
                  let model = reader.varint(), model < UInt64(models.count),
                  let input = reader.signedVarint(), let cacheWrite5m = reader.signedVarint(),
                  let cacheWrite1h = reader.signedVarint(), let cacheRead = reader.signedVarint(),
                  let output = reader.signedVarint(), let isFast = reader.bool()
            else { return nil }
            calls[key] = .init(entry: .init(
                timestamp: timestamp,
                model: models[Int(model)],
                tokens: TokenBreakdown(
                    input: input,
                    cacheWrite5m: cacheWrite5m,
                    cacheWrite1h: cacheWrite1h,
                    cacheRead: cacheRead,
                    output: output,
                    isFast: isFast
                )
            ))
        }
        guard reader.isAtEnd else { return nil }
        return DevinSessionUsageCheckpoint(
            revision: revision,
            databaseInode: databaseInode,
            schemaVersion: schemaVersion,
            maxRowID: maxRowID,
            rowCount: rowCount,
            fullReadAt: fullReadAt,
            calls: calls
        )
    }
}
