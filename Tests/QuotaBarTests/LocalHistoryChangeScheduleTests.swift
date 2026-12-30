import Foundation
import os
import XCTest
@testable import QuotaBar

final class LocalHistoryChangeScheduleTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_795_000_000)

    func testLocalGrokBuildUsageIsWatchedOnlyWhileItsExportIsUnavailable() throws {
        let home = try makeTempDir()
        let store = home.appendingPathComponent(".cursor/projects/p/sdk-agent-store/s")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try writeFile(store.appendingPathComponent("index.db"), modifiedAt: start)
        var sources = emptySources()
        sources.grokBuildLocalHome = home
        var schedule = LocalHistoryChangeSchedule(sources: sources)
        func probe(_ offset: TimeInterval) -> Set<String> {
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"], historyRefreshedAt: { _ in nil }, isVisible: true,
                onBatteryOrLowPower: false, now: start.addingTimeInterval(offset), uptime: offset
            )
        }
        XCTAssertEqual(probe(10), [])
        schedule.observeCursorFallback(isNeeded: true, readAt: nil)
        XCTAssertEqual(probe(20), ["cursor"])
        schedule.observeCursorFallback(isNeeded: true, readAt: start.addingTimeInterval(20))
        XCTAssertEqual(probe(1_000), [])
    }

    func testOpenCodeWALChangeRespectsVisibleAndHiddenIntervalsAndStaysIdleWhenUnchanged() throws {
        let root = try makeTempDir()
        let db = root.appendingPathComponent("opencode.db")
        let wal = root.appendingPathComponent("opencode.db-wal")
        try writeFile(db, modifiedAt: start)
        try writeFile(wal, modifiedAt: start.addingTimeInterval(30))

        var schedule = LocalHistoryChangeSchedule(sources: emptySources(openCodeDirs: [root.path]))

        // Hidden panel waits for 5-minute interval; visible panel triggers at 60s.
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["opencode"],
                historyRefreshedAt: { _ in start },
                isVisible: false,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(60),
                uptime: 60
            ),
            []
        )
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["opencode"],
                historyRefreshedAt: { _ in start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(60),
                uptime: 60
            ),
            ["opencode"]
        )

        // Once history refreshes past the WAL mtime, subsequent ticks stay completely idle.
        let refreshedAt = start.addingTimeInterval(65)
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["opencode"],
                historyRefreshedAt: { _ in refreshedAt },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(900),
                uptime: 900
            ),
            []
        )

        // New WAL write triggers on hidden panel once 5m elapses (and waits 10m on battery).
        try writeFile(wal, modifiedAt: start.addingTimeInterval(100))
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["opencode"],
                historyRefreshedAt: { _ in refreshedAt },
                isVisible: false,
                onBatteryOrLowPower: true,
                now: refreshedAt.addingTimeInterval(300),
                uptime: 365
            ),
            []
        )
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["opencode"],
                historyRefreshedAt: { _ in refreshedAt },
                isVisible: false,
                onBatteryOrLowPower: false,
                now: refreshedAt.addingTimeInterval(300),
                uptime: 365
            ),
            ["opencode"]
        )
    }

    func testClaudeAndCodexAndAntigravityDetectRealWritesAndIgnoreAntigravityShm() throws {
        let root = try makeTempDir()
        let claudeProjects = root.appendingPathComponent("claude-projects")
        let claudeSlug = claudeProjects.appendingPathComponent("proj-a")
        try FileManager.default.createDirectory(at: claudeSlug, withIntermediateDirectories: true)
        let claudeLog = claudeSlug.appendingPathComponent("session.jsonl")
        try writeFile(claudeLog, modifiedAt: start.addingTimeInterval(10))

        let codexHome = root.appendingPathComponent("codex-home")
        let cal = Calendar(identifier: .gregorian)
        var utcCal = cal
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let comps = utcCal.dateComponents([.year, .month, .day], from: start.addingTimeInterval(120))
        let codexDayDir = codexHome.appendingPathComponent(
            String(format: "sessions/%04d/%02d/%02d", comps.year!, comps.month!, comps.day!)
        )
        try FileManager.default.createDirectory(at: codexDayDir, withIntermediateDirectories: true)
        let codexLog = codexDayDir.appendingPathComponent("rollout.jsonl")
        try writeFile(codexLog, modifiedAt: start.addingTimeInterval(20))

        let agDir = root.appendingPathComponent("ag-conversations")
        try FileManager.default.createDirectory(at: agDir, withIntermediateDirectories: true)
        let agDB = agDir.appendingPathComponent("conv-1.db")
        let agSHM = agDir.appendingPathComponent("conv-1.db-shm")
        try writeFile(agDB, modifiedAt: start)
        try writeFile(agSHM, modifiedAt: start.addingTimeInterval(50))

        var sources = emptySources()
        sources.claudeProjectRoots = { [claudeProjects] }
        sources.codexHomes = { [codexHome] }
        sources.antigravityDirectories = { [agDir] }
        var schedule = LocalHistoryChangeSchedule(sources: sources)

        let changed = schedule.requestChangedProviderIDs(
            enabledProviderIDs: ["claude", "claude@alt", "codex@a", "antigravity"],
            historyRefreshedAt: { _ in start },
            isVisible: true,
            onBatteryOrLowPower: false,
            now: start.addingTimeInterval(120),
            uptime: 120
        )
        // Claude and Codex changed; Antigravity only had a `-shm` touch so it must NOT trigger.
        XCTAssertEqual(changed, ["claude", "claude@alt", "codex@a"])

        // Now write Antigravity's `.db-wal` and confirm Antigravity triggers cleanly.
        let agWAL = agDir.appendingPathComponent("conv-1.db-wal")
        try writeFile(agWAL, modifiedAt: start.addingTimeInterval(130))
        let agChanged = schedule.requestChangedProviderIDs(
            enabledProviderIDs: ["antigravity"],
            historyRefreshedAt: { _ in start },
            isVisible: true,
            onBatteryOrLowPower: false,
            now: start.addingTimeInterval(180),
            uptime: 180
        )
        XCTAssertEqual(agChanged, ["antigravity"])
    }

    func testCursorTriggersOnlyWhenMeterValuesChange() {
        let provider = Provider(id: "cursor", displayName: "Cursor", icon: .providerMark("cursor"), links: [])
        let initial = ProviderSnapshot.make(
            provider: provider,
            plan: "Pro",
            lines: [.progress(label: "Total usage", used: 12, limit: 100, format: .percent)],
            refreshedAt: start
        )
        let same = ProviderSnapshot.make(
            provider: provider,
            plan: "Pro",
            lines: [.progress(label: "Total usage", used: 12, limit: 100, format: .percent)],
            refreshedAt: start.addingTimeInterval(60)
        )
        let updated = ProviderSnapshot.make(
            provider: provider,
            plan: "Pro",
            lines: [.progress(label: "Total usage", used: 18, limit: 100, format: .percent)],
            refreshedAt: start.addingTimeInterval(120)
        )

        var schedule = LocalHistoryChangeSchedule(sources: emptySources())
        schedule.observeCursorSnapshot(initial)
        schedule.observeCursorSnapshot(same)
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(600),
                uptime: 600
            ),
            []
        )

        schedule.observeCursorSnapshot(updated)
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(600),
                uptime: 600
            ),
            ["cursor"]
        )
        // Latch cleared after firing: next tick without another meter change stays idle.
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(1_200),
                uptime: 1_200
            ),
            []
        )
    }

    func testPiChangesFanOutToClaudeCodexAndOpenCodeAndDetectSecondFileAppend() throws {
        let root = try makeTempDir()
        let piRoot = root.appendingPathComponent("pi-sessions")
        let first = piRoot.appendingPathComponent("project/session-a.jsonl")
        let second = piRoot.appendingPathComponent("project/session-b.jsonl")
        try writeFile(first, modifiedAt: start.addingTimeInterval(10))
        try writeFile(second, modifiedAt: start)
        var sources = emptySources()
        sources.piSessionsDirectory = { piRoot }
        var schedule = LocalHistoryChangeSchedule(sources: sources)
        let enabled: Set<String> = ["claude@a", "codex@a", "opencode", "opencode@b"]

        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: enabled,
                historyRefreshedAt: { _ in self.start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(120),
                uptime: 120
            ),
            enabled
        )

        // Append to the older file (not the single newest file): the cached active set still sees it.
        try writeFile(second, modifiedAt: start.addingTimeInterval(125))
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: enabled,
                historyRefreshedAt: { _ in self.start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(240),
                uptime: 240
            ),
            enabled
        )
    }

    func testClaudeNestedCoworkAndCustomRootsAndOpenCodeFanout() throws {
        let root = try makeTempDir()
        let home = root.appendingPathComponent("home")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "LocalHistoryChangeScheduleTests-\(UUID().uuidString)"))

        let nested = home.appendingPathComponent(".claude/projects/proj/session/subagents/agent.jsonl")
        try writeFile(nested, modifiedAt: start.addingTimeInterval(10))

        let customConfig = root.appendingPathComponent("custom-claude")
        let customLog = customConfig.appendingPathComponent("projects/proj/session.jsonl")
        try writeFile(customLog, modifiedAt: start.addingTimeInterval(20))
        let historyFile = home.appendingPathComponent(".quotabar/claude-history.json")
        try FileManager.default.createDirectory(
            at: historyFile.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let config = try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "directories": [customConfig.path]
        ])
        try config.write(to: historyFile)

        let coworkLog = home.appendingPathComponent(
            "Library/Application Support/Claude/local-agent-mode-sessions/group/sub/local_session/.claude/projects/proj/session.jsonl"
        )
        try writeFile(coworkLog, modifiedAt: start.addingTimeInterval(30))

        let live = LocalHistoryChangeSchedule.Sources.live(
            environment: FakeEnvironment([:]),
            homeDirectory: home,
            defaults: defaults
        )
        let discovered = Set(live.claudeProjectRoots().map(\.path))
        XCTAssertTrue(discovered.contains(home.appendingPathComponent(".claude/projects").standardizedFileURL.path))
        XCTAssertTrue(discovered.contains(customConfig.appendingPathComponent("projects").standardizedFileURL.path))
        XCTAssertTrue(discovered.contains(coworkLog.deletingLastPathComponent().deletingLastPathComponent().path))

        let roots = live.claudeProjectRoots()
        var sources = emptySources()
        sources.claudeProjectRoots = { roots }
        var schedule = LocalHistoryChangeSchedule(sources: sources)
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["claude", "opencode"],
                historyRefreshedAt: { _ in self.start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(120),
                uptime: 120
            ),
            ["claude", "opencode"]
        )
    }

    func testCodexArchivedProxyAndRouterHomesAreWatched() throws {
        let root = try makeTempDir()
        let codexHome = root.appendingPathComponent("codex-home")
        let archived = codexHome.appendingPathComponent("archived_sessions/2024/01/01/rollout-old.jsonl.zst")
        try writeFile(archived, modifiedAt: start.addingTimeInterval(10))
        let proxyDB = root.appendingPathComponent(".fcc/usage.db")
        let proxyWAL = root.appendingPathComponent(".fcc/usage.db-wal")
        try writeFile(proxyDB, modifiedAt: start)
        try writeFile(proxyWAL, modifiedAt: start)

        let routerState = root.appendingPathComponent("router-state")
        let routerHome = routerState.appendingPathComponent("chatgpt-accounts/acct_pool")
        try writeFile(routerHome.appendingPathComponent("auth.json"), modifiedAt: start)
        let live = LocalHistoryChangeSchedule.Sources.live(
            environment: FakeEnvironment([
                "CODEX_HOME": codexHome.path,
                "CODEX_ROUTER_STATE_DIR": routerState.path
            ]),
            homeDirectory: root,
            defaults: try XCTUnwrap(UserDefaults(suiteName: "LocalHistoryChangeScheduleTests-\(UUID().uuidString)"))
        )
        XCTAssertTrue(live.codexHomes().contains { $0.path.hasSuffix("chatgpt-accounts/acct_pool") })

        var sources = emptySources()
        sources.codexHomes = { [codexHome] }
        sources.codexProxyDatabases = { [proxyDB] }
        var schedule = LocalHistoryChangeSchedule(sources: sources)
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["codex"],
                historyRefreshedAt: { _ in self.start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(120),
                uptime: 120
            ),
            ["codex"]
        )

        // A proxy WAL write also triggers, even though the rollout tree is unchanged.
        let refreshedAt = start.addingTimeInterval(130)
        try writeFile(proxyWAL, modifiedAt: start.addingTimeInterval(200))
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["codex"],
                historyRefreshedAt: { _ in refreshedAt },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(300),
                uptime: 300
            ),
            ["codex"]
        )
    }

    func testGrokAndZaiSourcesTrigger() throws {
        let root = try makeTempDir()
        let grokHome = root.appendingPathComponent("grok")
        let grokRoot = grokHome.appendingPathComponent("sessions")
        try writeFile(
            grokRoot.appendingPathComponent("2026/12/21/session/updates.jsonl"),
            modifiedAt: start.addingTimeInterval(10)
        )
        let zaiDB = root.appendingPathComponent(".zcode/cli/db/db.sqlite")
        let zaiWAL = root.appendingPathComponent(".zcode/cli/db/db.sqlite-wal")
        let levelDB = root.appendingPathComponent("leveldb")
        try writeFile(zaiDB, modifiedAt: start)
        try writeFile(levelDB.appendingPathComponent("000001.log"), modifiedAt: start.addingTimeInterval(20))

        let live = LocalHistoryChangeSchedule.Sources.live(
            environment: FakeEnvironment(["GROK_HOME": grokHome.path]),
            homeDirectory: root,
            defaults: try XCTUnwrap(UserDefaults(suiteName: "LocalHistoryChangeScheduleTests-\(UUID().uuidString)"))
        )
        XCTAssertEqual(live.grokSessionsRoot().standardizedFileURL.path, grokRoot.standardizedFileURL.path)

        var sources = emptySources()
        sources.grokSessionsRoot = { grokRoot }
        sources.zaiSQLiteDB = { zaiDB }
        sources.zaiLevelDBDirectory = { levelDB }
        var schedule = LocalHistoryChangeSchedule(sources: sources)
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["grok", "zai"],
                historyRefreshedAt: { _ in self.start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(120),
                uptime: 120
            ),
            ["grok", "zai"]
        )

        // A Z.ai SQLite WAL sidecar write also triggers once the earlier fold is old enough.
        let refreshedAt = start.addingTimeInterval(30)
        try writeFile(zaiWAL, modifiedAt: start.addingTimeInterval(200))
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["grok", "zai"],
                historyRefreshedAt: { _ in refreshedAt },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(300),
                uptime: 300
            ),
            ["zai"]
        )
    }

    func testOpenCodeMuseBridgeAndNewNestedDirectoryAreWatched() throws {
        let root = try makeTempDir()
        let bridge = root.appendingPathComponent("muse-bridge")
        try writeFile(
            bridge.appendingPathComponent("session/sub/session.jsonl"),
            modifiedAt: start.addingTimeInterval(10)
        )
        var bridgeSources = emptySources()
        bridgeSources.openCodeMuseBridgeRoot = { bridge }
        var bridgeSchedule = LocalHistoryChangeSchedule(sources: bridgeSources)
        XCTAssertEqual(
            bridgeSchedule.requestChangedProviderIDs(
                enabledProviderIDs: ["opencode"],
                historyRefreshedAt: { _ in self.start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(120),
                uptime: 120
            ),
            ["opencode"]
        )

        // A nested session directory created after first discovery is found without waiting for
        // the five-minute full rescan.
        let piRoot = root.appendingPathComponent("pi-sessions")
        try writeFile(
            piRoot.appendingPathComponent("project/session-a.jsonl"),
            modifiedAt: start.addingTimeInterval(10)
        )
        var piSources = emptySources()
        piSources.piSessionsDirectory = { piRoot }
        var piSchedule = LocalHistoryChangeSchedule(sources: piSources)
        XCTAssertEqual(
            piSchedule.requestChangedProviderIDs(
                enabledProviderIDs: ["claude"],
                historyRefreshedAt: { _ in self.start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(120),
                uptime: 120
            ),
            ["claude"]
        )
        try writeFile(
            piRoot.appendingPathComponent("new-project/sub/session-b.jsonl"),
            modifiedAt: start.addingTimeInterval(125)
        )
        XCTAssertEqual(
            piSchedule.requestChangedProviderIDs(
                enabledProviderIDs: ["claude"],
                historyRefreshedAt: { _ in self.start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(240),
                uptime: 240
            ),
            ["claude"]
        )
    }

    func testProbeActorRunsFileChecksOffTheMainThreadAndKeepsCaches() async throws {
        let root = try makeTempDir()
        let db = root.appendingPathComponent("opencode.db")
        try writeFile(db, modifiedAt: start)
        let observedMainThread = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let rootPath = root.path
        var sources = emptySources()
        sources.openCodeDirectories = {
            observedMainThread.withLock { $0 = Thread.isMainThread }
            return [rootPath]
        }
        let probe = LocalHistoryChangeProbe(schedule: LocalHistoryChangeSchedule(sources: sources))

        let changed = await probe.requestChangedProviderIDs(.init(
            enabledProviderIDs: ["opencode"],
            historyRefreshedAt: [:],
            isVisible: true,
            onBatteryOrLowPower: false,
            now: start.addingTimeInterval(60),
            uptime: 60
        ))
        XCTAssertEqual(changed, ["opencode"])
        XCTAssertEqual(observedMainThread.withLock { $0 }, false, "stat probes must run off the main thread")

        // The actor keeps the schedule's per-provider interval cache across calls.
        let unchanged = await probe.requestChangedProviderIDs(.init(
            enabledProviderIDs: ["opencode"],
            historyRefreshedAt: ["opencode": start.addingTimeInterval(60)],
            isVisible: true,
            onBatteryOrLowPower: false,
            now: start.addingTimeInterval(120),
            uptime: 120
        ))
        XCTAssertEqual(unchanged, [])
    }

    func testAuthenticatedCursorWithMissingOrOverdueHistoryTriggersWithoutWaitingForMeterDrift() {
        let provider = Provider(id: "cursor", displayName: "Grok Build", icon: .providerMark("cursor"), links: [])
        let meters = ProviderSnapshot.make(
            provider: provider,
            plan: "Pro",
            lines: [.progress(label: "Total usage", used: 2, limit: 100, format: .percent)],
            refreshedAt: start
        )
        var schedule = LocalHistoryChangeSchedule(sources: emptySources(), staleHistoryInterval: 4 * 3600)

        // Before any authenticated meter observation, missing history stays idle.
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in nil },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start,
                uptime: 10
            ),
            []
        )

        // Once live meters succeed (e.g. launch or account switch), missing history schedules immediately.
        schedule.observeCursorSnapshot(meters)
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in nil },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start,
                uptime: 20
            ),
            ["cursor"]
        )

        // Fresh history after the fold stays idle within the stale interval.
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in self.start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(600),
                uptime: 620
            ),
            []
        )

        // Overdue history (>= staleHistoryInterval) triggers even if meters stayed flat.
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in self.start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(4 * 3600),
                uptime: 4 * 3600 + 20
            ),
            ["cursor"]
        )

        // While the export is failing, overdue history does not hammer the endpoint.
        schedule.observeCursorFallback(isNeeded: true, readAt: start.addingTimeInterval(4 * 3600), exportUnavailable: true)
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in nil },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(5 * 3600),
                uptime: 5 * 3600 + 20
            ),
            []
        )

        // Once sign-in recovers (local fallback still held, export no longer unavailable), it schedules once.
        schedule.observeCursorFallback(isNeeded: true, readAt: start.addingTimeInterval(4 * 3600), exportUnavailable: false)
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in self.start.addingTimeInterval(5 * 3600) },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(5 * 3600 + 10),
                uptime: 5 * 3600 + 30
            ),
            ["cursor"]
        )
    }

    func testAuthenticatedCursorTriggersWhenLocalSdkOrCacheUpdatesAfterLastFold() throws {
        let home = try makeTempDir()
        let store = home.appendingPathComponent(".cursor/projects/p/sdk-agent-store/s")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let db = store.appendingPathComponent("index.db")
        try writeFile(db, modifiedAt: start.addingTimeInterval(120))

        var sources = emptySources()
        sources.grokBuildLocalHome = home
        var schedule = LocalHistoryChangeSchedule(sources: sources)
        let provider = Provider(id: "cursor", displayName: "Grok Build", icon: .providerMark("cursor"), links: [])
        schedule.observeCursorSnapshot(ProviderSnapshot.make(
            provider: provider,
            plan: "Pro",
            lines: [.progress(label: "Total usage", used: 2, limit: 100, format: .percent)],
            refreshedAt: start
        ))

        // Local SDK write newer than last fold triggers after cursor cooldown even with flat meters.
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in self.start },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(600),
                uptime: 600
            ),
            ["cursor"]
        )
        // Once folded past the file mtime, subsequent ticks stay idle.
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in self.start.addingTimeInterval(600) },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(1_200),
                uptime: 1_200
            ),
            []
        )

        let legacy = home.appendingPathComponent(".t3/userdata/usage-cursor-account-cache-v1.json")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeFile(legacy, modifiedAt: start.addingTimeInterval(1_500))
        XCTAssertEqual(
            schedule.requestChangedProviderIDs(
                enabledProviderIDs: ["cursor"],
                historyRefreshedAt: { _ in self.start.addingTimeInterval(1_200) },
                isVisible: true,
                onBatteryOrLowPower: false,
                now: start.addingTimeInterval(1_800),
                uptime: 1_800
            ),
            ["cursor"]
        )
    }

    private func emptySources(openCodeDirs: [String] = []) -> LocalHistoryChangeSchedule.Sources {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)")
        return LocalHistoryChangeSchedule.Sources(
            openCodeDirectories: { openCodeDirs },
            openCodeConfigFile: { missing },
            openCodeMuseBridgeRoot: { nil },
            claudeProjectRoots: { [] },
            codexHomes: { [] },
            codexProxyDatabases: { [] },
            antigravityDirectories: { [] },
            grokSessionsRoot: { missing },
            hermesStateDB: { missing },
            piSessionsDirectory: { missing },
            zaiSQLiteDB: { missing },
            zaiLevelDBDirectory: { missing }
        )
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func writeFile(_ url: URL, modifiedAt: Date) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("x".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
    }
}
