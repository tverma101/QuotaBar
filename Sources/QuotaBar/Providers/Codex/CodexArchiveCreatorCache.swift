import Darwin
import Foundation

/// Remembers which account created each compressed Codex archive.
///
/// Shared-home attribution reads the start of every rollout to find its `creator_account_id`. For a
/// `.jsonl.zst` archive that means running `zstd`, and every background pass runs in a fresh worker
/// process, so each pass spawned one `zstd` per archive for every Codex home. Archives are finished
/// sessions that Codex does not rewrite, so the answer is stored against the file's exact stat stamp
/// and kept beside the scan caches. Any change to the file — another inode, size, modification or
/// status-change time — misses and reads the archive again. A read that fails is never stored.
final class CodexArchiveCreatorCache: @unchecked Sendable {
    enum Peek: Equatable, Sendable {
        case creator(String)
        case noCreator

        var creator: String? {
            if case .creator(let value) = self { return value }
            return nil
        }
    }

    struct Stamp: Equatable, Sendable {
        var device: UInt64
        var inode: UInt64
        var size: Int64
        var modifiedNanoseconds: Int64
        var changedNanoseconds: Int64
    }

    private struct Entry {
        var stamp: Stamp
        var peek: Peek
    }

    static let shared = CodexArchiveCreatorCache(
        url: LogFile.isRunningUnderTest
            ? nil
            : JSONLScanCachePaths.defaultDirectory.appendingPathComponent("codex-archive-creators.bin")
    )

    private static let magic: UInt32 = 0x4143_4251 // "QBCA"
    private static let formatVersion: UInt32 = 1
    private static let maximumBytes = 8 * 1_024 * 1_024
    private static let diagnosticKey = "codex.archive-creators"

    private let url: URL?
    private let lock = NSLock()
    private var entries: [String: Entry]?
    private var isDirty = false

    /// `url` nil keeps the memo in this process only.
    init(url: URL?) {
        self.url = url
    }

    /// The archive's creator, reading it with `peek` only when no stored answer matches the file.
    /// `peek` returns nil when the archive could not be read.
    func creator(path: String, peek: () -> Peek?) -> String? {
        guard let stamp = Self.stamp(path) else { return peek()?.creator }
        let stored: Peek? = lock.withLock {
            guard let entry = loadedEntries()[path], entry.stamp == stamp else { return nil }
            return entry.peek
        }
        if let stored { return stored.creator }
        guard let result = peek() else { return nil }
        lock.withLock {
            var current = loadedEntries()
            current[path] = Entry(stamp: stamp, peek: result)
            entries = current
            isDirty = true
        }
        return result.creator
    }

    /// Persists answers learned since the last save. Archives that no longer exist are dropped.
    func saveIfNeeded() {
        guard let url else { return }
        let data: Data? = lock.withLock {
            guard isDirty, var current = entries else { return nil }
            current = current.filter { Self.stamp($0.key) != nil }
            entries = current
            isDirty = false
            return Self.encode(current)
        }
        guard let data else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            DiagnosticGate.clearFailure(Self.diagnosticKey)
        } catch {
            DiagnosticGate.logOnce(for: Self.diagnosticKey) {
                AppLog.warn(LogTag.plugin("codex"), "archive attribution cache could not be saved: \(error.localizedDescription)")
            }
        }
    }

    static func stamp(_ path: String) -> Stamp? {
        var value = stat()
        guard stat(path, &value) == 0 else { return nil }
        return Stamp(
            device: UInt64(bitPattern: Int64(value.st_dev)),
            inode: UInt64(value.st_ino),
            size: Int64(value.st_size),
            modifiedNanoseconds: Int64(value.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(value.st_mtimespec.tv_nsec),
            changedNanoseconds: Int64(value.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(value.st_ctimespec.tv_nsec)
        )
    }

    /// Caller holds `lock`.
    private func loadedEntries() -> [String: Entry] {
        if let entries { return entries }
        let loaded = url.flatMap(Self.load) ?? [:]
        entries = loaded
        return loaded
    }

    private static func load(_ url: URL) -> [String: Entry]? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        guard data.count <= maximumBytes, let entries = decode(data) else {
            DiagnosticGate.logOnce(for: diagnosticKey + ".decode") {
                AppLog.warn(LogTag.plugin("codex"), "archive attribution cache was unreadable; rebuilding it")
            }
            return nil
        }
        return entries
    }

    private static func encode(_ entries: [String: Entry]) -> Data {
        var writer = LocalBinaryWriter(reservingCapacity: 64 + entries.count * 160)
        writer.u32(magic)
        writer.u32(formatVersion)
        writer.varint(UInt64(entries.count))
        for (path, entry) in entries {
            writer.string(path)
            writer.u64(entry.stamp.device)
            writer.u64(entry.stamp.inode)
            writer.i64(entry.stamp.size)
            writer.i64(entry.stamp.modifiedNanoseconds)
            writer.i64(entry.stamp.changedNanoseconds)
            switch entry.peek {
            case .noCreator:
                writer.u8(0)
            case .creator(let creator):
                writer.u8(1)
                writer.string(creator)
            }
        }
        writer.appendChecksum()
        return writer.data
    }

    private static func decode(_ data: Data) -> [String: Entry]? {
        guard var reader = LocalBinaryReader(checksummed: data),
              reader.u32() == magic, reader.u32() == formatVersion,
              let count = reader.count()
        else { return nil }
        var entries: [String: Entry] = [:]
        entries.reserveCapacity(count)
        for _ in 0..<count {
            guard let path = reader.string(),
                  let device = reader.u64(), let inode = reader.u64(), let size = reader.i64(),
                  let modified = reader.i64(), let changed = reader.i64(),
                  let kind = reader.u8()
            else { return nil }
            let peek: Peek
            switch kind {
            case 0:
                peek = .noCreator
            case 1:
                guard let creator = reader.string() else { return nil }
                peek = .creator(creator)
            default:
                return nil
            }
            entries[path] = Entry(
                stamp: Stamp(
                    device: device, inode: inode, size: size,
                    modifiedNanoseconds: modified, changedNanoseconds: changed
                ),
                peek: peek
            )
        }
        guard reader.isAtEnd else { return nil }
        return entries
    }
}
