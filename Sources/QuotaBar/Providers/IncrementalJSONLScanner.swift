import Foundation

/// The `Item`-independent half of the incremental scan machinery: file discovery and the scan-window
/// lower bound. A non-generic namespace keeps file discovery independent of each provider's parsed
/// row type and lets call sites read `JSONLScanning.sinceDate(...)`.
enum JSONLScanning {
    /// A discovered log file plus the stat fields the parse cache is keyed on. Attribute modification
    /// time is the metadata-change timestamp (ctime-like on Darwin): it changes on an in-place rewrite
    /// even when a writer restores the old content mtime and byte length.
    struct DiscoveredFile: Sendable, Equatable {
        var path: String
        var size: Int
        var mtime: Date
        var attributeMtime: Date? = nil
        var gatewayAppendWitness: GatewayAppendWitness? = nil
    }

    struct GatewayAppendWitness: Equatable, Sendable {
        let stamp: AppendOnlyFileStamp
        let prefix: Data

        var revision: AppendOnlyFileRevision { stamp.revision }
    }

    /// Start of the day `daysBack` days before `now` — the lower bound of the scan window.
    static func sinceDate(daysBack: Int, now: Date) -> Date {
        let shifted = Calendar.current.date(byAdding: .day, value: -daysBack, to: now) ?? now
        return Calendar.current.startOfDay(for: shifted)
    }

    /// Local usage records may be a little ahead of wall time, but larger skew can create future-day
    /// history and should keep the source incomplete until its timestamp is trustworthy.
    static func maximumTimestamp(now: Date) -> Date {
        now.addingTimeInterval(5 * 60)
    }

    /// Consistency check for append-only corpora, replacing the strict `filesStillMatch` on fold
    /// paths. On a live machine agents append to their session logs constantly, so a discovered
    /// tree *grown since discovery* is the normal case, not a torn fold — `foldItems` would void
    /// every completed scan on those machines and return false forever. The rule: a file whose
    /// size strictly grew is an append; a file whose size is identical must have the identical
    /// stat (in-place rewrite of an equal-size file is a torn source, not an append). What still
    /// taints the fold: the file vanished, shrank, or changed bytes without growing. A rewrite
    /// that only *grows* bytes past the observed size is tolerated; those shapes are caught
    /// earlier by the append checkpoints (anchor sampling and fragment carry) and self-correct
    /// on the next scan.
    static func filesStillConsistent(_ files: [DiscoveredFile]) -> Bool {
        files.allSatisfy { file in
            autoreleasepool { fileStillConsistent(file) }
        }
    }

    private static func fileStillConsistent(_ file: DiscoveredFile) -> Bool {
        guard !Task.isCancelled, file.size >= 0 else { return false }
        // One stat covers size, mtime, and ctime. The Foundation resource-values check below
        // remains as a fallback for any Date-conversion difference or real change.
        guard let stamp = AppendOnlyFileProbe.stamp(atPath: file.path) else { return false }
        if stamp.revision.size > UInt64(file.size) {
            // Appended since discovery — the normal case while an agent is running.
            return true
        }
        if matchesRawMetadata(file, stamp: stamp, allowMissingAttribute: true) {
            return true
        }
        return resourceValuesMatch(
            file,
            at: URL(fileURLWithPath: file.path),
            allowMissingAttribute: true
        )
    }

    /// Recheck after asynchronous ownership/cache work; a discovered revision can change while its
    /// caller is suspended. Keep this identical for full folds and compact-result cache hits.
    static func filesStillMatch(_ files: [DiscoveredFile]) -> Bool {
        files.allSatisfy { file in
            autoreleasepool { fileStillMatches(file) }
        }
    }

    static func fileStillMatches(_ file: DiscoveredFile) -> Bool {
        guard !Task.isCancelled else { return false }
        guard let stamp = AppendOnlyFileProbe.stamp(atPath: file.path) else { return false }
        // The discovery witness already paired these exact filesystem timestamps and inode with
        // the Foundation dates. Each subsequent validation needs only one metadata lookup.
        if let witness = file.gatewayAppendWitness { return stamp == witness.stamp }
        if matchesRawMetadata(file, stamp: stamp, allowMissingAttribute: false) {
            return true
        }
        return matchesDiscoveredMetadataSlow(file, stamp: stamp)
    }

    /// Fast comparison of `DiscoveredFile` metadata against one `stat` result. Returns false
    /// when a raw timestamp differs so the caller can confirm against Foundation's exact Date
    /// representation before treating the source as changed.
    private static func matchesRawMetadata(
        _ file: DiscoveredFile,
        stamp: AppendOnlyFileStamp,
        allowMissingAttribute: Bool
    ) -> Bool {
        guard file.size >= 0, stamp.revision.size == UInt64(file.size),
              stamp.modificationDate == file.mtime else { return false }
        if allowMissingAttribute, file.attributeMtime == nil { return true }
        return stamp.attributeModificationDate == file.attributeMtime
    }

    private static func resourceValuesMatch(
        _ file: DiscoveredFile,
        at url: URL,
        allowMissingAttribute: Bool
    ) -> Bool {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .attributeModificationDateKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              values.fileSize == file.size,
              values.contentModificationDate == file.mtime else { return false }
        if !allowMissingAttribute {
            return values.attributeModificationDate == file.attributeMtime
        }
        if let attributeMtime = values.attributeModificationDate,
           let observedAttribute = file.attributeMtime {
            return attributeMtime == observedAttribute
        }
        return true
    }

    private static func matchesDiscoveredMetadataSlow(
        _ file: DiscoveredFile, stamp: AppendOnlyFileStamp
    ) -> Bool {
        guard file.size >= 0, stamp.revision.size == UInt64(file.size) else { return false }
        let url = URL(fileURLWithPath: file.path)
        guard resourceValuesMatch(file, at: url, allowMissingAttribute: false),
              AppendOnlyFileProbe.stamp(at: url) == stamp else { return false }
        return true
    }

    // Gateway logs can grow during a fold. Sample the discovered prefix using the same
    // bounded probe as the append caches; compressed archives and old files stay strict.
    static func gatewayAppendWitnesses(
        for files: [DiscoveredFile], since: Date
    ) -> [String: GatewayAppendWitness] {
        var witnesses: [String: GatewayAppendWitness] = [:]
        for file in files where file.mtime >= since && file.path.hasSuffix(".jsonl") {
            guard !Task.isCancelled else { break }
            // Discovery-time witnesses cover appends while the rest of a source tree is being enumerated.
            witnesses[file.path] = file.gatewayAppendWitness ?? gatewayAppendWitness(for: file)
        }
        return witnesses
    }

    private static func gatewayAppendWitness(for file: DiscoveredFile) -> GatewayAppendWitness? {
        let url = URL(fileURLWithPath: file.path)
        guard let stamp = AppendOnlyFileProbe.stamp(at: url),
              matchesDiscoveredMetadataSlow(file, stamp: stamp),
              let prefix = AppendOnlyFileProbe.anchor(at: url, endingAt: stamp.revision.size),
              let after = AppendOnlyFileProbe.stamp(at: url),
              after.revision.device == stamp.revision.device, after.revision.inode == stamp.revision.inode,
              after.revision.size >= stamp.revision.size,
              after.revision.size > stamp.revision.size || after.modificationTimes == stamp.modificationTimes
        else { return nil }
        return GatewayAppendWitness(stamp: stamp, prefix: prefix)
    }

    static func gatewayAppendedPaths(
        in files: [DiscoveredFile], witnesses: [String: GatewayAppendWitness]
    ) -> Set<String>? {
        var appended: Set<String> = []
        for file in files {
            guard !Task.isCancelled else { return nil }
            if fileStillMatches(file) { continue }
            let url = URL(fileURLWithPath: file.path)
            guard let witness = witnesses[file.path],
                  let before = AppendOnlyFileProbe.stamp(at: url),
                  before.revision.device == witness.revision.device,
                  before.revision.inode == witness.revision.inode,
                  before.revision.size > witness.revision.size,
                  AppendOnlyFileProbe.anchor(at: url, endingAt: witness.revision.size) == witness.prefix,
                  let after = AppendOnlyFileProbe.stamp(at: url),
                  after.revision.device == before.revision.device,
                  after.revision.inode == before.revision.inode,
                  after.revision.size >= before.revision.size,
                  after.revision.size > before.revision.size
                    || after.modificationTimes == before.modificationTimes else { return nil }
            appended.insert(file.path)
        }
        return appended
    }
    /// Every `*.jsonl` regular file under `dir` (recursively), path-sorted so a keep-first dedup is
    /// deterministic. A missing optional root is a complete empty result; an existing root that cannot
    /// be read or fully enumerated returns nil so a multi-root caller cannot publish partial history.
    /// `includeCompressedJSONL` additionally yields `*.jsonl.zst` archives (Codex compacts finished
    /// sessions this way); callers that opt in must route them through a decompressor — the file
    /// bytes are not JSONL until expanded. `named` selects one exact filename before reading its
    /// revision and sampling a witness for possible appends. `skipsDirectory` leaves out whole
    /// subtrees by directory name, for sources that keep large unrelated data beside their logs.
    static func jsonlFilesIfComplete(
        under dir: URL,
        includeCompressedJSONL: Bool = false,
        named fileName: String? = nil,
        gatewayAppendWitnessesSince: Date? = nil,
        skipsDirectory: ((String) -> Bool)? = nil
    ) -> [DiscoveredFile]? {
        guard !Task.isCancelled else { return nil }
        return JSONLAccountingWorkPacer.shared.perform {
            // `FileManager.enumerator` silently yields nothing when `dir` itself is a symlink.
            // Resolve first so the enumeration sees the real directory.
            let dir = dir.resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory) else { return [] }
            guard isDirectory.boolValue, FileManager.default.isReadableFile(atPath: dir.path) else { return nil }
            let keys: [URLResourceKey] = [
                .isRegularFileKey,
                .fileSizeKey,
                .contentModificationDateKey,
                .attributeModificationDateKey,
            ]
            // One set for the whole enumeration: allocating per file dominated deep trees.
            let keySet = Set(keys)
            var enumerationFailed = false
            guard let enumerator = FileManager.default.enumerator(
                at: dir,
                includingPropertiesForKeys: fileName == nil ? keys : [],
                options: [],
                errorHandler: { _, _ in
                    enumerationFailed = true
                    return false
                }
            ) else { return nil }
            var files: [DiscoveredFile] = []
            for case let url as URL in enumerator {
                guard !Task.isCancelled else { return nil }
                // Per-URL NSURL/URLResourceValues autoreleases pile into the caller's pool for
                // the whole tree otherwise; drain them per file on big corpora.
                var discovered: DiscoveredFile?
                var readFailed = false
                autoreleasepool {
                    let name = url.lastPathComponent
                    if let skipsDirectory, url.hasDirectoryPath, skipsDirectory(name) {
                        enumerator.skipDescendants()
                        return
                    }
                    guard fileName == nil || name == fileName else { return }
                    let compressed = name.hasSuffix(".jsonl.zst")
                    guard url.pathExtension == "jsonl" || (includeCompressedJSONL && compressed) else { return }
                    guard let values = try? url.resourceValues(forKeys: keySet) else {
                        readFailed = true
                        return
                    }
                    guard values.isRegularFile == true else { return }
                    var file = DiscoveredFile(
                        path: url.path,
                        size: values.fileSize ?? 0,
                        mtime: values.contentModificationDate ?? .distantPast,
                        attributeMtime: values.attributeModificationDate
                    )
                    if let since = gatewayAppendWitnessesSince, !compressed, file.mtime >= since {
                        // Resource values prefetched by the enumerator can predate this file's turn.
                        let freshURL = URL(fileURLWithPath: file.path)
                        if let fresh = try? freshURL.resourceValues(forKeys: keySet),
                           let size = fresh.fileSize, let mtime = fresh.contentModificationDate {
                            file.size = size
                            file.mtime = mtime
                            file.attributeMtime = fresh.attributeModificationDate
                            file.gatewayAppendWitness = gatewayAppendWitness(for: file)
                        }
                    }
                    discovered = file
                }
                if readFailed { return nil }
                if let discovered { files.append(discovered) }
            }
            guard !enumerationFailed else { return nil }
            return files.sorted { $0.path < $1.path }
        }
    }

    /// Compatibility wrapper for scanners whose source is not combined with another independent
    /// source. Completeness-sensitive callers should use `jsonlFilesIfComplete`.
    static func jsonlFiles(under dir: URL) -> [DiscoveredFile] {
        jsonlFilesIfComplete(under: dir) ?? []
    }
}

/// The incremental, off-main-actor scan machinery shared by the Claude, Codex, Grok, and pi log scanners:
/// discover `*.jsonl` files, re-parse only those changed since the last scan (a per-file cache keyed by
/// path + size + content mtime + attribute mtime), and return the parsed items concatenated in file order.
/// Each provider supplies its own file discovery, per-file parser, and post-parse dedup/aggregation; this
/// owns the cache, bounded parallel parse, mtime-window skip, and JSONL enumeration.
///
/// An actor so the parse cache persists across the ~5-minute provider refreshes while staying off the
/// main actor. Provider scanner instances share one actor per parser; `Item` is that parser's row.
actor IncrementalJSONLScanner<Item: Codable & Sendable> {
    private typealias CachedFile = JSONLScanCachedFile<Item>

    private struct IdentityWaiter {
        var id: UUID
        var continuation: CheckedContinuation<Bool, Never>
    }

    /// One in-memory partition per provider/home identity. Provider scanner instances share this actor,
    /// so same-home multi-account cards reuse both memory and disk without letting disjoint homes prune
    /// one another's files. Long-running account/home churn is bounded by an LRU resident-identity cap;
    /// evicted identities reload from the authoritative disk cache (or safely reparse when persistence
    /// is disabled) instead of remaining in RAM forever.
    private var caches: [String: [String: CachedFile]] = [:]
    private var persistedMetadata: [String: [String: JSONLScanCacheFileMetadata]] = [:]
    /// Eagerly snapshotted upsert payloads. Encoding happens when a path becomes dirty so
    /// `CachedFile.items` can be unloaded before the debounced writer runs.
    private var pendingUpserts: [String: [String: JSONLScanCacheUpsert]] = [:]
    private var dirtyRemovals: [String: [String: JSONLScanCacheFileMetadata]] = [:]
    private var invalidPersistenceIdentities: Set<String> = []
    private var loadedIdentities: Set<String> = []
    private var activeIdentities: Set<String> = []
    private var identityWaiters: [String: [IdentityWaiter]] = [:]
    private var writeTasks: [String: Task<Void, Never>] = [:]
    private var writeGenerations: [String: Int] = [:]
    private var residentAccessTick: UInt64 = 0
    private var residentAccessByIdentity: [String: UInt64] = [:]
    private let maxConcurrentParses: Int
    private let maxResidentIdentities: Int
    private let maxResidentItems: Int?
    /// When false, `CachedFile.items` are cleared after each `items()` return and identities load
    /// metadata-only from disk. Codex/Claude/Grok/Muse/Pi enable this so resident parse arrays are
    /// not retained between refreshes (hydrate from disk or reparse on the next scan).
    private let retainResidentItems: Bool
    /// Heavy callers can keep a bounded warm index while the UI is active, then suspend residency
    /// after the panel closes or memory pressure fires. The durable parse cache remains authoritative.
    private var residentItemsSuspended = false
    private var unloadedResidentPaths: [String: Set<String>] = [:]
    private let parsePermitPool: JSONLParsePermitPool
    private let readFailureReporter: UsageLogReadFailureReporter
    private let persistence: JSONLScanCachePersistence?
    private let logTag: String

    init(
        maxConcurrentParses: Int = 2,
        maxResidentIdentities: Int = 8,
        maxResidentItems: Int? = nil,
        retainResidentItems: Bool = true,
        logTag: String = LogTag.refresh.rawValue,
        readFailureWarning: UsageLogReadFailureReporter.Warning? = nil,
        persistence: JSONLScanCachePersistence? = nil
    ) {
        precondition(maxConcurrentParses > 0)
        precondition(maxResidentIdentities > 0)
        if let maxResidentItems {
            precondition(maxResidentItems > 0)
        }
        self.maxConcurrentParses = maxConcurrentParses
        self.maxResidentIdentities = maxResidentIdentities
        self.maxResidentItems = maxResidentItems
        self.retainResidentItems = retainResidentItems
        self.parsePermitPool = JSONLParsePermitPool(limit: maxConcurrentParses)
        self.readFailureReporter = UsageLogReadFailureReporter(logTag: logTag, warning: readFailureWarning)
        self.persistence = persistence
        self.logTag = logTag
        // A one-shot scan worker exits after its fold; pruning stale cache identities on every
        // provider init would repeat launch-time maintenance the app already owns.
        if let persistence, ProcessInfo.processInfo.environment["QUOTABAR_IN_SCAN_WORKER"] == nil {
            Task.detached(priority: .utility) {
                await JSONLScanCacheWriter.shared.pruneStaleIdentitiesIfDue(persistence: persistence)
            }
        }
    }

    /// Suspend in-memory parsed rows after an active UI session or on memory pressure. Unchanged
    /// records remain recoverable from the durable cache; the next scan hydrates them as needed.
    func unloadResidentItems() {
        residentItemsSuspended = true
        for identity in Array(caches.keys) {
            guard var files = caches[identity] else { continue }
            for path in Array(files.keys) {
                guard var cached = files[path], !cached.items.isEmpty else { continue }
                unloadedResidentPaths[identity, default: []].insert(path)
                cached.items = []
                files[path] = cached
            }
            caches[identity] = files
        }
    }

    /// Resume warm retention after memory pressure has passed and the UI is active again.
    func resumeResidentItems() {
        residentItemsSuspended = false
    }

    private var retainsResidentItemsNow: Bool {
        retainResidentItems && !residentItemsSuspended
    }

    /// Compatibility overload for parsers that already own a `Data`-based test surface. Production
    /// providers should use the URL overload below so large JSONL files are parsed incrementally.
    func items(
        from files: [JSONLScanning.DiscoveredFile],
        since: Date,
        cacheIdentity: String = "default",
        parse: @Sendable @escaping (Data) -> [Item]?
    ) async -> [Item]? {
        await items(from: files, since: since, cacheIdentity: cacheIdentity, parseFile: { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return parse(data)
        })
    }

    /// Re-parse the in-window files (reusing the cache only when the complete cheap revision tuple
    /// matches), then return every file's items concatenated in input order. Files whose content mtime
    /// predates `since` are skipped, so a years-deep tree stays cheap to rescan; an unreadable file is
    /// skipped and not cached, so a transient read failure doesn't stick. `nil` means cancellation.
    func items(
        from files: [JSONLScanning.DiscoveredFile],
        since: Date,
        cacheIdentity: String = "default",
        parseFile: @Sendable @escaping (URL) -> [Item]?
    ) async -> [Item]? {
        precondition(!cacheIdentity.isEmpty)
        guard await acquire(cacheIdentity) else { return nil }
        defer { release(cacheIdentity) }
        guard !Task.isCancelled else { return nil }

        let retainItems = retainsResidentItemsNow
        await loadCacheIfNeeded(identity: cacheIdentity, retainItems: retainItems)
        guard !Task.isCancelled else { return nil }
        // Keep other same-parser scans' files in the shared partition until they age out of the window.
        // This lets multi-account cards with disjoint roots share one actor safely; only the current
        // call's input paths are returned below.
        guard let plan = await planScanCache(
            identity: cacheIdentity,
            files: files,
            since: since,
            retainItems: retainItems
        ) else { return nil }
        let currentCache = plan.currentCache
        var nextCache = plan.nextCache
        let toParse = plan.toParse
        let parseResults = await Self.parseFiles(
            toParse,
            maxConcurrentParses: maxConcurrentParses,
            permitPool: parsePermitPool,
            parseFile: parseFile
        )
        guard !Task.isCancelled else { return nil }
        if !parseResults.isEmpty {
            let checkedPaths = Set(parseResults.lazy.map(\.file.path))
            let unreadablePaths = Set(parseResults.lazy.filter(\.readFailed).map(\.file.path))
            await readFailureReporter.update(checkedPaths: checkedPaths, failingPaths: unreadablePaths)
            guard !Task.isCancelled else { return nil }
        }
        // A scan is one publication unit. If any changed file could not be read or parsed, return no
        // result and leave the last-good cache untouched; publishing the readable subset made a
        // transient filesystem error look like usage had disappeared from the failed file.
        guard parseResults.allSatisfy({ $0.items != nil }) else { return nil }
        guard discoveredFilesStillMatch(files, cacheIdentity: cacheIdentity) else { return nil }
        var newlyCached: [(path: String, cached: CachedFile)] = []
        for result in parseResults {
            let (file, parsed) = (result.file, result.items)
            guard let parsed else { continue }
            let cached = CachedFile(
                size: file.size,
                mtime: file.mtime,
                attributeMtime: file.attributeMtime,
                items: parsed
            )
            nextCache[file.path] = cached
            unloadedResidentPaths[cacheIdentity]?.remove(file.path)
            newlyCached.append((file.path, cached))
        }
        for (path, cached) in currentCache where nextCache[path] == nil {
            unloadedResidentPaths[cacheIdentity]?.remove(path)
            dirtyRemovals[cacheIdentity, default: [:]][path] = JSONLScanCacheFileMetadata(
                size: cached.size,
                mtime: cached.mtime,
                attributeMtime: cached.attributeMtime,
                recordFileName: JSONLScanCachePaths.recordFileName(path: path)
            )
            // A cancelled earlier debounce may still hold an upsert for this path. Drop it so the
            // prune commit cannot republish the record after removing it from the manifest.
            pendingUpserts[cacheIdentity]?[path] = nil
        }
        if !newlyCached.isEmpty {
            await snapshotPendingUpserts(identity: cacheIdentity, files: newlyCached)
        }
        caches[cacheIdentity] = nextCache
        touchResidentIdentity(cacheIdentity)
        if !(pendingUpserts[cacheIdentity] ?? [:]).isEmpty
            || !dirtyRemovals[cacheIdentity, default: [:]].isEmpty
            || invalidPersistenceIdentities.contains(cacheIdentity)
        {
            scheduleWrite(identity: cacheIdentity)
        }
        trimResidentIdentities(protecting: cacheIdentity)

        // Append then immediately drop resident items per file when unload mode is on, so peak RAM
        // is one growing result array rather than result + full nextCache duplication.
        var items: [Item] = []
        for file in files {
            guard let cached = nextCache[file.path] else { continue }
            var offset = 0
            while offset < cached.items.count {
                let end = min(offset + 512, cached.items.count)
                JSONLAccountingWorkPacer.shared.perform {
                    items.append(contentsOf: cached.items[offset..<end])
                }
                offset = end
            }
            if !retainItems {
                var cleared = cached
                cleared.items = []
                nextCache[file.path] = cleared
                if retainResidentItems {
                    unloadedResidentPaths[cacheIdentity, default: []].insert(file.path)
                }
            }
        }
        caches[cacheIdentity] = nextCache
        trimResidentItems(protecting: cacheIdentity)
        guard discoveredFilesStillMatch(files, cacheIdentity: cacheIdentity) else { return nil }
        return Task.isCancelled ? nil : items
    }

    /// Same scan/cache contract as `items`, but visits each file's rows and never builds a concatenated
    /// mega-array. Production Codex/Claude/OpenCode folds use this so a 13 GB session corpus cannot
    /// force a multi-hundred-MB `[Event]` spike on every refresh. Returns `false` on cancellation,
    /// read failure, or when a source revision changes during the scan.
    @discardableResult
    func foldItems(
        from files: [JSONLScanning.DiscoveredFile],
        since: Date,
        cacheIdentity: String = "default",
        parseFile: @Sendable @escaping (URL) -> [Item]?,
        visit: @Sendable (Item) -> Void,
        skipPrefixCounts: [String: Int] = [:],
        fileStarted: (@Sendable (String) -> Void)? = nil,
        fileCompleted: (@Sendable (String, Int) -> Void)? = nil,
        toleratesGatewayAppends: Bool = false
    ) async -> Bool {
        precondition(!cacheIdentity.isEmpty)
        let witnesses = toleratesGatewayAppends
            ? JSONLScanning.gatewayAppendWitnesses(for: files, since: since)
            : [:]
        guard await acquire(cacheIdentity) else { return false }
        defer { release(cacheIdentity) }
        guard !Task.isCancelled else { return false }

        let retainItems = retainsResidentItemsNow
        await loadCacheIfNeeded(identity: cacheIdentity, retainItems: retainItems)
        guard !Task.isCancelled else { return false }
        guard let plan = await planScanCache(
            identity: cacheIdentity,
            files: files,
            since: since,
            retainItems: retainItems,
            deferHydration: true
        ) else { return false }
        let currentCache = plan.currentCache
        var nextCache = plan.nextCache
        let toParse = plan.toParse
        let parseResults = await Self.parseFiles(
            toParse,
            maxConcurrentParses: maxConcurrentParses,
            permitPool: parsePermitPool,
            parseFile: parseFile
        )
        guard !Task.isCancelled else { return false }
        if !parseResults.isEmpty {
            let checkedPaths = Set(parseResults.lazy.map(\.file.path))
            let unreadablePaths = Set(parseResults.lazy.filter(\.readFailed).map(\.file.path))
            await readFailureReporter.update(checkedPaths: checkedPaths, failingPaths: unreadablePaths)
            guard !Task.isCancelled else { return false }
        }
        // Do not publish a partial fold or replace stale cache records until every changed file has
        // been read and parsed. Callers treat false as an incomplete source and keep last-good data.
        guard parseResults.allSatisfy({ $0.items != nil }) else { return false }
        guard let appendedDuringRead = validatedAppendedPaths(
            files, witnesses: witnesses, cacheIdentity: cacheIdentity
        ) else { return false }
        var newlyCached: [(path: String, cached: CachedFile)] = []
        for result in parseResults {
            let (file, parsed) = (result.file, result.items)
            guard let parsed else { continue }
            let cached = CachedFile(
                size: file.size,
                mtime: file.mtime,
                attributeMtime: file.attributeMtime,
                items: parsed
            )
            nextCache[file.path] = cached
            unloadedResidentPaths[cacheIdentity]?.remove(file.path)
            // Parsing may see new turns, so only stable reads are cached.
            if !appendedDuringRead.contains(file.path) {
                newlyCached.append((file.path, cached))
            }
        }
        for (path, cached) in currentCache where nextCache[path] == nil {
            unloadedResidentPaths[cacheIdentity]?.remove(path)
            dirtyRemovals[cacheIdentity, default: [:]][path] = JSONLScanCacheFileMetadata(
                size: cached.size,
                mtime: cached.mtime,
                attributeMtime: cached.attributeMtime,
                recordFileName: JSONLScanCachePaths.recordFileName(path: path)
            )
            pendingUpserts[cacheIdentity]?[path] = nil
        }
        if !newlyCached.isEmpty {
            await snapshotPendingUpserts(identity: cacheIdentity, files: newlyCached)
        }
        caches[cacheIdentity] = nextCache
        touchResidentIdentity(cacheIdentity)
        if !(pendingUpserts[cacheIdentity] ?? [:]).isEmpty
            || !dirtyRemovals[cacheIdentity, default: [:]].isEmpty
            || invalidPersistenceIdentities.contains(cacheIdentity)
        {
            scheduleWrite(identity: cacheIdentity)
        }
        trimResidentIdentities(protecting: cacheIdentity)

        // Hydrate just ahead of each visit in bounded chunks. On exit, publish resolved records
        // alongside their updated unloaded-path state, and release rows for nonresident scans.
        let pendingHydration = plan.pendingHydration
        let pendingHydrationSet = Set(pendingHydration.lazy.map(\.path))
        var nextHydrationIndex = 0
        var consumedHydration: Set<String> = []
        var hydrationMisses: Set<String> = []
        /// Pending-hydration paths that produced real items — decoded successfully or reparsed
        /// — so the exit path can tell a leftover stub from a legitimately empty record.
        var resolvedHydration: Set<String> = []
        defer {
            if !retainItems || !appendedDuringRead.isEmpty || !resolvedHydration.isEmpty {
                for path in appendedDuringRead {
                    nextCache.removeValue(forKey: path)
                }
                if !retainItems {
                    let unvisited = nextCache.keys.filter { nextCache[$0]?.items.isEmpty == false }
                    for path in unvisited {
                        if var cached = nextCache[path] {
                            cached.items = []
                            nextCache[path] = cached
                            if retainResidentItems {
                                unloadedResidentPaths[cacheIdentity, default: []].insert(path)
                            }
                        }
                    }
                }
                caches[cacheIdentity] = nextCache
            }
            // Deferred-hydration stubs never resolved to real items — early return before
            // their turn, or a failed hydration/reparse — must not masquerade as real empty
            // parses on a later keep-resident scan. Mark them for rehydration like any other
            // dropped items.
            if retainResidentItems {
                for request in pendingHydration
                where !resolvedHydration.contains(request.path)
                    && nextCache[request.path]?.items.isEmpty == true {
                    unloadedResidentPaths[cacheIdentity, default: []].insert(request.path)
                }
            }
            trimResidentItems(protecting: cacheIdentity)
        }

        for file in files {
            guard !Task.isCancelled else { return false }
            if pendingHydrationSet.contains(file.path), !consumedHydration.contains(file.path) {
                var chunk: [(path: String, expected: CachedFile)] = []
                var chunkSourceBytes = 0
                while nextHydrationIndex < pendingHydration.count {
                    guard chunk.isEmpty
                            || (chunk.count < Self.hydrationPrefetchFileLimit
                                && chunkSourceBytes < Self.hydrationPrefetchSourceByteLimit)
                    else { break }
                    let request = pendingHydration[nextHydrationIndex]
                    nextHydrationIndex += 1
                    chunk.append(request)
                    consumedHydration.insert(request.path)
                    chunkSourceBytes += max(0, request.expected.size)
                }
                let decoded = await hydrateResidentItemsBatch(
                    identity: cacheIdentity,
                    requests: chunk
                )
                for request in chunk {
                    if let hydrated = decoded[request.path] {
                        nextCache[request.path] = hydrated
                        resolvedHydration.insert(request.path)
                        unloadedResidentPaths[cacheIdentity]?.remove(request.path)
                    } else {
                        hydrationMisses.insert(request.path)
                    }
                }
            }
            if hydrationMisses.contains(file.path) {
                hydrationMisses.remove(file.path)
                // A record that failed validation reparses from source, mirroring the upfront
                // `toParse` path — synchronously, since visit order must be preserved.
                guard let reparsed = await reparseAfterHydrationMiss(
                    file: file,
                    parseFile: parseFile
                ) else { return false }
                nextCache[file.path] = reparsed
                resolvedHydration.insert(file.path)
                unloadedResidentPaths[cacheIdentity]?.remove(file.path)
                await snapshotPendingUpserts(identity: cacheIdentity, files: [(file.path, reparsed)])
                scheduleWrite(identity: cacheIdentity)
            }
            guard var cached = nextCache[file.path] else { continue }
            fileStarted?(file.path)
            let skipped = min(skipPrefixCounts[file.path, default: 0], cached.items.count)
            var offset = skipped
            while offset < cached.items.count {
                let end = min(offset + 512, cached.items.count)
                let batchCompleted = JSONLAccountingWorkPacer.shared.perform {
                    autoreleasepool { () -> Bool in
                        for index in offset..<end {
                            guard !Task.isCancelled else { return false }
                            visit(cached.items[index])
                        }
                        return !Task.isCancelled
                    }
                }
                guard batchCompleted else { return false }
                offset = end
            }
            fileCompleted?(file.path, cached.items.count)
            if !retainItems {
                cached.items = []
                nextCache[file.path] = cached
                if retainResidentItems {
                    unloadedResidentPaths[cacheIdentity, default: []].insert(file.path)
                }
            }
            // The visit/accumulate phase churns its own allocations (accumulator dictionaries,
            // dedup sets, priced rows). Threshold-gated: this costs one mach trap when quiet.
            ProcessMemoryBudget.reliefCheckpointIfGrown()
        }
        guard validatedAppendedPaths(
            files, witnesses: witnesses, cacheIdentity: cacheIdentity
        ) != nil else { return false }
        return !Task.isCancelled
    }

    /// Bounds for `foldItems`'s lazy hydration window: how many persisted records may decode
    /// ahead of the visit loop at once, by file count and by summed source bytes. The first
    /// pending record always fits, so one oversized file can still hydrate.
    private static var hydrationPrefetchFileLimit: Int { 8 }
    private static var hydrationPrefetchSourceByteLimit: Int { 48 * 1024 * 1024 }

    /// Synchronous fallback for a persisted record that failed validation inside `foldItems`'s
    /// lazy hydration window. Mirrors the upfront `parseFiles` contract — parse permit,
    /// autoreleasepool, read-failure reporter — but runs in visit order so one bad record costs
    /// a reparse of its own file only.
    private func reparseAfterHydrationMiss(
        file: JSONLScanning.DiscoveredFile,
        parseFile: @Sendable @escaping (URL) -> [Item]?
    ) async -> CachedFile? {
        guard !Task.isCancelled, await parsePermitPool.acquire() else { return nil }
        let exists = FileManager.default.fileExists(atPath: file.path)
        let parsed: [Item]? = (Task.isCancelled || !exists)
            ? nil
            : autoreleasepool { parseFile(URL(fileURLWithPath: file.path)) }
        await parsePermitPool.release()
        await readFailureReporter.update(
            checkedPaths: [file.path],
            failingPaths: exists && parsed == nil ? [file.path] : []
        )
        guard let parsed else { return nil }
        return CachedFile(
            size: file.size,
            mtime: file.mtime,
            attributeMtime: file.attributeMtime,
            items: parsed
        )
    }

    private func discoveredFilesStillMatch(
        _ files: [JSONLScanning.DiscoveredFile],
        cacheIdentity: String
    ) -> Bool {
        // Keep the fold-path tolerance for live appends: a file that only grew since discovery is
        // normal while an agent is writing, not a torn source. The witness path below is the
        // stricter recheck used after asynchronous cache work and by full folds.
        if JSONLScanning.filesStillConsistent(files) { return true }
        return validatedAppendedPaths(files, witnesses: [:], cacheIdentity: cacheIdentity) != nil
    }

    private func validatedAppendedPaths(
        _ files: [JSONLScanning.DiscoveredFile],
        witnesses: [String: JSONLScanning.GatewayAppendWitness],
        cacheIdentity: String
    ) -> Set<String>? {
        let diagnosticKey = "jsonl.scan.source-changed.\(JSONLScanCachePaths.stableFingerprint(logTag + "|" + cacheIdentity))"
        if let appended = JSONLScanning.gatewayAppendedPaths(in: files, witnesses: witnesses) {
            DiagnosticGate.clearFailure(diagnosticKey)
            return appended
        }
        DiagnosticGate.logOnce(for: diagnosticKey) {
            AppLog.warn(logTag, "session source changed during its scan; preserving last-good history")
        }
        return nil
    }

    /// Wait for the real debounced tasks rather than bypassing them. Tests configure a tiny debounce,
    /// then use this to prove ordinary scans actually schedule and finish persistence.
    func waitForPendingWritesForTesting() async {
        for task in Array(writeTasks.values) {
            await task.value
        }
    }

    /// Commits the latest snapshots immediately. One-shot processes call this before exiting; the
    /// long-lived app keeps the ordinary debounced path so refresh latency is unaffected.
    func flushPendingWrites() async {
        var identities = Set(writeTasks.keys)
        identities.formUnion(pendingUpserts.compactMap { $0.value.isEmpty ? nil : $0.key })
        identities.formUnion(dirtyRemovals.compactMap { $0.value.isEmpty ? nil : $0.key })
        identities.formUnion(invalidPersistenceIdentities)
        for identity in identities {
            writeTasks[identity]?.cancel()
            writeTasks[identity] = nil
            let generation = writeGenerations[identity, default: 0] + 1
            writeGenerations[identity] = generation
            await persistCache(identity: identity, generation: generation)
        }
    }

    func cacheRecordURLForTesting(identity: String, filePath: String) -> URL? {
        guard let persistence else { return nil }
        return JSONLScanCachePaths.recordURL(
            persistence: persistence,
            identity: identity,
            fileName: JSONLScanCachePaths.recordFileName(path: filePath)
        )
    }

    func queuedScanCountForTesting(identity: String) -> Int {
        identityWaiters[identity]?.count ?? 0
    }

    func residentIdentityCountForTesting() -> Int {
        caches.count
    }

    func residentItemCountForTesting() -> Int {
        caches.values.reduce(into: 0) { total, files in
            for cached in files.values {
                total += cached.items.count
            }
        }
    }

    private func trimResidentItems(protecting protectedIdentity: String) {
        guard let maxResidentItems else { return }
        var residentCount = residentItemCountForTesting()
        guard residentCount > maxResidentItems else { return }

        let identities = caches.keys
            .filter { $0 == protectedIdentity || !activeIdentities.contains($0) }
            .sorted {
                residentAccessByIdentity[$0, default: 0] < residentAccessByIdentity[$1, default: 0]
            }
        for identity in identities {
            guard var files = caches[identity] else { continue }
            let paths = files.keys.sorted {
                (files[$0]?.mtime ?? .distantPast) < (files[$1]?.mtime ?? .distantPast)
            }
            for path in paths where residentCount > maxResidentItems {
                guard var cached = files[path], !cached.items.isEmpty else { continue }
                residentCount -= cached.items.count
                cached.items = []
                files[path] = cached
                unloadedResidentPaths[identity, default: []].insert(path)
            }
            caches[identity] = files
            if residentCount <= maxResidentItems { return }
        }
    }

    // MARK: - Same-identity scan serialization

    private func acquire(_ identity: String) async -> Bool {
        guard activeIdentities.contains(identity) else {
            activeIdentities.insert(identity)
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    identityWaiters[identity, default: []].append(
                        IdentityWaiter(id: waiterID, continuation: continuation)
                    )
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(identity: identity, waiterID: waiterID) }
        }
    }

    private func cancelWaiter(identity: String, waiterID: UUID) {
        guard var waiters = identityWaiters[identity],
              let index = waiters.firstIndex(where: { $0.id == waiterID })
        else { return }
        let waiter = waiters.remove(at: index)
        identityWaiters[identity] = waiters.isEmpty ? nil : waiters
        waiter.continuation.resume(returning: false)
    }

    private func release(_ identity: String) {
        guard var waiters = identityWaiters[identity], !waiters.isEmpty else {
            activeIdentities.remove(identity)
            identityWaiters[identity] = nil
            return
        }
        let next = waiters.removeFirst()
        identityWaiters[identity] = waiters.isEmpty ? nil : waiters
        next.continuation.resume(returning: true)
    }

    // MARK: - Resident cache bounds

    private func touchResidentIdentity(_ identity: String) {
        residentAccessTick &+= 1
        residentAccessByIdentity[identity] = residentAccessTick
    }

    /// Drop least-recently-used in-memory partitions after their durable state is clean. This bounds
    /// account/home churn without changing the disk-retention policy. A partition with an in-flight or
    /// dirty persistent write is temporarily protected; the next scan can evict it after publication.
    private func trimResidentIdentities(protecting protectedIdentity: String) {
        while caches.count > maxResidentIdentities {
            let candidates = caches.keys.filter { identity in
                guard identity != protectedIdentity,
                      !activeIdentities.contains(identity),
                      identityWaiters[identity]?.isEmpty != false,
                      writeTasks[identity] == nil
                else { return false }

                if persistence != nil {
                    guard pendingUpserts[identity]?.isEmpty != false,
                          dirtyRemovals[identity]?.isEmpty != false,
                          !invalidPersistenceIdentities.contains(identity)
                    else { return false }
                }
                return true
            }
            guard let victim = candidates.min(by: {
                residentAccessByIdentity[$0, default: 0] < residentAccessByIdentity[$1, default: 0]
            }) else { return }
            evictResidentIdentity(victim)
        }
    }

    private func evictResidentIdentity(_ identity: String) {
        caches[identity] = nil
        persistedMetadata[identity] = nil
        pendingUpserts[identity] = nil
        dirtyRemovals[identity] = nil
        invalidPersistenceIdentities.remove(identity)
        loadedIdentities.remove(identity)
        unloadedResidentPaths[identity] = nil
        residentAccessByIdentity[identity] = nil
        writeGenerations[identity] = nil
    }

    // MARK: - Persistence

    private func loadCacheIfNeeded(identity: String, retainItems: Bool) async {
        guard loadedIdentities.insert(identity).inserted, let persistence else { return }
        do {
            if retainItems {
                guard let snapshot = try JSONLScanCacheWriter.shared.load(
                    persistence: persistence,
                    identity: identity,
                    itemType: Item.self
                ) else { return }
                let manifest = snapshot.manifest
                guard manifest.formatVersion == JSONLScanCachePaths.formatVersion,
                      manifest.schemaVersion == persistence.schemaVersion,
                      manifest.identity == identity
                else {
                    AppLog.info(.cache, "\(persistence.namespace) log parse cache schema changed; rebuilding")
                    invalidPersistenceIdentities.insert(identity)
                    return
                }
                persistedMetadata[identity] = manifest.files
                caches[identity] = snapshot.files
                dirtyRemovals[identity, default: [:]].merge(snapshot.invalidRecords) { _, new in new }
                if !snapshot.invalidRecords.isEmpty {
                    AppLog.warn(
                        .cache,
                        "\(persistence.namespace) log parse cache has \(snapshot.invalidRecords.count) unreadable file records; reparsing"
                    )
                }
                AppLog.debug(
                    .cache,
                    "loaded \(snapshot.files.count) \(persistence.namespace) log files from parse cache"
                )
            } else {
                guard let manifest = try JSONLScanCacheWriter.shared.loadManifest(
                    persistence: persistence,
                    identity: identity
                ) else { return }
                guard manifest.formatVersion == JSONLScanCachePaths.formatVersion,
                      manifest.schemaVersion == persistence.schemaVersion,
                      manifest.identity == identity
                else {
                    AppLog.info(.cache, "\(persistence.namespace) log parse cache schema changed; rebuilding")
                    invalidPersistenceIdentities.insert(identity)
                    return
                }
                persistedMetadata[identity] = manifest.files
                var metadataOnly: [String: CachedFile] = [:]
                metadataOnly.reserveCapacity(manifest.files.count)
                for (path, metadata) in manifest.files {
                    metadataOnly[path] = CachedFile(
                        size: metadata.size,
                        mtime: metadata.mtime,
                        attributeMtime: metadata.attributeMtime,
                        items: []
                    )
                }
                caches[identity] = metadataOnly
                AppLog.debug(
                    .cache,
                    "loaded \(manifest.files.count) \(persistence.namespace) log files from parse cache (metadata-only)"
                )
            }
        } catch {
            invalidPersistenceIdentities.insert(identity)
            AppLog.warn(
                .cache,
                "\(persistence.namespace) log parse cache unreadable; rebuilding: \(error.localizedDescription)"
            )
        }
    }

    /// Classification for one scan pass: which cache entries carry forward, which files need parsing,
    /// and what the previous pass had retained. Shared by `items` and `foldItems`, which used to run
    /// two diverging copies of the same loop.
    private struct ScanCachePlan {
        var currentCache: [String: CachedFile]
        var nextCache: [String: CachedFile]
        var toParse: [JSONLScanning.DiscoveredFile]
        /// `foldItems` only (`deferHydration`): files needing a persisted-record decode, in
        /// `files` order. Their `nextCache` entries stay metadata stubs until the visit loop
        /// decodes them in bounded chunks just ahead of each visit, so a warm scan keeps a
        /// window of items live instead of the whole window's items at once.
        var pendingHydration: [(path: String, expected: CachedFile)] = []
    }

    /// Revision-classify the discovered files against the resident cache and hydrate every metadata
    /// hit in ONE locked cross-process pass. Hydrating N records through the per-record API cost
    /// N lock acquisitions (~8 syscalls each) on every refresh; batching keeps the identical
    /// shared-read guarantees while paying the acquisition once.
    private func planScanCache(
        identity: String,
        files: [JSONLScanning.DiscoveredFile],
        since: Date,
        retainItems: Bool,
        deferHydration: Bool = false
    ) async -> ScanCachePlan? {
        let currentCache = caches[identity] ?? [:]
        var nextCache = currentCache.filter { $0.value.mtime >= since }
        var toParse: [JSONLScanning.DiscoveredFile] = []
        var toHydrate: [(path: String, expected: CachedFile)] = []
        var pendingHydration: [(path: String, expected: CachedFile)] = []

        for file in files {
            guard file.mtime >= since else { continue }
            if let cached = currentCache[file.path],
               cached.size == file.size,
               cached.mtime == file.mtime,
               cached.attributeMtime == file.attributeMtime
            {
                if cached.items.isEmpty && (!retainItems || unloadedResidentPaths[identity]?.contains(file.path) == true) {
                    // Metadata hit after unload (or metadata-only disk load): hydrate or reparse.
                    toHydrate.append((file.path, cached))
                } else {
                    nextCache[file.path] = cached
                }
            } else {
                nextCache[file.path] = nil
                unloadedResidentPaths[identity]?.remove(file.path)
                toParse.append(file)
            }
        }

        if !toHydrate.isEmpty {
            if deferHydration {
                // Stubs stand in for each record until the fold's visit loop decodes it in a
                // bounded chunk, so a warm scan never holds the whole window's items at once.
                for request in toHydrate {
                    nextCache[request.path] = request.expected
                }
                pendingHydration = toHydrate
            } else {
                let hydrated = await hydrateResidentItemsBatch(identity: identity, requests: toHydrate)
                guard !Task.isCancelled else { return nil }
                let filesByPath = Dictionary(
                    files.map { ($0.path, $0) },
                    uniquingKeysWith: { _, latest in latest }
                )
                for request in toHydrate {
                    if let cached = hydrated[request.path] {
                        nextCache[request.path] = cached
                        unloadedResidentPaths[identity]?.remove(request.path)
                    } else {
                        nextCache[request.path] = nil
                        unloadedResidentPaths[identity]?.remove(request.path)
                        if let file = filesByPath[request.path] {
                            toParse.append(file)
                        }
                    }
                }
            }
        }
        return ScanCachePlan(
            currentCache: currentCache,
            nextCache: nextCache,
            toParse: toParse,
            pendingHydration: pendingHydration
        )
    }

    /// Encoded upsert payloads may pile up faster than the debounce drains them on a cold fold
    /// (cache rebuild, schema bump, mass rotation). Past this cap the write persists immediately
    /// instead of letting `Data` copies of every fresh parse array sit next to the fold's own.
    private static var maxBufferedUpsertBytes: Int { 32 * 1024 * 1024 }

    private func scheduleWrite(identity: String) {
        guard let persistence else { return }
        let generation = writeGenerations[identity, default: 0] + 1
        writeGenerations[identity] = generation
        writeTasks[identity]?.cancel()
        let bufferedBytes = (pendingUpserts[identity] ?? [:]).values.reduce(0) {
            $0 + $1.recordData.count
        }
        let urgent = bufferedBytes >= Self.maxBufferedUpsertBytes
        writeTasks[identity] = Task { [weak self] in
            guard let self else { return }
            if !urgent {
                do {
                    try await Task.sleep(for: persistence.writeDebounce)
                } catch {
                    await self.finishWriteTask(identity: identity, generation: generation)
                    return
                }
            }
            guard !Task.isCancelled else { return }
            await self.persistCache(identity: identity, generation: generation)
            await self.finishWriteTask(identity: identity, generation: generation)
        }
    }

    private func finishWriteTask(identity: String, generation: Int) {
        guard writeGenerations[identity] == generation else { return }
        writeTasks[identity] = nil
    }

    private func persistCache(identity: String, generation: Int) async {
        guard let persistence,
              writeGenerations[identity] == generation
        else { return }

        var upserts = pendingUpserts[identity] ?? [:]
        let removalSnapshot = dirtyRemovals[identity, default: [:]]
        for path in removalSnapshot.keys {
            upserts[path] = nil
        }
        guard !upserts.isEmpty
            || !removalSnapshot.isEmpty
            || invalidPersistenceIdentities.contains(identity)
        else { return }

        do {
            guard !Task.isCancelled, writeGenerations[identity] == generation else { return }
            let result = try await JSONLScanCacheWriter.shared.commit(
                JSONLScanCacheWriteBatch(
                    persistence: persistence,
                    identity: identity,
                    upserts: upserts,
                    removals: removalSnapshot
                )
            )
            guard writeGenerations[identity] == generation else { return }
            persistedMetadata[identity] = result.manifest.files
            if var pending = pendingUpserts[identity] {
                for path in result.acceptedUpsertPaths {
                    pending[path] = nil
                }
                pendingUpserts[identity] = pending.isEmpty ? nil : pending
            }
            for path in removalSnapshot.keys {
                dirtyRemovals[identity]?[path] = nil
            }
            invalidPersistenceIdentities.remove(identity)
            DiagnosticGate.clearFailure(cacheWriteDiagnosticKey(persistence: persistence, identity: identity))
            AppLog.debug(
                .cache,
                "persisted \(result.acceptedUpsertPaths.count) changed / \(result.manifest.files.count) retained \(persistence.namespace) log files"
            )
        } catch is CancellationError {
            return
        } catch {
            let key = cacheWriteDiagnosticKey(persistence: persistence, identity: identity)
            DiagnosticGate.logOnce(for: key) {
                AppLog.warn(
                    .cache,
                    "could not persist \(persistence.namespace) log parse cache: \(error.localizedDescription)"
                )
            }
        }
    }

    private func cacheWriteDiagnosticKey(
        persistence: JSONLScanCachePersistence,
        identity: String
    ) -> String {
        let scope = [persistence.directory.standardizedFileURL.path, persistence.namespace, identity]
            .joined(separator: "|")
        return "jsonl.cache.write.\(JSONLScanCachePaths.stableFingerprint(scope))"
    }

    /// Encode dirty file payloads immediately so unload-after-return cannot persist empty records.
    private func snapshotPendingUpserts(
        identity: String,
        files: [(path: String, cached: CachedFile)]
    ) async {
        guard persistence != nil, !files.isEmpty else { return }
        let encoded: [String: JSONLScanCacheUpsert]
        let paceAccountingWork = ProviderRefreshContext.accountingCPUThrottleEnabled
        do {
            let snapshotTask = Task.detached(priority: .utility) {
                try Task.checkCancellation()
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                return try Dictionary(uniqueKeysWithValues: files.map { input in
                    try Task.checkCancellation()
                    // One record encode's plist debris drains per file rather than collecting
                    // across the whole batch inside this detached task.
                    return try autoreleasepool { () -> (String, JSONLScanCacheUpsert) in
                        let metadata = JSONLScanCacheFileMetadata(
                            size: input.cached.size,
                            mtime: input.cached.mtime,
                            attributeMtime: input.cached.attributeMtime,
                            recordFileName: JSONLScanCachePaths.recordFileName(path: input.path)
                        )
                        let record = JSONLScanCacheRecord(
                            path: input.path,
                            size: input.cached.size,
                            mtime: input.cached.mtime,
                            attributeMtime: input.cached.attributeMtime,
                            items: input.cached.items
                        )
                        let recordData = try JSONLAccountingWorkPacer.shared.perform(enabled: paceAccountingWork) {
                            try encoder.encode(record)
                        }
                        return (
                            input.path,
                            JSONLScanCacheUpsert(
                                metadata: metadata,
                                recordData: recordData
                            )
                        )
                    }
                })
            }
            encoded = try await withTaskCancellationHandler {
                try await snapshotTask.value
            } onCancel: {
                snapshotTask.cancel()
            }
        } catch is CancellationError {
            return
        } catch {
            AppLog.warn(
                .cache,
                "could not snapshot log parse cache upserts: \(error.localizedDescription)"
            )
            return
        }
        for (path, upsert) in encoded {
            pendingUpserts[identity, default: [:]][path] = upsert
        }
    }

    /// Revision-checked persisted metadata for one unloaded path. nil means the durable record's
    /// revision cannot serve the expected cheap tuple (reparsing is the only safe path).
    private func hydrationMetadata(
        identity: String,
        path: String,
        expected: CachedFile
    ) -> JSONLScanCacheFileMetadata? {
        guard persistence != nil else { return nil }
        let metadata = persistedMetadata[identity]?[path] ?? JSONLScanCacheFileMetadata(
            size: expected.size,
            mtime: expected.mtime,
            attributeMtime: expected.attributeMtime,
            recordFileName: JSONLScanCachePaths.recordFileName(
                path: path,
                size: expected.size,
                mtime: expected.mtime,
                attributeMtime: expected.attributeMtime
            )
        )
        guard metadata.size == expected.size,
              metadata.mtime == expected.mtime,
              metadata.attributeMtime == expected.attributeMtime
        else { return nil }
        return metadata
    }

    /// One locked pass for every metadata hit in a scan. Missing bytes and revision mismatches map
    /// to nil so the caller reparses them, matching the single-record contract.
    private func hydrateResidentItemsBatch(
        identity: String,
        requests: [(path: String, expected: CachedFile)]
    ) async -> [String: CachedFile] {
        guard let persistence, !requests.isEmpty else { return [:] }
        var requested: [String: JSONLScanCacheFileMetadata] = [:]
        requested.reserveCapacity(requests.count)
        for request in requests {
            guard let metadata = hydrationMetadata(
                identity: identity,
                path: request.path,
                expected: request.expected
            ) else { continue }
            requested[request.path] = metadata
        }
        guard !requested.isEmpty else { return [:] }
        do {
            let (files, invalid) = try JSONLScanCacheWriter.shared.loadRecords(
                persistence: persistence,
                identity: identity,
                requested: requested,
                itemType: Item.self
            )
            var result = files
            for path in invalid.keys {
                result[path] = nil
            }
            return result
        } catch {
            return [:]
        }
    }

    /// Reload one persisted record whose resident items were unloaded (or never loaded).
    private func hydrateResidentItems(
        identity: String,
        path: String,
        expected: CachedFile
    ) async -> CachedFile? {
        guard let persistence,
              let metadata = hydrationMetadata(identity: identity, path: path, expected: expected)
        else { return nil }

        do {
            return try JSONLScanCacheWriter.shared.loadRecord(
                persistence: persistence,
                identity: identity,
                path: path,
                metadata: metadata,
                itemType: Item.self
            )
        } catch {
            return nil
        }
    }

    private func metadata(for files: [String: CachedFile]) -> [String: JSONLScanCacheFileMetadata] {
        var result: [String: JSONLScanCacheFileMetadata] = [:]
        result.reserveCapacity(files.count)
        for (path, cached) in files {
            result[path] = JSONLScanCacheFileMetadata(
                size: cached.size,
                mtime: cached.mtime,
                attributeMtime: cached.attributeMtime,
                recordFileName: JSONLScanCachePaths.recordFileName(path: path)
            )
        }
        return result
    }

    /// Read + parse a bounded number of changed files in parallel. Results are keyed back to the input
    /// order; a `nil` item list keeps the scan incomplete, while `readFailed` marks an existing path
    /// that could not be read or parsed. A path removed after discovery is not a warning condition.
    /// Each parser is responsible for streaming its file so concurrency does not multiply whole-file allocations.
    private static func parseFiles(
        _ files: [JSONLScanning.DiscoveredFile],
        maxConcurrentParses: Int,
        permitPool: JSONLParsePermitPool,
        parseFile: @Sendable @escaping (URL) -> [Item]?
    ) async -> [(file: JSONLScanning.DiscoveredFile, items: [Item]?, readFailed: Bool)] {
        if files.isEmpty { return [] }
        return await withTaskGroup(
            of: (Int, [Item]?, Bool).self,
            returning: [(file: JSONLScanning.DiscoveredFile, items: [Item]?, readFailed: Bool)].self
        ) { group in
            func addTask(at index: Int) {
                let file = files[index]
                group.addTask {
                    guard await permitPool.acquire() else { return (index, nil, false) }
                    let result: (Int, [Item]?, Bool)
                    if Task.isCancelled {
                        result = (index, nil, false)
                    } else if !FileManager.default.fileExists(atPath: file.path) {
                        result = (index, nil, false)
                    } else {
                        let parsed = autoreleasepool {
                            parseFile(URL(fileURLWithPath: file.path))
                        }
                        result = (index, parsed, parsed == nil)
                    }
                    await permitPool.release()
                    return result
                }
            }

            var nextIndex = 0
            let initialCount = min(maxConcurrentParses, files.count)
            for index in 0..<initialCount where !Task.isCancelled {
                addTask(at: index)
                nextIndex += 1
            }

            var results = files.map { (file: $0, items: Optional<[Item]>.none, readFailed: false) }
            for await (index, items, readFailed) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                results[index] = (files[index], items, readFailed)
                if nextIndex < files.count {
                    addTask(at: nextIndex)
                    nextIndex += 1
                }
            }
            return results
        }
    }
}
