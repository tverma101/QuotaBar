import Foundation

/// Stores rebuildable per-inode indexes. The lock coordinates app and worker writes with the
/// daily prune so a fresh atomic replacement cannot be unlinked based on its old timestamp.
enum CodexInodeAggregateFiles {
    static let defaultDirectory = JSONLScanCachePaths.defaultDirectory
        .appendingPathComponent("aggregates", isDirectory: true)

    private static let prefix = "codex-sessions-"

    static func fileURL(identity: String, in directory: URL = defaultDirectory) -> URL {
        directory.appendingPathComponent("\(prefix)\(JSONLScanCachePaths.stableFingerprint(identity)).json")
    }

    static func write(
        _ data: Data, identity: String, in directory: URL = defaultDirectory, now: Date = Date()
    ) throws {
        try JSONLScanCacheWriter.withExclusiveLock(at: directory.appendingPathComponent(".codex-sessions.lock")) {
            let written = fileURL(identity: identity, in: directory)
            try data.write(to: written, options: .atomic)
            do {
                try pruneIfDue(in: directory, keeping: written.lastPathComponent, now: now)
            } catch {
                DiagnosticGate.logOnce(for: "codex.inode-aggregate.prune") {
                    AppLog.warn(.cache, "could not prune Codex usage aggregate indexes: \(error.localizedDescription)")
                }
            }
        }
    }

    private static func pruneIfDue(in directory: URL, keeping written: String, now: Date) throws {
        let stamp = directory.appendingPathComponent(".codex-sessions.pruned")
        let last = (try? String(contentsOf: stamp, encoding: .utf8)).flatMap(TimeInterval.init)
        let time = now.timeIntervalSince1970
        if let last, (0..<86_400).contains(time - last) { return }

        let cutoff = now.addingTimeInterval(-JSONLScanCachePaths.staleIdentityRetention)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        )
        for file in files where file.lastPathComponent != written && isIndex(file) {
            let values = try file.resourceValues(forKeys: keys)
            guard values.isRegularFile == true, values.isSymbolicLink == false,
                  let modified = values.contentModificationDate, modified < cutoff
            else { continue }
            try FileManager.default.removeItem(at: file)
        }
        try Data(String(time).utf8).write(to: stamp, options: .atomic)
        DiagnosticGate.clearFailure("codex.inode-aggregate.prune")
    }

    private static func isIndex(_ file: URL) -> Bool {
        let name = file.deletingPathExtension().lastPathComponent
        let fingerprint = name.dropFirst(prefix.count)
        return file.pathExtension == "json" && name.hasPrefix(prefix)
            && fingerprint.utf8.count == 16 && UInt64(fingerprint, radix: 16) != nil
    }
}
