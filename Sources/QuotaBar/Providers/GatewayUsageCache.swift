import Foundation
import os

/// The gateway subset is independent of pricing and can be re-folded against new rates
/// without rehydrating the native transcript cache. The complete, ordered inventory is part
/// of the key because file order and attribution can affect which duplicate wins.
struct GatewayUsageCache<Item: Codable & Sendable>: Sendable {
    struct Record: Codable, Sendable {
        var identity: String
        var files: [JSONLScanning.DiscoveredFile]
        var since: Date
        var observedAt: Date
        var items: [Item]
    }

    private let cache: CompletedUsageCache<Record>
    private let identity: String
    private let files: [JSONLScanning.DiscoveredFile]
    private let since: Date
    private let now: Date

    init(directory: URL, namespace: String, identity: String,
         files: [JSONLScanning.DiscoveredFile], since: Date, now: Date) {
        self.cache = CompletedUsageCache(directory: directory, namespace: namespace, identity: identity)
        self.identity = identity
        self.files = files
        self.since = since
        self.now = now
    }

    func read() -> [Item]? {
        guard let record = cache.read(), record.identity == identity,
              record.files == files, record.since == since, now >= record.observedAt,
              JSONLScanning.filesStillConsistent(files)
        else { return nil }
        return record.items
    }

    func write(_ items: [Item]) {
        guard items.count <= Self.maximumItems else { return }
        cache.write(Record(identity: identity, files: files, since: since, observedAt: now, items: items))
    }

    private static var maximumItems: Int { 4_096 }

    /// Records a complete projection while the normal visitor runs, with a fixed memory bound.
    final class Capture: Sendable {
        private let items = OSAllocatedUnfairLock<[Item]?>(initialState: [])

        func append(_ item: Item) {
            items.withLock { items in
                guard let count = items?.count else { return }
                if count == GatewayUsageCache.maximumItems {
                    items = nil
                } else {
                    items?.append(item)
                }
            }
        }

        func write(to cache: GatewayUsageCache) {
            if let items = items.withLock({ $0 }) {
                cache.write(items)
            }
        }
    }
}
