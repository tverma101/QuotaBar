import CryptoKit
import Foundation

/// Persists the completed daily fold for `MuseLocalHistory` across one-shot scan workers.
///
/// Every refresh previously loaded and decoded all per-file `IncrementalJSONLScanner` plists
/// (~1,354 files / ~18 MB on a busy machine), rebuilt the dedup set, formatted day keys, and
/// priced every receipt — even when no session file changed. The fold record stores only a
/// SHA-256 digest of the exact discovered file revisions plus the window, calendar, pricing
/// token, bridge root, and next future-dated receipt timestamp, so a warm restart returns the
/// completed `LogUsageScan` after directory discovery alone.
enum MuseLocalHistoryFoldCache {
    static let namespace = "muse-native-fold-v1"

    struct Inputs: Codable, Equatable, Sendable {
        var since: Date
        var calendar: Calendar
        var pricingToken: String
        var bridgePath: String
        var nativeRoots: [String]
        var extraRoots: [String]
        var fallbackRoots: [String]
    }

    struct Record: Codable, Sendable {
        var inputs: Inputs
        var filesDigest: Data
        var usedFallback: Bool
        var computedAt: Date
        var nextFutureTimestamp: Date?
        var result: LogUsageScan

        func matches(inputs: Inputs, filesDigest: Data, now: Date, maximum: Date) -> Bool {
            self.inputs == inputs
                && self.filesDigest == filesDigest
                && now >= computedAt
                && (nextFutureTimestamp.map { maximum < $0 } ?? true)
        }
    }

    static func cache(directory: URL, identity: String) -> CompletedUsageCache<Record> {
        CompletedUsageCache(directory: directory, namespace: namespace, identity: identity)
    }

    static func filesDigest(
        native: [JSONLScanning.DiscoveredFile],
        fallback: [JSONLScanning.DiscoveredFile],
        extras: [JSONLScanning.DiscoveredFile]
    ) -> Data {
        var hash = SHA256()
        for (label, group) in [("n", native), ("f", fallback), ("e", extras)] {
            hashString(label, into: &hash)
            var count = UInt64(group.count).littleEndian
            withUnsafeBytes(of: &count) { hash.update(bufferPointer: $0) }
            for file in group {
                hashString(file.path, into: &hash)
                var size = Int64(file.size).littleEndian
                var mtime = file.mtime.timeIntervalSince1970.bitPattern.littleEndian
                var hasCtime: UInt8 = file.attributeMtime == nil ? 0 : 1
                var ctime = (file.attributeMtime?.timeIntervalSince1970 ?? 0).bitPattern.littleEndian
                withUnsafeBytes(of: &size) { hash.update(bufferPointer: $0) }
                withUnsafeBytes(of: &mtime) { hash.update(bufferPointer: $0) }
                withUnsafeBytes(of: &hasCtime) { hash.update(bufferPointer: $0) }
                withUnsafeBytes(of: &ctime) { hash.update(bufferPointer: $0) }
            }
        }
        return Data(hash.finalize())
    }

    private static func hashString(_ value: String, into hash: inout SHA256) {
        var length = UInt64(value.utf8.count).littleEndian
        withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
        hash.update(data: Data(value.utf8))
    }
}
