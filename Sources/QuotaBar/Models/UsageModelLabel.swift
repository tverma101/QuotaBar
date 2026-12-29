import Foundation

/// The route is part of identity, even when a single model can be shown by its
/// short name. Decide once per group, before collapsing the visible list.
enum UsageModelLabel {
    static func short(_ id: String) -> String {
        guard let slash = id.lastIndex(of: "/"), slash > id.startIndex else { return id }
        let tail = id[id.index(after: slash)...]
        return tail.isEmpty ? id : String(tail)
    }

    static func labels(for ids: some Sequence<String>, preferred: [String: String]? = nil) -> [String: String] {
        var labels: [String: String] = [:]
        var counts: [String: Int] = [:]
        for id in ids where labels[id] == nil {
            let label = id.isEmpty ? "Unattributed" : preferred?[id] ?? short(raw(id))
            labels[id] = label
            counts[label, default: 0] += 1
        }
        for (id, label) in labels where counts[label, default: 0] > 1 {
            // Explicit catalogue labels take precedence. Revealing an opaque
            // legacy key instead would regress Freebuff identity resolution.
            if !id.isEmpty && preferred?[id] == nil { labels[id] = raw(id) }
        }
        return labels
    }

    private static func raw(_ id: String) -> String {
        id.hasPrefix("\t") ? String(id.dropFirst()) : id
    }
}
