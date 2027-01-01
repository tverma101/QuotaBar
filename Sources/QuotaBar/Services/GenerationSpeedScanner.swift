import Foundation

struct GenerationSpeedScanWindow: Encodable {
    let nowMs: Int64
    let todayMs: Int64
    let yesterdayMs: Int64
    let weekMs: Int64
    /// Start of retained history; the seven-day bucket still ends at `weekMs`.
    let historyMs: Int64

    init(now: Date, calendar: Calendar, historyDays: Int = 7) {
        func milliseconds(_ date: Date) -> Int64 {
            Int64(date.timeIntervalSince1970 * 1000)
        }

        let today = calendar.startOfDay(for: now)
        nowMs = milliseconds(now)
        todayMs = milliseconds(today)
        yesterdayMs = milliseconds(calendar.date(byAdding: .day, value: -1, to: today) ?? today)
        weekMs = milliseconds(calendar.date(byAdding: .day, value: -6, to: today) ?? today)
        let days = max(7, historyDays)
        historyMs = milliseconds(calendar.date(byAdding: .day, value: -(days - 1), to: today) ?? today)
    }
}

/// One reply whose timing Swift already read, for sources the Rust engine doesn't parse itself.
struct GenerationSpeedCall: Encodable, Sendable {
    let finishedMs: Int64
    let durationMs: Int64
    let uncachedInput: Int64
    let cachedInput: Int64
    let output: Int64
    let model: String

    init?(_ receipt: CapyLocalHistory.Receipt, in window: GenerationSpeedScanWindow) {
        guard let duration = receipt.durationMs else { return nil }
        finishedMs = Int64(receipt.date.timeIntervalSince1970 * 1000) + Int64(duration)
        // Match the engine's inclusive completion window before building model names
        // and serializing a year of receipts for a seven-day report.
        guard finishedMs >= min(window.weekMs, window.historyMs), finishedMs <= window.nowMs else { return nil }
        durationMs = Int64(duration)
        uncachedInput = Int64(receipt.input + receipt.cacheWrite)
        cachedInput = Int64(receipt.cacheRead)
        output = Int64(receipt.output)
        model = CapyLocalHistory.displayName(receipt.model)
    }
}

struct GenerationSpeedScanner: Sendable {
    var zcodePath: String = ZAIProvider.zcodeSqlitePath
    var home: URL?
    var codexHomes: [String] = []
    var enabledSources: [String]?
    /// Retained history for the screen's widest configured period; never less than a week.
    var historyDays = 7
    var includePoints = false
    /// Nobody is waiting for the result, so the read keeps to the background CPU allowance.
    var inBackground = false
    var freebuffCatalogURL: URL? = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/QuotaBar/freebuff-model-identities.json")

    func scan(now: Date = Date(), calendar: Calendar = .current) async throws -> GenerationSpeedReport {
        try Task.checkCancellation()
        let window = GenerationSpeedScanWindow(now: now, calendar: calendar, historyDays: historyDays)
        var capyCalls: [GenerationSpeedCall] = []
        var capyIsIncomplete = false
        if enabledSources == nil || enabledSources?.contains("capy") == true {
            let history = home.map(CapyLocalHistory.inside(home:)) ?? CapyLocalHistory()
            (capyCalls, capyIsIncomplete) = try await loadOffMainActor {
                try Task.checkCancellation()
                guard history.hasLocalHistory() else { return ([], false) }
                let (receipts, isIncomplete) = history.receipts(now: now)
                try Task.checkCancellation()
                return (receipts.compactMap { GenerationSpeedCall($0, in: window) }, isIncomplete)
            }
        }
        // Capy's blocking file read may already be running when the task is cancelled.
        // Do not start the engine scan after it returns to a cancelled caller.
        try Task.checkCancellation()
        var historyHomes = codexHomes
        var codexHistoryFailed = false
        if enabledSources == nil || enabledSources?.contains("codex") == true {
            do {
                let sourceHome = home ?? FileManager.default.homeDirectoryForCurrentUser
                historyHomes += try await loadOffMainActor { try CodexHistorySources(home: sourceHome).homes() }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                AppLog.error(.refresh, "Codex-compatible timing locations could not be read: \(error.localizedDescription)")
                codexHistoryFailed = true
            }
        }
        try Task.checkCancellation()
        var report = try await RustEngine.generationSpeedScan(
            zcodePath: zcodePath,
            home: home,
            codexHomes: historyHomes,
            enabledSources: enabledSources,
            capyCalls: capyCalls,
            window: window,
            includePoints: includePoints,
            inBackground: inBackground
        )
        try Task.checkCancellation()
        report.scannedAt = now
        if codexHistoryFailed { report.codex.issue = .unavailable }
        if capyIsIncomplete { report.capy.issue = .unavailable }
        let includesFreebuff = enabledSources == nil || enabledSources?.contains("freebuff") == true
        let freebuffBundles = report.customProviders.indices.filter { index in
            let id = report.customProviders[index].provider.id
            return id == "freebuff" || id.hasPrefix("freebuff-") || id.hasPrefix("freebuff_")
        }
        if includesFreebuff || !freebuffBundles.isEmpty {
            // Both native and custom Freebuff timing can contain legacy IDs. Only the catalog can
            // resolve them, and display names leave the original sample IDs intact.
            let entries = await FreebuffModelCatalog(cacheURL: freebuffCatalogURL).currentOrBundled()
            var identities = FreebuffModelIdentity(entries: entries, pricing: .empty)
            func label(_ model: String) -> String? {
                identities.resolve(model, pricing: .empty).displayName
            }
            if includesFreebuff { report.freebuff = report.freebuff.withModelDisplayNames(label) }
            for index in freebuffBundles {
                var bundle = report.customProviders[index]
                bundle.reading = bundle.reading.withModelDisplayNames(label)
                bundle.subscriptionReadings = bundle.subscriptionReadings.mapValues {
                    $0.withModelDisplayNames(label)
                }
                report.customProviders[index] = bundle
            }
        }
        try Task.checkCancellation()
        return report
    }
}

/// Headless local-only view of the same data the TPS panel renders.
public enum GenerationSpeedDiagnostics {
    @MainActor
    public static func read(defaults: UserDefaults, warmCache: Bool) async throws -> Data {
        let homes = defaults.stringArray(forKey: CodexAccountRegistrationStore.storageKey) ?? []
        let scanner = GenerationSpeedScanner(codexHomes: homes)
        let now = Date()
        if warmCache {
            _ = try await scanner.scan(now: now)
        }
        let providers = ProviderCatalog.make(defaults: defaults).map(\.provider)
        return try encode(await scanner.scan(now: now), providers: providers)
    }

    static func encode(_ report: GenerationSpeedReport, providers: [Provider] = []) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Report(report: report, providers: providers))
    }

    private struct Report: Encodable {
        let report: GenerationSpeedReport
        let providers: [Provider]

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: ReportKey.self)
            for source in GenerationSpeedSource.allCases {
                try container.encode(ProviderReading(report[source]), forKey: ReportKey(stringValue: source.rawValue))
            }
            if !report.customProviders.isEmpty {
                try container.encode(report.customProviders.map(CustomReading.init), forKey: ReportKey(stringValue: "customProviders"))
            }
            if report.customUnavailable {
                try container.encode(true, forKey: ReportKey(stringValue: "customUnavailable"))
            }
            if !providers.isEmpty {
                let catalog = providers.map { GenerationSpeedReport.Coverage(provider: $0, report: report) }
                let coverage = Dictionary(catalog.map { ($0.id, ProviderCoverage($0)) }, uniquingKeysWith: { first, _ in first })
                try container.encode(coverage, forKey: ReportKey(stringValue: "providerCoverage"))
            }
        }
    }

    private struct ProviderCoverage: Encodable {
        let nativeSource: String?
        let receiptTargetID: String
        let receiptProviderID: String?
        let status: String

        init(_ coverage: GenerationSpeedReport.Coverage) {
            nativeSource = coverage.source?.rawValue
            receiptTargetID = coverage.id
            receiptProviderID = coverage.receipts?.provider.id
            let readings = coverage.sections.compactMap(\.reading)
            if readings.contains(where: \.hasAnySamples) {
                status = "measured"
            } else if readings.contains(where: { $0.issue == .unavailable }) {
                status = "couldNotReadTiming"
            } else if readings.contains(where: { $0.issue == nil }) {
                status = "noTimedResponses"
            } else {
                status = "timingUnavailable"
            }
        }
    }

    private struct ReportKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    private struct CustomReading: Encodable {
        let id: String
        let name: String
        let combined: ProviderReading
        let subscriptions: [String: ProviderReading]

        init(_ custom: GenerationSpeedReport.CustomProvider) {
            id = custom.provider.id
            name = custom.provider.name
            combined = ProviderReading(custom.reading)
            subscriptions = Dictionary(uniqueKeysWithValues: custom.provider.subscriptions.map {
                ($0, ProviderReading(custom.subscriptionReadings[$0] ?? GenerationSpeedReading()))
            })
        }
    }

    private struct ProviderReading: Encodable {
        let today: Measurement
        let yesterday: Measurement
        let sevenDays: Measurement
        let issue: GenerationSpeedReading.Issue?
        let models: ModelReadings
        let transcriptFiles: GenerationSpeedReading.TranscriptFiles?
        let databaseFiles: GenerationSpeedReading.DatabaseFiles?
        let writingEstimates: [String: GenerationSpeedReading.WritingEstimate]?

        init(_ reading: GenerationSpeedReading) {
            today = Measurement(reading.today)
            yesterday = Measurement(reading.yesterday)
            sevenDays = Measurement(reading.week)
            issue = reading.issue
            models = ModelReadings(reading)
            transcriptFiles = reading.files
            databaseFiles = reading.databases
            writingEstimates = reading.writing?.isEmpty == false ? reading.writing : nil
        }
    }

    private struct ModelReadings: Encodable {
        let today: [ModelMeasurement]
        let yesterday: [ModelMeasurement]
        let sevenDays: [ModelMeasurement]

        init(_ reading: GenerationSpeedReading) {
            today = reading.models(for: .today).map(ModelMeasurement.init)
            yesterday = reading.models(for: .yesterday).map(ModelMeasurement.init)
            sevenDays = reading.models(for: .week).map(ModelMeasurement.init)
        }
    }

    private struct ModelMeasurement: Encodable {
        let model: String?
        let requestedModel: Bool
        let measurement: Measurement

        init(_ row: GenerationSpeedReading.Model) {
            model = row.reportedName
            requestedModel = row.isRequested
            measurement = Measurement(row.totals)
        }
    }

    private struct Measurement: Encodable {
        let outputTokens: Double
        let timedSeconds: Double
        let responses: Int
        let tokensPerSecond: Double?

        init(_ totals: GenerationSpeedTotals) {
            outputTokens = totals.tokens
            timedSeconds = totals.seconds
            responses = totals.samples
            tokensPerSecond = totals.rate
        }
    }
}
