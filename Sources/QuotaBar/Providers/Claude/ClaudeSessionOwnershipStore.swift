import Darwin
import Foundation

/// The ownership a Claude session's preamble declared, for one exact revision of the file.
struct ClaudeSessionOwnershipRecord: Equatable, Sendable {
    var size: Int
    var mtime: Date
    var attributeMtime: Date?
    var organizationID: String?
    var accountID: String?
    var isAmbiguous: Bool

    func matches(_ file: JSONLScanning.DiscoveredFile) -> Bool {
        size == file.size && mtime == file.mtime && attributeMtime == file.attributeMtime
    }
}

/// Keeps `ClaudeSessionOwnershipIndex` answers across processes.
///
/// Each background pass runs in a fresh scan worker, so the in-memory index started empty and every
/// pass re-read the preamble of every session file to learn which account owns it. Answers are stored
/// against the same exact revision the in-memory index checks (size, content and attribute
/// modification times), so a changed session is always read again. The file is a private local cache
/// beside the scan caches; anything unreadable is ignored and rebuilt.
struct ClaudeSessionOwnershipStore: Sendable {
    let url: URL

    private static let magic: UInt32 = 0x4f43_4251 // "QBCO"
    private static let formatVersion: UInt32 = 1
    private static let maximumBytes = 32 * 1_024 * 1_024
    private static let diagnosticKey = "claude.session.ownership-store"

    /// Nil under tests, which must never read or write the real Application Support caches.
    static let standard: ClaudeSessionOwnershipStore? = LogFile.isRunningUnderTest
        ? nil
        : ClaudeSessionOwnershipStore(
            url: JSONLScanCachePaths.defaultDirectory.appendingPathComponent("claude-session-owners.bin")
        )

    func load() -> [String: ClaudeSessionOwnershipRecord] {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [:] }
        guard data.count <= Self.maximumBytes, let records = Self.decode(data) else {
            DiagnosticGate.logOnce(for: Self.diagnosticKey + ".decode") {
                AppLog.warn(LogTag.plugin("claude"), "session ownership cache was unreadable; rebuilding it")
            }
            return [:]
        }
        return records
    }

    /// Saves `records`, dropping sessions whose files no longer exist.
    func save(_ records: [String: ClaudeSessionOwnershipRecord]) {
        let present = records.filter { Darwin.access($0.key, F_OK) == 0 }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try Self.encode(present).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            DiagnosticGate.clearFailure(Self.diagnosticKey)
        } catch {
            DiagnosticGate.logOnce(for: Self.diagnosticKey) {
                AppLog.warn(LogTag.plugin("claude"), "session ownership cache could not be saved: \(error.localizedDescription)")
            }
        }
    }

    static func encode(_ records: [String: ClaudeSessionOwnershipRecord]) -> Data {
        var writer = LocalBinaryWriter(reservingCapacity: 64 + records.count * 200)
        writer.u32(magic)
        writer.u32(formatVersion)
        writer.varint(UInt64(records.count))
        for (path, record) in records {
            var flags: UInt8 = 0
            if record.attributeMtime != nil { flags |= 1 }
            if record.organizationID != nil { flags |= 2 }
            if record.accountID != nil { flags |= 4 }
            if record.isAmbiguous { flags |= 8 }
            writer.string(path)
            writer.u8(flags)
            writer.i64(Int64(record.size))
            writer.date(record.mtime)
            if let attributeMtime = record.attributeMtime { writer.date(attributeMtime) }
            if let organizationID = record.organizationID { writer.string(organizationID) }
            if let accountID = record.accountID { writer.string(accountID) }
        }
        writer.appendChecksum()
        return writer.data
    }

    static func decode(_ data: Data) -> [String: ClaudeSessionOwnershipRecord]? {
        guard var reader = LocalBinaryReader(checksummed: data),
              reader.u32() == magic, reader.u32() == formatVersion,
              let count = reader.count()
        else { return nil }
        var records: [String: ClaudeSessionOwnershipRecord] = [:]
        records.reserveCapacity(count)
        for _ in 0..<count {
            guard let path = reader.string(),
                  let flags = reader.u8(), flags & ~15 == 0,
                  let size = reader.i64(),
                  let mtime = reader.date()
            else { return nil }
            var record = ClaudeSessionOwnershipRecord(
                size: Int(size), mtime: mtime, attributeMtime: nil,
                organizationID: nil, accountID: nil, isAmbiguous: flags & 8 != 0
            )
            if flags & 1 != 0 {
                guard let value = reader.date() else { return nil }
                record.attributeMtime = value
            }
            if flags & 2 != 0 {
                guard let value = reader.string() else { return nil }
                record.organizationID = value
            }
            if flags & 4 != 0 {
                guard let value = reader.string() else { return nil }
                record.accountID = value
            }
            records[path] = record
        }
        guard reader.isAtEnd else { return nil }
        return records
    }
}
