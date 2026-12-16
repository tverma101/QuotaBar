import Foundation

/// Freebuff Desktop persists measured usage on assistant messages and separate mission-manager
/// receipts. Read only those usage fields, never transcripts or harness state. A database+WAL
/// revision cache avoids starting sqlite3 on each fold, and the cache holds the *derived* numbers
/// rather than the raw JSON, so unchanged history is not decoded again on every fold.
actor FreebuffDesktopUsageScanner {
    struct Scan: Codable, Equatable, Sendable {
        var usage: LogUsageScan
        var partialDays: Set<String>
        /// The subset of `partialDays` whose gap is actionable (a completed live run with a missing or
        /// incomplete receipt). Failed/cancelled runs and imported legacy history stay lower bounds in
        /// `partialDays` but are explained — they must not raise the provider's missing-receipt warning.
        var unexplainedPartialDays: Set<String> = []
    }

    private typealias AccountingCache = FreebuffDesktopAccountingCache
    private typealias TurnRecord = FreebuffDesktopTurnPersistence.Record

    /// How long the resolved project database list stays fresh.
    static let pathCacheInterval: TimeInterval = 300
    /// A renamed chat is picked up on the next refresh after this interval. Automatic refreshes
    /// inside the interval keep the last title, so an active project's WAL does not spawn sqlite3
    /// on every menu-bar poll.
    static let titleRefreshInterval: TimeInterval = 60

    /// The most usage events kept in memory across project databases. Assistant messages and
    /// auto-run manager receipts both count; older raw caches are dropped at the cap and read again
    /// only if a source or pricing change later requires rebuilding the aggregate.
    static let maximumRetainedTurns = 200_000
    /// Keep the completed UI-ready aggregate small as well; pathological histories can contain a
    /// large number of distinct model spellings and daily breakdown rows.
    static let maximumCachedScanBytes = 8 * 1_024 * 1_024

    private var databases: [String: TurnRecord] = [:]
    /// The project databases in the order they were read, so the oldest can be dropped first.
    private var databaseOrder: [String] = []
    private var retainedTurns = 0
    private var routePricingToken: String?
    private var routeCatalog: [String: FreebuffModelCatalog.Entry] = [:]
    /// Reuses the completed daily fold while the local databases and pricing inputs are unchanged.
    /// File revisions still get checked every refresh; cached derived turns remain the fallback when
    /// pricing changes or a future-dated row crosses into the scan window.
    private var cachedScan: AccountingCache.Fold?
    private let accountingCacheDirectory: URL?
    private let foldCache: CompletedUsageCache<AccountingCache.Fold>?
    private var cachedPaths: [String]?
    private var cachedPathsAt: Date?
    private var modelIdentity = FreebuffModelIdentity(entries: [:], pricing: .empty)
    private let sqlite: any SQLiteAccessing
    private let databasePaths: @Sendable () throws -> [String]
    private let sessionEndsPath: @Sendable () -> String?
    /// Decodes one receipt's metrics JSON. Injectable so a test can count how often the history is
    /// decoded.
    private let parseMetrics: @Sendable (String) -> [String: Any]?
    /// The most usage events kept in memory across every project database.
    private let maximumRetainedTurns: Int

    struct SessionChatInfo: Sendable, Equatable {
        var chatTitle: String
        var projectPath: String
        var threadID: String
        var sourcePath: String
        var sourceStamp: SourceStamp
        var fetchedAt: Date
    }

    /// Size and mtime of a project database and its WAL. A title rename updates one of them.
    struct SourceStamp: Sendable, Equatable {
        var dbSize: UInt64
        var dbModified: TimeInterval
        var walSize: UInt64
        var walModified: TimeInterval

        static let missing = SourceStamp(dbSize: 0, dbModified: 0, walSize: 0, walModified: 0)
    }

    private var cachedSessionChats: [String: SessionChatInfo] = [:]
    /// Databases already searched for these session and thread IDs without a match. Finding a title
    /// reads every thread row, so a session from another profile or the CLI must not repeat that read
    /// on each quota check; only a changed database is searched again.
    private var searchedDatabases: [String: (stamp: SourceStamp, ids: Set<String>)] = [:]

    init(
        // A busy Mac can take more than the default SQLite deadline to drain a large project's
        // complete receipt history. The encompassing provider refresh still bounds the fold.
        // No read-write fallback: these are another app's live databases — a non-readonly open can
        // trigger journal/WAL recovery writes into them.
        sqlite: (any SQLiteAccessing)? = nil,
        databasePaths: @escaping @Sendable () throws -> [String] = FreebuffDesktopUsageScanner.defaultDatabasePaths,
        sessionEndsPath: @escaping @Sendable () -> String? = FreebuffDesktopUsageScanner.defaultSessionEndsPath,
        parseMetrics: @escaping @Sendable (String) -> [String: Any]? = { ProviderParse.jsonObject(Data($0.utf8)) },
        maximumRetainedTurns: Int = FreebuffDesktopUsageScanner.maximumRetainedTurns,
        accountingCacheDirectory: URL? = nil
    ) {
        self.sqlite = sqlite ?? NativeSQLiteAccessor(
            allowsReadWriteFallback: false, queryTimeout: 15, queryMemoryMapBytes: 2 * 1_024 * 1_024 * 1_024
        )
        let directory = accountingCacheDirectory ?? (sqlite == nil ? JSONLScanCachePaths.defaultDirectory : nil)
        self.accountingCacheDirectory = directory
        foldCache = directory.map {
            CompletedUsageCache(directory: $0, namespace: AccountingCache.namespace, identity: "projects")
        }
        self.databasePaths = databasePaths
        self.sessionEndsPath = sessionEndsPath
        self.parseMetrics = parseMetrics
        self.maximumRetainedTurns = maximumRetainedTurns
    }

    static func defaultSessionEndsPath() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/freebuff-desktop/state.json.session-ends.json")
        return FileManager.default.fileExists(atPath: url.path) ? url.path : nil
    }

    static func defaultDatabasePaths() throws -> [String] {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/freebuff-desktop/projects", isDirectory: true)
        let projects: [URL]
        do {
            projects = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        return projects
            .map { $0.appendingPathComponent("desktop-v2.db").path }
            .filter { FileManager.default.fileExists(atPath: $0) }
            .sorted()
    }

    func hasHistory(now: Date = Date()) throws -> Bool { try !resolvedPaths(now: now).isEmpty }

    /// The project databases, resolved at most once per interval.
    ///
    /// Both the live-quota refresh (which asks whether any Desktop history exists) and the history
    /// fold need this list, and resolving it means a directory read plus a stat per project. A
    /// manual refresh re-resolves it right away; a scheduled refresh reuses the recent answer.
    private func resolvedPaths(now: Date) throws -> [String] {
        if !ProviderRefreshContext.isManual,
           let cachedPaths, let cachedPathsAt,
           now.timeIntervalSince(cachedPathsAt) < Self.pathCacheInterval {
            return cachedPaths
        }
        let paths = try databasePaths().sorted()
        cachedPaths = paths
        cachedPathsAt = now
        return paths
    }

    func scan(now: Date, pricing: ModelPricing = .empty,
              modelCatalog: [String: FreebuffModelCatalog.Entry] = [:],
              hostedReceipts: [FreebuffUsageReceipt] = []) throws -> Scan? {
        try Task.checkCancellation()
        let paths = try resolvedPaths(now: now)
        dropRemovedDatabases(paths)
        guard !paths.isEmpty || !hostedReceipts.isEmpty else {
            cachedScan = nil
            return nil
        }
        let calendar = Calendar.current
        let pricingToken = pricing.aggregateCacheToken
        let inputs = AccountingCache.Inputs(
            hostedReceipts: AccountingCache.hostedReceipts(hostedReceipts),
            pricingToken: pricingToken, catalog: modelCatalog, calendar: calendar
        )
        let sources = try paths.map { try AccountingCache.Source(path: $0) }
        if let cachedScan, cachedScan.sources == sources, cachedScan.applies(to: inputs, now: now) {
            return cachedScan.result
        }
        let diskEligible = sources.allSatisfy(\.hasDatabase)
        let previousFold = cachedScan ?? (diskEligible ? foldCache?.read() : nil)
        if let previousFold, previousFold.sources == sources, previousFold.applies(to: inputs, now: now),
           try sourcesAreCurrent(sources) {
            cachedScan = previousFold
            return previousFold.result
        }

        var changedRecords: [String: TurnRecord] = [:]
        if let previousFold, previousFold.applies(to: inputs, now: now),
           paths == previousFold.sources.map(\.path), sources.count == previousFold.projections.count {
            // Title edits and WAL checkpoints can change one revision without changing accounting.
            // The completed fold already proves the projection for every unchanged project.
            var projectionsMatch = true
            for index in sources.indices where sources[index] != previousFold.sources[index] {
                try Task.checkCancellation()
                let source = sources[index]
                let record = try readTurns(for: source)
                changedRecords[source.path] = record
                if record.revision != source.revisions || record.projection != previousFold.projections[index] {
                    projectionsMatch = false
                    break
                }
            }
            if projectionsMatch {
                var replacement = previousFold
                replacement.sources = sources
                if try saveFold(replacement, diskEligible: diskEligible, revisionsMatch: true) {
                    return replacement.result
                }
            }
        }

        let records = try sources.map { source in
            try Task.checkCancellation()
            return try changedRecords[source.path] ?? readTurns(for: source)
        }
        // The catalogue token changes only when prices or aliases change.
        if routePricingToken != pricingToken || routeCatalog != modelCatalog {
            modelIdentity = FreebuffModelIdentity(entries: modelCatalog, pricing: pricing)
            routePricingToken = pricingToken
            routeCatalog = modelCatalog
        }
        // The current hosted receipt wins over an older Desktop copy of the same cloud:<run>.
        let (result, nextFutureTimestamp) = try Self.fold(
            hostedReceipts: hostedReceipts, records: records, parseMetrics: parseMetrics,
            now: now, calendar: calendar, pricing: pricing, modelIdentity: &modelIdentity
        )
        let fold = AccountingCache.Fold(
            sources: sources, projections: records.map(\.projection), inputs: inputs, computedAt: now,
            nextFutureTimestamp: nextFutureTimestamp, result: result
        )
        let revisionsMatch = zip(sources, records).allSatisfy { $0.revisions == $1.revision }
        try saveFold(fold, diskEligible: diskEligible, revisionsMatch: revisionsMatch)
        return result
    }

    private func sourcesAreCurrent(_ sources: [AccountingCache.Source]) throws -> Bool {
        for source in sources where try AccountingCache.Source(path: source.path) != source { return false }
        return true
    }

    @discardableResult
    private func saveFold(
        _ fold: AccountingCache.Fold, diskEligible: Bool, revisionsMatch: Bool
    ) throws -> Bool {
        try Task.checkCancellation()
        guard revisionsMatch, Self.fitsCachedScanBudget(fold.result), try sourcesAreCurrent(fold.sources)
        else {
            cachedScan = nil
            return false
        }
        cachedScan = fold
        if diskEligible { foldCache?.write(fold) }
        return true
    }

    private func readTurns(for source: AccountingCache.Source) throws -> TurnRecord {
        let path = source.path
        var previous = databases[path]
        if previous == nil, source.hasDatabase, let accountingCacheDirectory {
            previous = FreebuffDesktopTurnPersistence.read(path: path, directory: accountingCacheDirectory)
        }
        if let previous, previous.revision == source.revisions {
            if databases[path] == nil { store(path: path, record: previous) }
            return previous
        }
        // The WAL moved, but most writes never touch accounting rows. One small in-SQLite
        // fingerprint over the exact projection fields decides cheaply: a match reuses the
        // derived turns under the new revision, while an edit, delete, insert, or reorder
        // mismatches and follows the full read below. A build without `sha3_agg` (or any probe
        // failure) also falls through, so the full read remains the error surface.
        var probeFingerprint: String?
        if let previous {
            try Task.checkCancellation()
            probeFingerprint = (try? FreebuffDesktopUsageSQL.readFingerprint(sqlite: sqlite, path: path)) ?? nil
            if let stored = previous.sqlFingerprint, stored == probeFingerprint {
                var record = previous
                record.revision = source.revisions
                if try AccountingCache.Source(path: path) == source {
                    store(path: path, record: record)
                    if source.hasDatabase, let accountingCacheDirectory {
                        FreebuffDesktopTurnPersistence.write(record, path: path, directory: accountingCacheDirectory)
                    }
                } else {
                    record.revision = []
                }
                return record
            }
        }
        guard let text = try FreebuffDesktopUsageSQL.readRows(sqlite: sqlite, path: path) else {
            throw FreebuffUsageError.localHistoryUnreadable
        }
        try Task.checkCancellation()
        let data = Data(text.utf8)
        let projection = AccountingCache.projection(data)
        var record: TurnRecord
        if let previous, previous.projection == projection {
            record = previous
            record.revision = source.revisions
            if let probeFingerprint { record.sqlFingerprint = probeFingerprint }
        } else {
            record = try Self.deriveTurns(from: data, parseMetrics: parseMetrics, previous: previous,
                                          revision: source.revisions, projection: projection,
                                          sqlFingerprint: probeFingerprint)
        }
        // A single SELECT is consistent, but it can span a commit. Use the query result for this
        // pass and do not bind it to the earlier revision if the files moved during the read.
        if try AccountingCache.Source(path: path) == source {
            store(path: path, record: record)
            if source.hasDatabase, let accountingCacheDirectory {
                FreebuffDesktopTurnPersistence.write(record, path: path, directory: accountingCacheDirectory)
            }
        } else {
            record.revision = []
        }
        return record
    }

    func resolveLocalSessions(
        _ sessions: [FreebuffActiveSession],
        now: Date = Date()
    ) -> [FreebuffActiveSession] {
        guard !sessions.isEmpty else {
            cachedSessionChats.removeAll(keepingCapacity: false)
            searchedDatabases.removeAll(keepingCapacity: false)
            return []
        }
        let activeIDs = Set(sessions.map(\.instanceID))
        cachedSessionChats = cachedSessionChats.filter { activeIDs.contains($0.key) }

        var result = sessions
        var unresolvedIndices: [Int] = []
        let manual = ProviderRefreshContext.isManual

        for (index, session) in sessions.enumerated() {
            if session.instanceID == "single" || session.instanceID == "cli" { continue }
            if let cached = cachedSessionChats[session.instanceID],
               cachedTitleIsReusable(cached, now: now, manual: manual) {
                if !cached.chatTitle.isEmpty {
                    result[index].chatTitle = cached.chatTitle
                    result[index].projectPath = cached.projectPath
                    result[index].threadID = cached.threadID
                }
            } else {
                unresolvedIndices.append(index)
            }
        }
        guard !unresolvedIndices.isEmpty else { return result }

        var remainingInstanceIDs = Set(unresolvedIndices.map { result[$0].instanceID })
        let instanceToThread = sessionEndThreads(for: remainingInstanceIDs)
        var remainingThreadIDs = Set(instanceToThread.values)

        let knownPaths = Array(Set(unresolvedIndices.compactMap { index -> String? in
            cachedSessionChats[result[index].instanceID]?.sourcePath.nilIfEmpty
        }))
        for path in knownPaths where !remainingInstanceIDs.isEmpty {
            ingestSessionChats(
                path: path, now: now,
                instanceToThread: instanceToThread,
                remainingInstanceIDs: &remainingInstanceIDs,
                remainingThreadIDs: &remainingThreadIDs
            )
        }

        if !remainingInstanceIDs.isEmpty, let paths = try? databasePaths() {
            let known = Set(knownPaths)
            let newestFirst = paths.filter { !known.contains($0) }.map { (path: $0, stamp: sourceStamp($0)) }
                .sorted { $0.stamp.dbModified > $1.stamp.dbModified }
            for (path, stamp) in newestFirst where !remainingInstanceIDs.isEmpty {
                let searched = searchedDatabases[path]
                if let searched, searched.stamp == stamp,
                   searched.ids.isSuperset(of: remainingInstanceIDs.union(remainingThreadIDs)) { continue }
                let completed = ingestSessionChats(
                    path: path, now: now,
                    instanceToThread: instanceToThread,
                    remainingInstanceIDs: &remainingInstanceIDs,
                    remainingThreadIDs: &remainingThreadIDs
                )
                searchedDatabases[path] = completed
                    ? (stamp, remainingInstanceIDs.union(remainingThreadIDs)) : nil
            }
        }

        for id in remainingInstanceIDs {
            if var existing = cachedSessionChats[id], !existing.sourcePath.isEmpty {
                existing.fetchedAt = now
                cachedSessionChats[id] = existing
            } else {
                cachedSessionChats[id] = SessionChatInfo(
                    chatTitle: "", projectPath: "", threadID: "",
                    sourcePath: "", sourceStamp: .missing, fetchedAt: now
                )
            }
        }

        for index in unresolvedIndices {
            let iid = result[index].instanceID
            if let resolved = cachedSessionChats[iid], !resolved.chatTitle.isEmpty {
                result[index].chatTitle = resolved.chatTitle
                result[index].projectPath = resolved.projectPath
                result[index].threadID = resolved.threadID
            }
        }
        return result
    }

    /// An unchanged database keeps its title with no sqlite3 spawn. A changed database waits out
    /// `titleRefreshInterval` unless the user asked for a refresh, so chat traffic does not re-read
    /// titles on every poll. The next read then returns the renamed title.
    private func cachedTitleIsReusable(_ cached: SessionChatInfo, now: Date, manual: Bool) -> Bool {
        if cached.sourcePath.isEmpty {
            return !manual && now.timeIntervalSince(cached.fetchedAt) < Self.titleRefreshInterval
        }
        if sourceStamp(cached.sourcePath) == cached.sourceStamp { return true }
        return !manual && now.timeIntervalSince(cached.fetchedAt) < Self.titleRefreshInterval
    }

    private func sessionEndThreads(for instanceIDs: Set<String>) -> [String: String] {
        guard let endsPath = sessionEndsPath(),
              let data = try? Data(contentsOf: URL(fileURLWithPath: endsPath)),
              let rawArray = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        else { return [:] }
        var instanceToThread: [String: String] = [:]
        for entry in rawArray {
            if let iid = (entry["instanceId"] as? String)?.nilIfEmpty,
               let tid = (entry["threadId"] as? String)?.nilIfEmpty,
               instanceIDs.contains(iid) {
                instanceToThread[iid] = tid
            }
        }
        return instanceToThread
    }

    /// Returns whether the database was read.
    @discardableResult
    private func ingestSessionChats(
        path: String,
        now: Date,
        instanceToThread: [String: String],
        remainingInstanceIDs: inout Set<String>,
        remainingThreadIDs: inout Set<String>
    ) -> Bool {
        guard let jsonString = try? FreebuffDesktopUsageSQL.readActiveSessionChats(
            sqlite: sqlite, path: path,
            instanceIDs: Array(remainingInstanceIDs),
            threadIDs: Array(remainingThreadIDs)
        ),
        let data = jsonString.data(using: .utf8),
        let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return false }

        let stamp = sourceStamp(path)
        var best: [String: (preferred: Bool, info: SessionChatInfo)] = [:]
        for row in rows {
            let iid = (row["instanceId"] as? String) ?? ""
            let tid = (row["threadId"] as? String) ?? ""
            let title = ((row["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let project = (row["projectPath"] as? String) ?? ""
            guard !title.isEmpty else { continue }
            let info = SessionChatInfo(
                chatTitle: title, projectPath: project, threadID: tid,
                sourcePath: path, sourceStamp: stamp, fetchedAt: now
            )
            var targets: [String] = []
            if !iid.isEmpty, remainingInstanceIDs.contains(iid) { targets.append(iid) }
            for (targetIID, targetTID) in instanceToThread where targetTID == tid && remainingInstanceIDs.contains(targetIID) {
                targets.append(targetIID)
            }
            guard !targets.isEmpty else { continue }
            for target in Set(targets) {
                let preferred = instanceToThread[target] == tid && !tid.isEmpty
                if let existing = best[target], existing.preferred, !preferred { continue }
                best[target] = (preferred, info)
            }
            if !tid.isEmpty { remainingThreadIDs.remove(tid) }
        }
        for (instanceID, match) in best {
            cachedSessionChats[instanceID] = match.info
            remainingInstanceIDs.remove(instanceID)
        }
        return true
    }

    private func sourceStamp(_ path: String) -> SourceStamp {
        func part(_ name: String) -> (UInt64, TimeInterval) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: name) else { return (0, 0) }
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return (size, modified)
        }
        let db = part(path)
        let wal = part(path + "-wal")
        return SourceStamp(dbSize: db.0, dbModified: db.1, walSize: wal.0, walModified: wal.1)
    }

    func unloadCachesForMemoryPressure() {
        databases.removeAll(keepingCapacity: false)
        databaseOrder.removeAll(keepingCapacity: false)
        retainedTurns = 0
        cachedScan = nil
        cachedPaths = nil
        cachedPathsAt = nil
        routePricingToken = nil
        routeCatalog.removeAll(keepingCapacity: false)
        modelIdentity = FreebuffModelIdentity(entries: [:], pricing: .empty)
    }

    /// Forget the databases whose project directory is gone.
    private func dropRemovedDatabases(_ paths: [String]) {
        let known = Set(paths)
        let removed = databases.keys.filter { !known.contains($0) }
        guard !removed.isEmpty else { return }
        for path in removed {
            if let dropped = databases.removeValue(forKey: path) { retainedTurns -= dropped.rows.count }
            databaseOrder.removeAll { $0 == path }
        }
    }

    /// Keep a database's derived turns while evicting whole older databases to stay under the cap.
    private func store(path: String, record: TurnRecord) {
        if let existing = databases.removeValue(forKey: path) { retainedTurns -= existing.rows.count }
        databaseOrder.removeAll { $0 == path }
        guard record.rows.count <= maximumRetainedTurns else { return }
        while retainedTurns > maximumRetainedTurns - record.rows.count,
              let oldest = databaseOrder.first {
            databaseOrder.removeFirst()
            if let dropped = databases.removeValue(forKey: oldest) { retainedTurns -= dropped.rows.count }
        }
        databaseOrder.append(path)
        databases[path] = record
        retainedTurns += record.rows.count
    }
}
