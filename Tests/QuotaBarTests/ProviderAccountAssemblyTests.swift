import XCTest
@testable import QuotaBar

/// The launch account pass end to end: observer outcomes → account registry records → the per-card
/// identity map consumed by the snapshot cache stamp and the bare-id resolver.
@MainActor
final class ProviderAccountAssemblyTests: XCTestCase {
    private func makeScratchDefaults() -> UserDefaults {
        let suiteName = "OpenUsageTests.ProviderAccountAssembly.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    func testResolvedFamiliesFeedIdentityKeysAndTheRegistry() throws {
        let defaults = makeScratchDefaults()
        let store = ProviderAccountsStore(defaults: defaults)
        let observer = DefaultAccountObserver(
            environment: FakeEnvironment([:]),
            files: FakeFiles([
                // Claude resolved at the default home; Codex has credentials that name no account.
                "/Users/dev/.claude.json": #"{"oauthAccount": {"accountUuid": "ACCT-1", "emailAddress": "dev@example.com"}}"#,
                "/Users/dev/.codex/auth.json": #"{"tokens": {"access_token": "at-1"}}"#,
            ]),
            keychain: FakeKeychain(nil),
            homeDirectory: { URL(fileURLWithPath: "/Users/dev") }
        )

        let assembly = ProviderAccountAssembly.make(observer: observer, accountsStore: store)

        XCTAssertEqual(assembly.identityKeysByCard, ["claude": "acct-1"])
        // The registry recorded the resolved account under the bare id, holding the default badge.
        let record = try XCTUnwrap(store.defaultBadgeHolder(family: "claude"))
        XCTAssertEqual(record.id, "claude")
        XCTAssertEqual(record.label, "dev@example.com")
        XCTAssertEqual(record.sources.map(\.kind), [.defaultHome])
        // An unresolved family claims no account: no record, no identity key.
        XCTAssertNil(store.defaultBadgeHolder(family: "codex"))
    }

    /// A family whose home facts aren't readable this launch (first Finder/Dock launch racing a
    /// slow shell) is left out of the pass entirely: not observed, not reconciled — while a family
    /// whose home override is already in the process environment still resolves.
    func testFamiliesOutsideThePassAreNeitherObservedNorReconciled() {
        let defaults = makeScratchDefaults()
        let store = ProviderAccountsStore(defaults: defaults)
        let observer = DefaultAccountObserver(
            environment: FakeEnvironment([:]),
            files: FakeFiles([
                "/Users/dev/.claude.json": #"{"oauthAccount": {"accountUuid": "ACCT-1"}}"#,
                "/Users/dev/.codex/auth.json": #"{"tokens": {"access_token": "at-1", "account_id": "CODEX-1"}}"#,
            ]),
            keychain: FakeKeychain(nil),
            homeDirectory: { URL(fileURLWithPath: "/Users/dev") }
        )

        let assembly = ProviderAccountAssembly.make(observer: observer, accountsStore: store, families: ["codex"])

        XCTAssertEqual(assembly.identityKeysByCard, ["codex": "codex-1"])
        XCTAssertNil(store.defaultBadgeHolder(family: "claude"), "an out-of-pass family must not be reconciled")
    }

    func testNothingObservedLeavesRegistryAndKeysEmpty() {
        let defaults = makeScratchDefaults()
        let store = ProviderAccountsStore(defaults: defaults)
        let observer = DefaultAccountObserver(
            environment: FakeEnvironment([:]),
            files: FakeFiles([:]),
            keychain: FakeKeychain(nil),
            homeDirectory: { URL(fileURLWithPath: "/Users/dev") }
        )

        let assembly = ProviderAccountAssembly.make(observer: observer, accountsStore: store)

        XCTAssertTrue(assembly.identityKeysByCard.isEmpty)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertNil(defaults.data(forKey: ProviderAccountsStore.storageKey), "no observations, no write")
    }

    func testDefaultIdentitySourceScanRunsOffMainActor() async {
        let files = ThreadRecordingAccountFiles([
            "/Users/dev/.claude.json": #"{"oauthAccount":{"accountUuid":"ACCT-1","emailAddress":"dev@example.com"}}"#,
            "/Users/dev/.codex/auth.json": #"{"tokens":{"access_token":"token","account_id":"CODEX-1"}}"#
        ])
        let keychain = ThreadRecordingAccountKeychain()
        let observer = DefaultAccountObserver(
            environment: FakeEnvironment([:]),
            files: files,
            keychain: keychain,
            homeDirectory: { URL(fileURLWithPath: "/Users/dev") }
        )

        let discovery = await loadOffMainActor {
            ProviderAccountAssembly.scan(
                observer: observer,
                families: ["claude", "codex"]
            )
        }

        XCTAssertEqual(files.lastReadWasOnMainThread, false)
        XCTAssertEqual(keychain.existenceProbeWasOnMainThread, false)
        guard case .resolved(let identityKey, _, _)? = discovery.defaultOutcomes.first(where: {
            $0.family == "claude"
        })?.outcome else {
            return XCTFail("expected Claude's source identity to remain resolved")
        }
        XCTAssertEqual(identityKey, "acct-1")
        guard case .resolved(let codexIdentity, _, _)? = discovery.defaultOutcomes.first(where: {
            $0.family == "codex"
        })?.outcome else {
            return XCTFail("expected Codex's source identity to remain resolved")
        }
        XCTAssertEqual(codexIdentity, "codex-1")
    }

    func testRegisteredCodexHomesStayInThePassWhenShellFactsAreUnavailable() {
        let families = ProviderAccountAssembly.familiesForAccountPass(
            shellFactsReadable: false,
            processEnvironment: [:],
            registeredCodexHomes: ["/Users/dev/codex-b"]
        )

        XCTAssertEqual(families, ["codex"])
    }

    func testProcessConfiguredCodexHomesStayInThePassWhenShellFactsAreUnavailable() {
        let families = ProviderAccountAssembly.familiesForAccountPass(
            shellFactsReadable: false,
            processEnvironment: ["OPENUSAGE_CODEX_HOMES": "/Users/dev/codex-b"],
            registeredCodexHomes: []
        )

        XCTAssertEqual(families, ["codex"])
    }

    func testExplicitClaudeEnableRetriesDiscoveryWhenShellFactsAreUnavailable() {
        let families = ProviderAccountAssembly.familiesForAccountPass(
            shellFactsReadable: false,
            processEnvironment: [:],
            registeredCodexHomes: [],
            forceClaudeAccountDiscovery: true
        )

        XCTAssertTrue(families.contains("claude"))
    }

    /// The scan worker narrows its launch pass to the families it will fold. A child folding
    /// no account-family provider (e.g. Freebuff, Devin) must read no credential files, probe
    /// no Keychain items, and read no shell-only CodexRouter env keys — those reads are what
    /// forced a login-shell capture and Claude/Codex identity probes into every one-shot
    /// child regardless of the provider it folded.
    func testNarrowedPassWithNoAccountFamiliesReadsNoCredentials() {
        let files = CountingAccountFiles([
            "/Users/dev/.claude.json": #"{"oauthAccount": {"accountUuid": "ACCT-1"}}"#,
            "/Users/dev/.codex/auth.json": #"{"tokens": {"access_token": "token", "account_id": "CODEX-1"}}"#,
        ])
        let keychain = CountingAccountKeychain()
        let environment = CountingEnvironment()
        let observer = DefaultAccountObserver(
            environment: environment,
            files: files,
            keychain: keychain,
            homeDirectory: { URL(fileURLWithPath: "/Users/dev") }
        )

        let discovery = ProviderAccountAssembly.scanForLaunch(
            waitsForLoginShell: false,
            rawRegisteredCodexHomes: [],
            discoverClaudeDesktopOrganizations: true,
            requestedFamilies: [],
            observer: observer
        )

        XCTAssertTrue(discovery.defaultOutcomes.isEmpty)
        XCTAssertTrue(discovery.configuredCodexOutcomes.isEmpty)
        XCTAssertTrue(discovery.desktopOrganizations.isEmpty)
        XCTAssertTrue(
            files.readPaths.isEmpty,
            "a narrowed-away family must not have its credential files read: \(files.readPaths)"
        )
        XCTAssertEqual(keychain.existenceProbeCount, 0, "Codex's Keychain probe must not fire")
        XCTAssertEqual(keychain.readCount, 0)
        XCTAssertFalse(
            environment.readNames.contains("MODEL_ROUTER_CHATGPT_ACCOUNT_HOMES"),
            "router discovery reads shell-only keys that force a login-shell capture per child"
        )
        XCTAssertFalse(environment.readNames.contains("CODEX_ROUTER_STATE_DIR"))
        XCTAssertFalse(environment.readNames.contains("MODEL_ROUTER_STATE_DIR"))
    }

    /// Narrowing is a subset, not a switch: requesting Codex still observes Codex (including
    /// router-home discovery) while Claude's identity file and Desktop discovery stay unread.
    func testNarrowedPassStillObservesTheRequestedFamilyOnly() {
        let files = CountingAccountFiles([
            "/Users/dev/.claude.json": #"{"oauthAccount": {"accountUuid": "ACCT-1"}}"#,
            "/Users/dev/.codex/auth.json": #"{"tokens": {"access_token": "token", "account_id": "CODEX-1"}}"#,
        ])
        let keychain = CountingAccountKeychain()
        let environment = CountingEnvironment()
        let observer = DefaultAccountObserver(
            environment: environment,
            files: files,
            keychain: keychain,
            homeDirectory: { URL(fileURLWithPath: "/Users/dev") }
        )

        let discovery = ProviderAccountAssembly.scanForLaunch(
            waitsForLoginShell: false,
            rawRegisteredCodexHomes: [],
            discoverClaudeDesktopOrganizations: true,
            requestedFamilies: ["codex"],
            observer: observer
        )

        XCTAssertTrue(files.readPaths.contains("/Users/dev/.codex/auth.json"))
        XCTAssertFalse(
            files.readPaths.contains("/Users/dev/.claude.json"),
            "Claude reads must not fire for a Codex-only child: \(files.readPaths)"
        )
        XCTAssertEqual(keychain.existenceProbeCount, 1)
        XCTAssertTrue(
            environment.readNames.contains("MODEL_ROUTER_CHATGPT_ACCOUNT_HOMES"),
            "router discovery is retained when Codex itself is folded"
        )
        XCTAssertEqual(discovery.defaultOutcomes.map(\.family), ["codex"])
        XCTAssertTrue(discovery.desktopOrganizations.isEmpty)
        XCTAssertTrue(discovery.didSkipClaudeDesktopDiscovery)
    }

    func testClaudeOmittedFromLaunchPassIsMarkedForRetryOnEnable() {
        let discovery = ProviderAccountAssembly.scan(
            observer: DefaultAccountObserver(
                environment: FakeEnvironment([:]),
                files: FakeFiles([:]),
                keychain: FakeKeychain(nil),
                homeDirectory: { URL(fileURLWithPath: "/Users/dev") }
            ),
            families: ["codex"]
        )

        XCTAssertTrue(discovery.didSkipClaudeDesktopDiscovery)
    }
}

private final class ThreadRecordingAccountFiles: TextFileAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private let contents: [String: String]
    private var readWasOnMainThread: Bool?

    init(_ contents: [String: String]) {
        self.contents = contents
    }

    var lastReadWasOnMainThread: Bool? {
        lock.lock(); defer { lock.unlock() }
        return readWasOnMainThread
    }

    func exists(_ path: String) -> Bool {
        contents[path] != nil
    }

    func readTextIfPresent(_ path: String) throws -> String? {
        lock.lock()
        readWasOnMainThread = Thread.isMainThread
        lock.unlock()
        return contents[path]
    }

    func readText(_ path: String) throws -> String {
        lock.lock()
        readWasOnMainThread = Thread.isMainThread
        lock.unlock()
        return contents[path] ?? ""
    }

    func writeText(_ path: String, _ text: String) throws {}

    func remove(_ path: String) throws {}
}

private final class ThreadRecordingAccountKeychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var probeWasOnMainThread: Bool?

    var existenceProbeWasOnMainThread: Bool? {
        lock.lock(); defer { lock.unlock() }
        return probeWasOnMainThread
    }

    func readGenericPassword(service: String) throws -> String? { nil }

    func writeGenericPassword(service: String, value: String) throws {}

    func genericPasswordExists(service: String) -> Bool? {
        lock.lock()
        probeWasOnMainThread = Thread.isMainThread
        lock.unlock()
        return false
    }
}

/// Records every credential-file read so narrowed-pass tests can prove a family's files were
/// never touched, without needing real credentials on disk.
private final class CountingAccountFiles: TextFileAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private let contents: [String: String]
    private var reads: [String] = []

    init(_ contents: [String: String]) {
        self.contents = contents
    }

    var readPaths: [String] {
        lock.lock(); defer { lock.unlock() }
        return reads
    }

    func exists(_ path: String) -> Bool {
        contents[path] != nil
    }

    func readTextIfPresent(_ path: String) throws -> String? {
        lock.lock(); reads.append(path); lock.unlock()
        return contents[path]
    }

    func readText(_ path: String) throws -> String {
        lock.lock(); reads.append(path); lock.unlock()
        return contents[path] ?? ""
    }

    func writeText(_ path: String, _ text: String) throws {}

    func remove(_ path: String) throws {}
}

/// Counts Keychain probes; reports "no such item" so Codex observation proceeds to its files.
private final class CountingAccountKeychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var probes = 0
    private var reads = 0

    var existenceProbeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return probes
    }

    var readCount: Int {
        lock.lock(); defer { lock.unlock() }
        return reads
    }

    func genericPasswordExists(service: String) -> Bool? {
        lock.lock(); probes += 1; lock.unlock()
        return false
    }

    func readGenericPassword(service: String) throws -> String? {
        lock.lock(); reads += 1; lock.unlock()
        return nil
    }

    func writeGenericPassword(service: String, value: String) throws {}
}

/// Records env reads so tests can prove shell-only router keys are not consulted (each such
/// off-main read in production spawns the once-per-process login-shell capture).
private final class CountingEnvironment: EnvironmentReading, @unchecked Sendable {
    private let lock = NSLock()
    private var reads: [String] = []

    var readNames: [String] {
        lock.lock(); defer { lock.unlock() }
        return reads
    }

    func value(for name: String) -> String? {
        lock.lock(); reads.append(name); lock.unlock()
        return nil
    }
}
