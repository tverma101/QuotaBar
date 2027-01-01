import Foundation

/// `UserDefaults` is thread-safe but is not declared `Sendable` in this SDK. This box lets the
/// background history probe read the registered Codex homes from its `@Sendable` closures.
private struct SendableUserDefaults: @unchecked Sendable {
    let defaults: UserDefaults
}

/// Lightweight, stat-only change detection for local-history providers and remote-export Cursor.
///
/// The background maintenance sweep runs every four hours so idle Macs do almost no work. Without
/// change detection, active sessions in OpenCode, Claude Code, Codex, Antigravity, Grok, Hermes,
/// pi, Z.ai, or Cursor wait up to four hours for token usage to update. On each quota tick this
/// checks only the active files' modification times (never opening databases or reading logs) and
/// queues narrow `.panelAccounting` refreshes strictly for providers whose sources actually changed.
struct LocalHistoryChangeSchedule: Sendable {
    static let defaultVisibleInterval: TimeInterval = 60
    static let defaultHiddenInterval: TimeInterval = 5 * 60
    static let defaultBatteryHiddenInterval: TimeInterval = 10 * 60
    static let defaultDiscoveryInterval: TimeInterval = 5 * 60
    static let defaultStaleHistoryInterval: TimeInterval = RefreshSetting.backgroundHistoryInterval
    private static let newestFileLimit = 8

    /// Inputs for one probe, captured on the caller's actor. The probe only reads these values and
    /// the file system, so it can run on a background actor without touching UI state.
    struct ProbeRequest: Sendable {
        let enabledProviderIDs: Set<String>
        let historyRefreshedAt: [String: Date]
        let isVisible: Bool
        let onBatteryOrLowPower: Bool
        let now: Date
        let uptime: TimeInterval
    }

    struct Sources: Sendable {
        var openCodeDirectories: @Sendable () -> [String]
        var openCodeConfigFile: @Sendable () -> URL
        var openCodeMuseBridgeRoot: @Sendable () -> URL?
        var claudeProjectRoots: @Sendable () -> [URL]
        var codexHomes: @Sendable () -> [URL]
        var codexProxyDatabases: @Sendable () -> [URL]
        var antigravityDirectories: @Sendable () -> [URL]
        var grokSessionsRoot: @Sendable () -> URL
        var hermesStateDB: @Sendable () -> URL
        var piSessionsDirectory: @Sendable () -> URL
        var zaiSQLiteDB: @Sendable () -> URL
        var zaiLevelDBDirectory: @Sendable () -> URL
        /// Home folder holding Grok Build usage saved on this Mac.
        var grokBuildLocalHome: URL? = nil

        static func live(
            environment: EnvironmentReading = QuotaBarEnvironmentReader(),
            homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
            defaults: UserDefaults = .standard
        ) -> Sources {
            let defaultsBox = SendableUserDefaults(defaults: defaults)
            return Sources(
                openCodeDirectories: {
                    let primary = OpenCodePaths.dataDirectory(
                        environment: environment,
                        homeDirectory: homeDirectory
                    )
                    let additional = OpenCodePaths.additionalHistoryDirectories(environment: environment)
                    return Array(Set([primary] + additional)).sorted()
                },
                openCodeConfigFile: {
                    homeDirectory.appendingPathComponent(".quotabar/opencode-history.json")
                },
                openCodeMuseBridgeRoot: {
                    MuseLocalHistory.bridgeRoot(environment: environment)
                },
                claudeProjectRoots: {
                    Self.discoverClaudeProjectRoots(
                        environment: environment,
                        homeDirectory: homeDirectory
                    )
                },
                codexHomes: {
                    Self.discoverCodexHomes(
                        environment: environment,
                        homeDirectory: homeDirectory,
                        defaults: defaultsBox.defaults
                    )
                },
                codexProxyDatabases: {
                    CodexProxyUsageScanner.defaultDatabasePaths(
                        environment: environment,
                        homeDirectory: homeDirectory
                    ).map { URL(fileURLWithPath: $0) }
                },
                antigravityDirectories: {
                    AntigravityConversationRoots.discover(home: homeDirectory)
                        .directories
                        .map { URL(fileURLWithPath: $0, isDirectory: true) }
                },
                grokSessionsRoot: {
                    let home = environment.value(for: "GROK_HOME")?
                        .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                        .map { Self.expandedURL($0, homeDirectory: homeDirectory) }
                        ?? homeDirectory.appendingPathComponent(".grok", isDirectory: true)
                    return home.appendingPathComponent("sessions", isDirectory: true)
                },
                hermesStateDB: {
                    URL(fileURLWithPath: HermesPaths.stateDBPath(
                        environment: environment,
                        homeDirectory: homeDirectory
                    ))
                },
                piSessionsDirectory: {
                    PiPaths.sessionsDirectory(
                        environment: environment,
                        homeDirectory: homeDirectory
                    )
                },
                zaiSQLiteDB: {
                    Self.expandedURL(ZAIProvider.zcodeSqlitePath, homeDirectory: homeDirectory)
                },
                zaiLevelDBDirectory: {
                    homeDirectory.appendingPathComponent(
                        "Library/Application Support/ZCode/session/Local Storage/leveldb",
                        isDirectory: true
                    )
                },
                grokBuildLocalHome: homeDirectory
            )
        }

        private static func expandedURL(_ raw: String, homeDirectory: URL) -> URL {
            if raw == "~" { return homeDirectory }
            if raw.hasPrefix("~/") {
                return homeDirectory.appendingPathComponent(String(raw.dropFirst(2)), isDirectory: true)
            }
            // Match Rust `expand_home(&base, raw)`: only `~` / `~/` expand; other relative paths
            // stay relative to the process working directory.
            return URL(fileURLWithPath: raw, isDirectory: true)
        }

        private static func discoverClaudeProjectRoots(
            environment: EnvironmentReading,
            homeDirectory: URL
        ) -> [URL] {
            var roots: [URL] = []
            if let configured = environment.value(for: "CLAUDE_CONFIG_DIR")?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                for raw in configured.split(separator: ",") {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    var url = URL(fileURLWithPath: expandHome(trimmed), isDirectory: true)
                    if url.lastPathComponent != "projects" {
                        url = url.appendingPathComponent("projects", isDirectory: true)
                    }
                    roots.append(url)
                }
            } else {
                let xdgConfig = environment.value(for: "XDG_CONFIG_HOME")?
                    .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    .map { URL(fileURLWithPath: expandHome($0), isDirectory: true) }
                    ?? homeDirectory.appendingPathComponent(".config", isDirectory: true)
                roots.append(xdgConfig.appendingPathComponent("claude/projects", isDirectory: true))
                roots.append(homeDirectory.appendingPathComponent(".claude/projects", isDirectory: true))
            }
            // User-selected Claude history folders from `~/.quotabar/claude-history.json`.
            let historyFile = homeDirectory.appendingPathComponent(".quotabar/claude-history.json")
            if let directories = try? ClaudeHistorySources(file: historyFile).directories() {
                for raw in directories {
                    var url = URL(fileURLWithPath: raw, isDirectory: true)
                    if url.lastPathComponent != "projects" {
                        url = url.appendingPathComponent("projects", isDirectory: true)
                    }
                    roots.append(url)
                }
            }
            // Cowork sandboxes keep their own `.claude/projects` trees under Application Support.
            for sandbox in ClaudeLogUsageScanner.coworkClaudeDirs(
                home: homeDirectory, organizationID: nil, accountID: nil
            ) {
                roots.append(sandbox.appendingPathComponent("projects", isDirectory: true))
            }
            return Array(Set(roots.map { $0.standardizedFileURL })).sorted { $0.path < $1.path }
        }

        private static func discoverCodexHomes(
            environment: EnvironmentReading,
            homeDirectory: URL,
            defaults: UserDefaults
        ) -> [URL] {
            var paths: [String] = []
            if let configured = environment.value(for: "CODEX_HOME")?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                for raw in configured.split(separator: ",") {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { paths.append(expandHome(trimmed)) }
                }
            } else {
                paths.append(homeDirectory.appendingPathComponent(".codex", isDirectory: true).path)
            }
            let registered = (defaults.stringArray(forKey: CodexAccountRegistrationStore.storageKey) ?? [])
                .compactMap { CodexAccountRegistrationStore.normalizedHome($0, homeDirectory: homeDirectory) }
            let routerHomes = ProviderAccountAssembly.discoveredCodexRouterChatGPTHomes(
                environment: environment,
                homeDirectory: homeDirectory
            )
            paths.append(contentsOf: ProviderAccountAssembly.configuredCodexHomes(
                environment: environment,
                registeredHomes: registered,
                homeDirectory: homeDirectory,
                discoveredRouterHomes: routerHomes
            ))
            do { paths.append(contentsOf: try CodexHistorySources(home: homeDirectory).homes()) }
            catch { AppLog.error(.refresh, "Codex-compatible history watch could not read settings: \(error.localizedDescription)") }
            return Array(Set(paths.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }))
                .sorted { $0.path < $1.path }
        }
    }

    private struct DirectoryCache {
        var lastDiscoveryUptime: TimeInterval?
        var directoryMtimes: [String: Date] = [:]
        var newestFile: URL?
    }

    /// Cached recursive tree for JSONL-style providers. Each call stats known directories and the
    /// newest files, so creating a subdirectory, adding a file, or appending to any of the top
    /// active files all surface without walking the whole tree again until the discovery interval.
    private struct FileTreeCache {
        var lastDiscoveryUptime: TimeInterval?
        var rootSignature: String = ""
        var directoryMtimes: [String: Date] = [:]
        var newestFiles: [String] = []
        /// Newest matching file per directory, polled every tick alongside the global active set.
        var newestByDirectory: [String: String] = [:]
    }

    private let sources: Sources
    private let visibleInterval: TimeInterval
    private let hiddenInterval: TimeInterval
    private let batteryHiddenInterval: TimeInterval
    private let discoveryInterval: TimeInterval
    private let staleHistoryInterval: TimeInterval

    private var lastRequestUptime: [String: TimeInterval] = [:]
    private var openCodeBridgeCache = FileTreeCache()
    private var claudeCache = FileTreeCache()
    private var codexCache = FileTreeCache()
    private var antigravityCache = DirectoryCache()
    private var grokCache = FileTreeCache()
    private var piCache = FileTreeCache()
    private var zaiLevelDBCache = FileTreeCache()
    private var lastCursorMeterSignature: String?
    private var cursorHasNewActivity = false
    private var cursorFallback: (isNeeded: Bool, readAt: Date?, exportUnavailable: Bool) = (false, nil, false)
    private var cursorStores: (discoveredAt: TimeInterval, databases: [URL])?

    init(
        sources: Sources = .live(),
        visibleInterval: TimeInterval = defaultVisibleInterval,
        hiddenInterval: TimeInterval = defaultHiddenInterval,
        batteryHiddenInterval: TimeInterval = defaultBatteryHiddenInterval,
        discoveryInterval: TimeInterval = defaultDiscoveryInterval,
        staleHistoryInterval: TimeInterval = defaultStaleHistoryInterval
    ) {
        self.sources = sources
        self.visibleInterval = visibleInterval
        self.hiddenInterval = hiddenInterval
        self.batteryHiddenInterval = batteryHiddenInterval
        self.discoveryInterval = discoveryInterval
        self.staleHistoryInterval = staleHistoryInterval
    }

    /// Observe Cursor's meter snapshot after a quota pass. Cursor has no local token log, so a
    /// change in its live usage meters signals new runs whose remote CSV export should be folded.
    mutating func observeCursorSnapshot(_ snapshot: ProviderSnapshot?) {
        guard let snapshot, snapshot.errorCategory == nil else { return }
        let signature = Self.cursorMeterSignature(from: snapshot)
        guard !signature.isEmpty else { return }
        if let previous = lastCursorMeterSignature, previous != signature {
            cursorHasNewActivity = true
        }
        lastCursorMeterSignature = signature
    }

    /// While Grok Build's export is unavailable, changes to usage saved on this Mac refresh its card.
    mutating func observeCursorFallback(isNeeded: Bool, readAt: Date?, exportUnavailable: Bool? = nil) {
        cursorFallback = (isNeeded, readAt, exportUnavailable ?? isNeeded)
    }

    /// Dictionary-backed counterpart of the closure API below, for callers that capture provider
    /// timestamps on one actor and run the probe on another.
    mutating func requestChangedProviderIDs(_ request: ProbeRequest) -> Set<String> {
        requestChangedProviderIDs(
            enabledProviderIDs: request.enabledProviderIDs,
            historyRefreshedAt: { request.historyRefreshedAt[$0] },
            isVisible: request.isVisible,
            onBatteryOrLowPower: request.onBatteryOrLowPower,
            now: request.now,
            uptime: request.uptime
        )
    }

    mutating func requestChangedProviderIDs(
        enabledProviderIDs: Set<String>,
        historyRefreshedAt: (String) -> Date?,
        isVisible: Bool,
        onBatteryOrLowPower: Bool,
        now: Date,
        uptime: TimeInterval
    ) -> Set<String> {
        let localInterval = isVisible
            ? visibleInterval
            : (onBatteryOrLowPower ? batteryHiddenInterval : hiddenInterval)
        let cursorCooldown = onBatteryOrLowPower ? batteryHiddenInterval : hiddenInterval

        let sources = self.sources
        let discoveryInterval = self.discoveryInterval
        var changed: Set<String> = []
        var byFamily: [String: [String]] = [:]
        for id in enabledProviderIDs {
            byFamily[ProviderAccountID.family(of: id), default: []].append(id)
        }

        let openCodeIDs = byFamily["opencode"] ?? []
        if let ids = byFamily["opencode"],
           let stale = Self.staleIDs(
               providerIDs: ids,
               minInterval: localInterval,
               lastRequest: lastRequestUptime["opencode"],
               historyRefreshedAt: historyRefreshedAt,
               now: now,
               uptime: uptime,
               sourceModifiedAt: {
                   Self.openCodeModifiedAt(
                       sources: sources,
                       bridgeCache: &openCodeBridgeCache,
                       discoveryInterval: discoveryInterval,
                       uptime: uptime
                   )
               }
           ) {
            lastRequestUptime["opencode"] = uptime
            changed.formUnion(stale)
        }
        if let ids = byFamily["claude"],
           let stale = Self.staleIDs(
               providerIDs: ids,
               minInterval: localInterval,
               lastRequest: lastRequestUptime["claude"],
               historyRefreshedAt: historyRefreshedAt,
               now: now,
               uptime: uptime,
               sourceModifiedAt: {
                   Self.recursiveFilesModifiedAt(
                       roots: sources.claudeProjectRoots(),
                       cache: &claudeCache,
                       discoveryInterval: discoveryInterval,
                       uptime: uptime,
                       matches: { $0.hasSuffix(".jsonl") }
                   )
               }
           ) {
            lastRequestUptime["claude"] = uptime
            changed.formUnion(stale)
            // OpenCode's gateway folds enabled Claude history into its own cards.
            changed.formUnion(openCodeIDs)
        }
        if let ids = byFamily["codex"],
           let stale = Self.staleIDs(
               providerIDs: ids,
               minInterval: localInterval,
               lastRequest: lastRequestUptime["codex"],
               historyRefreshedAt: historyRefreshedAt,
               now: now,
               uptime: uptime,
               sourceModifiedAt: {
                   Self.codexModifiedAt(
                       homes: sources.codexHomes(),
                       proxyDatabases: sources.codexProxyDatabases(),
                       cache: &codexCache,
                       discoveryInterval: discoveryInterval,
                       uptime: uptime
                   )
               }
           ) {
            lastRequestUptime["codex"] = uptime
            changed.formUnion(stale)
            changed.formUnion(openCodeIDs)
        }
        if let ids = byFamily["antigravity"],
           let stale = Self.staleIDs(
               providerIDs: ids,
               minInterval: localInterval,
               lastRequest: lastRequestUptime["antigravity"],
               historyRefreshedAt: historyRefreshedAt,
               now: now,
               uptime: uptime,
               sourceModifiedAt: {
                   Self.antigravityModifiedAt(
                       directories: sources.antigravityDirectories(),
                       cache: &antigravityCache,
                       discoveryInterval: discoveryInterval,
                       uptime: uptime
                   )
               }
           ) {
            lastRequestUptime["antigravity"] = uptime
            changed.formUnion(stale)
        }
        if let ids = byFamily["grok"],
           let stale = Self.staleIDs(
               providerIDs: ids,
               minInterval: localInterval,
               lastRequest: lastRequestUptime["grok"],
               historyRefreshedAt: historyRefreshedAt,
               now: now,
               uptime: uptime,
               sourceModifiedAt: {
                   Self.recursiveFilesModifiedAt(
                       roots: [sources.grokSessionsRoot()],
                       cache: &grokCache,
                       discoveryInterval: discoveryInterval,
                       uptime: uptime,
                       matches: { $0 == "updates.jsonl" || $0 == "summary.json" }
                   )
               }
           ) {
            lastRequestUptime["grok"] = uptime
            changed.formUnion(stale)
        }
        if let ids = byFamily["hermes"],
           let stale = Self.staleIDs(
               providerIDs: ids,
               minInterval: localInterval,
               lastRequest: lastRequestUptime["hermes"],
               historyRefreshedAt: historyRefreshedAt,
               now: now,
               uptime: uptime,
               sourceModifiedAt: { Self.sqliteWithSidecarsModifiedAt(sources.hermesStateDB()) }
           ) {
            lastRequestUptime["hermes"] = uptime
            changed.formUnion(stale)
            changed.formUnion(openCodeIDs)
        }
        if let ids = byFamily["zai"],
           let stale = Self.staleIDs(
               providerIDs: ids,
               minInterval: localInterval,
               lastRequest: lastRequestUptime["zai"],
               historyRefreshedAt: historyRefreshedAt,
               now: now,
               uptime: uptime,
               sourceModifiedAt: {
                   Self.zaiModifiedAt(
                       sqliteDB: sources.zaiSQLiteDB(),
                       levelDBDirectory: sources.zaiLevelDBDirectory(),
                       cache: &zaiLevelDBCache,
                       discoveryInterval: discoveryInterval,
                       uptime: uptime
                   )
               }
           ) {
            lastRequestUptime["zai"] = uptime
            changed.formUnion(stale)
        }
        // Pi has no provider card of its own: its sessions fold into enabled Claude and Codex
        // cards (and those in turn feed OpenCode's gateway).
        let piTargets = (byFamily["claude"] ?? []) + (byFamily["codex"] ?? [])
        if !piTargets.isEmpty,
           let stale = Self.staleIDs(
               providerIDs: piTargets,
               minInterval: localInterval,
               lastRequest: lastRequestUptime["pi"],
               historyRefreshedAt: historyRefreshedAt,
               now: now,
               uptime: uptime,
               sourceModifiedAt: {
                   Self.recursiveFilesModifiedAt(
                       roots: [sources.piSessionsDirectory()],
                       cache: &piCache,
                       discoveryInterval: discoveryInterval,
                       uptime: uptime,
                       matches: { $0.hasSuffix(".jsonl") }
                   )
               }
           ) {
            lastRequestUptime["pi"] = uptime
            changed.formUnion(stale)
            changed.formUnion(openCodeIDs)
        }
        if let ids = byFamily["cursor"] {
            let canRequest = lastRequestUptime["cursor"].map { uptime - $0 >= cursorCooldown } ?? true
            let lastFold = ids
                .compactMap { historyRefreshedAt($0).flatMap { $0 <= now ? $0 : nil } }
                .min() ?? .distantPast
            let cursorAuthenticated = lastCursorMeterSignature != nil && !cursorFallback.exportUnavailable
            let cursorRecoveredWithFallback = cursorAuthenticated && cursorFallback.isNeeded
            let exportOverdue = cursorAuthenticated
                && (now.timeIntervalSince(lastFold) >= staleHistoryInterval || cursorRecoveredWithFallback)
            if cursorHasNewActivity {
                if canRequest, now.timeIntervalSince(lastFold) >= cursorCooldown {
                    lastRequestUptime["cursor"] = uptime
                    cursorHasNewActivity = false
                    changed.formUnion(ids)
                }
            } else if exportOverdue {
                if canRequest {
                    lastRequestUptime["cursor"] = uptime
                    changed.formUnion(ids)
                }
            } else if cursorAuthenticated, let home = sources.grokBuildLocalHome {
                if let stale = Self.staleIDs(
                    providerIDs: ids,
                    minInterval: cursorCooldown,
                    lastRequest: lastRequestUptime["cursor"],
                    historyRefreshedAt: historyRefreshedAt,
                    now: now,
                    uptime: uptime,
                    sourceModifiedAt: { cursorLocalModifiedAt(home: home, uptime: uptime) }
                ) {
                    lastRequestUptime["cursor"] = uptime
                    changed.formUnion(stale)
                }
            } else if cursorFallback.isNeeded, let home = sources.grokBuildLocalHome {
                let readAt = cursorFallback.readAt
                if let stale = Self.staleIDs(
                    providerIDs: ids,
                    minInterval: cursorCooldown,
                    lastRequest: lastRequestUptime["cursor"],
                    historyRefreshedAt: { _ in readAt },
                    now: now,
                    uptime: uptime,
                    sourceModifiedAt: { cursorLocalModifiedAt(home: home, uptime: uptime) }
                ) {
                    lastRequestUptime["cursor"] = uptime
                    changed.formUnion(stale)
                }
            }
        }
        return changed
    }

    private mutating func cursorLocalModifiedAt(home: URL, uptime: TimeInterval) -> Date? {
        if cursorStores.map({ uptime - $0.discoveredAt >= discoveryInterval }) ?? true {
            let children = { (url: URL) in
                (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            }
            let databases = children(home.appendingPathComponent(".cursor/projects"))
                .flatMap { children($0.appendingPathComponent("sdk-agent-store")) }
                .map { $0.appendingPathComponent("index.db") }
            cursorStores = (uptime, databases)
        }
        let cache = home.appendingPathComponent(".t3/userdata/usage-cursor-account-cache-v2.json")
        let legacy = home.appendingPathComponent(".t3/userdata/usage-cursor-account-cache-v1.json")
        let exported = Self.latest(Self.modifiedAt(cache), Self.modifiedAt(legacy))
        return (cursorStores?.databases ?? []).reduce(exported) { newest, database in
            Self.latest(newest, Self.sqliteWithSidecarsModifiedAt(database))
        }
    }

    private static func staleIDs(
        providerIDs: [String],
        minInterval: TimeInterval,
        lastRequest: TimeInterval?,
        historyRefreshedAt: (String) -> Date?,
        now: Date,
        uptime: TimeInterval,
        sourceModifiedAt: () -> Date?
    ) -> [String]? {
        if let lastRequest, uptime - lastRequest < minInterval {
            return nil
        }
        let foldTimes: [(id: String, lastFold: Date)] = providerIDs.map { id in
            let lastFold = historyRefreshedAt(id).flatMap { $0 <= now ? $0 : nil } ?? .distantPast
            return (id, lastFold)
        }
        guard let oldestFold = foldTimes.map(\.lastFold).min(),
              now.timeIntervalSince(oldestFold) >= minInterval else {
            return nil
        }
        guard let changedAt = sourceModifiedAt(), changedAt > oldestFold else {
            return nil
        }
        let stale = foldTimes.compactMap { entry in
            entry.lastFold < changedAt && now.timeIntervalSince(entry.lastFold) >= minInterval
                ? entry.id : nil
        }
        return stale.isEmpty ? nil : stale
    }

    // MARK: - Per-provider stat-only probes

    private static func openCodeModifiedAt(
        sources: Sources,
        bridgeCache: inout FileTreeCache,
        discoveryInterval: TimeInterval,
        uptime: TimeInterval
    ) -> Date? {
        var newest = modifiedAt(sources.openCodeConfigFile())
        for directory in sources.openCodeDirectories() {
            guard let dbPaths = try? OpenCodePaths.databaseFiles(in: directory) else { continue }
            for path in dbPaths {
                if let mtime = sqliteWithSidecarsModifiedAt(URL(fileURLWithPath: path)) {
                    newest = latest(newest, mtime)
                }
            }
        }
        if let bridge = sources.openCodeMuseBridgeRoot() {
            let mtime = recursiveFilesModifiedAt(
                roots: [bridge],
                cache: &bridgeCache,
                discoveryInterval: discoveryInterval,
                uptime: uptime,
                matches: { $0.hasSuffix(".jsonl") }
            )
            newest = latest(newest, mtime)
        }
        return newest
    }

    /// Checks `.db`, `.db-wal`, and `.db-journal` — deliberately never `-shm`, which SQLite
    /// touches on read-only opens.
    private static func sqliteWithSidecarsModifiedAt(_ database: URL) -> Date? {
        let candidates = [
            database,
            URL(fileURLWithPath: database.path + "-wal"),
            URL(fileURLWithPath: database.path + "-journal"),
        ]
        return candidates.compactMap(modifiedAt).max()
    }

    private static func latest(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (l?, r?): return max(l, r)
        case let (l?, nil): return l
        case let (nil, r?): return r
        default: return nil
        }
    }

    /// Codex rollouts live under `<home>/sessions/` and `<home>/archived_sessions/`, and FCC's
    /// proxy ledger is a SQLite database. Watch all configured homes, archived rollouts, and the
    /// proxy database sidecars so older resumed sessions and proxied requests also narrow-fold.
    private static func codexModifiedAt(
        homes: [URL],
        proxyDatabases: [URL],
        cache: inout FileTreeCache,
        discoveryInterval: TimeInterval,
        uptime: TimeInterval
    ) -> Date? {
        var roots: [URL] = []
        for home in homes {
            roots.append(home.appendingPathComponent("sessions", isDirectory: true))
            roots.append(home.appendingPathComponent("archived_sessions", isDirectory: true))
        }
        let sessions = recursiveFilesModifiedAt(
            roots: roots,
            cache: &cache,
            discoveryInterval: discoveryInterval,
            uptime: uptime,
            matches: { $0.hasSuffix(".jsonl") || $0.hasSuffix(".jsonl.zst") }
        )
        let proxy = proxyDatabases.compactMap { sqliteWithSidecarsModifiedAt($0) }.max()
        return latest(sessions, proxy)
    }

    private static func zaiModifiedAt(
        sqliteDB: URL,
        levelDBDirectory: URL,
        cache: inout FileTreeCache,
        discoveryInterval: TimeInterval,
        uptime: TimeInterval
    ) -> Date? {
        let database = sqliteWithSidecarsModifiedAt(sqliteDB)
        let levelDB = recursiveFilesModifiedAt(
            roots: [levelDBDirectory],
            cache: &cache,
            discoveryInterval: discoveryInterval,
            uptime: uptime,
            matches: { $0.hasSuffix(".log") || $0.hasSuffix(".ldb") }
        )
        return latest(database, levelDB)
    }

    /// Recursive file-tree probe. Directories are tracked by mtime so new files and subdirectories
    /// surface, and the newest active files are statted every tick so appends outside the single
    /// newest file are still observed. A full rescan runs every `discoveryInterval`.
    private static func recursiveFilesModifiedAt(
        roots: [URL],
        cache: inout FileTreeCache,
        discoveryInterval: TimeInterval,
        uptime: TimeInterval,
        matches: (String) -> Bool
    ) -> Date? {
        let rootPaths = Array(Set(roots.map { $0.standardizedFileURL.path })).sorted()
        let signature = rootPaths.joined(separator: "\n")
        if cache.rootSignature != signature {
            let previousDiscovery = cache.lastDiscoveryUptime
            cache = FileTreeCache()
            cache.lastDiscoveryUptime = previousDiscovery
            cache.rootSignature = signature
        }
        let discoveryDue = cache.lastDiscoveryUptime.map { uptime - $0 >= discoveryInterval } ?? true
        var directoryMtimes = cache.directoryMtimes
        var candidates: [String: Date] = [:]
        func seedCandidate(_ path: String) {
            if candidates[path] != nil { return }
            guard let info = nodeInfo(path), info.isRegular else { return }
            candidates[path] = info.mtime
        }
        for path in cache.newestFiles { seedCandidate(path) }
        var directoryFiles: [String: String] = [:]
        for (dir, path) in cache.newestByDirectory {
            seedCandidate(path)
            if candidates[path] != nil,
               URL(fileURLWithPath: path).deletingLastPathComponent().path == dir {
                directoryFiles[dir] = path
            }
        }

        var existingRoots: [String] = []
        var queue: [String] = []
        var queued: Set<String> = []
        func enqueue(_ path: String) {
            if queued.insert(path).inserted { queue.append(path) }
        }

        for rootPath in rootPaths {
            guard let rootMtime = followedDirectoryInfo(rootPath) else {
                directoryMtimes = directoryMtimes.filter { key, _ in
                    key != rootPath && !key.hasPrefix(rootPath + "/")
                }
                continue
            }
            existingRoots.append(rootPath)
            let previous = directoryMtimes[rootPath]
            directoryMtimes[rootPath] = rootMtime
            if previous == nil || previous != rootMtime || discoveryDue {
                enqueue(rootPath)
            }
        }
        let rootSet = Set(rootPaths)
        for path in Array(directoryMtimes.keys) {
            if rootSet.contains(path) { continue }
            guard let info = nodeInfo(path), info.isDirectory else {
                directoryMtimes.removeValue(forKey: path)
                continue
            }
            let previous = directoryMtimes[path]
            directoryMtimes[path] = info.mtime
            if previous != info.mtime || discoveryDue {
                enqueue(path)
            }
        }

        var index = 0
        while index < queue.count {
            let dirPath = queue[index]
            index += 1
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else {
                continue
            }
            var bestInDir: (path: String, mtime: Date)?
            for name in names {
                let childPath = dirPath == "/" ? "/" + name : dirPath + "/" + name
                autoreleasepool {
                    guard let info = nodeInfo(childPath) else { return }
                    if info.isDirectory {
                        let previous = directoryMtimes[childPath]
                        directoryMtimes[childPath] = info.mtime
                        if previous == nil || previous != info.mtime || discoveryDue {
                            enqueue(childPath)
                        }
                    } else if info.isRegular, matches(name) {
                        candidates[childPath] = info.mtime
                        if let best = bestInDir {
                            if info.mtime > best.mtime || (info.mtime == best.mtime && childPath < best.path) {
                                bestInDir = (childPath, info.mtime)
                            }
                        } else {
                            bestInDir = (childPath, info.mtime)
                        }
                    }
                }
            }
            if let best = bestInDir {
                directoryFiles[dirPath] = best.path
            } else {
                directoryFiles.removeValue(forKey: dirPath)
            }
        }

        let validCandidates = candidates.filter { path, _ in
            existingRoots.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        directoryMtimes = directoryMtimes.filter { path, _ in
            existingRoots.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        let validDirectories = Set(directoryMtimes.keys)
        directoryFiles = directoryFiles.filter { dir, path in
            validDirectories.contains(dir) && validCandidates[path] != nil
        }
        let newest = validCandidates.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.prefix(newestFileLimit)
        if discoveryDue {
            cache.lastDiscoveryUptime = uptime
        }
        cache.directoryMtimes = directoryMtimes
        cache.newestFiles = newest.map(\.key)
        cache.newestByDirectory = directoryFiles
        return newest.first?.value
    }

    /// POSIX `lstat` avoids resolving symlinks and Foundation bridging on hot stat-only paths.
    /// Symlinks below a watched root are skipped, matching the scanners' directory walkers.
    private static func nodeInfo(_ path: String) -> (mtime: Date, isDirectory: Bool, isRegular: Bool)? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let mode = info.st_mode & S_IFMT
        let mtime = Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
        return (mtime, mode == S_IFDIR, mode == S_IFREG)
    }

    private static func followedDirectoryInfo(_ path: String) -> Date? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
    }

    /// Flat conversation directories containing `<uuid>.db` + `-wal` + `-journal` (never `-shm`).
    private static func antigravityModifiedAt(
        directories: [URL],
        cache: inout DirectoryCache,
        discoveryInterval: TimeInterval,
        uptime: TimeInterval
    ) -> Date? {
        let fileManager = FileManager.default
        let discoveryDue = cache.lastDiscoveryUptime
            .map { uptime - $0 >= discoveryInterval } ?? true
        var currentDirMtimes: [String: Date] = [:]
        var dirsToScan: [URL] = []

        for dir in directories {
            guard let dirMtime = modifiedAt(dir) else { continue }
            currentDirMtimes[dir.path] = dirMtime
            if discoveryDue || cache.directoryMtimes[dir.path] != dirMtime {
                dirsToScan.append(dir)
            }
        }

        var newest: (url: URL, mtime: Date)?
        if let cached = cache.newestFile, let cachedMtime = modifiedAt(cached) {
            newest = (cached, cachedMtime)
        }
        if !dirsToScan.isEmpty || newest == nil {
            for dir in dirsToScan {
                guard let names = try? fileManager.contentsOfDirectory(atPath: dir.path) else {
                    continue
                }
                for name in names where name.hasSuffix(".db") || name.hasSuffix(".db-wal") || name.hasSuffix(".db-journal") {
                    let fileURL = dir.appendingPathComponent(name)
                    if let mtime = modifiedAt(fileURL), newest.map({ mtime > $0.mtime }) ?? true {
                        newest = (fileURL, mtime)
                    }
                }
            }
        }
        if discoveryDue {
            cache.lastDiscoveryUptime = uptime
        }
        cache.directoryMtimes = currentDirMtimes
        cache.newestFile = newest?.url
        return newest?.mtime
    }

    private static func modifiedAt(_ url: URL) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        return attributes?[.modificationDate] as? Date
    }

    private static func cursorMeterSignature(from snapshot: ProviderSnapshot) -> String {
        let spendLabels: Set<String> = ["Today", "Yesterday", "Last 30 Days", "Usage Trend"]
        return snapshot.lines.compactMap { line -> String? in
            switch line {
            case let .progress(label, used, limit, _, _, _, _, _):
                guard !spendLabels.contains(label) else { return nil }
                return "p:\(label)=\(used)/\(limit)"
            case let .values(label, values, _, _, _, _):
                guard !spendLabels.contains(label) else { return nil }
                let parts = values.map { "\($0.kind.rawValue):\($0.number)" }.joined(separator: ",")
                return "v:\(label)=\(parts)"
            default:
                return nil
            }
        }.joined(separator: "|")
    }
}

/// Owns one `LocalHistoryChangeSchedule` off the main actor. Each quota tick probes watched
/// history trees with `lstat` and directory reads, and every five minutes walks them in full; on a
/// large corpus that is thousands of blocking file-system calls. Keeping the schedule on its own
/// actor prevents those calls from delaying panel rendering, scrolling, and refresh wakes.
actor LocalHistoryChangeProbe {
    private var schedule: LocalHistoryChangeSchedule

    init(schedule: LocalHistoryChangeSchedule = LocalHistoryChangeSchedule()) {
        self.schedule = schedule
    }

    func requestChangedProviderIDs(_ request: LocalHistoryChangeSchedule.ProbeRequest) -> Set<String> {
        schedule.requestChangedProviderIDs(request)
    }

    func observeCursorSnapshot(_ snapshot: ProviderSnapshot?) {
        schedule.observeCursorSnapshot(snapshot)
    }

    func observeCursorFallback(isNeeded: Bool, readAt: Date?, exportUnavailable: Bool? = nil) {
        schedule.observeCursorFallback(isNeeded: isNeeded, readAt: readAt, exportUnavailable: exportUnavailable)
    }
}
