import XCTest
@testable import QuotaBar

final class UsageHistoryAggregatorTests: XCTestCase {
    func testSyncedHistoryKeepsOnlyExplicitReportedCostsAndMarksMissingEstimateCoverage() throws {
        let day = "2026-07-13"
        let localHistory = ProviderUsageHistory(series: .init(daily: [
            .init(date: day, totalTokens: 100, costUSD: 20,
                  reportedCost: .init(dollars: 5, coveredTokens: 100))
        ]), apiEstimateByDay: [day: 3])
        let peerHistory = ProviderUsageHistory(series: .init(daily: [
            .init(date: day, totalTokens: 100, costUSD: 10)
        ]))
        let merged = UsageHistoryAggregator.merged(
            localSnapshots: ["grok": ProviderSnapshot(providerID: "grok", displayName: "Grok", lines: [], usageHistory: localHistory)],
            peerDocuments: [document(deviceID: "peer", updatedAt: 100, providers: ["grok": peerHistory])],
            descriptors: ["grok": UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")],
            now: localDay(2026, 7, 13)
        )
        let result = try XCTUnwrap(merged["grok"])
        XCTAssertEqual(result.series.daily.first?.reportedCost, .init(dollars: 5, coveredTokens: 100))
        XCTAssertEqual(result.apiEstimateByDay?[day], 3)
        XCTAssertTrue(result.apiEstimateIncompleteDays?.contains(day) == true)
    }

    func testAggregationAddsMachineLocalHistoryAndIgnoresAccountWideHistory() throws {
        let local = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [],
            usageHistory: history(tokens: 100, cost: 1, model: "Opus", unknown: ["unknown-a"])
        )
        let cursor = ProviderSnapshot(
            providerID: "cursor",
            displayName: "Cursor",
            lines: [],
            usageHistory: history(tokens: 9_000, cost: 90, model: "Cursor Model")
        )
        let oldDuplicate = document(
            deviceID: "peer-a",
            updatedAt: 100,
            providers: ["claude": history(tokens: 9_999, cost: 99, model: "Opus")]
        )
        let newestDuplicate = document(
            deviceID: "peer-a",
            updatedAt: 200,
            providers: [
                "claude": history(tokens: 200, cost: 2, model: "opus", unknown: ["unknown-b"]),
                "cursor": history(tokens: 9_000, cost: 90, model: "Cursor Model")
            ]
        )
        let secondPeer = document(
            deviceID: "peer-b",
            updatedAt: 150,
            providers: ["claude": history(tokens: 50, cost: nil, model: "Sonnet", unknown: ["Sonnet"])]
        )

        let merged = UsageHistoryAggregator.merged(
            localSnapshots: ["claude": local, "cursor": cursor],
            peerDocuments: [oldDuplicate, newestDuplicate, secondPeer],
            descriptors: [
                "claude": UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "logs"),
                "cursor": UsageHistoryDescriptor(scope: .accountWide, estimatedCost: true, sourceNote: "export")
            ],
            now: localDay(2026, 7, 13)
        )

        let claude = try XCTUnwrap(merged["claude"])
        XCTAssertEqual(claude.series.daily, [
            DailyUsageEntry(
                date: "2026-07-13",
                totalTokens: 350,
                costUSD: 3,
                costIsComplete: false,
                hasUnexplainedIncompleteCost: false
            )
        ], "known prices remain available while the coverage flag marks the subtotal incomplete")
        XCTAssertEqual(claude.modelUsage?.daily[0].models.map(\.model), ["Opus", "Sonnet"])
        XCTAssertEqual(claude.modelUsage?.daily[0].models.first?.totalTokens, 300)
        XCTAssertEqual(claude.unknownModelsByDay["2026-07-13"], ["Sonnet", "unknown-a", "unknown-b"])
        XCTAssertNil(merged["cursor"], "account-wide Cursor history must never be added across Macs")
    }

    func testFinitePeerCostsThatOverflowMergeKeepSubtotalAndRemainEncodable() throws {
        let local = ProviderSnapshot(
            providerID: "opencode",
            displayName: "OpenCode",
            lines: [],
            usageHistory: history(tokens: 1, cost: 1e308, model: "space-bunny")
        )
        let peer = document(
            deviceID: "peer",
            updatedAt: 200,
            providers: ["opencode": history(tokens: 1, cost: 1e308, model: "space-bunny")]
        )

        let merged = UsageHistoryAggregator.merged(
            localSnapshots: ["opencode": local],
            peerDocuments: [peer],
            descriptors: ["opencode": UsageHistoryDescriptor(
                scope: .machineLocal, estimatedCost: true, sourceNote: "gateway logs"
            )],
            now: localDay(2026, 7, 13)
        )
        let history = try XCTUnwrap(merged["opencode"])
        let day = try XCTUnwrap(history.series.daily.first)
        let model = try XCTUnwrap(history.modelUsage?.daily.first?.models.first)

        XCTAssertEqual(day.totalTokens, 2)
        XCTAssertEqual(day.costUSD, 1e308)
        XCTAssertFalse(day.costIsComplete)
        XCTAssertTrue(day.hasUnexplainedIncompleteCost == false)
        XCTAssertEqual(model.costUSD, 1e308)
        XCTAssertTrue(model.hasIncompleteCost)
        XCTAssertNoThrow(try JSONEncoder().encode(history),
                         "peer history cannot create a non-finite cost in a provider snapshot")
    }

    func testSameModelKeepsKnownSubtotalAcrossMacs() throws {
        let local = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [],
            usageHistory: history(tokens: 100, cost: nil, model: "same-model", unknown: ["same-model"])
        )
        let peer = document(
            deviceID: "peer",
            updatedAt: 200,
            providers: ["claude": history(tokens: 200, cost: 2, model: "same-model")]
        )
        let merged = UsageHistoryAggregator.merged(
            localSnapshots: ["claude": local],
            peerDocuments: [peer],
            descriptors: ["claude": UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")],
            now: localDay(2026, 7, 13)
        )

        let model = try XCTUnwrap(merged["claude"]?.modelUsage?.daily.first?.models.first)
        XCTAssertEqual(model.totalTokens, 300)
        XCTAssertEqual(model.costUSD, 2)
        XCTAssertTrue(model.hasIncompleteCost)
    }

    func testLegacyPartialDayUsesNamedUnknownModelAsExplanation() throws {
        let day = "2026-07-13"
        let legacyJSON = #"{"series":{"daily":[{"date":"2026-07-13","totalTokens":100,"costUSD":1,"costIsComplete":false}]},"modelUsage":{"daily":[{"date":"2026-07-13","models":[{"model":"mystery-model","totalTokens":100,"costUSD":1}]}]},"unknownModelsByDay":{"2026-07-13":["mystery-model"]}}"#
        let legacyHistory = try JSONDecoder().decode(ProviderUsageHistory.self, from: Data(legacyJSON.utf8))
        let local = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [],
            usageHistory: legacyHistory
        )

        let merged = UsageHistoryAggregator.merged(
            localSnapshots: ["claude": local],
            peerDocuments: [],
            descriptors: ["claude": UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")],
            now: localDay(2026, 7, 13)
        )
        let history = try XCTUnwrap(merged["claude"])
        XCTAssertEqual(history.series.daily.first?.hasUnexplainedIncompleteCost, false)
        XCTAssertTrue(try XCTUnwrap(history.modelUsage?.daily.first?.models.first).hasIncompleteCost)

        var lines: [MetricLine] = []
        SpendTileMapper.appendTokenUsage(
            history.series,
            to: &lines,
            now: localDay(2026, 7, 13),
            unknownModelsByDay: history.unknownModelsByDay,
            modelUsage: history.modelUsage
        )
        guard case .values(_, let values, _, _, let unknownModels, _) = try XCTUnwrap(
            lines.first { $0.label == "Today" }
        ) else {
            return XCTFail("the legacy partial spend row should render")
        }
        XCTAssertEqual(values.first(where: { $0.kind == .dollars })?.number, 1)
        XCTAssertEqual(unknownModels, ["mystery-model"])
        XCTAssertEqual(history.series.daily.first?.date, day)
    }

    func testLegacyUnknownModelDoesNotMaskUnreconciledTokenTotal() throws {
        let day = "2026-07-13"
        let legacyJSON = #"{"series":{"daily":[{"date":"2026-07-13","totalTokens":110,"costUSD":1,"costIsComplete":false}]},"modelUsage":{"daily":[{"date":"2026-07-13","models":[{"model":"known-model","totalTokens":90,"costUSD":1},{"model":"mystery-model","totalTokens":10,"costUSD":null}]}]},"unknownModelsByDay":{"2026-07-13":["mystery-model"]}}"#
        let legacyHistory = try JSONDecoder().decode(ProviderUsageHistory.self, from: Data(legacyJSON.utf8))
        let local = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [],
            usageHistory: legacyHistory
        )

        let merged = UsageHistoryAggregator.merged(
            localSnapshots: ["claude": local],
            peerDocuments: [],
            descriptors: ["claude": UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")],
            now: localDay(2026, 7, 13)
        )
        let history = try XCTUnwrap(merged["claude"])
        XCTAssertEqual(history.series.daily.first?.hasUnexplainedIncompleteCost, true)

        var lines: [MetricLine] = []
        SpendTileMapper.appendTokenUsage(
            history.series,
            to: &lines,
            now: localDay(2026, 7, 13),
            unknownModelsByDay: history.unknownModelsByDay,
            modelUsage: history.modelUsage
        )
        guard case .values(_, let values, _, _, let unknownModels, _) = try XCTUnwrap(
            lines.first { $0.label == "Today" }
        ) else {
            return XCTFail("the legacy structural-gap spend row should render")
        }
        XCTAssertEqual(values, [MetricValue(number: 110, kind: .count, label: "tokens")])
        XCTAssertEqual(unknownModels, ["mystery-model"])
        XCTAssertEqual(history.series.daily.first?.date, day)
    }

    func testAggregationExcludesRowsOutsideLifetimeWindow() throws {
        let now = localDay(2026, 7, 13)
        let includedDate = Calendar.current.date(byAdding: .year, value: -10, to: now)!
        let excludedDate = Calendar.current.date(byAdding: .day, value: -1, to: includedDate)!
        XCTAssertTrue(UsageHistoryWindow.lifetimeDayKeys(through: now).contains(DailyUsageAccumulator.dayKey(from: includedDate)))
        XCTAssertFalse(UsageHistoryWindow.lifetimeDayKeys(through: now).contains(DailyUsageAccumulator.dayKey(from: excludedDate)))
        let includedKey = DailyUsageAccumulator.dayKey(from: includedDate)
        let excludedKey = DailyUsageAccumulator.dayKey(from: excludedDate)
        let peerHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-07-13", totalTokens: 10, costUSD: 1),
                DailyUsageEntry(date: includedKey, totalTokens: 20, costUSD: 2),
                DailyUsageEntry(date: excludedKey, totalTokens: 9_000, costUSD: 90)
            ]),
            modelUsage: ModelUsageSeries(daily: [
                DailyModelUsageEntry(date: "2026-07-13", models: [
                    ModelUsageEntry(model: "Current", totalTokens: 10, costUSD: 1)
                ]),
                DailyModelUsageEntry(date: includedKey, models: [
                    ModelUsageEntry(model: "Older detail", totalTokens: 20, costUSD: 2)
                ]),
                DailyModelUsageEntry(date: excludedKey, models: [
                    ModelUsageEntry(model: "Stale", totalTokens: 9_000, costUSD: 90)
                ])
            ]),
            unknownModelsByDay: [
                "2026-07-13": ["current-unknown"],
                includedKey: ["older-unknown"],
                excludedKey: ["stale-unknown"]
            ],
            apiEstimateByDay: ["2026-07-13": 1, includedKey: 2, excludedKey: 90]
        )

        let merged = UsageHistoryAggregator.merged(
            localSnapshots: [:],
            peerDocuments: [document(deviceID: "peer", updatedAt: 100, providers: ["claude": peerHistory])],
            descriptors: [
                "claude": UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")
            ],
            now: now
        )

        let claude = try XCTUnwrap(merged["claude"])
        XCTAssertEqual(claude.series.daily.map(\.date), ["2026-07-13", includedKey])
        XCTAssertEqual(claude.series.daily.reduce(0) { $0 + $1.totalTokens }, 30)
        XCTAssertEqual(claude.modelUsage?.daily.flatMap(\.models).map(\.model), ["Current", "Older detail"])
        XCTAssertEqual(claude.unknownModelsByDay, ["2026-07-13": ["current-unknown"], includedKey: ["older-unknown"]])
        XCTAssertEqual(claude.apiEstimateByDay, ["2026-07-13": 1, includedKey: 2])
        XCTAssertEqual(claude.apiEstimateIncompleteDays, Set(["2026-07-13", includedKey]))
    }

    func testAggregationSaturatesCombinedTokenTotals() throws {
        let local = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [],
            usageHistory: history(tokens: .max, cost: nil, model: "Opus")
        )
        let peer = document(
            deviceID: "peer",
            updatedAt: 100,
            providers: ["claude": history(tokens: 1, cost: nil, model: "Opus")]
        )
        let merged = UsageHistoryAggregator.merged(
            localSnapshots: ["claude": local],
            peerDocuments: [peer],
            descriptors: ["claude": UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")],
            now: localDay(2026, 7, 13)
        )

        XCTAssertEqual(merged["claude"]?.series.daily.first?.totalTokens, .max)
        XCTAssertEqual(merged["claude"]?.modelUsage?.daily.first?.models.first?.totalTokens, .max)
    }

    func testClaudeOrganizationsMatchByIdentityInsteadOfCardID() throws {
        let personalID = "claude"
        let workID = "claude@1234abcd"
        let personal = ProviderSnapshot(
            providerID: personalID,
            displayName: "Claude Personal",
            lines: [],
            usageHistory: history(tokens: 100, cost: 1, model: "Opus")
        )
        let work = ProviderSnapshot(
            providerID: workID,
            displayName: "Claude Work",
            lines: [],
            usageHistory: history(tokens: 200, cost: 2, model: "Sonnet")
        )
        let codex = ProviderSnapshot(
            providerID: "codex",
            displayName: "Codex",
            lines: [],
            usageHistory: history(tokens: 300, cost: 3, model: "GPT")
        )
        var peer = document(
            deviceID: "peer",
            updatedAt: 200,
            providers: [
                "claude": history(tokens: 40, cost: 4, model: "Sonnet"),
                "claude@abcdef12": history(tokens: 30, cost: 3, model: "Opus"),
                "codex": history(tokens: 50, cost: 5, model: "GPT"),
            ]
        )
        peer.schema = UsageHistoryDocument.accountSchema
        peer.identities = ["claude": "USER|WORK", "claude@abcdef12": "user|personal"]
        XCTAssertNoThrow(try peer.validate())

        let descriptor = UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")
        let merged = UsageHistoryAggregator.merged(
            localSnapshots: [personalID: personal, workID: work, "codex": codex],
            peerDocuments: [peer],
            descriptors: [personalID: descriptor, workID: descriptor, "codex": descriptor],
            providerIdentityKeys: [personalID: "user|personal", workID: "user|work", "codex": "different-codex"],
            now: localDay(2026, 7, 13)
        )

        XCTAssertEqual(try XCTUnwrap(merged[personalID]).series.daily.first?.totalTokens, 130)
        XCTAssertEqual(try XCTUnwrap(merged[workID]).series.daily.first?.totalTokens, 240)
        XCTAssertEqual(try XCTUnwrap(merged["codex"]).series.daily.first?.totalTokens, 350)
    }

    func testMismatchedClaudeIdentityNeverFallsBackToMatchingCardID() throws {
        let local = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [],
            usageHistory: history(tokens: 100, cost: 1, model: "Opus")
        )
        var peer = document(
            deviceID: "peer",
            updatedAt: 200,
            providers: ["claude": history(tokens: 900, cost: 9, model: "Opus")]
        )
        peer.identities = ["claude": "user|different"]

        let merged = UsageHistoryAggregator.merged(
            localSnapshots: ["claude": local],
            peerDocuments: [peer],
            descriptors: [
                "claude": UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")
            ],
            providerIdentityKeys: ["claude": "user|personal"],
            now: localDay(2026, 7, 13)
        )

        XCTAssertEqual(try XCTUnwrap(merged["claude"]).series.daily.first?.totalTokens, 100)
    }

    func testLegacyClaudeHistoryMergesOnlyWhenOneOrganizationExists() throws {
        let peer = document(
            deviceID: "peer",
            updatedAt: 200,
            providers: [
                "claude": history(tokens: 90, cost: 9, model: "Opus"),
                "codex": history(tokens: 50, cost: 5, model: "GPT"),
            ]
        )
        let descriptor = UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")

        let single = UsageHistoryAggregator.merged(
            localSnapshots: [:],
            peerDocuments: [peer],
            descriptors: ["claude": descriptor, "codex": descriptor],
            providerIdentityKeys: ["claude": "user|personal"],
            now: localDay(2026, 7, 13)
        )
        XCTAssertEqual(try XCTUnwrap(single["claude"]).series.daily.first?.totalTokens, 90)

        let switched = UsageHistoryAggregator.merged(
            localSnapshots: [:],
            peerDocuments: [peer],
            descriptors: ["claude@1234abcd": descriptor],
            providerIdentityKeys: ["claude@1234abcd": "user|personal"],
            now: localDay(2026, 7, 13)
        )
        XCTAssertEqual(try XCTUnwrap(switched["claude@1234abcd"]).series.daily.first?.totalTokens, 90)

        let multiple = UsageHistoryAggregator.merged(
            localSnapshots: [:],
            peerDocuments: [peer],
            descriptors: ["claude": descriptor, "claude@1234abcd": descriptor, "codex": descriptor],
            providerIdentityKeys: ["claude": "user|personal", "claude@1234abcd": "user|work"],
            now: localDay(2026, 7, 13)
        )
        XCTAssertNil(multiple["claude"])
        XCTAssertNil(multiple["claude@1234abcd"])
        XCTAssertEqual(try XCTUnwrap(multiple["codex"]).series.daily.first?.totalTokens, 50)
    }

    @MainActor
    func testCloudExportUsesLegacySchemaUntilAnOwnedClaudeAccountCardExists() throws {
        let suiteName = "UsageHistoryAggregatorTests.Export.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let personal = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let work = Provider(id: "claude@1234abcd", displayName: "Claude Work", icon: .providerMark("claude"))
        let codex = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
        let providers = [personal, work, codex]
        let descriptors = providers.map {
            WidgetDescriptor.usageTrend(provider: $0)
                .exportingHistory(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")
        }
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        let identities = ["claude": "User|Personal", "claude@1234abcd": "user|work", "codex": "codex-account"]
        for provider in providers {
            cache.store(
                ProviderSnapshot(
                    providerID: provider.id,
                    displayName: provider.displayName,
                    lines: [],
                    usageHistory: history(tokens: 10, cost: 1, model: "model")
                ),
                producedByIdentityKey: identities[provider.id]
            )
        }

        let single = WidgetDataStore(
            registry: WidgetRegistry(providers: [personal, codex], descriptors: descriptors.filter {
                $0.providerID != work.id
            }),
            providers: [], cache: cache, defaults: defaults,
            providerIdentityKeys: identities
        ).localHistoryDocument(deviceID: "this-mac", deviceName: "This Mac")

        XCTAssertEqual(single.schema, UsageHistoryDocument.currentSchema)
        XCTAssertEqual(single.identities, ["claude": "user|personal"])
        XCTAssertNotNil(single.providers["codex"])
        XCTAssertNoThrow(try single.validate())

        let switched = WidgetDataStore(
            registry: WidgetRegistry(providers: [work, codex], descriptors: descriptors.filter {
                $0.providerID != personal.id
            }),
            providers: [], cache: cache, defaults: defaults,
            providerIdentityKeys: identities
        ).localHistoryDocument(deviceID: "this-mac", deviceName: "This Mac")

        XCTAssertEqual(switched.schema, UsageHistoryDocument.currentSchema)
        XCTAssertEqual(switched.identities, ["claude": "user|work"])
        XCTAssertEqual(Set(switched.providers.keys), ["claude", "codex"])
        XCTAssertNoThrow(try switched.validate())

        let multiple = WidgetDataStore(
            registry: WidgetRegistry(providers: providers, descriptors: descriptors),
            providers: [], cache: cache, defaults: defaults,
            providerIdentityKeys: identities
        ).localHistoryDocument(deviceID: "this-mac", deviceName: "This Mac")

        XCTAssertEqual(multiple.schema, UsageHistoryDocument.accountSchema)
        XCTAssertEqual(multiple.identities, ["claude": "user|personal", "claude@1234abcd": "user|work"])
        XCTAssertEqual(Set(multiple.providers.keys), ["claude", "claude@1234abcd", "codex"])
        XCTAssertNoThrow(try multiple.validate())
    }

    @MainActor
    func testCloudExportKeepsLifetimeTotalsAndModelDetails() throws {
        let suiteName = "UsageHistoryAggregatorTests.ExportWindow.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = localDay(2026, 7, 13)
        let oldDate = Calendar.current.date(byAdding: .day, value: -90, to: now)!
        let oldKey = DailyUsageAccumulator.dayKey(from: oldDate)
        let history = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-07-13", totalTokens: 100, costUSD: 1),
                DailyUsageEntry(date: oldKey, totalTokens: 200, costUSD: 2)
            ]),
            modelUsage: ModelUsageSeries(daily: [
                DailyModelUsageEntry(date: "2026-07-13", models: [
                    ModelUsageEntry(model: "Current", totalTokens: 100, costUSD: 1)
                ]),
                DailyModelUsageEntry(date: oldKey, models: [
                    ModelUsageEntry(model: "Older", totalTokens: 200, costUSD: 2)
                ])
            ]),
            unknownModelsByDay: ["2026-07-13": ["current-unknown"], oldKey: ["old-unknown"]],
            apiEstimateByDay: ["2026-07-13": 1, oldKey: 2]
        )
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let descriptor = WidgetDescriptor.usageTrend(provider: provider)
            .exportingHistory(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        cache.store(ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            lines: [],
            usageHistory: history
        ))
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [provider], descriptors: [descriptor]),
            providers: [],
            cache: cache,
            defaults: defaults,
            now: { now }
        )

        let exported = try XCTUnwrap(store.localHistoryDocument(
            deviceID: "this-mac",
            deviceName: "This Mac",
            updatedAt: now
        ).providers["claude"])

        XCTAssertEqual(exported.series.daily.map(\.date), ["2026-07-13", oldKey])
        XCTAssertEqual(exported.modelUsage?.daily.map(\.date), ["2026-07-13", oldKey])
        XCTAssertEqual(exported.unknownModelsByDay, ["2026-07-13": ["current-unknown"], oldKey: ["old-unknown"]])
        XCTAssertEqual(exported.apiEstimateByDay, ["2026-07-13": 1, oldKey: 2])
    }

    func testRendererReplacesOnlySpendRowsAndKeepsLocalState() throws {
        let local = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            plan: "Max",
            lines: [
                .progress(label: "Session", used: 40, limit: 100, format: .percent),
                .values(label: "Today", values: [MetricValue(number: 1, kind: .dollars)]),
                .badge(label: "Local notice", text: "Keep me", colorHex: "#123456")
            ],
            refreshedAt: Date(timeIntervalSince1970: 500),
            warning: "Local warning"
        )
        let combined = history(tokens: 350, cost: 3, model: "Opus")

        let rendered = UsageHistorySnapshotRenderer.render(
            local: local,
            history: combined,
            descriptor: UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "From logs"),
            now: localDay(2026, 7, 13)
        )

        XCTAssertEqual(rendered.plan, "Max")
        XCTAssertEqual(rendered.warning, "Local warning")
        XCTAssertEqual(rendered.refreshedAt, local.refreshedAt)
        XCTAssertEqual(rendered.line(label: "Session"), local.line(label: "Session"))
        XCTAssertEqual(rendered.line(label: "Local notice"), local.line(label: "Local notice"))
        guard case .values(_, let values, _, _, _, let breakdown) = rendered.line(label: "Today") else {
            return XCTFail("Today should be rebuilt as a values row")
        }
        XCTAssertEqual(values.map(\.number), [3, 350])
        XCTAssertTrue(values.first(where: { $0.kind == .dollars })?.estimated == true,
                      "uniformly estimated providers fall back to their history descriptor")
        XCTAssertEqual(breakdown?.totalTokens, 350)
        XCTAssertEqual(breakdown?.models.map(\.model), ["Opus"])
        XCTAssertTrue(rendered.lines.contains { $0.label == "Usage Trend" })
        XCTAssertEqual(rendered.usageHistory, combined)
    }

    func testRendererRestoresPerDayEstimatedCostMarkers() throws {
        let today = "2026-07-13"
        let yesterday = "2026-07-12"
        let history = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: today, totalTokens: 100, costUSD: 1),
                DailyUsageEntry(date: yesterday, totalTokens: 50, costUSD: 0.5)
            ]),
            estimatedCostDays: [today]
        )
        let local = ProviderSnapshot(providerID: "opencode", displayName: "OpenCode", lines: [])
        let descriptor = UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: false, sourceNote: "From logs")

        let rendered = UsageHistorySnapshotRenderer.render(
            local: local,
            history: history,
            descriptor: descriptor,
            now: localDay(2026, 7, 13)
        )

        guard case .values(_, let todayValues, _, _, _, _) = rendered.line(label: "Today"),
              case .values(_, let yesterdayValues, _, _, _, _) = rendered.line(label: "Yesterday"),
              case .values(_, let monthValues, _, _, _, _) = rendered.line(label: "Last 30 Days") else {
            return XCTFail("rendered spend rows should be available")
        }
        XCTAssertTrue(todayValues.first(where: { $0.kind == .dollars })?.estimated == true)
        XCTAssertFalse(yesterdayValues.first(where: { $0.kind == .dollars })?.estimated == true)
        XCTAssertTrue(monthValues.first(where: { $0.kind == .dollars })?.estimated == true)
    }

    func testLegacyOpenCodeHistoryKeepsUnknownEstimateProvenance() throws {
        let day = "2026-07-13"
        let now = localDay(2026, 7, 13)
        let legacyHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [DailyUsageEntry(date: day, totalTokens: 100, costUSD: 1)])
        )
        let local = ProviderSnapshot(
            providerID: "opencode",
            displayName: "OpenCode",
            lines: [],
            usageHistory: legacyHistory
        )
        let descriptor = UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: false, sourceNote: "From logs")

        let renderedLegacy = UsageHistorySnapshotRenderer.render(
            local: local,
            history: legacyHistory,
            descriptor: descriptor,
            now: now,
            combined: false
        )
        guard case .values(_, let legacyValues, _, _, _, _) = renderedLegacy.line(label: "Today") else {
            return XCTFail("legacy history should keep its spend row")
        }
        XCTAssertTrue(legacyValues.first(where: { $0.kind == .dollars })?.estimated == true,
                      "missing legacy provenance must not claim imputed gateway cost is authoritative")

        let mergedLegacy = UsageHistoryAggregator.merged(
            localSnapshots: [:],
            peerDocuments: [document(deviceID: "peer", updatedAt: 200, providers: ["opencode": legacyHistory])],
            descriptors: ["opencode": descriptor],
            now: now
        )
        XCTAssertEqual(mergedLegacy["opencode"]?.estimatedCostDays, [day],
                       "legacy peer history is conservatively marked until its source publishes explicit provenance")

        let knownExactHistory = ProviderUsageHistory(
            series: legacyHistory.series,
            estimatedCostDays: []
        )
        let mergedKnownExact = UsageHistoryAggregator.merged(
            localSnapshots: ["opencode": ProviderSnapshot(
                providerID: "opencode",
                displayName: "OpenCode",
                lines: [],
                usageHistory: knownExactHistory
            )],
            peerDocuments: [],
            descriptors: ["opencode": descriptor],
            now: now
        )
        XCTAssertEqual(mergedKnownExact["opencode"]?.estimatedCostDays, [],
                       "a fresh known-empty set must remain distinct from missing legacy metadata")
    }

    func testPartialOpenCodeDaySurvivesPeerMergeAndSnapshotRender() throws {
        let day = "2026-07-13"
        let now = localDay(2026, 7, 13)
        let localHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: day, totalTokens: 100, costUSD: 1)
            ]),
            partialDays: [day],
            estimatedCostDays: [day]
        )
        let local = ProviderSnapshot(
            providerID: "opencode",
            displayName: "OpenCode",
            lines: [],
            usageHistory: localHistory
        )
        let peer = document(
            deviceID: "peer",
            updatedAt: 200,
            providers: ["opencode": history(tokens: 200, cost: 2, model: "Opus")]
        )
        let descriptor = UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "From logs")

        let merged = UsageHistoryAggregator.merged(
            localSnapshots: ["opencode": local],
            peerDocuments: [peer],
            descriptors: ["opencode": descriptor],
            now: now
        )
        let combined = try XCTUnwrap(merged["opencode"])
        XCTAssertEqual(combined.partialDays, [day])
        XCTAssertEqual(combined.estimatedCostDays, [day])

        let rendered = UsageHistorySnapshotRenderer.render(
            local: local,
            history: combined,
            descriptor: descriptor,
            now: now
        )
        guard case .values(_, let values, _, _, _, _) = rendered.line(label: "Today") else {
            return XCTFail("Today should render after merging histories")
        }
        XCTAssertTrue(values.first(where: { $0.kind == .count })?.estimated == true)
        guard case .chart(_, _, let note) = rendered.line(label: "Usage Trend") else {
            return XCTFail("Usage Trend should render after merging histories")
        }
        XCTAssertTrue(try XCTUnwrap(note).contains("Some days are incomplete"))
    }

    func testPartialMarkerSurvivesBeyondThirtyDayDetailWindow() throws {
        let day = "2026-06-12"
        let now = localDay(2026, 7, 13)
        let local = ProviderSnapshot(
            providerID: "hermes",
            displayName: "Hermes",
            lines: [],
            usageHistory: ProviderUsageHistory(
                series: DailyUsageSeries(daily: [DailyUsageEntry(date: day, totalTokens: 100, costUSD: 1)]),
                partialDays: [day]
            )
        )
        let merged = UsageHistoryAggregator.merged(
            localSnapshots: ["hermes": local],
            peerDocuments: [],
            descriptors: ["hermes": UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: true, sourceNote: "From logs")],
            now: now
        )

        let history = try XCTUnwrap(merged["hermes"])
        XCTAssertEqual(history.series.daily.first?.date, day, "lifetime totals retain the day")
        XCTAssertEqual(history.partialDays, [day], "lifetime totals must retain its active-session marker")
    }

    @MainActor
    func testRenderedSnapshotExposesLifetimePeerHistoryWithoutChangingLocalExport() throws {
        let suiteName = "UsageHistoryAggregatorTests.RenderedPeers.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = localDay(2026, 7, 13)
        let oldDate = Calendar.current.date(byAdding: .day, value: -3_300, to: now)!
        let oldKey = DailyUsageAccumulator.dayKey(from: oldDate)
        let localHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-07-13", totalTokens: 100, costUSD: 1),
                DailyUsageEntry(date: oldKey, totalTokens: 1_000, costUSD: 10)
            ]),
            unknownModelsByDay: [:]
        )
        let peerHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-07-13", totalTokens: 200, costUSD: 2),
                DailyUsageEntry(date: oldKey, totalTokens: 2_000, costUSD: 20)
            ]),
            unknownModelsByDay: [:]
        )
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let descriptor = WidgetDescriptor.usageTrend(provider: provider)
            .exportingHistory(scope: .machineLocal, estimatedCost: true, sourceNote: "logs")
        let registry = WidgetRegistry(providers: [provider], descriptors: [descriptor])
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        cache.store(ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            lines: [],
            usageHistory: localHistory
        ))
        let store = WidgetDataStore(
            registry: registry,
            providers: [],
            cache: cache,
            defaults: defaults,
            now: { now }
        )

        store.setPeerHistoryDocuments(
            [document(deviceID: "peer", updatedAt: 200, providers: ["claude": peerHistory])],
            ownDeviceID: "this-mac"
        )

        XCTAssertEqual(store.snapshots["claude"]?.usageHistory?.series.daily.map(\.totalTokens), [300, 3_000])
        XCTAssertEqual(store.localSnapshots["claude"]?.usageHistory?.series.daily.map(\.totalTokens), [100, 1_000])
    }

    @MainActor
    func testClaudeDashboardHistorySnapshotCombinesOnlyHostAndNestedSources() throws {
        let suiteName = "UsageHistoryAggregatorTests.ClaudeDashboard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = localDay(2026, 7, 13)
        let session: MetricLine = .progress(label: "Session", used: 42, limit: 100, format: .percent)
        let hostHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2026-07-12", totalTokens: 100, costUSD: 1)
        ]))
        let additionalHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2026-07-12", totalTokens: 200, costUSD: 2),
            DailyUsageEntry(date: "2026-07-13", totalTokens: 300, costUSD: 3)
        ]))
        let host = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [session],
            usageHistory: hostHistory
        )
        let additional = ProviderSnapshot(
            providerID: "claude@folder",
            displayName: "Claude Folder",
            lines: [],
            usageHistory: additionalHistory
        )
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [provider], descriptors: []),
            providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots"),
            defaults: defaults,
            now: { now }
        )

        store.snapshots = [host.providerID: host, additional.providerID: additional]
        let combined = try XCTUnwrap(store.combinedDashboardHistorySnapshot(for: .claude, host: host, additionalProviderIDs: [additional.providerID]))

        XCTAssertNotNil(combined.line(label: "Today"))
        XCTAssertEqual(combined.line(label: "Session"), session)
        let tokensByDay = Dictionary(uniqueKeysWithValues: combined.usageHistory?.series.daily.map { ($0.date, $0.totalTokens) } ?? [])
        XCTAssertEqual(tokensByDay["2026-07-13"], 300)
        XCTAssertEqual(tokensByDay["2026-07-12"], 300)
        XCTAssertEqual(host.lines, [session])
        XCTAssertEqual(host.usageHistory, hostHistory)
        XCTAssertEqual(store.snapshots[additional.providerID]?.usageHistory, additionalHistory)

        XCTAssertNil(store.combinedDashboardHistorySnapshot(for: .claude, host: host, additionalProviderIDs: ["claude@empty"]))
    }

    @MainActor
    func testPooledCodexCardIncludesTodaysUsageFromSiblingAccounts() throws {
        let suiteName = "UsageHistoryAggregatorTests.CodexDashboard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = localDay(2026, 7, 13)
        let session = MetricLine.progress(label: "Session", used: 42, limit: 100, format: .percent)
        let provider = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [provider], descriptors: []),
            providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots"),
            defaults: defaults,
            now: { now }
        )
        let host = ProviderSnapshot(
            providerID: provider.id, displayName: provider.displayName, lines: [session],
            usageHistory: .init(series: .init(daily: [.init(date: "2026-07-12", totalTokens: 100, costUSD: 1)]))
        )
        let work = ProviderSnapshot(
            providerID: "codex@work", displayName: "Work", lines: [],
            usageHistory: .init(series: .init(daily: [.init(date: "2026-07-13", totalTokens: 200, costUSD: 2)]))
        )
        let personal = ProviderSnapshot(
            providerID: "codex@personal", displayName: "Personal", lines: [],
            usageHistory: .init(series: .init(daily: [.init(date: "2026-07-13", totalTokens: 300, costUSD: 3)]))
        )
        store.snapshots = [host.providerID: host, work.providerID: work, personal.providerID: personal]

        let combined = try XCTUnwrap(store.combinedDashboardHistorySnapshot(
            for: .codex, host: host, additionalProviderIDs: [work.providerID, personal.providerID]
        ))
        let daily = try XCTUnwrap(combined.usageHistory?.series.daily)
        XCTAssertNotNil(combined.line(label: "Today"))
        let today = try XCTUnwrap(daily.first { $0.date == "2026-07-13" })
        XCTAssertEqual(today.totalTokens, 500)
        XCTAssertEqual(today.costUSD, 5)
        XCTAssertEqual(daily.reduce(0) { $0 + $1.totalTokens }, 600)
        XCTAssertEqual(combined.line(label: "Session"), session)
        XCTAssertEqual(store.snapshots[host.providerID], host)

        let smallerPool = try XCTUnwrap(store.combinedDashboardHistorySnapshot(
            for: .codex, host: host, additionalProviderIDs: [work.providerID]
        ))
        XCTAssertEqual(smallerPool.usageHistory?.series.daily.first { $0.date == "2026-07-13" }?.totalTokens, 200)
    }

    /// The combined Claude card is requested on every dashboard body pass, so unchanged inputs
    /// must reuse the merged snapshot instead of recomputing the lifetime histories — and every
    /// real input change (a source fold, the host snapshot, a source leaving the set, day
    /// rollover) must recompute rather than serve the stale combination.
    @MainActor
    func testClaudeDashboardHistorySnapshotReusesUnchangedInputsAndRecomputesOnChange() throws {
        let suiteName = "UsageHistoryAggregatorTests.ClaudeDashboardCache.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var now = localDay(2026, 7, 13)
        let session: MetricLine = .progress(label: "Session", used: 42, limit: 100, format: .percent)
        let host = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [session],
            usageHistory: ProviderUsageHistory(series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-07-12", totalTokens: 100, costUSD: 1)
            ]))
        )
        func folderSnapshot(tokensOn13th: Int) -> ProviderSnapshot {
            ProviderSnapshot(
                providerID: "claude@folder",
                displayName: "Claude Folder",
                lines: [],
                usageHistory: ProviderUsageHistory(series: DailyUsageSeries(daily: [
                    DailyUsageEntry(date: "2026-07-12", totalTokens: 200, costUSD: 2),
                    DailyUsageEntry(date: "2026-07-13", totalTokens: tokensOn13th, costUSD: 3)
                ]))
            )
        }
        let other = ProviderSnapshot(
            providerID: "claude@other",
            displayName: "Claude Other",
            lines: [],
            usageHistory: ProviderUsageHistory(series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-07-13", totalTokens: 50, costUSD: 0.5)
            ]))
        )
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [provider], descriptors: []),
            providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots"),
            defaults: defaults,
            now: { now }
        )
        func tokensByDay(_ snapshot: ProviderSnapshot?) -> [String: Int] {
            Dictionary(uniqueKeysWithValues: snapshot?.usageHistory?.series.daily.map { ($0.date, $0.totalTokens) } ?? [])
        }
        store.snapshots = [host.providerID: host, "claude@folder": folderSnapshot(tokensOn13th: 300), other.providerID: other]

        let first = try XCTUnwrap(store.combinedDashboardHistorySnapshot(for: .claude, host: host, additionalProviderIDs: ["claude@folder"]))
        XCTAssertEqual(store.combinedDashboardHistoryComputeCountForTesting, 1)
        XCTAssertEqual(tokensByDay(first)["2026-07-13"], 300)

        // Re-renders with identical inputs reuse the merged snapshot.
        let repeated = store.combinedDashboardHistorySnapshot(for: .claude, host: host, additionalProviderIDs: ["claude@folder"])
        XCTAssertEqual(store.combinedDashboardHistoryComputeCountForTesting, 1, "unchanged inputs must not recompute")
        XCTAssertEqual(repeated, first)

        // A source history fold recomputes and shows the new tokens.
        store.snapshots = [host.providerID: host, "claude@folder": folderSnapshot(tokensOn13th: 400), other.providerID: other]
        let refolded = try XCTUnwrap(store.combinedDashboardHistorySnapshot(for: .claude, host: host, additionalProviderIDs: ["claude@folder"]))
        XCTAssertEqual(store.combinedDashboardHistoryComputeCountForTesting, 2)
        XCTAssertEqual(tokensByDay(refolded)["2026-07-13"], 400)

        // A changed host snapshot recomputes even when every history is unchanged.
        let changedSession: MetricLine = .progress(label: "Session", used: 43, limit: 100, format: .percent)
        var changedHost = host
        changedHost.lines = [changedSession]
        let hostChanged = try XCTUnwrap(store.combinedDashboardHistorySnapshot(for: .claude, host: changedHost, additionalProviderIDs: ["claude@folder"]))
        XCTAssertEqual(store.combinedDashboardHistoryComputeCountForTesting, 3)
        XCTAssertEqual(hostChanged.line(label: "Session"), changedSession)
        XCTAssertEqual(tokensByDay(hostChanged)["2026-07-13"], 400)
        _ = store.combinedDashboardHistorySnapshot(for: .claude, host: changedHost, additionalProviderIDs: ["claude@folder"])
        XCTAssertEqual(store.combinedDashboardHistoryComputeCountForTesting, 3)

        // Adding a source to the set recomputes with its history folded in.
        let withOther = try XCTUnwrap(store.combinedDashboardHistorySnapshot(for: .claude, host: changedHost, additionalProviderIDs: ["claude@folder", "claude@other"]))
        XCTAssertEqual(store.combinedDashboardHistoryComputeCountForTesting, 4)
        XCTAssertEqual(tokensByDay(withOther)["2026-07-13"], 450)

        // The source leaving the store (disabled/removed) recomputes without it, even though
        // the requested ID list is unchanged.
        store.snapshots = [host.providerID: host, "claude@folder": folderSnapshot(tokensOn13th: 400)]
        let withoutOther = try XCTUnwrap(store.combinedDashboardHistorySnapshot(for: .claude, host: changedHost, additionalProviderIDs: ["claude@folder", "claude@other"]))
        XCTAssertEqual(store.combinedDashboardHistoryComputeCountForTesting, 5)
        XCTAssertEqual(tokensByDay(withoutOther)["2026-07-13"], 400)

        // Day rollover recomputes against the new day: July 13 becomes Yesterday.
        now = localDay(2026, 7, 14)
        let rolled = try XCTUnwrap(store.combinedDashboardHistorySnapshot(for: .claude, host: changedHost, additionalProviderIDs: ["claude@folder", "claude@other"]))
        XCTAssertEqual(store.combinedDashboardHistoryComputeCountForTesting, 6)
        XCTAssertNil(rolled.line(label: "Today"))
        XCTAssertNotNil(rolled.line(label: "Yesterday"))
        _ = store.combinedDashboardHistorySnapshot(for: .claude, host: changedHost, additionalProviderIDs: ["claude@folder", "claude@other"])
        XCTAssertEqual(store.combinedDashboardHistoryComputeCountForTesting, 6)
    }

    func testGapFillMergePreservesModelVariants() throws {
        let primary = LogUsageScan(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-07-13", totalTokens: 100, costUSD: 0.1)
            ]),
            modelUsage: ModelUsageSeries(daily: [
                DailyModelUsageEntry(date: "2026-07-13", models: [
                    ModelUsageEntry(
                        model: "gpt-5.4",
                        totalTokens: 100,
                        costUSD: 0.1,
                        variants: [ModelUsageVariant(model: "anthropic/openai/gpt-5.4", totalTokens: 100, costUSD: 0.1)]
                    )
                ])
            ]),
            unknownModelsByDay: [:]
        )

        let merged = try XCTUnwrap(DailyUsageAccumulator.mergedPreferringPrimary(primary, fillingGapsFrom: []).scan)
        let model = try XCTUnwrap(merged.modelUsage?.daily.first?.models.first)
        XCTAssertEqual(model.totalTokens, 100)
        XCTAssertEqual(model.variants?.map(\.model), ["anthropic/openai/gpt-5.4"])
    }

    private func history(
        tokens: Int,
        cost: Double?,
        model: String,
        unknown: Set<String> = []
    ) -> ProviderUsageHistory {
        ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-07-13", totalTokens: tokens, costUSD: cost)
            ]),
            modelUsage: ModelUsageSeries(daily: [
                DailyModelUsageEntry(date: "2026-07-13", models: [
                    ModelUsageEntry(model: model, totalTokens: tokens, costUSD: cost)
                ])
            ]),
            unknownModelsByDay: unknown.isEmpty ? [:] : ["2026-07-13": unknown]
        )
    }

    private func document(
        deviceID: String,
        updatedAt: TimeInterval,
        providers: [String: ProviderUsageHistory]
    ) -> UsageHistoryDocument {
        UsageHistoryDocument(
            deviceID: deviceID,
            deviceName: deviceID,
            updatedAt: Date(timeIntervalSince1970: updatedAt),
            providers: providers
        )
    }

    private func localDay(_ year: Int, _ month: Int, _ day: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }
}
