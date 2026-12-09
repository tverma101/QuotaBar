import Foundation
import os

/// Reuse JSON for unchanged provider entries while keeping the cache's existing single-object
/// format. The cache still reads and commits the whole object under its existing process fence.
struct ProviderSnapshotJSON {
    private struct Fragment {
        let snapshot: ProviderSnapshot
        let json: Data
    }

    private let fragments = OSAllocatedUnfairLock<[String: Fragment]>(initialState: [:])

    func encode(
        snapshots: [String: ProviderSnapshot],
        sidecars: Data,
        using encoder: JSONEncoder,
        metrics: ProviderSnapshotCacheMetrics?
    ) throws -> Data {
        try fragments.withLock { previous in
            var output = Data("{\"snapshots\":{".utf8)
            var current: [String: Fragment] = [:]
            current.reserveCapacity(snapshots.count)
            for (id, snapshot) in snapshots {
                let fragment: Fragment
                if let cached = previous[id], cached.snapshot == snapshot {
                    fragment = cached
                } else {
                    var json = try encoder.encode(id)
                    json.append(UInt8(ascii: ":"))
                    json.append(try encoder.encode(snapshot))
                    fragment = Fragment(snapshot: snapshot, json: json)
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
