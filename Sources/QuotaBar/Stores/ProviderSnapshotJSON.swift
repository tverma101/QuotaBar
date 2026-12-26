import Foundation
import os

/// Reuse JSON for unchanged provider entries while keeping the cache's existing single-object
/// format. The cache still reads and commits the whole object under its existing process fence.
struct ProviderSnapshotJSON {
    /// An immutable candidate, not cache state. Only exact matching snapshots may use these bytes.
    struct PreparedFragment: Sendable {
        fileprivate let snapshot: ProviderSnapshot
        fileprivate let json: Data
    }

    static func prepare(_ snapshot: ProviderSnapshot, using encoder: JSONEncoder) throws -> PreparedFragment {
        var json = try encoder.encode(snapshot.providerID)
        json.append(UInt8(ascii: ":"))
        json.append(try encoder.encode(snapshot))
        return PreparedFragment(snapshot: snapshot, json: json)
    }

    private let fragments = OSAllocatedUnfairLock<[String: PreparedFragment]>(initialState: [:])

    func encode(
        snapshots: [String: ProviderSnapshot],
        sidecars: Data,
        using encoder: JSONEncoder,
        metrics: ProviderSnapshotCacheMetrics?,
        prepared: PreparedFragment? = nil
    ) throws -> Data {
        try fragments.withLock { previous in
            var output = Data("{\"snapshots\":{".utf8)
            var current: [String: PreparedFragment] = [:]
            current.reserveCapacity(snapshots.count)
            for (id, snapshot) in snapshots {
                let fragment: PreparedFragment
                if let cached = previous[id], cached.snapshot == snapshot {
                    fragment = cached
                } else if let prepared, prepared.snapshot.providerID == id, prepared.snapshot == snapshot {
                    // A cross-process merge may preserve old meters or history. Never trust the
                    // pre-encoded result unless the entire snapshot chosen for persistence matches.
                    fragment = prepared
                    metrics?.recordPreparedSnapshotReuse()
                } else {
                    var json = try encoder.encode(id)
                    json.append(UInt8(ascii: ":"))
                    json.append(try encoder.encode(snapshot))
                    fragment = PreparedFragment(snapshot: snapshot, json: json)
                    metrics?.recordSnapshotEncode()
                }
                if !current.isEmpty { output.append(UInt8(ascii: ",")) }
                output.append(fragment.json)
                current[id] = fragment
            }
            previous = current
            // `sidecars` is a JSON object produced by the same encoder. Keep its fields and
            // closing brace inside the outer cache object.
            output.append(contentsOf: "},".utf8)
            output.append(contentsOf: sidecars.dropFirst())
            return output
        }
    }
}
