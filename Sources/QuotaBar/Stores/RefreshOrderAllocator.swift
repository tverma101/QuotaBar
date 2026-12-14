import Foundation
import os

/// The process-shared refresh-order allocator.
///
/// A provider refresh takes a monotonic order *before* its work starts, so a late result can be
/// fenced against a newer one. The order has to be visible to the *other* process that shares this
/// snapshot store (`quotabar-cli`), so it is persisted in a separate file.
/// Allocating an order used to re-encode and rewrite the whole (tens of kilobytes) payload just to
/// bump a counter, which doubled the write volume of every refresh pass.
///
/// The map is also kept in memory, and re-read only when the persisted bytes change, so the common
/// case costs one small read and one small write instead of a whole-blob round trip.
final class RefreshOrderAllocator: @unchecked Sendable {
    private let storage: ProviderCacheStorage
    private let state = OSAllocatedUnfairLock<(bytes: Data?, orders: [String: UInt64])>(
        initialState: (bytes: nil, orders: [:])
    )

    init(storage: ProviderCacheStorage) {
        self.storage = storage
    }

    /// The highest order issued for `providerID` across every process, never below `floor`.
    ///
    /// `floor` keeps the allocator ahead of the orders the snapshot blob already committed, so a
    /// cleared allocator key cannot hand out an order the cross-process fence would reject.
    func issuedOrder(providerID: String, floor: UInt64) throws -> UInt64 {
        max(try persistedOrders()[providerID] ?? 0, floor)
    }

    /// Reserve one strictly increasing order per provider with one persisted map update.
    /// An exhausted provider does not prevent other providers from receiving an order.
    func reserve(floors: [String: UInt64]) throws -> [String: UInt64] {
        guard !floors.isEmpty else { return [:] }
        var updated = try persistedOrders()
        var reserved: [String: UInt64] = [:]
        for (providerID, floor) in floors {
            let previous = max(updated[providerID] ?? 0, floor)
            guard previous < UInt64.max else { continue }
            let next = previous + 1
            updated[providerID] = next
            reserved[providerID] = next
        }
        guard !reserved.isEmpty else { return [:] }
        let orders = updated
        let data = try JSONEncoder().encode(orders)
        try storage.write(data)
        state.withLock { $0 = (bytes: data, orders: orders) }
        return reserved
    }

    /// The persisted map, decoded only when the bytes on disk changed.
    private func persistedOrders() throws -> [String: UInt64] {
        let current = try storage.read()
        let cached = state.withLock { $0 }
        if current == cached.bytes { return cached.orders }
        guard let current else {
            state.withLock { $0 = (bytes: nil, orders: [:]) }
            return [:]
        }
        let decoded = (try? JSONDecoder().decode([String: UInt64].self, from: current)) ?? [:]
        state.withLock { $0 = (bytes: current, orders: decoded) }
        return decoded
    }
}
