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

    func testUnrelatedRefreshUpdatesSessionExpiriesAndRewindowsSpendAfterTimeZoneChange() async throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        var west = utc
        west.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: -8 * 3600))
        var calendar = utc
        let day = DateComponents(year: 2027, month: 1, day: 10)
        let start = try XCTUnwrap(utc.date(from: day))
        let noon = start.addingTimeInterval(12 * 3600)
        var current = noon
        let stamp = start.addingTimeInterval(3600)
        let expiry = noon.addingTimeInterval(10)
        XCTAssertEqual(DailyUsageAccumulator.dayKey(from: noon, calendar: utc),
                       DailyUsageAccumulator.dayKey(from: noon, calendar: west))
        XCTAssertTrue(utc.isDate(stamp, inSameDayAs: noon))
        XCTAssertFalse(west.isDate(stamp, inSameDayAs: noon))

        let alpha = Provider(id: "alpha", displayName: "Alpha", icon: .providerMark("claude"))
        let beta = Provider(id: "beta", displayName: "Beta", icon: .providerMark("claude"))
        let countdown = WidgetDescriptor.percent(id: "alpha.session", provider: alpha, title: "Session")
            .showingSessionTimersInMenuBar(metricLabel: "Active Sessions")
        let today = try XCTUnwrap(WidgetDescriptor.spendTiles(provider: alpha).first {
            $0.metricLabel == "Today"
        })
        let meter = WidgetDescriptor.percent(id: "beta.session", provider: beta, title: "Session")
        // The cache accepts a history domain only for a provider advertising history export.
        // Without this descriptor, the first cache write strips alpha's history and stamp,
        // and the resolver correctly falls back to its unchanged legacy spend line.
        let trend = WidgetDescriptor.usageTrend(provider: alpha).exportingHistory(
            scope: .machineLocal, estimatedCost: true, sourceNote: "From test logs"
        )
        let session = FreebuffActiveSession(instanceID: "fixture", expiresAt: expiry)
        let alphaRuntime = Runtime(
            provider: alpha,
            descriptors: [countdown, today, trend],
            snapshot: ProviderSnapshot.make(
                provider: alpha,
                plan: "Pro",
                lines: [
                    .progress(label: "Session", used: 20, limit: 100, format: .percent),
                    .values(label: "Active Sessions", values: [], expiriesAt: [expiry]),
                    // A legacy tile is only trustworthy on the local day of its stamp.
                    .values(label: "Today", values: [.init(number: 12, kind: .dollars)])
                ],
                refreshedAt: stamp,
                usageHistory: ProviderUsageHistory(series: DailyUsageSeries(daily: [
                    DailyUsageEntry(date: DailyUsageAccumulator.dayKey(from: noon, calendar: utc),
                                    totalTokens: 120_000, costUSD: 3)
                ])),
                activeSessions: [session]
            )
        )
        func betaSnapshot(used: Double) -> ProviderSnapshot {
            ProviderSnapshot.make(
                provider: beta,
                plan: "Pro",
                lines: [.progress(label: "Session", used: used, limit: 100, format: .percent)],
                refreshedAt: noon.addingTimeInterval(used)
            )
        }
        let betaRuntime = Runtime(provider: beta, descriptors: [meter], snapshot: betaSnapshot(used: 1))
        let descriptors = [countdown, today, trend, meter]
        let suiteName = "QuotaBarTests.IncrementalDerivedState.Clock." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [alpha, beta], descriptors: descriptors),
            providers: [alphaRuntime, betaRuntime],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { noon }),
            defaults: defaults,
            now: { current },
            spendCalendar: { calendar },
            isOverSoftMemoryLimit: { false }
        )
        await store.refreshAll(force: true, bypassSnapshotCache: true, bypassFailureBackoff: true)
        let unchangedAlpha = try XCTUnwrap(store.snapshots[alpha.id])
        let retainedHistory = try XCTUnwrap(unchangedAlpha.usageHistory)
        XCTAssertEqual(retainedHistory.series.daily.map(\.costUSD), [3])
        XCTAssertEqual(unchangedAlpha.historyRefreshedAt, stamp)
        XCTAssertEqual(store.widgetDataByDescriptorID[countdown.id]?.activeSessions, [session])
        XCTAssertEqual(store.widgetDataByDescriptorID[countdown.id]?.traySessionExpiriesAt, [expiry])
        XCTAssertEqual(store.widgetDataByDescriptorID[today.id]?.values.filter { $0.kind == .dollars }.map(\.number), [12])

        // Only beta refreshes; alpha's raw snapshot is unchanged throughout this fixture.
        func refreshBeta(used: Double) async {
            betaRuntime.snapshot = betaSnapshot(used: used)
            let outcome = await store.refresh(providerID: beta.id, force: true, bypassSnapshotCache: true,
                                              bypassFailureBackoff: true)
            XCTAssertEqual(outcome, .refreshed)
            XCTAssertEqual(store.snapshots[alpha.id], unchangedAlpha)
            XCTAssertEqual(store.widgetDataByDescriptorID[meter.id]?.used, used)
        }

        current = noon.addingTimeInterval(20)
        await refreshBeta(used: 2)
        XCTAssertEqual(store.widgetDataByDescriptorID[countdown.id]?.activeSessions, [])
        XCTAssertEqual(store.widgetDataByDescriptorID[countdown.id]?.traySessionExpiriesAt, [])
        assertDerivedStateMatchesResolvers(store, descriptors: descriptors)

        // A same-day clock correction must restore still-live timers, not leave them missing.
        current = noon.addingTimeInterval(5)
        await refreshBeta(used: 3)
        XCTAssertEqual(store.widgetDataByDescriptorID[countdown.id]?.activeSessions, [session])
        XCTAssertEqual(store.widgetDataByDescriptorID[countdown.id]?.traySessionExpiriesAt, [expiry])
        assertDerivedStateMatchesResolvers(store, descriptors: descriptors)

        // No global Calendar or TimeZone mutation. The local day key stays the same, but the
        // saved history stamp is now yesterday, so another provider's spend needs re-windowing.
        calendar = west
        await refreshBeta(used: 4)
        XCTAssertEqual(store.widgetDataByDescriptorID[today.id]?.values.filter { $0.kind == .dollars }.map(\.number), [3])
        assertDerivedStateMatchesResolvers(store, descriptors: descriptors)
        let incremental = store.widgetDataByDescriptorID
        store.usageVisibilityDidChange()
        XCTAssertEqual(store.widgetDataByDescriptorID, incremental)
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
