import Darwin
import Foundation

/// The app and one-shot CLI can temporarily use different rates for a model. Keep the previous
/// priced fold alongside the current one so they can both resume instead of repeatedly replacing
/// each other's only disk checkpoint. Unrelated catalogue changes still use one file.
enum CodexRouterAggregatePersistence {
    private static let mutationLock = NSLock()
    private static let staleRecordRetention: TimeInterval = 7 * 86_400
    private static let pruneInterval: TimeInterval = 86_400
    nonisolated(unsafe) private static var lastPruneAtByDirectory: [String: Date] = [:]

    private static var defaultDirectory: URL {
        JSONLScanCachePaths.defaultDirectory
            .appendingPathComponent("codex-router-aggregate", isDirectory: true)
    }

    static func fileURL(id: String) -> URL {
        fileURL(id: id, in: defaultDirectory)
    }

    private static func fileURL(id: String, in directory: URL) -> URL {
        directory.appendingPathComponent("\(id).json")
    }

    static func read(id: String) -> CodexRouterAggregateIndex.Record? {
        read(id: id, in: defaultDirectory)
    }

    private static func read(id: String, in directory: URL) -> CodexRouterAggregateIndex.Record? {
        autoreleasepool {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            guard let data = try? Data(contentsOf: fileURL(id: id, in: directory)),
                  let record = try? decoder.decode(CodexRouterAggregateIndex.Record.self, from: data),
                  record.schema == CodexRouterAggregateIndex.schema
            else { return nil }
            return record
        }
    }

    static func write(_ record: CodexRouterAggregateIndex.Record, id: String) throws {
        try write(record, id: id, in: defaultDirectory, now: Date())
    }

    /// Internal entry point for deterministic prune tests.
    static func write(
        _ record: CodexRouterAggregateIndex.Record,
        id: String,
        in directory: URL,
        now: Date = Date(),
        schedulePrune: ((URL, Date) -> Void)? = nil
    ) throws {
        var pruneCutoff: Date?
        try mutationLock.withLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // A separate kernel lock protects the two-file update across app/CLI processes. Atomic
            // individual writes also let readers safely inspect either completed checkpoint.
            let descriptor = Darwin.open(directory.appendingPathComponent("aggregate-write.lock").path,
                                         O_CREAT | O_RDWR | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
            guard descriptor >= 0 else { throw posixError() }
            defer { Darwin.close(descriptor) }
            guard flock(descriptor, LOCK_EX) == 0 else { throw posixError() }
            defer { flock(descriptor, LOCK_UN) }

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            if let previous = read(id: id, in: directory), previous.complete,
               previous.key.matchesIgnoringPricing(record.key),
               previous.pricingDependencies != nil,
               previous.key.pricingToken != record.key.pricingToken,
               previous.pricingDependencies != record.pricingDependencies {
                try encoder.encode(previous).write(
                    to: fileURL(id: id + "-previous", in: directory),
                    options: .atomic
                )
            }
            try encoder.encode(record).write(to: fileURL(id: id, in: directory), options: .atomic)
            let directoryKey = directory.standardizedFileURL.path
            if lastPruneAtByDirectory[directoryKey].map({
                now.timeIntervalSince($0) < pruneInterval
            }) != true {
                lastPruneAtByDirectory = lastPruneAtByDirectory.filter {
                    now.timeIntervalSince($0.value) < pruneInterval
                }
                lastPruneAtByDirectory[directoryKey] = now
                pruneCutoff = now.addingTimeInterval(-staleRecordRetention)
            }
        }
        guard let pruneCutoff else { return }
        if let schedulePrune {
            schedulePrune(directory, pruneCutoff)
        } else {
            DispatchQueue.global(qos: .utility).async {
                pruneStaleRecords(in: directory, before: pruneCutoff)
            }
        }
    }

    /// Remove old fold records outside the aggregate write lock. The directory scan happens
    /// without a lock; each unlink rechecks the file and holds the write lock for that short
    /// critical section so a concurrent save cannot have its fresh record deleted.
    static func pruneStaleRecords(in directory: URL, before cutoff: Date) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        let candidates = files.filter { $0.pathExtension == "json" }
        guard !candidates.isEmpty else { return }
        let descriptor = Darwin.open(directory.appendingPathComponent("aggregate-write.lock").path,
                                     O_CREAT | O_RDWR | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        for url in candidates {
            guard let initial = AppendOnlyFileProbe.stamp(at: url),
                  initial.modificationDate < cutoff else { continue }
            guard flock(descriptor, LOCK_EX) == 0 else { continue }
            if let current = AppendOnlyFileProbe.stamp(at: url),
               current.modificationDate < cutoff {
                url.withUnsafeFileSystemRepresentation { path in
                    guard let path else { return }
                    _ = Darwin.unlink(path)
                }
            }
            _ = flock(descriptor, LOCK_UN)
        }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
