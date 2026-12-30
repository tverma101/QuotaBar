import Foundation
import XCTest
@testable import QuotaBar

final class GenerationSpeedTests: XCTestCase {
    private func packedPointBytes(_ points: [GenerationSpeedReading.Point]) -> Data {
        var packed = Data()
        func put<Value: FixedWidthInteger>(_ value: Value) {
            withUnsafeBytes(of: value.littleEndian) { packed.append(contentsOf: $0) }
        }
        for point in points {
            put(point.finishedMs)
            put(UInt32(point.durationMs))
            put(point.outputTokens)
            put(UInt32(point.model))
            put(UInt32(point.writingMs))
        }
        return packed
    }

    func testPackedPointsUnpackToTheSameRepliesInExactRoom() throws {
        XCTAssertEqual(MemoryLayout<GenerationSpeedReading.Point>.stride, 32)
        let tokens: [Int64] = [100, Int64(UInt32.max) + 5, Int64.max, Int64.min]
        let points: [GenerationSpeedReading.Point] = tokens.enumerated().map { index, output in
            .init(finishedMs: 1_800_000_000_000 + Int64(index), durationMs: 2_000,
                  outputTokens: output, model: index, writingMs: 1_500)
        }
        let packed = packedPointBytes(points)
        XCTAssertEqual(packed.count, 28 * points.count)
        XCTAssertEqual(GenerationSpeedReading.Point.unpack(packed), points)
        // A slice starts at an offset that is not aligned for these integers.
        XCTAssertEqual(GenerationSpeedReading.Point.unpack((Data([0]) + packed).dropFirst()), points)
        XCTAssertEqual(GenerationSpeedReading.Point.unpack(Data()), [])
        XCTAssertNil(GenerationSpeedReading.Point.unpack(packed.dropLast()))
    }

    private func decodePointReading(_ additions: [String: Any]) throws -> GenerationSpeedReading {
        let totals = ["tokens": 0, "seconds": 0, "samples": 0]
        let periods = ["today": [String: Any](), "yesterday": [String: Any](), "week": [String: Any]()]
        var wire: [String: Any] = ["today": totals, "yesterday": totals, "week": totals, "models": periods]
        wire.merge(additions) { _, incoming in incoming }
        return try JSONDecoder().decode(GenerationSpeedReading.self, from: JSONSerialization.data(withJSONObject: wire))
    }

    func testPointReadingDecodesPackedLegacyAndTotalsOnlyReplies() throws {
        let output = Int64(UInt32.max) + 5
        let point = GenerationSpeedReading.Point(
            finishedMs: 1_800_000_000_000, durationMs: 2_000, outputTokens: output, model: 0, writingMs: 1_500
        )
        let legacy = [[point.finishedMs, point.durationMs, output, Int64(point.model), point.writingMs]]
        let packed = packedPointBytes([point]).base64EncodedString()
        XCTAssertEqual(try decodePointReading(["points": legacy]).points, [point])
        XCTAssertEqual(try decodePointReading(["points": [Any](), "packedPoints": packed]).points, [point])
        XCTAssertEqual(try decodePointReading(["packedPoints": packed]).points, [point])
        XCTAssertEqual(try decodePointReading(["points": [Any]()]).points, [], "totals-only reply")
        XCTAssertNil(try decodePointReading([:]).points, "legacy omitted points")
        XCTAssertEqual(try decodePointReading(["points": [Any](), "packedPoints": ""]).points, [])
        XCTAssertThrowsError(try decodePointReading(["points": legacy, "packedPoints": packed]))
        XCTAssertThrowsError(try decodePointReading(["packedPoints": "not base64!"]))
        XCTAssertThrowsError(try decodePointReading(["packedPoints": Data([0]).base64EncodedString()]))
        XCTAssertThrowsError(try decodePointReading(["points": [[1, 2, 3, 4]]]))
        XCTAssertThrowsError(try decodePointReading(["points": [[1, 2, 3, 4, 5, 6]]]))
        XCTAssertThrowsError(try decodePointReading(["points": [[1, 2, 3, -1, 5]]]))
    }

    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()
    private let now = Date(timeIntervalSince1970: 1_795_262_400) // 2026-11-21T12:00:00Z

    func testCollidingModelNamesRetainDistinctRoutesAcrossFixedAndCustomPeriods() {
        let ids = ["a/fast", "b/fast", "provider/slow"]
        let totals = GenerationSpeedTotals(tokens: 10, seconds: 1, samples: 1)
        let points = ids.indices.map { index in
            GenerationSpeedReading.Point(finishedMs: Int64(now.timeIntervalSince1970 * 1000) - 50,
                                         durationMs: 1000, outputTokens: 10, model: index)
        }
        let reading = GenerationSpeedReading(
            week: .init(tokens: 30, seconds: 3, samples: 3),
            models: .init(week: Dictionary(uniqueKeysWithValues: ids.map { ($0, totals) })),
            points: points, pointModels: ids
        )
        XCTAssertEqual(reading.models(for: .week).map(\.name), ["a/fast", "b/fast", "slow"])
        let month = GenerationSpeedAnalytics(reading: reading, selection: .init(preset: .month), now: now, calendar: calendar)
        XCTAssertEqual(month.models.map(\.name), ["a/fast", "b/fast", "slow"])
        XCTAssertEqual(month.models.map(\.id), ids)
    }

    func testModelNamesDropRoutingAndVendorPrefixes() {
        typealias Model = GenerationSpeedReading.Model
        XCTAssertEqual(Model.shortened("deepseek/deepseek-v4-flash"), "deepseek-v4-flash")
        XCTAssertEqual(Model.shortened("DeepSeek/deepseek-v4"), "deepseek-v4")
        XCTAssertEqual(Model.shortened("openrouter/deepseek-v4-flash"), "deepseek-v4-flash")
        XCTAssertEqual(Model.shortened("anthropic/opencode_go/deepseek-v4-flash"), "deepseek-v4-flash")
        XCTAssertEqual(Model.shortened("claude-opus-5-5"), "claude-opus-5-5")
        XCTAssertEqual(Model.shortened("/model"), "/model")
        XCTAssertEqual(Model.shortened("vendor/"), "vendor/")
    }

    func testPeriodBoundariesFollowCalendarAcrossClockChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let iso = ISO8601DateFormatter()
        let now = try XCTUnwrap(iso.date(from: "2026-11-02T16:00:00Z"))
        let window = GenerationSpeedScanWindow(now: now, calendar: calendar)
        XCTAssertEqual(window.todayMs - window.yesterdayMs, 25 * 60 * 60 * 1000)
        XCTAssertEqual(window.todayMs - window.weekMs, (6 * 24 + 1) * 60 * 60 * 1000)
    }

    func testScanWindowRetainsConfiguredHistoryWithoutMovingTheWeek() {
        let month = GenerationSpeedScanWindow(now: now, calendar: calendar, historyDays: 30)
        XCTAssertEqual(month.todayMs - month.historyMs, 29 * 24 * 60 * 60 * 1000)
        XCTAssertEqual(month.todayMs - month.weekMs, 6 * 24 * 60 * 60 * 1000)
        // A one-day request never shrinks the retained history below the original week.
        let week = GenerationSpeedScanWindow(now: now, calendar: calendar, historyDays: 1)
        XCTAssertEqual(week.historyMs, week.weekMs)
    }

    func testSpeedSelectionsCoverWholeTrailingDays() throws {
        let today = calendar.startOfDay(for: now)
        XCTAssertEqual(
            SpendPeriodSettings.Selection(preset: .today).dateRange(through: now, calendar: calendar),
            today..<now.addingTimeInterval(0.001)
        )
        XCTAssertEqual(
            SpendPeriodSettings.Selection(preset: .yesterday).dateRange(through: now, calendar: calendar),
            try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))..<today
        )
        let week = SpendPeriodSettings.Selection(preset: .week).dateRange(through: now, calendar: calendar)
        XCTAssertEqual(calendar.dateComponents([.day], from: week.lowerBound, to: today).day, 6)
        let month = SpendPeriodSettings.Selection(preset: .month).dateRange(through: now, calendar: calendar)
        XCTAssertEqual(calendar.dateComponents([.day], from: month.lowerBound, to: today).day, 29)
        XCTAssertEqual(SpendPeriodSettings.Selection(preset: .week).matchingBucket, .week)
        XCTAssertNil(SpendPeriodSettings.Selection(preset: .month).matchingBucket)
    }

    func testConfigurableSpeedPeriodFoldsPointsBeyondTheWeekBucket() {
        let tenDaysAgo = calendar.startOfDay(for: now)
            .addingTimeInterval(-10 * 24 * 60 * 60 + 3_600)
        let point = GenerationSpeedReading.Point(
            finishedMs: Int64(tenDaysAgo.timeIntervalSince1970 * 1000),
            durationMs: 2_000, outputTokens: 100, model: 0
        )
        let reading = GenerationSpeedReading(
            week: .init(tokens: 10, seconds: 1, samples: 1),
            models: .init(week: ["m": .init(tokens: 10, seconds: 1, samples: 1)]),
            points: [point], pointModels: ["m"]
        )
        let selection = SpendPeriodSettings.Selection(preset: .month)
        let month = GenerationSpeedAnalytics(reading: reading, selection: selection, now: now, calendar: calendar)
        XCTAssertEqual(month.totals.samples, 1)
        XCTAssertEqual(month.totals.tokens, 100)
        XCTAssertEqual(month.models.map(\.id), ["m"])
        XCTAssertTrue(selection.hasSamples(in: reading, now: now, calendar: calendar))
        let bucketOnly = GenerationSpeedReading(week: reading.week)
        XCTAssertFalse(selection.hasSamples(in: bucketOnly, now: now, calendar: calendar))
        XCTAssertTrue(SpendPeriodSettings.Selection(preset: .week).hasSamples(in: bucketOnly, now: now, calendar: calendar))
        // The stock week view keeps using the scan's own bucket, which excludes the older point.
        let week = GenerationSpeedAnalytics(reading: reading, period: .week, now: now, calendar: calendar)
        XCTAssertEqual(week.totals.samples, 1)
        XCTAssertEqual(week.totals.tokens, 10)
    }

    func testPointOnlyModelKeepsItsDisplayName() {
        // Mirrors a 30-day view: this model has no responses in the fixed 7-day buckets, so its
        // display name can only be assigned from the retained points.
        let old = now.addingTimeInterval(-21 * 24 * 60 * 60)
        let point = GenerationSpeedReading.Point(
            finishedMs: Int64(old.timeIntervalSince1970 * 1000),
            durationMs: 2_000, outputTokens: 100, model: 0
        )
        let reading = GenerationSpeedReading(points: [point], pointModels: ["m-096e75164d"])
            .withModelDisplayNames { $0 == "m-096e75164d" ? "DeepSeek V4.1 Flash Fast" : nil }
        let month = GenerationSpeedAnalytics(
            reading: reading, selection: .init(preset: .month), now: now, calendar: calendar
        )
        XCTAssertEqual(month.models.map(\.id), ["m-096e75164d"])
        XCTAssertEqual(month.models.map(\.name), ["DeepSeek V4.1 Flash Fast"])
    }

    func testSpeedPeriodSettingsClampAndMigrateTheOldSelection() {
        let defaults = UserDefaults(suiteName: "speed-period-\(UUID().uuidString)")!
        GenerationSpeedPeriodSettings.migrateLegacySlot(defaults)
        XCTAssertEqual(defaults.integer(forKey: GenerationSpeedPeriodSettings.slotKey), 0)

        defaults.set("7 Days", forKey: GenerationSpeedPeriodSettings.legacyPeriodKey)
        defaults.removeObject(forKey: GenerationSpeedPeriodSettings.slotKey)
        GenerationSpeedPeriodSettings.migrateLegacySlot(defaults)
        XCTAssertEqual(
            GenerationSpeedPeriodSlot(rawValue: defaults.integer(forKey: GenerationSpeedPeriodSettings.slotKey)),
            .last
        )

        var settings = GenerationSpeedPeriodSettings()
        settings[.last] = .init(preset: .custom, customDays: 5_000)
        XCTAssertEqual(settings[.last].customDays, GenerationSpeedPeriodSettings.maxDays)
        XCTAssertEqual(settings.historyDays, GenerationSpeedPeriodSettings.maxDays)
        settings.save(defaults)
        XCTAssertEqual(GenerationSpeedPeriodSettings.load(defaults), settings)

        // A decoded (or externally edited) value is clamped when read, not just when set.
        let decodedWide = GenerationSpeedPeriodSettings(
            first: .init(preset: .custom, customDays: 5_000),
            middle: .init(preset: .yesterday),
            last: .init(preset: .week)
        )
        // The stored field stays untouched: it is the read that clamps, not decoding.
        XCTAssertEqual(decodedWide.first.customDays, 5_000)
        XCTAssertEqual(decodedWide[.first].customDays, GenerationSpeedPeriodSettings.maxDays)
        XCTAssertEqual(decodedWide.historyDays, GenerationSpeedPeriodSettings.maxDays)
    }

    func testPeriodDragHitTestingMatchesThePaintedTrack() {
        let size = CGSize(width: 300, height: 28)
        let geometry = PeriodSegmentedControl<GenerationSpeedPeriod>.self
        XCTAssertEqual(geometry.visualIndex(at: CGPoint(x: 0, y: 10), in: size, inset: 3, count: 3), 0)
        XCTAssertEqual(geometry.visualIndex(at: CGPoint(x: 150, y: 10), in: size, inset: 3, count: 3), 1)
        XCTAssertEqual(geometry.visualIndex(at: CGPoint(x: 300, y: 30), in: size, inset: 3, count: 3), 2)
        XCTAssertNil(geometry.visualIndex(at: CGPoint(x: 301, y: 10), in: size, inset: 3, count: 3))
        XCTAssertNil(geometry.visualIndex(at: CGPoint(x: 200, y: 50), in: size, inset: 3, count: 3))
    }

    func testZCodeSamplesRequireCompletedTimingAndIntegerCounts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("db.sqlite").path
        let sqlite = SQLiteCLIAccessor()
        try sqlite.execute(path: path, sql: """
        CREATE TABLE model_usage(status TEXT, completed_at, first_token_at, model_id, output_tokens);
        """)
        func row(_ completed: Int64, _ first: Any, _ model: Any, _ output: Any, _ status: String = "completed") -> String {
            let firstSQL = first is Int64 ? "\(first)" : "NULL"
            let modelSQL = model is String ? "'\(model)'" : "NULL"
            let outputSQL = output is String ? "'\(output)'" : "\(output)"
            return "INSERT INTO model_usage VALUES('\(status)', \(completed), \(firstSQL), \(modelSQL), \(outputSQL));"
        }
        try sqlite.execute(path: path, sql: [
            row(1_795_262_400_000, Int64(1_795_262_398_000), "m|name", Int64(100)),
            row(1_795_262_400_000, Int64(1_795_262_398_000), "m|name", Int64(100), "error"),
            row(1_795_262_400_000, "nil", "m|name", Int64(100)),
            row(1_795_262_400_000, Int64(1_795_262_401_000), "m|name", Int64(100)),
            row(1_700_000_000_000, Int64(1_700_000_998_000), "m|name", Int64(100)),
            row(1_795_262_400_000, Int64(1_795_262_398_000), "m|name", "100")
        ].joined(separator: "\n"))
        let emptyHome = directory.appendingPathComponent("empty-home", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyHome, withIntermediateDirectories: true)
        let scan = try await GenerationSpeedScanner(zcodePath: path, home: emptyHome, includePoints: true)
            .scan(now: Date(timeIntervalSince1970: 1_795_262_400), calendar: calendar)
        XCTAssertEqual(scan.zcode.today.samples, 1)
        XCTAssertEqual(scan.zcode.today.tokens, 100)
        XCTAssertEqual(scan.zcode.today.seconds, 2)
        XCTAssertEqual(scan.zcode.today.rate, 50)
        let models = scan.zcode.models(for: .today)
        XCTAssertEqual(models.map(\.name), ["m|name"])
        XCTAssertEqual(models.first?.totals.rate, 50)
        XCTAssertEqual(scan.zcode.points?.first?.totals.rate, 50)
        XCTAssertEqual(scan.zcode.pointModels, ["m|name"])
        XCTAssertNil(scan.zcode.yesterday.rate)
        XCTAssertNil(scan.antigravity.week.rate)
    }

    func testPackedLargeTokenCountsAgreeAcrossFixedAndCustomPeriods() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("genspeed-wide-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let path = home.appendingPathComponent("db.sqlite").path
        let end = Int64(now.timeIntervalSince1970 * 1000)
        let output = Int64(UInt32.max) + 5
        try SQLiteCLIAccessor().execute(path: path, sql: """
        CREATE TABLE model_usage(status TEXT, completed_at, first_token_at, model_id, output_tokens);
        INSERT INTO model_usage VALUES('completed', \(end), \(end - 2000), 'model', \(output));
        """)
        let report = try await GenerationSpeedScanner(
            zcodePath: path, home: home, enabledSources: ["zcode"], includePoints: true
        ).scan(now: now, calendar: calendar)
        let reading = report.zcode
        XCTAssertEqual(reading.points?.first?.outputTokens, output)
        let fixed = GenerationSpeedAnalytics(reading: reading, period: .today, now: now, calendar: calendar)
        let custom = GenerationSpeedAnalytics(
            reading: reading, selection: .init(preset: .custom, customDays: 2), now: now, calendar: calendar
        )
        XCTAssertEqual(fixed.totals.tokens, Double(output))
        XCTAssertEqual(fixed.totals, custom.totals)
        XCTAssertEqual(fixed.models.first?.totals, custom.models.first?.totals)
        XCTAssertEqual(fixed.models.first?.typicalRate, Double(output) / 2)
        XCTAssertEqual(custom.models.first?.typicalRate, fixed.models.first?.typicalRate)
    }

    func testSpeedDetailsCalculateMedianCurveAndPreviousPeriod() throws {
        let today = Int64(calendar.startOfDay(for: now).timeIntervalSince1970 * 1000)
        let pastPoints = (1...3).map {
            GenerationSpeedReading.Point(finishedMs: today - Int64($0) * 1_000, durationMs: 1_000, outputTokens: 20, model: 0)
        }
        let recentPoints = (1...5).map {
            GenerationSpeedReading.Point(finishedMs: today + Int64($0) * 1_000, durationMs: 1_000,
                                         outputTokens: Int64(20 * $0), model: 0)
        }
        let reading = GenerationSpeedReading(
            today: .init(tokens: 300, seconds: 5, samples: 5), yesterday: .init(tokens: 60, seconds: 3, samples: 3),
            models: .init(today: ["model": .init(tokens: 300, seconds: 5, samples: 5)],
                          yesterday: ["model": .init(tokens: 60, seconds: 3, samples: 3)]),
            points: pastPoints + recentPoints, pointModels: ["model"]
        )
        let analytics = GenerationSpeedAnalytics(reading: reading, period: .today, now: now, calendar: calendar)
        XCTAssertEqual(analytics.medianRate, 60)
        XCTAssertEqual(analytics.models.first?.medianRate, 60)
        XCTAssertEqual(analytics.models.first?.change, 2)
        XCTAssertEqual(analytics.previousRate, 20)
        XCTAssertEqual(analytics.change, 2)
        XCTAssertEqual(analytics.models.first?.curve.samples.first?.speed, 60)
    }

    func testEstimatedWritingSpeedLeadsAndCountsRepliesByTheirOutput() throws {
        let today = Int64(calendar.startOfDay(for: now).timeIntervalSince1970 * 1000)
        // Three short replies that were mostly waiting, one long one, and yesterday's three.
        let points: [GenerationSpeedReading.Point] = (1...3).map {
            .init(finishedMs: today + Int64($0), durationMs: 2_500, outputTokens: 20, model: 0, writingMs: 400)
        } + [
            .init(finishedMs: today + 4, durationMs: 7_000, outputTokens: 1_000, model: 0, writingMs: 5_000),
            .init(finishedMs: today + 5, durationMs: 2_000, outputTokens: 100, model: 1)
        ] + (1...3).map {
            .init(finishedMs: today - Int64($0), durationMs: 4_000, outputTokens: 200, model: 0, writingMs: 2_000)
        }
        let reading = GenerationSpeedReading(
            today: .init(tokens: 1_160, seconds: 16.5, samples: 5),
            yesterday: .init(tokens: 600, seconds: 12, samples: 3),
            models: .init(today: ["m": .init(tokens: 1_060, seconds: 14.5, samples: 4),
                                  "few": .init(tokens: 100, seconds: 2, samples: 1)],
                          yesterday: ["m": .init(tokens: 600, seconds: 12, samples: 3)]),
            writing: ["m": .init(tokensPerSecond: 200, startSeconds: 2, calls: 90)],
            points: points, pointModels: ["m", "few"]
        )
        let models = GenerationSpeedAnalytics(reading: reading, period: .today, now: now, calendar: calendar).models
        let model = try XCTUnwrap(models.first)
        XCTAssertTrue(model.isEstimated)
        XCTAssertEqual(model.value(.speed), 200)
        XCTAssertEqual(model.value(.responseTime), 3.625, "the whole reply, waiting included")
        XCTAssertEqual(model.curve.samples.first?.speed, 200, "the line shares the headline's measure")
        XCTAssertEqual(try XCTUnwrap(model.change), 1_060 / 6.2 / 100 - 1, accuracy: 0.0001)
        XCTAssertEqual(models.last?.isEstimated, false)
        XCTAssertEqual(models.last?.value(.speed), 50)
    }

    func testCardShowsOneModelAtATimeStartingWithTheMostUsedNamedOne() {
        let today = Int64(calendar.startOfDay(for: now).timeIntervalSince1970 * 1000)
        // Six unnamed replies at 10 tokens/s, five "main" at 60, four "side" at 20.
        let groups: [(count: Int, tokens: Int64)] = [(6, 10), (5, 60), (4, 20)]
        let points = groups.enumerated().flatMap { index, group in
            (1...group.count).map {
                GenerationSpeedReading.Point(finishedMs: today + Int64($0) * 1_000, durationMs: 1_000,
                                             outputTokens: group.tokens, model: index)
            }
        }
        let analytics = GenerationSpeedAnalytics(
            reading: .init(points: points, pointModels: ["", "main", "side"]),
            selection: .init(preset: .month), now: now, calendar: calendar
        )
        XCTAssertEqual(analytics.models.map(\.id), ["main", "side", ""])

        XCTAssertEqual(analytics.model(picked: nil)?.id, "main")
        XCTAssertEqual(analytics.model(picked: nil)?.value(.speed), 60)
        XCTAssertEqual(analytics.model(picked: "side")?.value(.speed), 20)
        XCTAssertEqual(analytics.model(picked: "side")?.curve.samples.compactMap(\.speed).max(), 20)
        XCTAssertEqual(analytics.model(picked: "")?.value(.speed), 10)
        // A picked model without replies in the period falls back to the default.
        XCTAssertEqual(analytics.model(picked: "gone")?.id, "main")

        let unnamed = GenerationSpeedAnalytics(
            reading: .init(points: Array(points.prefix(6)), pointModels: [""]),
            selection: .init(preset: .month), now: now, calendar: calendar
        )
        XCTAssertEqual(unnamed.model(picked: nil)?.id, "")
    }

    func testModelComparisonsDoNotUseOtherModelsInTheProvider() throws {
        let today = ["model-a": GenerationSpeedTotals(tokens: 1_200, seconds: 12, samples: 4),
                     "model-b": GenerationSpeedTotals(tokens: 600, seconds: 12, samples: 4)]
        let reading = GenerationSpeedReading(
            today: .init(tokens: 1_800, seconds: 24, samples: 8),
            yesterday: .init(tokens: 1_200, seconds: 20, samples: 8),
            models: .init(today: today, yesterday: ["model-a": .init(tokens: 300, seconds: 6, samples: 4),
                                                       "model-c": .init(tokens: 900, seconds: 14, samples: 4)])
        ).withModelDisplayNames { _ in "Shared Display Label" }
        let analytics = GenerationSpeedAnalytics(reading: reading, period: .today, now: now, calendar: calendar)
        XCTAssertEqual(analytics.models.first(where: { $0.id == "model-a" })?.change, 1)
        XCTAssertNil(analytics.models.first(where: { $0.id == "model-b" })?.change)
        XCTAssertEqual(analytics.previousRate, 60)
        XCTAssertEqual(analytics.models.map(\.name), ["Shared Display Label", "Shared Display Label"])
    }

    func testAntigravityRequiresExplicitTimingAndDeduplicatesCopies() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("genspeed-ag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let endMs = Int64(now.timeIntervalSince1970 * 1000)
        let roots = [".gemini/antigravity/conversations", ".config/antigravity/conversations"]
        for (rootIndex, root) in roots.enumerated() {
            let dir = home.appendingPathComponent(root, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let db = dir.appendingPathComponent("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.db").path
            try createConversation(at: db)
            // Same response recorded in both roots: counts once.
            try insertResponse(at: db, idx: 1, startMs: endMs - 60_000, endOffset: 10_000,
                               output: 200, responseId: "shared-1", status: 3)
            // Missing field 7 (finished_generating_at): no explicit end, must not qualify.
            try insertResponse(at: db, idx: 2, startMs: endMs - 60_000, endOffset: nil,
                               output: 200, responseId: "no-end-\(rootIndex)", status: 3)
        }
        let scan = try await GenerationSpeedScanner(
            zcodePath: home.appendingPathComponent("missing-zcode.db").path,
            home: home
        ).scan(now: now, calendar: calendar)
        XCTAssertNil(scan.antigravity.issue)
        XCTAssertEqual(scan.antigravity.today.samples, 1)
        XCTAssertEqual(scan.antigravity.week.seconds, 10)
        XCTAssertEqual(scan.antigravity.week.tokens, 200)
    }

    func testIdenticalModelNamesKeepIndependentRatesForEveryProvider() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let finish = Int64(now.timeIntervalSince1970 * 1000)
        let start = finish - 2_000
        let iso = ISO8601DateFormatter()
        let started = iso.string(from: Date(timeIntervalSince1970: Double(start) / 1000))
        let completed = iso.string(from: now)
        let model = "shared-model"

        try writeEvents([
            ["type": "api-request", "timestamp": started],
            ["type": "assistant", "timestamp": completed, "requestId": "request", "message": [
                "model": model, "stop_reason": "end_turn", "usage": ["output_tokens": 60]
            ]]
        ], to: home.appendingPathComponent(".claude/projects/p/claude.jsonl"))
        try writeEvents([
            ["type": "event_msg", "payload": ["type": "task_started"]],
            ["type": "turn_context", "payload": ["turn_id": "turn", "model": "requested-model"]],
            ["type": "event_msg", "payload": ["type": "item_completed", "thread_id": "thread",
                    "turn_id": "turn", "started_at_ms": start, "completed_at_ms": finish,
                    "item": ["type": "Reasoning", "id": "reason"]]],
            ["type": "response_item", "payload": ["type": "reasoning", "id": "reason"]],
            ["type": "token_usage_record", "timestamp": completed, "payload": [
                "turn_id": "turn", "thread_id": "thread", "response_id": "reply",
                "model": model, "usage": ["output_tokens": 80]
            ]]
        ], to: home.appendingPathComponent(".codex/sessions/codex.jsonl"))
        try writeEvents([
            ["type": "message", "timestamp": completed, "message": [
                "role": "assistant", "model": model, "usage": ["output": 140], "stopReason": "stop",
                "timestamp": start, "durationMs": 2_000, "responseId": "pi-reply"
            ]]
        ], to: home.appendingPathComponent(".pi/agent/sessions/project/pi.jsonl"))
        try writeEvents([
            ["schema_version": 1, "record_type": "event", "payload_type": "runtime.session",
             "payload_schema_version": 3, "id": "muse-record", "recorded_at": finish * 1_000,
             "stream": ["kind": "session"],
             "payload": ["source_run_record_id": "muse-response", "event": [
                "kind": "model_completed", "model": model, "duration_ms": 2_000,
                "usage": ["input_tokens": 10_000, "output_tokens": 220]
             ]]]
        ], to: home.appendingPathComponent(".local/share/muse/sessions/p/session.jsonl"))

        let conversations = home.appendingPathComponent(".gemini/antigravity/conversations")
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        let antigravity = conversations.appendingPathComponent("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.db").path
        try createConversation(at: antigravity)
        try insertResponse(at: antigravity, idx: 1, startMs: start, endOffset: 2000,
                           output: 100, responseId: "antigravity", status: 3)
        let chat = SpeedProto.stringField(19, model)
        let generation = SpeedProto.bytesField(1, chat) + SpeedProto.varintField(2, 1)
        try sqlite(antigravity, """
            INSERT INTO gen_metadata (idx, data, size) VALUES (1, x'\(SpeedProto.hex(generation))', \(generation.count));
            """)

        let freebuffProject = home.appendingPathComponent(".config/freebuff-desktop/projects/p")
        try FileManager.default.createDirectory(at: freebuffProject, withIntermediateDirectories: true)
        try sqlite(freebuffProject.appendingPathComponent("desktop-v2.db").path, """
            CREATE TABLE threads(id TEXT, harness_id TEXT);
            CREATE TABLE auto_run_decision_receipts(id INTEGER, thread_id TEXT, manager_json TEXT, updated_at INTEGER);
            INSERT INTO threads VALUES ('t', 'codebuff');
            INSERT INTO auto_run_decision_receipts VALUES (1, 't', '{"harnessId":"codebuff","model":"\(model)","finishedAt":\(finish),"durationMs":2000,"usage":{"outputTokens":160}}', \(finish));
            """)

        let devin = home.appendingPathComponent(".local/share/devin/cli")
        try FileManager.default.createDirectory(at: devin, withIntermediateDirectories: true)
        try sqlite(devin.appendingPathComponent("sessions.db").path, """
            CREATE TABLE message_nodes(row_id INTEGER PRIMARY KEY, created_at INTEGER, chat_message TEXT);
            INSERT INTO message_nodes VALUES (1, \(finish / 1000),
              '{"role":"assistant","metadata":{"request_id":"devin-reply","created_at":"\(completed)",
                "generation_model":"\(model)","metrics":{"total_time_ms":2000,"output_tokens":200}}}');
            """)

        let factory = home.appendingPathComponent(".factory/logs")
        try FileManager.default.createDirectory(at: factory, withIntermediateDirectories: true)
        let factoryTags = #""tags":{"sessionId":"session","modelId":"\#(model)"}"#
        try """
            [\(started)] INFO: [metrics_log_chat_client_time_to_first_token] | Context: {"value":0.5,\(factoryTags)}
            [\(completed)] INFO: [metrics_log_chat_client_request_duration] | Context: {"value":2.5,\(factoryTags)}
            [\(completed)] INFO: [Agent] Streaming result | Context: {"outputTokens":260,"upstreamResponseId":"factory-reply",\(factoryTags)}
            """.write(to: factory.appendingPathComponent("droid-log-single.log"), atomically: true, encoding: .utf8)

        let opencodeData = home.appendingPathComponent(".local/share/opencode")
        try FileManager.default.createDirectory(at: opencodeData, withIntermediateDirectories: true)
        try sqlite(opencodeData.appendingPathComponent("opencode.db").path, """
            CREATE TABLE session_v2(id TEXT PRIMARY KEY, time_created INTEGER);
            CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER,
                                         time_created INTEGER, time_updated INTEGER, data TEXT);
            INSERT INTO session_v2 VALUES ('s', \(start - 10_000));
            INSERT INTO session_message VALUES ('m', 's', 'assistant', 1, \(start - 1_000), \(finish),
              '{"time":{"created":\(start - 1_000),"firstToken":\(start),"streamed":\(finish)},"model":{"id":"\(model)"},"tokens":{"output":150,"reasoning":30}}');
            """)

        let cursorStore = home.appendingPathComponent(".cursor/projects/p/sdk-agent-store/s")
        try FileManager.default.createDirectory(at: cursorStore, withIntermediateDirectories: true)
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let cursorStart = precise.string(from: Date(timeIntervalSince1970: Double(start) / 1000))
        let cursorFinish = precise.string(from: Date(timeIntervalSince1970: Double(finish) / 1000))
        try sqlite(cursorStore.appendingPathComponent("index.db").path, """
            CREATE TABLE runs(run_id TEXT, agent_id TEXT, model TEXT, usage_json TEXT, started_at TEXT,
                              finished_at TEXT, cancelled_at TEXT, expired_at TEXT, updated_at TEXT);
            INSERT INTO runs VALUES ('run', 'agent', '\(model)', '{"inputTokens":10,"outputTokens":100}',
                                     '\(cursorStart)', '\(cursorFinish)', NULL, NULL, '\(cursorFinish)');
            """)

        let zcode = home.appendingPathComponent("zcode.sqlite").path
        try sqlite(zcode, """
            CREATE TABLE model_usage(status TEXT, completed_at, first_token_at, model_id, output_tokens);
            INSERT INTO model_usage VALUES ('completed', \(finish), \(start), '\(model)', 120);
            INSERT INTO model_usage VALUES ('completed', \(finish - 86_400_000), \(start - 86_400_000), 'yesterday-only', 180);
            """)

        let capy = CapyLocalHistory.inside(home: home)
        try FileManager.default.createDirectory(at: capy.ledger.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sent = Double(start) / 1000 - Date.timeIntervalBetween1970AndReferenceDate
        try Data("""
            {"version":2,"receipts":[
             {"id":"timed","date":\(sent),"model":"\(model)-ads","input":5,"cacheRead":90,"cacheWrite":5,"output":\(120 * (finish - start) / 1000),"durationMs":\(finish - start)},
             {"id":"untimed","date":\(sent),"model":"other","input":5,"cacheRead":0,"cacheWrite":0,"output":7}]}
            """.utf8).write(to: capy.ledger)

        let scanner = GenerationSpeedScanner(zcodePath: zcode, home: home, freebuffCatalogURL: nil)
        let report = try await scanner.scan(now: now, calendar: calendar)
        let warm = try await scanner.scan(now: now, calendar: calendar)
        XCTAssertEqual(warm.antigravity.databases?.cacheHits, 1)
        let expected: [GenerationSpeedSource: Double] = [
            .claude: 30, .codex: 40, .cursor: 50, .antigravity: 50, .freebuff: 80, .muse: 110,
            .opencode: 90, .pi: 70, .zcode: 60, .capy: 120, .devin: 100, .factory: 130,
        ]
        for source in GenerationSpeedSource.allCases {
            let reading = report[source]
            XCTAssertTrue(reading.hasAttributedModels(for: .today))
            XCTAssertEqual(reading.models(for: .today).map(\.name), [model])
            XCTAssertEqual(reading.models(for: .today).first?.totals.rate, expected[source])
            XCTAssertEqual(reading.models(for: .today).first?.totals, reading.today)
            XCTAssertEqual(warm[source].models(for: .today).first?.totals, reading.today)
        }
        XCTAssertEqual(report.zcode.models(for: .yesterday).map(\.name), ["yesterday-only"])
        XCTAssertEqual(report.zcode.models(for: .week).first { $0.name == "yesterday-only" }?.totals.rate, 90)
    }

    func testCustomBundleDecodesAndPublishesCombinedAndSubscriptionModelRates() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = home.appendingPathComponent(".quotabar")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let path = folder.appendingPathComponent("provider-usage.sqlite3").path
        let end = Int64(now.timeIntervalSince1970 * 1000)
        try sqlite(path, """
            CREATE TABLE providers(id TEXT, name TEXT);
            CREATE TABLE subscriptions(provider_id TEXT, id TEXT);
            CREATE TABLE receipts(provider_id TEXT, subscription_id TEXT, response_id TEXT,
                                  model TEXT, first_output_ms INTEGER, finished_ms INTEGER, output_tokens INTEGER);
            INSERT INTO providers VALUES ('lab', 'Claude');
            INSERT INTO subscriptions VALUES ('lab', 'personal'), ('lab', 'team'), ('lab', 'empty');
            INSERT INTO receipts VALUES
                ('lab', 'personal', 'r1', 'm1', \(end - 2_000), \(end), 40),
                ('lab', 'team', 'r1', 'm1', \(end - 4_000), \(end), 200),
                ('lab', 'team', 'r2', 'm2', \(end - 1_000), \(end), 5);
            """)
        let report = try await GenerationSpeedScanner(zcodePath: home.appendingPathComponent("absent.sqlite").path, home: home)
            .scan(now: now, calendar: calendar)
        XCTAssertFalse(report.customUnavailable)
        let sections = GenerationSpeedReport.sections(for: report)
        XCTAssertEqual(sections.filter { $0.title == "Claude" }.map(\.id), [.standard(.claude), .custom("lab")])
        let provider = try XCTUnwrap(report.customProviders.first)
        XCTAssertEqual(provider.reading.models(for: .today).map(\.name), ["m1", "m2"])
        XCTAssertEqual(provider.reading.models(for: .today).map { $0.totals.rate }, [40, 5])
        XCTAssertEqual(provider.subscriptionReadings["team"]?.models(for: .today).first?.totals.rate, 50)
        XCTAssertNil(report.claude.today.rate)

        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: GenerationSpeedDiagnostics.encode(report)) as? [String: Any])
        let custom = try XCTUnwrap((encoded["customProviders"] as? [[String: Any]])?.first)
        XCTAssertEqual(custom["id"] as? String, "lab")
        let subscriptions = try XCTUnwrap(custom["subscriptions"] as? [String: [String: Any]])
        XCTAssertEqual(Set(subscriptions.keys), ["personal", "team", "empty"])
        XCTAssertEqual((subscriptions["empty"]?["today"] as? [String: Any])?["responses"] as? Int, 0)
        let combined = try XCTUnwrap(custom["combined"] as? [String: Any])
        let combinedModels = try XCTUnwrap(combined["models"] as? [String: [[String: Any]]])
        XCTAssertEqual(combinedModels["today"]?.compactMap { $0["model"] as? String }, ["m1", "m2"])
    }

    func testFreebuffReceiptsUseTheCatalogNameWithoutRenamingOtherBundles() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = home.appendingPathComponent(".quotabar")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let legacy = "deepseek/deepseek-v4-flash"
        let catalog = home.appendingPathComponent("models.json")
        let data = try JSONSerialization.data(withJSONObject: [
            "fetchedAt": 0,
            "entries": [[
                "key": "example-model",
                "displayName": "DeepSeek V4.1 Flash Fast",
                "legacyDigests": [FreebuffModelIdentity.legacyDigest(legacy)],
            ]],
        ])
        try data.write(to: catalog)
        let end = Int64(now.timeIntervalSince1970 * 1000)
        try sqlite(folder.appendingPathComponent("provider-usage.sqlite3").path, """
            CREATE TABLE providers(id TEXT, name TEXT);
            CREATE TABLE subscriptions(provider_id TEXT, id TEXT);
            CREATE TABLE receipts(provider_id TEXT, subscription_id TEXT, response_id TEXT,
                                  model TEXT, first_output_ms INTEGER, finished_ms INTEGER, output_tokens INTEGER);
            INSERT INTO providers VALUES ('freebuff-work', 'Hosted'), ('freebuff_box', 'Box'), ('other', 'Other');
            INSERT INTO subscriptions VALUES ('freebuff-work', 'team'), ('freebuff_box', 'team'), ('other', 'team');
            INSERT INTO receipts VALUES
                ('freebuff-work', 'team', 'r1', '\(legacy)', \(end - 2_000), \(end), 160),
                ('freebuff_box', 'team', 'r1', '\(legacy)', \(end - 2_000), \(end), 160),
                ('other', 'team', 'r2', '\(legacy)', \(end - 2_000), \(end), 160);
            """)
        let report = try await GenerationSpeedScanner(
            zcodePath: home.appendingPathComponent("absent.sqlite").path,
            home: home, enabledSources: [], freebuffCatalogURL: catalog
        ).scan(now: now, calendar: calendar)
        let hosted = try XCTUnwrap(report.customProviders.first { $0.provider.id == "freebuff-work" })
        let model = try XCTUnwrap(hosted.reading.models(for: .today).first)
        XCTAssertEqual(model.name, "DeepSeek V4.1 Flash")
        XCTAssertEqual(model.id, legacy)
        XCTAssertEqual(model.totals.rate, 80)
        XCTAssertEqual(hosted.subscriptionReadings["team"]?.models(for: .today).first?.name, model.name)
        XCTAssertEqual(report.customProviders.first { $0.provider.id == "freebuff_box" }?
            .reading.models(for: .today).first?.name, "DeepSeek V4.1 Flash")
        XCTAssertEqual(report.customProviders.first { $0.provider.id == "other" }?
            .reading.models(for: .today).first?.name, "deepseek-v4-flash")
    }

    private func writeEvents(_ events: [[String: Any]], to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var jsonl = Data()
        for event in events {
            jsonl += try JSONSerialization.data(withJSONObject: event)
            jsonl.append(10)
        }
        try jsonl.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    }

    // MARK: - Fixtures (same shapes as the Antigravity corpus tests)

    private func insertResponse(
        at database: String, idx: Int64, startMs: Int64, endOffset: Int64?,
        output: Int64, responseId: String, status: Int64
    ) throws {
        func ts(_ ms: Int64) -> [UInt8] {
            SpeedProto.varintField(1, UInt64(bitPattern: ms / 1000)) + SpeedProto.varintField(2, 0)
        }
        var metadata = SpeedProto.bytesField(1, ts(startMs))                 // created_at
        if let endOffset { metadata += SpeedProto.bytesField(7, ts(startMs + endOffset)) } // finished_generating_at
        var usage = SpeedProto.varintField(2, 1_000)
        usage += SpeedProto.varintField(3, UInt64(output))
        usage += SpeedProto.stringField(11, responseId)
        metadata += SpeedProto.bytesField(9, usage)
        try sqlite(database, "INSERT INTO steps (idx, step_type, status, metadata) VALUES (\(idx), 15, \(status), x'\(SpeedProto.hex(metadata))');")
    }

    private func createConversation(at path: String) throws {
        try? FileManager.default.removeItem(atPath: path)
        try sqlite(path, """
        CREATE TABLE steps (idx integer primary key, step_type integer not null default 0, status integer not null default 0, metadata blob);
        CREATE TABLE gen_metadata (idx integer primary key, data blob, size integer not null default 0);
        CREATE TABLE executor_metadata (idx integer primary key, data blob, size integer not null default 0);
        """)
    }

    private func sqlite(_ path: String, _ sql: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [path, sql]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "fixture sqlite error: \(sql)")
    }
}

/// Minimal protobuf encoder for fixture blobs (varint + length-delimited).
private enum SpeedProto {
    static func varint(_ value: UInt64) -> [UInt8] {
        var bytes: [UInt8] = []
        var value = value
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            bytes.append(byte)
        } while value != 0
        return bytes
    }
    static func key(_ number: Int, wire: UInt8) -> [UInt8] { varint(UInt64(number << 3) | UInt64(wire)) }
    static func varintField(_ number: Int, _ value: UInt64) -> [UInt8] { key(number, wire: 0) + varint(value) }
    static func bytesField(_ number: Int, _ value: [UInt8]) -> [UInt8] {
        key(number, wire: 2) + varint(UInt64(value.count)) + value
    }
    static func stringField(_ number: Int, _ value: String) -> [UInt8] { bytesField(number, Array(value.utf8)) }
    static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
}
