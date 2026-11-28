import Foundation
import XCTest
@testable import QuotaBar

/// QuotaBar's own binary cache files: the shared reader/writer, the scan-cache record layout, and
/// the small caches that let a fresh scan worker skip work the previous pass already did.
final class LocalCacheCodecTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalCacheCodecTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: - LocalBinaryWriter / LocalBinaryReader

    func testIntegersStringsAndDatesRoundTrip() throws {
        let unsigned: [UInt64] = [0, 1, 127, 128, 255, 16_383, 16_384, UInt64(UInt32.max), UInt64.max]
        let signed: [Int] = [0, 1, -1, 63, -64, 64, -65, Int(Int32.min), Int.max, Int.min]
        let strings = ["", "glm-5", "ünïcødé ✨ 模型", String(repeating: "x", count: 300)]
        let date = Date(timeIntervalSinceReferenceDate: 812_345_678.123_456)

        var writer = LocalBinaryWriter()
        unsigned.forEach { writer.varint($0) }
        signed.forEach { writer.signedVarint($0) }
        strings.forEach { writer.string($0) }
        writer.u8(7)
        writer.bool(true)
        writer.u32(0xDEAD_BEEF)
        writer.i64(-42)
        writer.f64(-0.125)
        writer.date(date)
        writer.appendChecksum()

        var reader = try XCTUnwrap(LocalBinaryReader(checksummed: writer.data))
        XCTAssertEqual(unsigned.map { _ in reader.varint() }, unsigned.map { Optional($0) })
        XCTAssertEqual(signed.map { _ in reader.signedVarint() }, signed.map { Optional($0) })
        XCTAssertEqual(strings.map { _ in reader.string() }, strings.map { Optional($0) })
        XCTAssertEqual(reader.u8(), 7)
        XCTAssertEqual(reader.bool(), true)
        XCTAssertEqual(reader.u32(), 0xDEAD_BEEF)
        XCTAssertEqual(reader.i64(), -42)
        XCTAssertEqual(reader.f64(), -0.125)
        XCTAssertEqual(reader.date(), date)
        XCTAssertTrue(reader.isAtEnd)
        XCTAssertNil(reader.u8(), "reads past the end return nil instead of trapping")
    }

    func testChecksumRejectsEveryDamagedByteAndTruncation() {
        var writer = LocalBinaryWriter()
        writer.string("a cache file")
        writer.u64(123_456_789)
        writer.appendChecksum()
        let data = writer.data
        for index in data.indices {
            var damaged = data
            damaged[index] ^= 0x40
            XCTAssertNil(LocalBinaryReader(checksummed: damaged), "byte \(index)")
        }
        XCTAssertNil(LocalBinaryReader(checksummed: data.prefix(data.count - 1)))
        XCTAssertNil(LocalBinaryReader(checksummed: Data([1, 2, 3])))
    }

    func testDamagedCountsAndVarintsDecodeToNil() {
        // A count larger than the bytes left can never be honored.
        var oversized = LocalBinaryReader(Data([0x05, 0x01, 0x02]))
        XCTAssertNil(oversized.count())
        // A string length past the end.
        var shortString = LocalBinaryReader(Data([0x04, 0x61]))
        XCTAssertNil(shortString.string())
        // Eleven continuation bytes overflow a 64-bit varint.
        var overflow = LocalBinaryReader(Data(repeating: 0xFF, count: 11))
        XCTAssertNil(overflow.varint())
        // An unterminated varint.
        var unterminated = LocalBinaryReader(Data([0x80, 0x80]))
        XCTAssertNil(unterminated.varint())
        // Only 0 and 1 are booleans.
        var badBool = LocalBinaryReader(Data([2]))
        XCTAssertNil(badBool.bool())
    }

    // MARK: - Scan-cache records

    private func claudeRecord() -> JSONLScanCacheRecord<ClaudeLogUsageScanner.Entry> {
        var first = ClaudeLogUsageScanner.Entry(
            timestamp: Date(timeIntervalSince1970: 1_790_000_000.25),
            tokens: TokenBreakdown(input: 10, cacheWrite5m: 2, cacheWrite1h: 3, cacheRead: 4, output: 5, isFast: true)
        )
        first.messageID = "msg_01ünï"
        first.requestID = "req_1"
        first.isSidechain = true
        first.hasSpeed = true
        first.costUSD = 0.012_5
        first.model = "claude-opus-4-5"
        var second = ClaudeLogUsageScanner.Entry(
            timestamp: Date(timeIntervalSince1970: 1_790_000_100),
            tokens: TokenBreakdown(input: 0, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 0, output: -1, isFast: false)
        )
        second.model = "claude-opus-4-5"
        let bare = ClaudeLogUsageScanner.Entry(
            timestamp: Date(timeIntervalSince1970: 1_790_000_200),
            tokens: TokenBreakdown(input: 1, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 0, output: 1, isFast: false)
        )
        return JSONLScanCacheRecord(
            path: "/Users/someone/.claude/projects/p/session.jsonl",
            size: 4_096,
            mtime: Date(timeIntervalSince1970: 1_790_000_300.5),
            attributeMtime: Date(timeIntervalSince1970: 1_790_000_301),
            items: [first, second, bare]
        )
    }

    private func codexRecord() -> JSONLScanCacheRecord<CodexLogUsageScanner.Event> {
        JSONLScanCacheRecord(
            path: "/Users/someone/.codex/sessions/rollout.jsonl",
            size: 9_999,
            mtime: Date(timeIntervalSince1970: 1_790_000_000),
            items: [
                CodexLogUsageScanner.Event(
                    timestamp: Date(timeIntervalSince1970: 1_790_000_001), model: "gpt-5.5", pricingModel: "gpt-5.5-codex",
                    input: 1_000, cached: 200, output: 30, reasoning: 4, total: 1_234,
                    hasCompleteCostBreakdown: false, isFast: true, serviceTier: "priority"
                ),
                CodexLogUsageScanner.Event(
                    timestamp: Date(timeIntervalSince1970: 1_790_000_002), model: "gpt-5.5",
                    input: Int.max, cached: 0, output: 0, reasoning: 0, total: Int.max
                ),
            ]
        )
    }

    private func assertBinaryRoundTrip<Item: Codable & Sendable & Equatable>(
        _ record: JSONLScanCacheRecord<Item>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertTrue(JSONLScanCacheRecordCodec.usesBinaryLayout(Item.self), file: file, line: line)
        let data = try JSONLScanCacheRecordCodec.encode(record, plistEncoder: PropertyListEncoder())
        XCTAssertTrue(JSONLScanCacheRecordCodec.hasBinaryHeader(data), file: file, line: line)
        let decoded = try XCTUnwrap(
            JSONLScanCacheRecordCodec.decode(data, as: Item.self, plistDecoder: PropertyListDecoder()),
            file: file, line: line
        )
        XCTAssertFalse(decoded.isPropertyList, file: file, line: line)
        XCTAssertEqual(decoded.record.path, record.path, file: file, line: line)
        XCTAssertEqual(decoded.record.size, record.size, file: file, line: line)
        XCTAssertEqual(decoded.record.mtime, record.mtime, file: file, line: line)
        XCTAssertEqual(decoded.record.attributeMtime, record.attributeMtime, file: file, line: line)
        XCTAssertEqual(decoded.record.items, record.items, file: file, line: line)

        var damaged = data
        damaged[data.count / 2] ^= 0x01
        XCTAssertNil(
            JSONLScanCacheRecordCodec.decode(damaged, as: Item.self, plistDecoder: PropertyListDecoder()),
            file: file, line: line
        )
    }

    func testClaudeAndCodexRecordsRoundTripThroughTheBinaryLayout() throws {
        try assertBinaryRoundTrip(claudeRecord())
        try assertBinaryRoundTrip(codexRecord())
    }

    func testPropertyListRecordsStillDecodeAndAreFlaggedForUpgrade() throws {
        let record = codexRecord()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let plist = try encoder.encode(record)
        XCTAssertFalse(JSONLScanCacheRecordCodec.hasBinaryHeader(plist))
        let decoded = try XCTUnwrap(
            JSONLScanCacheRecordCodec.decode(plist, as: CodexLogUsageScanner.Event.self, plistDecoder: PropertyListDecoder())
        )
        XCTAssertTrue(decoded.isPropertyList)
        XCTAssertEqual(decoded.record.items, record.items)
    }

    func testABinaryRecordNeverDecodesAsAnotherItemType() throws {
        let data = try JSONLScanCacheRecordCodec.encode(codexRecord(), plistEncoder: PropertyListEncoder())
        XCTAssertNil(JSONLScanCacheRecordCodec.decode(
            data, as: ClaudeLogUsageScanner.Entry.self, plistDecoder: PropertyListDecoder()
        ))
        XCTAssertNil(JSONLScanCacheRecordCodec.decode(data, as: Int.self, plistDecoder: PropertyListDecoder()))
    }

    func testItemTypesWithoutABinaryLayoutKeepThePropertyList() throws {
        let record = JSONLScanCacheRecord(path: "/x", size: 1, mtime: Date(timeIntervalSince1970: 1), items: [1, 2, 3])
        let data = try JSONLScanCacheRecordCodec.encode(record, plistEncoder: PropertyListEncoder())
        XCTAssertFalse(JSONLScanCacheRecordCodec.hasBinaryHeader(data))
        XCTAssertEqual(
            JSONLScanCacheRecordCodec.decode(data, as: Int.self, plistDecoder: PropertyListDecoder())?.record.items,
            [1, 2, 3]
        )
    }

    func testLoadingAPropertyListRecordRewritesItInTheBinaryLayout() async throws {
        let persistence = JSONLScanCachePersistence(
            namespace: "codec-upgrade",
            schemaVersion: 1,
            directory: base.appendingPathComponent("cache", isDirectory: true),
            writeDebounce: .zero
        )
        let identity = "home"
        let sourceURL = base.appendingPathComponent("rollout.jsonl")
        try Data("{}\n".utf8).write(to: sourceURL)
        let values = try sourceURL.resourceValues(forKeys: [
            .fileSizeKey, .contentModificationDateKey, .attributeModificationDateKey,
        ])
        var record = codexRecord()
        record.path = sourceURL.path
        record.size = try XCTUnwrap(values.fileSize)
        record.mtime = try XCTUnwrap(values.contentModificationDate)
        record.attributeMtime = values.attributeModificationDate
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let metadata = JSONLScanCacheFileMetadata(
            size: record.size,
            mtime: record.mtime,
            attributeMtime: record.attributeMtime,
            recordFileName: JSONLScanCachePaths.recordFileName(path: record.path)
        )
        let writer = JSONLScanCacheWriter()
        let commit = try await writer.commit(JSONLScanCacheWriteBatch(
            persistence: persistence,
            identity: identity,
            upserts: [record.path: JSONLScanCacheUpsert(metadata: metadata, recordData: try encoder.encode(record))],
            removals: [:]
        ))
        let published = try XCTUnwrap(commit.manifest.files[record.path])
        let recordURL = JSONLScanCachePaths.recordURL(
            persistence: persistence, identity: identity, fileName: published.recordFileName
        )
        XCTAssertFalse(JSONLScanCacheRecordCodec.hasBinaryHeader(try Data(contentsOf: recordURL)))

        let first = try writer.loadRecords(
            persistence: persistence, identity: identity,
            requested: [record.path: published], itemType: CodexLogUsageScanner.Event.self
        )
        XCTAssertEqual(first.files[record.path]?.items, record.items)
        XCTAssertTrue(first.invalid.isEmpty)
        XCTAssertTrue(
            JSONLScanCacheRecordCodec.hasBinaryHeader(try Data(contentsOf: recordURL)),
            "the property list is rewritten in place once it has been read"
        )

        let second = try writer.loadRecords(
            persistence: persistence, identity: identity,
            requested: [record.path: published], itemType: CodexLogUsageScanner.Event.self
        )
        XCTAssertEqual(second.files[record.path]?.items, record.items)
    }

    // MARK: - CodexArchiveCreatorCache

    private func makeArchive(_ name: String, contents: String) throws -> String {
        let url = base.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url.path
    }

    func testArchiveCreatorIsReadOnceAndSurvivesANewProcess() throws {
        let url = base.appendingPathComponent("creators.bin")
        let archive = try makeArchive("rollout-1.jsonl.zst", contents: "compressed")
        let noCreator = try makeArchive("rollout-2.jsonl.zst", contents: "other")
        var peeks = 0

        let cache = CodexArchiveCreatorCache(url: url)
        XCTAssertEqual(cache.creator(path: archive) { peeks += 1; return .creator("acct_1") }, "acct_1")
        XCTAssertNil(cache.creator(path: noCreator) { peeks += 1; return .noCreator })
        XCTAssertEqual(cache.creator(path: archive) { peeks += 1; return .creator("wrong") }, "acct_1")
        XCTAssertNil(cache.creator(path: noCreator) { peeks += 1; return .creator("wrong") })
        XCTAssertEqual(peeks, 2)
        cache.saveIfNeeded()

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let nextProcess = CodexArchiveCreatorCache(url: url)
        XCTAssertEqual(nextProcess.creator(path: archive) { peeks += 1; return .creator("wrong") }, "acct_1")
        XCTAssertNil(nextProcess.creator(path: noCreator) { peeks += 1; return .creator("wrong") })
        XCTAssertEqual(peeks, 2)
    }

    func testAChangedArchiveIsReadAgainAndAFailedReadIsNotRemembered() throws {
        let url = base.appendingPathComponent("creators.bin")
        let archive = try makeArchive("rollout.jsonl.zst", contents: "first")
        let cache = CodexArchiveCreatorCache(url: url)
        var peeks = 0

        XCTAssertNil(cache.creator(path: archive) { peeks += 1; return nil })
        XCTAssertEqual(cache.creator(path: archive) { peeks += 1; return .creator("acct_1") }, "acct_1")
        XCTAssertEqual(peeks, 2, "a failed read must not be cached as 'no creator'")

        try Data("rewritten with a different size".utf8).write(to: URL(fileURLWithPath: archive))
        XCTAssertEqual(cache.creator(path: archive) { peeks += 1; return .creator("acct_2") }, "acct_2")
        XCTAssertEqual(peeks, 3)
    }

    func testArchivesThatNoLongerExistAreDroppedOnSave() throws {
        let url = base.appendingPathComponent("creators.bin")
        let kept = try makeArchive("kept.jsonl.zst", contents: "a")
        let removed = try makeArchive("removed.jsonl.zst", contents: "b")
        let cache = CodexArchiveCreatorCache(url: url)
        _ = cache.creator(path: kept) { .creator("acct_1") }
        _ = cache.creator(path: removed) { .creator("acct_2") }
        try FileManager.default.removeItem(atPath: removed)
        cache.saveIfNeeded()

        // Recreating the removed path must read it again: its entry was not saved.
        _ = try makeArchive("removed.jsonl.zst", contents: "b")
        var peeks = 0
        let nextProcess = CodexArchiveCreatorCache(url: url)
        _ = nextProcess.creator(path: kept) { peeks += 1; return .creator("wrong") }
        XCTAssertEqual(nextProcess.creator(path: removed) { peeks += 1; return .creator("acct_3") }, "acct_3")
        XCTAssertEqual(peeks, 1)
    }

    func testADamagedArchiveCacheIsIgnored() throws {
        let url = base.appendingPathComponent("creators.bin")
        let archive = try makeArchive("rollout.jsonl.zst", contents: "first")
        let cache = CodexArchiveCreatorCache(url: url)
        _ = cache.creator(path: archive) { .creator("acct_1") }
        cache.saveIfNeeded()
        var bytes = try Data(contentsOf: url)
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: url)

        var peeks = 0
        let nextProcess = CodexArchiveCreatorCache(url: url)
        XCTAssertEqual(nextProcess.creator(path: archive) { peeks += 1; return .creator("acct_1") }, "acct_1")
        XCTAssertEqual(peeks, 1)
    }

    // MARK: - ClaudeSessionOwnershipStore

    func testSessionOwnershipRoundTripsAndDropsMissingSessions() throws {
        let session = base.appendingPathComponent("session.jsonl")
        try Data("{}".utf8).write(to: session)
        let records: [String: ClaudeSessionOwnershipRecord] = [
            session.path: ClaudeSessionOwnershipRecord(
                size: 2, mtime: Date(timeIntervalSince1970: 1_790_000_000.5),
                attributeMtime: Date(timeIntervalSince1970: 1_790_000_001),
                organizationID: "org_ü", accountID: "acct_1", isAmbiguous: false
            ),
            base.appendingPathComponent("gone.jsonl").path: ClaudeSessionOwnershipRecord(
                size: 9, mtime: Date(timeIntervalSince1970: 1), attributeMtime: nil,
                organizationID: nil, accountID: nil, isAmbiguous: true
            ),
        ]
        XCTAssertEqual(ClaudeSessionOwnershipStore.decode(ClaudeSessionOwnershipStore.encode(records)), records)

        let store = ClaudeSessionOwnershipStore(url: base.appendingPathComponent("owners.bin"))
        XCTAssertEqual(store.load(), [:], "a missing file loads as empty")
        store.save(records)
        XCTAssertEqual(store.load(), [session.path: records[session.path]!])
        let attributes = try FileManager.default.attributesOfItem(atPath: store.url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testDamagedSessionOwnershipIsIgnored() throws {
        let records: [String: ClaudeSessionOwnershipRecord] = [
            "/a.jsonl": ClaudeSessionOwnershipRecord(
                size: 1, mtime: Date(timeIntervalSince1970: 5), attributeMtime: nil,
                organizationID: "org", accountID: nil, isAmbiguous: false
            ),
        ]
        let data = ClaudeSessionOwnershipStore.encode(records)
        for index in [0, 4, 8, data.count / 2, data.count - 1] {
            var damaged = data
            damaged[index] ^= 0x01
            XCTAssertNil(ClaudeSessionOwnershipStore.decode(damaged), "byte \(index)")
        }
        let store = ClaudeSessionOwnershipStore(url: base.appendingPathComponent("owners.bin"))
        try Data("not a cache".utf8).write(to: store.url)
        XCTAssertEqual(store.load(), [:])
    }

    func testOwnershipMatchesOnlyTheExactRevision() {
        let record = ClaudeSessionOwnershipRecord(
            size: 10, mtime: Date(timeIntervalSince1970: 100), attributeMtime: Date(timeIntervalSince1970: 101),
            organizationID: "org", accountID: "acct", isAmbiguous: false
        )
        let file = JSONLScanning.DiscoveredFile(
            path: "/a.jsonl", size: 10, mtime: Date(timeIntervalSince1970: 100),
            attributeMtime: Date(timeIntervalSince1970: 101)
        )
        XCTAssertTrue(record.matches(file))
        var grown = file
        grown.size = 11
        XCTAssertFalse(record.matches(grown))
        var touched = file
        touched.attributeMtime = Date(timeIntervalSince1970: 102)
        XCTAssertFalse(record.matches(touched))
    }
}
