import Foundation

/// Providers that move as one unit when reordering — the Codex accounts combined into one dashboard
/// card. A bundle sits where its first member sits, which is also where the combined card renders.
/// Dragging a member onto another provider moves the whole bundle; dragging it onto a fellow member
/// reorders the accounts inside the bundle (the combined card's legend order).
enum ProviderBundles {
    /// The ordered IDs grouped into move units. Each bundle collapses into one unit at the position
    /// of its first member, so members scattered by an older order come back together on the next move.
    static func units(_ ids: [String], key: (String) -> String?) -> [[String]] {
        var units: [[String]] = []
        var unitIndexByKey: [String: Int] = [:]
        for id in ids {
            if let bundle = key(id) {
                if let index = unitIndexByKey[bundle] {
                    units[index].append(id)
                    continue
                }
                unitIndexByKey[bundle] = units.count
            }
            units.append([id])
        }
        return units
    }

    /// `ids` after dropping `dragged` onto `target`, or nil when nothing changes.
    static func reordered(
        _ ids: [String],
        dragged: String,
        target: String,
        key: (String) -> String?
    ) -> [String]? {
        guard dragged != target else { return nil }
        var units = units(ids, key: key)
        guard let from = units.firstIndex(where: { $0.contains(dragged) }),
              let to = units.firstIndex(where: { $0.contains(target) }) else { return nil }
        if from == to {
            guard let members = LayoutStore.reordered(units[from], dragged: dragged, target: target) else { return nil }
            units[from] = members
        } else {
            let heads = units.map { $0[0] }
            guard let nextHeads = LayoutStore.reordered(heads, dragged: heads[from], target: heads[to]) else { return nil }
            let unitByHead = Dictionary(uniqueKeysWithValues: units.map { ($0[0], $0) })
            units = nextHeads.compactMap { unitByHead[$0] }
        }
        let next = units.flatMap { $0 }
        return next == ids ? nil : next
    }

    /// Whether two providers share a bundle.
    static func areBundled(_ first: String, _ second: String, key: (String) -> String?) -> Bool {
        guard let bundle = key(first) else { return false }
        return bundle == key(second)
    }
}
