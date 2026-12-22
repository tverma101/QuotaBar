import Darwin
import Foundation

/// Cheap identity/revision facts for proving that an append checkpoint still points at the same file.
/// Size is intentionally separate from identity: an append changes size while device+inode stay stable.
struct AppendOnlyFileRevision: Codable, Equatable, Sendable {
    var device: UInt64
    var inode: UInt64
    var size: UInt64
}

struct AppendOnlyFileModificationTimes: Codable, Equatable, Sendable {
    var mtimeSeconds: Int64
    var mtimeNanoseconds: Int64
    var ctimeSeconds: Int64
    var ctimeNanoseconds: Int64
}

struct AppendOnlyFileStamp: Codable, Equatable, Sendable {
    var revision: AppendOnlyFileRevision
    var modificationTimes: AppendOnlyFileModificationTimes

    var modificationDate: Date {
        Self.date(seconds: modificationTimes.mtimeSeconds, nanoseconds: modificationTimes.mtimeNanoseconds)
    }

    var attributeModificationDate: Date {
        Self.date(seconds: modificationTimes.ctimeSeconds, nanoseconds: modificationTimes.ctimeNanoseconds)
    }

    private static func date(seconds: Int64, nanoseconds: Int64) -> Date {
        // Match Foundation's URLResourceValues conversion (reference-date seconds plus the
        // fractional nanosecond part) so valid cached timestamps compare exactly without a
        // resource-values fallback.
        Date(
            timeIntervalSinceReferenceDate:
                TimeInterval(seconds - 978_307_200) + TimeInterval(nanoseconds) / 1_000_000_000
        )
    }
}

enum AppendOnlyFileProbe {
    /// Total prefix bytes sampled when validating a large append checkpoint. Small files up to this
    /// size are compared in full. Large files spread the same tiny budget across the historical prefix.
    static let anchorBytes = 4 * 1024
    private static let anchorSamples = 9

    static func revision(at url: URL) -> AppendOnlyFileRevision? {
        stamp(at: url)?.revision
    }

    static func modificationTimes(at url: URL) -> AppendOnlyFileModificationTimes? {
        stamp(at: url)?.modificationTimes
    }

    static func stamp(at url: URL) -> AppendOnlyFileStamp? {
        // Follow symlinks in the kernel. Resolving each component in Foundation before asking for
        // the same file's inode and timestamps multiplied the cost of walking a large session tree.
        url.withUnsafeFileSystemRepresentation { path -> AppendOnlyFileStamp? in
            guard let path else { return nil }
            return stamp(cPath: path)
        }
    }

    /// Path-based variant for hot validation loops. Avoids allocating a `URL` when the caller
    /// already has the discovered path string.
    static func stamp(atPath path: String) -> AppendOnlyFileStamp? {
        path.withCString { stamp(cPath: $0) }
    }

    private static func stamp(cPath path: UnsafePointer<CChar>) -> AppendOnlyFileStamp? {
        var value = stat()
        guard Darwin.fstatat(AT_FDCWD, path, &value, 0) == 0 else { return nil }
        return stamp(from: value)
    }

    /// Converts an existing `stat` result without a second metadata syscall. Discovery paths
    /// that already resolved symlinks can reuse one `lstat` for size, mtime, and ctime.
    static func stamp(from value: stat) -> AppendOnlyFileStamp? {
        guard value.st_size >= 0 else { return nil }
        return AppendOnlyFileStamp(
            revision: AppendOnlyFileRevision(
                device: UInt64(value.st_dev),
                inode: UInt64(value.st_ino),
                size: UInt64(value.st_size)
            ),
            modificationTimes: AppendOnlyFileModificationTimes(
                mtimeSeconds: Int64(value.st_mtimespec.tv_sec),
                mtimeNanoseconds: Int64(value.st_mtimespec.tv_nsec),
                ctimeSeconds: Int64(value.st_ctimespec.tv_sec),
                ctimeNanoseconds: Int64(value.st_ctimespec.tv_nsec)
            )
        )
    }

    /// A compact prefix signature for an append checkpoint. For small files it contains the complete
    /// prefix. For large files it samples head/interior/tail positions across the old prefix, catching
    /// replacement, truncate/regrow, and common in-place rewrites without hashing multi-GB history on
    /// every refresh. Device+inode are checked separately by the caller; this signature is a cheap
    /// append-vs-reparse discriminator, not a cryptographic integrity proof against adversarial writes.
    static func anchor(at url: URL, endingAt offset: UInt64, bytes: Int = anchorBytes) -> Data? {
        precondition(bytes > 0)
        guard let revision = revision(at: url), revision.size >= offset else { return nil }
        guard offset > 0 else { return Data() }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        do {
            if offset <= UInt64(bytes) {
                try handle.seek(toOffset: 0)
                guard let data = try handle.read(upToCount: Int(offset)), data.count == Int(offset) else {
                    return nil
                }
                return data
            }

            let sampleBytes = max(32, bytes / anchorSamples)
            let sampleLength = min(UInt64(sampleBytes), offset)
            let maxStart = offset - sampleLength
            var starts: [UInt64] = []
            starts.reserveCapacity(anchorSamples)
            for index in 0..<anchorSamples {
                let start = anchorSamples == 1
                    ? maxStart
                    : UInt64(index) * maxStart / UInt64(anchorSamples - 1)
                if starts.last != start {
                    starts.append(start)
                }
            }

            var signature = Data()
            signature.reserveCapacity(starts.count * (sampleBytes + 12))
            for start in starts {
                try handle.seek(toOffset: start)
                guard let sample = try handle.read(upToCount: Int(sampleLength)),
                      sample.count == Int(sampleLength)
                else { return nil }

                var encodedStart = start.littleEndian
                withUnsafeBytes(of: &encodedStart) { signature.append(contentsOf: $0) }
                var encodedLength = UInt32(sample.count).littleEndian
                withUnsafeBytes(of: &encodedLength) { signature.append(contentsOf: $0) }
                signature.append(sample)
            }
            return signature
        } catch {
            return nil
        }
    }
}

/// In-memory append checkpoints are deliberately bounded. They are an optimization layer over the
/// authoritative parse cache: eviction can make one future refresh do a full parse, but can never make
/// results incorrect. Both entry count and retained-item count are capped so this optimization cannot
/// itself become the long-running RAM leak it exists to prevent.
final class AppendOnlyFileTailCache<Item: Sendable, ParserState: Sendable>: @unchecked Sendable {
    struct Entry: Sendable {
        var revision: AppendOnlyFileRevision
        /// Optional extra guard for consumers that must reject same-size rewrites outside sampled
        /// prefix anchors. Append-only readers may leave this unset and rely on their own stamp.
        var modificationTimes: AppendOnlyFileModificationTimes? = nil
        var offset: UInt64
        var anchor: Data
        var partialLine: Data
        var isDiscardingOversizedLine: Bool
        var parserState: ParserState
        var items: [Item]
        /// Small append fragments can be shared by multiple account folds that observed the same
        /// file revision. Unlike `items`, this never contains historical rows.
        var appendedFromRevision: AppendOnlyFileRevision? = nil
        var appendedFromAnchor: Data? = nil
        var appendedItems: [Item] = []
        var appendedItemsAvailable = false
        /// False after `unloadRetainedItems()` cleared `items` while keeping the append checkpoint.
        /// Distinguished from a real empty parse (`items.isEmpty && itemsAvailable`).
        var itemsAvailable: Bool = true
    }

    struct Statistics: Equatable, Sendable {
        var fullParses = 0
        var tailParses = 0
        var bytesRead = 0
    }

    enum ParseKind: Sendable {
        case full
        case tail
    }

    private struct Stored {
        var entry: Entry
        var statistics: Statistics
        var accessTick: UInt64
    }

    private let lock = NSLock()
    private let maxEntries: Int
    private let maxRetainedItems: Int
    private var tick: UInt64 = 0
    private var storage: [String: Stored] = [:]

    init(maxEntries: Int = 128, maxRetainedItems: Int = 8_000) {
        precondition(maxEntries > 0)
        precondition(maxRetainedItems > 0)
        self.maxEntries = maxEntries
        self.maxRetainedItems = maxRetainedItems
    }

    func entry(for key: String) -> Entry? {
        lock.withLock {
            guard var stored = storage[key] else { return nil }
            tick &+= 1
            stored.accessTick = tick
            storage[key] = stored
            return stored.entry
        }
    }

    func store(
        _ entry: Entry,
        for key: String,
        parseKind: ParseKind,
        bytesRead: Int,
        retainItems: Bool = true
    ) {
        lock.withLock {
            tick &+= 1
            var stats = storage[key]?.statistics ?? Statistics()
            switch parseKind {
            case .full: stats.fullParses += 1
            case .tail: stats.tailParses += 1
            }
            stats.bytesRead += max(0, bytesRead)
            var storedEntry = entry
            if retainItems {
                storedEntry.itemsAvailable = true
            } else {
                storedEntry.items = []
                storedEntry.itemsAvailable = false
            }
            storage[key] = Stored(entry: storedEntry, statistics: stats, accessTick: tick)
            evictIfNeededLocked()
        }
    }

    func remove(_ key: String) {
        lock.withLock { storage[key] = nil }
    }

    func statistics(for key: String) -> Statistics? {
        lock.withLock { storage[key]?.statistics }
    }

    func entryCountForTesting() -> Int {
        lock.withLock { storage.count }
    }

    func retainedItemCountForTesting() -> Int {
        lock.withLock { retainedItemCountLocked() }
    }

    /// Drop retained item arrays while keeping append checkpoints (revision/offset/anchor/parserState).
    /// Callers that later need historical items must full-reparse when `items` is empty; append merges
    /// are only safe when items are still present.
    func unloadRetainedItems() {
        lock.withLock {
            for key in Array(storage.keys) {
                guard var stored = storage[key] else { continue }
                stored.entry.items = []
                stored.entry.appendedItems = []
                stored.entry.appendedItemsAvailable = false
                stored.entry.itemsAvailable = false
                storage[key] = stored
            }
        }
    }

    private func retainedItemCountLocked() -> Int {
        storage.values.reduce(into: 0) {
            $0 += $1.entry.items.count + $1.entry.appendedItems.count
        }
    }

    private func evictIfNeededLocked() {
        // Count retained items once and decrement per eviction. Recomputing the total inside the
        // loop made evicting k of n entries O(n·k) — each pass walked every cached item array
        // while holding the lock, on the refresh path this cache exists to make cheap.
        var retained = retainedItemCountLocked()
        while storage.count > maxEntries || retained > maxRetainedItems {
            guard let victim = storage.min(by: { $0.value.accessTick < $1.value.accessTick })?.key,
                  let removed = storage.removeValue(forKey: victim)
            else {
                return
            }
            retained -= removed.entry.items.count + removed.entry.appendedItems.count
        }
    }
}
