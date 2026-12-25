import XCTest
@testable import QuotaBar

/// A provider completion patches only that provider's widget entries in the derived view state.
/// A full rebuild from the same snapshots must produce the same headers, widgets, and totals.
@MainActor
final class IncrementalDerivedStateTests: XCTestCase {
    @MainActor
    private final class LayoutBox {
        var descriptors: [WidgetDescriptor]

        init(descriptors: [WidgetDescriptor]) {
            self.descriptors = descriptors
        }
    }

    private final class Runtime: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor]
        var snapshot: ProviderSnapshot
        var usesAccountingWorker: Bool { false }

        init(provider: Provider, descriptors: [WidgetDescriptor], snapshot: ProviderSnapshot) {
            self.provider = provider
            self.widgetDescriptors = descriptors
            self.snapshot = snapshot
        }

        func refresh() async -> ProviderSnapshot {
            snapshot
        }
    }

    func testIncrementalProviderRefreshMatchesFullDerivedRebuild() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let alpha = Provider(id: "alpha", displayName: "Alpha", icon: .providerMark("claude"))
        let beta = Provider(id: "beta", displayName: "Beta", icon: .providerMark("claude"))
        let historyDescriptor = UsageHistoryDescriptor(
            scope: .machineLocal,
            estimatedCost: true,
            sourceNote: "From test logs"
        )
        let dayKey = DailyUsageAccumulator.dayKey(from: now, calendar: .current)
        let history = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: dayKey, totalTokens: 120_000, costUSD: 2.5)
            ]),
            modelUsage: ModelUsageSeries(daily: [
                DailyModelUsageEntry(
                    date: dayKey,
                    models: [ModelUsageEntry(model: "test-model", totalTokens: 120_000, costUSD: 2.5)]
                )
            ])
        )
        func descriptors(for provider: Provider) -> [WidgetDescriptor] {
            let trend = WidgetDescriptor.usageTrend(provider: provider).exportingHistory(
                scope: historyDescriptor.scope,
                estimatedCost: historyDescriptor.estimatedCost,
                sourceNote: historyDescriptor.sourceNote
            )
            return [
                WidgetDescriptor.percent(id: provider.id + ".session", provider: provider, title: "Session"),
                trend
            ] + WidgetDescriptor.spendTiles(provider: provider)
        }
        func snapshot(for provider: Provider, used: Double, refreshedAt: Date) -> ProviderSnapshot {
            let local = ProviderSnapshot.make(
                provider: provider,
                plan: "Pro",
                lines: [.progress(
                    label: "Session",
                    used: used,
                    limit: 100,
                    format: .percent,
                    resetsAt: refreshedAt.addingTimeInterval(3600)
                )],
                refreshedAt: refreshedAt,
                usageHistory: history
            )
            return UsageHistorySnapshotRenderer.render(
                local: local,
                history: history,
                descriptor: historyDescriptor,
                now: now,
                combined: false
            )
        }

        let alphaDescriptors = descriptors(for: alpha)
        let betaDescriptors = descriptors(for: beta)
        let allDescriptors = alphaDescriptors + betaDescriptors
        let alphaRuntime = Runtime(
            provider: alpha,
            descriptors: alphaDescriptors,
            snapshot: snapshot(for: alpha, used: 20, refreshedAt: now)
        )
        let betaRuntime = Runtime(
            provider: beta,
            descriptors: betaDescriptors,
            snapshot: snapshot(for: beta, used: 40, refreshedAt: now)
        )
        let suiteName = "OpenUsageTests.IncrementalDerivedState." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let placedBox = LayoutBox(descriptors: allDescriptors)
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [alpha, beta], descriptors: allDescriptors),
            providers: [alphaRuntime, betaRuntime],
            cache: ProviderSnapshotCache(
                userDefaults: defaults,
                storageKey: "snapshots",
                ttl: 600,
                now: { now }
            ),
            defaults: defaults,
            orderedDescriptors: { placedBox.descriptors },
            placedDescriptors: { placedBox.descriptors },
            now: { now },
            isOverSoftMemoryLimit: { false }
        )

        await store.refreshAll(force: true, bypassSnapshotCache: true, bypassFailureBackoff: true)
        assertDerivedStateMatchesResolvers(store, descriptors: allDescriptors)
        let initialWidgets = store.widgetDataByDescriptorID
        let initialHeaders = store.providerHeaderInfo
        let initialTotals = store.totalSpendByPeriod
        store.usageVisibilityDidChange()
        XCTAssertEqual(store.widgetDataByDescriptorID, initialWidgets)
        XCTAssertEqual(store.providerHeaderInfo, initialHeaders)
        XCTAssertEqual(store.totalSpendByPeriod, initialTotals)

        betaRuntime.snapshot = snapshot(for: beta, used: 75, refreshedAt: now.addingTimeInterval(60))
        let outcome = await store.refresh(
            providerID: beta.id,
            force: true,
            bypassSnapshotCache: true,
            bypassFailureBackoff: true
        )
        XCTAssertEqual(outcome, .refreshed)
        for descriptor in alphaDescriptors {
            XCTAssertEqual(
                store.widgetDataByDescriptorID[descriptor.id],
                initialWidgets[descriptor.id],
                "another provider's widget must stay unchanged for " + descriptor.id
            )
        }
        assertDerivedStateMatchesResolvers(store, descriptors: allDescriptors)
        let updatedWidgets = store.widgetDataByDescriptorID
        let updatedHeaders = store.providerHeaderInfo
        let updatedTotals = store.totalSpendByPeriod
        store.usageVisibilityDidChange()
        XCTAssertEqual(store.widgetDataByDescriptorID, updatedWidgets)
        XCTAssertEqual(store.providerHeaderInfo, updatedHeaders)
        XCTAssertEqual(store.totalSpendByPeriod, updatedTotals)
        XCTAssertEqual(store.data(for: betaDescriptors[0]).used, 75)

        // A display-setting change must force a full widget rebuild: alpha is not refreshed, yet
        // its published widget must pick up the new meter style on beta's next publish.
        store.meterStyle = .used
        betaRuntime.snapshot = snapshot(for: beta, used: 55, refreshedAt: now.addingTimeInterval(120))
        _ = await store.refresh(
            providerID: beta.id,
            force: true,
            bypassSnapshotCache: true,
            bypassFailureBackoff: true
        )
        XCTAssertEqual(store.widgetDataByDescriptorID[alphaDescriptors[0].id]?.displayMode, .used)
        assertDerivedStateMatchesResolvers(store, descriptors: allDescriptors)

        // A layout change must also force the full path, removing alpha's unplaced widget even
        // though only beta refreshed.
        let hiddenID = alphaDescriptors[0].id
        placedBox.descriptors = allDescriptors.filter { $0.id != hiddenID }
        betaRuntime.snapshot = snapshot(for: beta, used: 60, refreshedAt: now.addingTimeInterval(180))
        _ = await store.refresh(
            providerID: beta.id,
            force: true,
            bypassSnapshotCache: true,
            bypassFailureBackoff: true
        )
        XCTAssertNil(store.widgetDataByDescriptorID[hiddenID])
        assertDerivedStateMatchesResolvers(store, descriptors: placedBox.descriptors)
    }

    private func assertDerivedStateMatchesResolvers(
        _ store: WidgetDataStore,
        descriptors: [WidgetDescriptor],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for descriptor in descriptors {
            XCTAssertEqual(
                store.widgetDataByDescriptorID[descriptor.id],
                store.data(for: descriptor),
                "widget map diverged for " + descriptor.id,
                file: file,
                line: line
            )
        }
        for providerID in ["alpha", "beta"] {
            XCTAssertEqual(
                store.providerHeaderInfo[providerID],
                store.headerInfo(for: providerID),
                "header map diverged for " + providerID,
                file: file,
                line: line
            )
        }
    }
}
