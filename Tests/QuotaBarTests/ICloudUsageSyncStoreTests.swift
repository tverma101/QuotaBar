import XCTest
@testable import QuotaBar

@MainActor
final class ICloudUsageSyncStoreTests: XCTestCase {
    func testEnableWritesLoadsAndDisableDeletesThisMac() async throws {
        let defaults = makeDefaults("enable-disable")
        let fileStore = RecordingHistoryFileStore()
        let sync = makeSync(defaults: defaults, fileStore: fileStore, writeDebounce: .milliseconds(10))

        sync.enabled = true
        try await waitUntil { await fileStore.writeCount == 1 && sync.displayedDocuments.count == 1 }

        XCTAssertEqual(sync.displayedDocuments.first?.deviceID, sync.deviceID)
        XCTAssertNil(sync.serviceError)

        sync.enabled = false
        try await waitUntil { await fileStore.deletedDeviceIDs.contains(sync.deviceID) }
        XCTAssertTrue(sync.documents.isEmpty)
    }

    func testAdjacentHistoryChangesDebounceToOneWrite() async throws {
        let defaults = makeDefaults("debounce")
        let fileStore = RecordingHistoryFileStore()
        let sync = makeSync(defaults: defaults, fileStore: fileStore, writeDebounce: .milliseconds(20))
        sync.enabled = true
        try await waitUntil { await fileStore.writeCount == 1 }

        sync.scheduleWrite()
        sync.scheduleWrite()
        sync.scheduleWrite()
        try await waitUntil { await fileStore.writeCount == 2 }
        try await Task.sleep(for: .milliseconds(40))

        let writeCount = await fileStore.writeCount
        XCTAssertEqual(writeCount, 2)
    }

    func testDisableDeletesWriteThatWasAlreadyInFlight() async throws {
        let defaults = makeDefaults("disable-in-flight-write")
        let fileStore = RecordingHistoryFileStore()
        let sync = makeSync(defaults: defaults, fileStore: fileStore)

        // Hold the enable write open so disable can race it deliberately, instead of hoping an
        // 80ms sleep is still in flight when the test flips the toggle on a loaded CI runner.
        await fileStore.holdNextWrite()
        sync.enabled = true
        try await waitUntil { await fileStore.writeInFlight }

        sync.enabled = false
        try await waitUntil {
            await fileStore.deletedDeviceIDs.contains(sync.deviceID)
        }

        await fileStore.releaseWrite()
        try await waitUntil {
            let deletedCount = await fileStore.deletedDeviceIDs.filter { $0 == sync.deviceID }.count
            let writeInFlight = await fileStore.writeInFlight
            return deletedCount >= 2 && !writeInFlight && !sync.isSyncing
        }

        let documents = await fileStore.documents
        XCTAssertFalse(documents.contains { $0.deviceID == sync.deviceID })
    }

    func testUnavailableStoreSurfacesFriendlyError() async throws {
        let defaults = makeDefaults("unavailable")
        let fileStore = RecordingHistoryFileStore(unavailable: true)
        let sync = makeSync(defaults: defaults, fileStore: fileStore)

        sync.enabled = true
        try await waitUntil { sync.serviceError != nil && !sync.isSyncing }

        XCTAssertEqual(sync.serviceError, ICloudUsageSyncError.unavailable.localizedDescription)
        XCTAssertFalse(sync.isSyncing)
    }

    func testMalformedPeerMessageIsVisibleAndValidDocumentsStillLoad() async throws {
        let defaults = makeDefaults("malformed")
        let peer = UsageHistoryDocument(
            deviceID: "peer",
            deviceName: "Peer Mac",
            updatedAt: .now,
            providers: [:]
        )
        let fileStore = RecordingHistoryFileStore(
            seedDocuments: [peer],
            invalidFileMessages: ["broken.json: invalid value"]
        )
        let sync = makeSync(defaults: defaults, fileStore: fileStore)

        sync.enabled = true
        try await waitUntil { sync.invalidFileMessages.count == 1 && sync.serviceError != nil }

        XCTAssertTrue(sync.displayedDocuments.contains { $0.deviceID == "peer" })
        XCTAssertNotNil(sync.serviceError)
    }

    func testBackgroundReloadShowsSyncActivity() async throws {
        let defaults = makeDefaults("background-sync-activity")
        let fileStore = RecordingHistoryFileStore()
        let sync = makeSync(defaults: defaults, fileStore: fileStore, writeDebounce: .milliseconds(10))

        sync.enabled = true
        try await waitUntil {
            await fileStore.writeCount == 1 && !sync.isSyncing
        }

        // Gate only the post-write reload so isSyncing stays true long enough to observe.
        await fileStore.holdNextLoad()
        sync.scheduleWrite()
        try await waitUntil {
            let writeCount = await fileStore.writeCount
            let loadInFlight = await fileStore.loadInFlight
            return writeCount == 2 && loadInFlight && sync.isSyncing
        }

        await fileStore.releaseLoad()
        try await waitUntil { !sync.isSyncing }
    }

    func testDeviceIdentitySurvivesPreferencesResetThroughKeychainStore() async throws {
        let expectedID = UUID().uuidString.lowercased()
        let firstDefaults = makeDefaults("identity-first")
        firstDefaults.set(expectedID, forKey: "openusage.icloudSync.deviceID.v1")
        firstDefaults.set(true, forKey: "openusage.icloudSync.enabled.v1")
        let deviceIDStore = MemoryDeviceIDStore(expectedID)

        let first = makeSync(defaults: firstDefaults, fileStore: RecordingHistoryFileStore(), deviceIDStore: deviceIDStore)
        let resetDefaults = makeDefaults("identity-after-reset")
        resetDefaults.set(true, forKey: "openusage.icloudSync.enabled.v1")
        let afterReset = makeSync(defaults: resetDefaults, fileStore: RecordingHistoryFileStore(), deviceIDStore: deviceIDStore)

        XCTAssertEqual(first.deviceID, expectedID)
        try await waitUntil { afterReset.deviceID == expectedID }
        XCTAssertEqual(afterReset.deviceID, expectedID)
        XCTAssertEqual(resetDefaults.string(forKey: "openusage.icloudSync.deviceID.v1"), expectedID)
    }

    func testDeviceIDKeychainLookupDoesNotBlockMainActorInitialization() async throws {
        let expectedID = UUID().uuidString.lowercased()
        let provisionalID = UUID().uuidString.lowercased()
        let deviceIDStore = BlockingDeviceIDStore(deviceID: expectedID)
        defer { deviceIDStore.releaseRead() }
        let fileStore = RecordingHistoryFileStore()
        let defaults = makeDefaults("device-id-off-main")
        defaults.set(provisionalID, forKey: "openusage.icloudSync.deviceID.v1")
        defaults.set(true, forKey: "openusage.icloudSync.enabled.v1")
        let sync = makeSync(
            defaults: defaults,
            fileStore: fileStore,
            deviceIDStore: deviceIDStore
        )

        XCTAssertEqual(sync.deviceID, provisionalID)
        try await waitUntil { deviceIDStore.didStartRead }
        XCTAssertEqual(deviceIDStore.readWasOnMainThread, false)
        XCTAssertEqual(sync.deviceID, provisionalID, "the provisional identity must not race the pending Keychain read")

        deviceIDStore.releaseRead()
        try await waitUntil {
            let writeCount = await fileStore.writeCount
            return sync.deviceID == expectedID && writeCount == 1 && !sync.isSyncing
        }
        XCTAssertTrue(sync.enabled)
        let writeCount = await fileStore.writeCount
        XCTAssertEqual(writeCount, 1, "enabling sync writes one initial history document")
    }

    func testDisabledSyncDoesNotReadOrWriteDeviceIdentityUntilEnabled() async throws {
        let deviceIDStore = MemoryDeviceIDStore()
        let fileStore = RecordingHistoryFileStore()
        let sync = makeSync(
            defaults: makeDefaults("identity-is-lazy"),
            fileStore: fileStore,
            deviceIDStore: deviceIDStore
        )

        XCTAssertFalse(sync.enabled)
        XCTAssertEqual(deviceIDStore.readCount, 0)
        XCTAssertEqual(deviceIDStore.writeCount, 0)

        sync.enabled = true
        try await waitUntil { await fileStore.writeCount == 1 && !sync.isSyncing }

        XCTAssertEqual(deviceIDStore.readCount, 1)
        XCTAssertEqual(deviceIDStore.writeCount, 1)
    }

    func testEnableDuringDeviceIDLookupReconcilesOnlyOnce() async throws {
        let expectedID = UUID().uuidString.lowercased()
        let deviceIDStore = BlockingDeviceIDStore(deviceID: expectedID)
        defer { deviceIDStore.releaseRead() }
        let fileStore = RecordingHistoryFileStore()
        let defaults = makeDefaults("enable-during-device-id-read")
        defaults.set(true, forKey: "openusage.icloudSync.enabled.v1")
        let sync = makeSync(
            defaults: defaults,
            fileStore: fileStore,
            deviceIDStore: deviceIDStore,
            writeDebounce: .milliseconds(10)
        )

        try await waitUntil { deviceIDStore.didStartRead }
        sync.enabled = false
        sync.enabled = true
        deviceIDStore.releaseRead()

        try await waitUntil { await fileStore.writeCount == 1 && !sync.isSyncing }
        try await Task.sleep(for: .milliseconds(40))

        let writeCount = await fileStore.writeCount
        XCTAssertEqual(writeCount, 1, "identity completion and the queued toggle must coalesce to one initial write")
    }

    func testKeychainIdentityIsScopedToDevelopmentAndProductionBundles() throws {
        let keychain = ServiceKeychain()
        let development = KeychainICloudDeviceIDStore(
            keychain: keychain,
            bundleIdentifier: "com.tverma101.quotabar.dev"
        )
        let production = KeychainICloudDeviceIDStore(
            keychain: keychain,
            bundleIdentifier: "com.tverma101.quotabar"
        )

        try development.writeDeviceID("development-id")
        try production.writeDeviceID("production-id")

        XCTAssertEqual(try development.readDeviceID(), "development-id")
        XCTAssertEqual(try production.readDeviceID(), "production-id")
    }

    private func makeSync(
        defaults: UserDefaults,
        fileStore: RecordingHistoryFileStore,
        deviceIDStore: any ICloudDeviceIDStoring = MemoryDeviceIDStore(),
        writeDebounce: Duration = .seconds(3)
    ) -> ICloudUsageSyncStore {
        let dataStore = WidgetDataStore(
            registry: WidgetRegistry(providers: [], descriptors: []),
            providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots"),
            defaults: defaults
        )
        return ICloudUsageSyncStore(
            dataStore: dataStore,
            defaults: defaults,
            fileStore: fileStore,
            deviceIDStore: deviceIDStore,
            writeDebounce: writeDebounce,
            observesMetadataChanges: false
        )
    }

    private func makeDefaults(_ name: String) -> UserDefaults {
        let suite = "OpenUsageTests.ICloudSync.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func waitUntil(
        timeout: Duration = .seconds(TestLimit.hang),
        condition: @escaping () async -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition was not met before timeout")
    }
}

private final class MemoryDeviceIDStore: ICloudDeviceIDStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var deviceID: String?
    private var reads = 0
    private var writes = 0

    init(_ deviceID: String? = nil) {
        self.deviceID = deviceID
    }

    var readCount: Int {
        lock.lock(); defer { lock.unlock() }
        return reads
    }

    var writeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return writes
    }

    func readDeviceID() throws -> String? {
        lock.lock(); defer { lock.unlock() }
        reads += 1
        return deviceID
    }

    func writeDeviceID(_ deviceID: String) throws {
        lock.lock(); defer { lock.unlock() }
        writes += 1
        self.deviceID = deviceID
    }
}

private final class BlockingDeviceIDStore: ICloudDeviceIDStoring, @unchecked Sendable {
    private let condition = NSCondition()
    private let deviceID: String
    private var started = false
    private var released = false
    private var mainThread: Bool?

    init(deviceID: String) {
        self.deviceID = deviceID
    }

    var didStartRead: Bool {
        condition.lock(); defer { condition.unlock() }
        return started
    }

    var readWasOnMainThread: Bool? {
        condition.lock(); defer { condition.unlock() }
        return mainThread
    }

    func readDeviceID() throws -> String? {
        condition.lock()
        started = true
        mainThread = Thread.isMainThread
        condition.broadcast()
        while !released { condition.wait() }
        condition.unlock()
        return deviceID
    }

    func writeDeviceID(_ deviceID: String) throws {}

    func releaseRead() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

private actor RecordingHistoryFileStore: UsageHistoryFileStoring {
    private(set) var documents: [UsageHistoryDocument]
    private(set) var invalidFileMessages: [String]
    private(set) var writeCount = 0
    private(set) var deletedDeviceIDs: [String] = []
    private let unavailable: Bool
    private(set) var loadInFlight = false
    private(set) var writeInFlight = false
    private var shouldHoldNextLoad = false
    private var shouldHoldNextWrite = false
    private var loadGate: CheckedContinuation<Void, Never>?
    private var writeGate: CheckedContinuation<Void, Never>?

    init(
        unavailable: Bool = false,
        seedDocuments: [UsageHistoryDocument] = [],
        invalidFileMessages: [String] = []
    ) {
        self.unavailable = unavailable
        self.documents = seedDocuments
        self.invalidFileMessages = invalidFileMessages
    }

    func loadDocuments() async throws -> UsageHistoryLoadResult {
        if unavailable { throw ICloudUsageSyncError.unavailable }
        loadInFlight = true
        defer { loadInFlight = false }
        if shouldHoldNextLoad {
            shouldHoldNextLoad = false
            await withCheckedContinuation { continuation in
                loadGate = continuation
            }
        }
        return UsageHistoryLoadResult(documents: documents, invalidFileMessages: invalidFileMessages)
    }

    func write(_ document: UsageHistoryDocument) async throws {
        if unavailable { throw ICloudUsageSyncError.unavailable }
        writeCount += 1
        writeInFlight = true
        defer { writeInFlight = false }
        if shouldHoldNextWrite {
            shouldHoldNextWrite = false
            await withCheckedContinuation { continuation in
                writeGate = continuation
            }
        }
        documents.removeAll { $0.deviceID == document.deviceID }
        documents.append(document)
    }

    func delete(deviceID: String) async throws {
        if unavailable { throw ICloudUsageSyncError.unavailable }
        deletedDeviceIDs.append(deviceID)
        documents.removeAll { $0.deviceID == deviceID }
    }

    func holdNextLoad() {
        shouldHoldNextLoad = true
    }

    func holdNextWrite() {
        shouldHoldNextWrite = true
    }

    func releaseLoad() {
        loadGate?.resume()
        loadGate = nil
    }

    func releaseWrite() {
        writeGate?.resume()
        writeGate = nil
    }
}
