import XCTest
import SwiftUI
@testable import QuotaBar

@MainActor
final class ModelUsageHoverTests: XCTestCase {
    func testValuesLineCodableRoundTripsModelBreakdown() throws {
        let breakdown = sampleBreakdown()
        let line = MetricLine.values(
            label: "Today",
            values: [MetricValue(number: 3, kind: .dollars), MetricValue(number: 300, kind: .count, label: "tokens")],
            modelBreakdown: breakdown
        )

        let data = try JSONEncoder().encode(line)
        let decoded = try JSONDecoder().decode(MetricLine.self, from: data)

        XCTAssertEqual(decoded, line)
    }

    func testDataStoreResolvesSingleAndMultipleModelBreakdowns() {
        let cases: [(providerID: String, breakdown: ModelUsageBreakdown, models: [String])] = [
            ("claude", sampleBreakdown(), ["alpha", "beta"]),
            ("codex", ModelUsageBreakdown(
                totalTokens: 300, totalCostUSD: 3,
                models: [ModelUsageEntry(model: "gpt-5.5", totalTokens: 300, costUSD: 3)],
                sourceNote: "From Codex test logs"
            ), ["gpt-5.5"])
        ]

        for item in cases {
            let provider = Provider(
                id: item.providerID, displayName: item.providerID.capitalized, icon: .providerMark(item.providerID)
            )
            let descriptor = WidgetDescriptor.spendTiles(provider: provider).first { $0.id == "\(provider.id).today" }!
            let store = WidgetDataStore(
                registry: WidgetRegistry(providers: [provider], descriptors: [descriptor]),
                providers: [],
                defaults: makeDefaults(item.providerID)
            )
            store.snapshots[provider.id] = ProviderSnapshot(
                providerID: provider.id,
                displayName: provider.displayName,
                lines: [.values(
                    label: "Today",
                    values: [
                        MetricValue(number: 3, kind: .dollars, estimated: true),
                        MetricValue(number: 300, kind: .count, label: "tokens")
                    ],
                    modelBreakdown: item.breakdown
                )]
            )

            let data = store.data(for: descriptor)
            XCTAssertTrue(data.hasModelBreakdown, item.providerID)
            XCTAssertEqual(data.modelBreakdown?.models.map(\.model), item.models, item.providerID)
            XCTAssertEqual(data.modelBreakdown?.sourceNote, item.breakdown.sourceNote, item.providerID)
        }
    }

    func testStoreResolvesBreakdownForEverySpendPeriod() {
        let provider = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
        let tiles = WidgetDescriptor.spendTiles(provider: provider)
        let last30 = tiles.first { $0.id == "codex.last30" }!
        let today = tiles.first { $0.id == "codex.today" }!
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [provider], descriptors: tiles),
            providers: [],
            defaults: makeDefaults("breakdown-periods")
        )
        store.snapshots[provider.id] = ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            lines: [.values(
                label: "Last 30 Days",
                values: [
                    MetricValue(number: 3, kind: .dollars),
                    MetricValue(number: 300, kind: .count, label: "tokens")
                ],
                modelBreakdown: sampleBreakdown()
            ), .values(
                label: "Today",
                values: [
                    MetricValue(number: 3, kind: .dollars),
                    MetricValue(number: 300, kind: .count, label: "tokens")
                ],
                modelBreakdown: sampleBreakdown()
            )]
        )

        XCTAssertTrue(store.data(for: last30).hasModelBreakdown)
        XCTAssertTrue(store.data(for: today).hasModelBreakdown)
    }

    func testWholePercentsAlwaysSumToOneHundred() {
        // Independent rounding would print 33 / 33 / 33 = 99; the largest remainder takes the leftover point.
        XCTAssertEqual(ModelUsageDetail.wholePercents([1.0 / 3, 1.0 / 3, 1.0 / 3]), [34, 33, 33])
        // Independent rounding would print 62 + 34 + 5 = 101 (0.045 rounds up); flooring plus
        // remainder distribution keeps the column at exactly 100.
        XCTAssertEqual(ModelUsageDetail.wholePercents([0.62, 0.335, 0.045]), [62, 34, 4])
        XCTAssertEqual(ModelUsageDetail.wholePercents([1.0]), [100])
        XCTAssertEqual(ModelUsageDetail.wholePercents([0, 0]), [0, 0], "an empty period stays all zero")
    }

    /// An upstream overflow can hand the view a non-finite share. `Int(_:)` on that traps inside the
    /// SwiftUI body and kills the app; the column must stay renderable instead.
    func testWholePercentsSurvivesNonFiniteShares() {
        let percents = ModelUsageDetail.wholePercents([.infinity, .nan, 2.0])
        XCTAssertEqual(percents.count, 3)
        XCTAssertEqual(percents.reduce(0, +), 100, "finite shares still complete the column")
        XCTAssertTrue(percents.allSatisfy { (0...100).contains($0) })
        XCTAssertEqual(ModelUsageDetail.wholePercents([.infinity, .nan]), [0, 0])
    }

    func testSharesUseCostWhenEveryModelIsPriced() {
        let models = [
            ModelUsageEntry(model: "alpha", totalTokens: 10, costUSD: 3),
            ModelUsageEntry(model: "beta", totalTokens: 90, costUSD: 1)
        ]

        XCTAssertEqual(ModelUsageDetail.shares(for: models), [0.75, 0.25])
    }

    func testFreebuffScreenshotSharesUseKnownSpendEvenWithOlderUnpricedUsage() {
        let models = [
            ModelUsageEntry(model: "DeepSeek V4.1 Flash", totalTokens: 22_000_000_000, costUSD: 168.45),
            ModelUsageEntry(model: "Older Freebuff Usage", totalTokens: 2_100_000_000, costUSD: nil),
            ModelUsageEntry(model: "Other", totalTokens: 136_300_000, costUSD: 7.76, costIsComplete: false)
        ]

        let shares = ModelUsageDetail.shares(for: models)
        XCTAssertEqual(ModelUsageDetail.wholePercents(shares), [96, 0, 4])
        XCTAssertEqual(models.sorted(by: ModelUsageEntry.ranksBefore).map(\.model),
                       ["DeepSeek V4.1 Flash", "Other", "Older Freebuff Usage"])
        XCTAssertEqual(models.reduce(0) { $0 + $1.totalTokens }, 24_236_300_000)
    }

    func testWithoutPositiveSpendSharesUseMeasuredTokens() {
        let models = [
            ModelUsageEntry(model: "free", totalTokens: 25, costUSD: 0),
            ModelUsageEntry(model: "unpriced", totalTokens: 75, costUSD: nil)
        ]
        XCTAssertEqual(ModelUsageDetail.shares(for: models), [0.25, 0.75])
    }

    func testSpendSharesStillWorkWhenTokenTotalSaturates() {
        let models = [
            ModelUsageEntry(model: "alpha", totalTokens: .max, costUSD: 1e308, tokenCountSaturated: true),
            ModelUsageEntry(model: "beta", totalTokens: 1, costUSD: 1e308)
        ]
        XCTAssertTrue(ModelUsageDetail.sharesAreReliable(for: models, aggregateTokenCountSaturated: true))
        XCTAssertEqual(ModelUsageDetail.shares(for: models, aggregateTokenCountSaturated: true), [0.5, 0.5])
    }

    func testSharesAreZeroWhenThereIsNoCostOrTokenTotal() {
        let models = [
            ModelUsageEntry(model: "alpha", totalTokens: 0, costUSD: nil),
            ModelUsageEntry(model: "beta", totalTokens: 0, costUSD: nil)
        ]

        XCTAssertEqual(ModelUsageDetail.shares(for: models), [0, 0])
    }

    func testSaturatedModelCountsDoNotClaimPreciseShares() {
        let models = [
            ModelUsageEntry(model: "alpha", totalTokens: .max, costUSD: nil, tokenCountSaturated: true),
            ModelUsageEntry(model: "beta", totalTokens: .max, costUSD: nil, tokenCountSaturated: true)
        ]

        XCTAssertFalse(ModelUsageDetail.sharesAreReliable(for: models))
        XCTAssertEqual(ModelUsageDetail.shares(for: models), [0, 0])
        XCTAssertEqual(ModelUsageDetail.wholePercents(ModelUsageDetail.shares(for: models)), [0, 0])
    }

    func testSaturatedPeriodTotalSuppressesSharesWhenEachModelIsIndividuallyExact() {
        let models = [
            ModelUsageEntry(model: "alpha", totalTokens: 6_000_000_000_000_000_000, costUSD: nil),
            ModelUsageEntry(model: "beta", totalTokens: 6_000_000_000_000_000_000, costUSD: nil)
        ]

        XCTAssertFalse(ModelUsageDetail.sharesAreReliable(for: models),
                       "the sum of exact model counts can still overflow Int.max")
        XCTAssertEqual(ModelUsageDetail.shares(for: models), [0, 0])
    }

    func testOtherRowSummaryNamesItsLargestFoldedModel() {
        let other = ModelUsageEntry(model: "Other", totalTokens: 10_500_000_100, costUSD: 0, variants: [
            ModelUsageVariant(model: "small-tail", totalTokens: 100, costUSD: 0),
            ModelUsageVariant(model: "space-bunny-free", totalTokens: 10_500_000_000, costUSD: 0)
        ])

        XCTAssertEqual(ModelUsageDetail.otherContributors(for: other).map(\.model), ["space-bunny-free", "small-tail"])
        XCTAssertTrue(ModelUsageDetail.otherContributors(for: ModelUsageEntry(
            model: "space-bunny-free", totalTokens: 10, costUSD: 0
        )).isEmpty)
    }

    func testOtherContributorsIncludeEveryKnownModelAndUnidentifiedUsageWithoutInventingModelCount() {
        let names = ["GPT-6.1 Terra", "Older Freebuff Usage", "Claude Haiku 5.5", "GLM 5.3 Flash",
                     "Muse Spark 1.3", "MiMo v2.6 Flash", "upstage/solar-pro4", "Unattributed"]
        let variants = names.enumerated().map { index, name in
            ModelUsageVariant(model: name, totalTokens: 100 - index, costUSD: index == 1 ? nil : 1)
        }
        let other = ModelUsageEntry(model: "Other", totalTokens: 772, costUSD: 7, variants: variants,
                                    costIsComplete: false)
        let contributors = ModelUsageDetail.otherContributors(for: other)
        XCTAssertEqual(contributors, variants.filter { $0.costUSD != nil } + [variants[1]])
        XCTAssertNil(contributors.last?.costUSD)
        XCTAssertTrue(contributors.last?.hasIncompleteCost == true)
    }

    func testOtherContributorDetailsRenderInABoundedNativePopover() throws {
        let variants = ["GPT-6.1 Terra", "Older Freebuff Usage", "Claude Haiku 5.5", "GLM 5.3 Flash",
                        "Muse Spark 1.3", "MiMo v2.6 Flash", "upstage/solar-pro4"].map {
            ModelUsageVariant(model: $0, totalTokens: 1_000_000, costUSD: $0 == "Older Freebuff Usage" ? nil : 1)
        }
        let breakdown = ModelUsageBreakdown(totalTokens: 100_000_000, totalCostUSD: 90, models: [
            .init(model: "DeepSeek V4.1 Flash", totalTokens: 93_000_000, costUSD: 84),
            .init(model: "Other", totalTokens: 7_000_000, costUSD: 6, variants: variants, costIsComplete: false)
        ], sourceNote: "Measured usage; dollars are public API estimates.")
        let renderer = ImageRenderer(content: ModelUsageDetail(title: "Last 30 Days", breakdown: breakdown,
            onHoverChange: { _ in }).environment(\.colorScheme, .dark))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 560)
        XCTAssertLessThan(image.height, 1_200, "large contributor lists scroll instead of growing beyond the display")
        if let path = ProcessInfo.processInfo.environment["QUOTABAR_MODEL_DETAIL_RENDER_PATH"] {
            let bitmap = NSBitmapImageRep(cgImage: image)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
    }

    func testHoverPopoverStateOpensThenClosesAroundBothRegions() async {
        let state = HoverPopoverState(revealDelay: .milliseconds(1), hideGrace: .milliseconds(1))
        XCTAssertFalse(state.isPresented)

        state.inlineHover(true)
        await waitUntil({ state.isPresented }, "opens after the reveal dwell while the row is hovered")

        state.inlineHover(false)
        state.detailHover(true)
        try? await Task.sleep(for: .milliseconds(15))
        XCTAssertTrue(state.isPresented, "stays open while the cursor is inside the popover")

        state.detailHover(false)
        await waitUntil({ !state.isPresented }, "closes once the cursor has left both the row and the popover")
    }

    func testHoverPopoverStateQuickPassDoesNotOpen() async {
        let state = HoverPopoverState(revealDelay: .milliseconds(20), hideGrace: .milliseconds(1))
        state.inlineHover(true)
        state.inlineHover(false)
        try? await Task.sleep(for: .milliseconds(35))
        XCTAssertFalse(state.isPresented, "a quick pass over the row never opens the popover")
    }

    func testMomentumCancelsHoverRevealsButLeavesPinnedPopoverOpen() async {
        let pinned = HoverPopoverState()
        pinned.presentForTap()
        pinned.setPinned(true)

        let hovered = HoverPopoverState(revealDelay: .milliseconds(1))
        hovered.inlineHover(true)
        XCTAssertTrue(hovered.overInline)

        HoverPopoverState.setScrolling(true)
        defer { HoverPopoverState.setScrolling(false) }
        XCTAssertFalse(hovered.overInline)
        for _ in 0..<96 { hovered.inlineHover(true) }
        try? await Task.sleep(for: .milliseconds(15))
        XCTAssertFalse(hovered.overInline)
        XCTAssertFalse(hovered.isPresented)
        XCTAssertTrue(pinned.isPresented)

        HoverPopoverState.setScrolling(false)
        hovered.inlineHover(true)
        await waitUntil({ hovered.isPresented }, "hover resumes when scrolling ends")
    }

    func testHoverPopoverStateDismissForcesClosed() async {
        let state = HoverPopoverState(revealDelay: .milliseconds(1), hideGrace: .milliseconds(1))
        state.inlineHover(true)
        await waitUntil({ state.isPresented }, "opens after the reveal dwell")

        state.dismiss()
        XCTAssertFalse(state.isPresented, "teardown closes it immediately")
    }

    func testHoverPopoverStateTapOpensWithoutWaitingForTheDwell() {
        // A reveal delay far beyond the test's life: only the tap's immediate path can open it.
        let state = HoverPopoverState(revealDelay: .seconds(60), hideGrace: .milliseconds(1))
        XCTAssertFalse(state.isPresented)

        state.presentForTap()
        XCTAssertTrue(state.isPresented, "a tap presents on the spot — a deliberate tap must not outwait the 400 ms dwell")
        XCTAssertTrue(state.overInline, "tap-present lights the value highlight like a hover-present does")
    }

    func testHoverPopoverStateSecondTapKeepsItPresented() {
        let state = HoverPopoverState(revealDelay: .milliseconds(1), hideGrace: .milliseconds(1))
        state.presentForTap()
        XCTAssertTrue(state.isPresented)

        state.presentForTap()
        XCTAssertTrue(state.isPresented, "a tap only opens — the popover must not vanish under the tap meant to keep it")
        XCTAssertTrue(state.overInline, "the value highlight stays lit while the popover is up")
    }

    func testHoverPopoverStateTapBeatsPendingHoverDwell() {
        let state = HoverPopoverState(revealDelay: .seconds(60), hideGrace: .milliseconds(1))
        // The cursor is already hovering, so a reveal is scheduled; the user taps out of impatience.
        state.inlineHover(true)
        state.presentForTap()

        XCTAssertTrue(state.isPresented, "tapping during the dwell opens now instead of dismissing")
    }

    func testHoverPopoverStatePresentingSupersedesOtherPopovers() {
        let first = HoverPopoverState(revealDelay: .seconds(60), hideGrace: .milliseconds(1))
        let second = HoverPopoverState(revealDelay: .seconds(60), hideGrace: .milliseconds(1))
        first.presentForTap()
        XCTAssertTrue(first.isPresented)

        second.presentForTap()
        XCTAssertTrue(second.isPresented)
        XCTAssertFalse(first.isPresented, "one hover surface at a time — the new popover supersedes the open one")
    }

    func testHoverPopoverStatePinnedPopoverSurvivesSupersede() {
        let pinned = HoverPopoverState(revealDelay: .seconds(60), hideGrace: .milliseconds(1))
        let other = HoverPopoverState(revealDelay: .seconds(60), hideGrace: .milliseconds(1))
        pinned.presentForTap()
        pinned.setPinned(true)
        other.presentForTap()
        XCTAssertTrue(other.isPresented)
        XCTAssertTrue(pinned.isPresented, "a pinned confirm/claim popover is not torn down by another row")

        pinned.setPinned(false)
        let third = HoverPopoverState(revealDelay: .seconds(60), hideGrace: .milliseconds(1))
        third.presentForTap()
        XCTAssertFalse(pinned.isPresented, "once unpinned the popover supersedes normally again")
    }

    func testHoverPopoverStateTapRightAfterDismissalDoesNotReopen() {
        final class Clock: @unchecked Sendable {
            var current = ContinuousClock.now
        }
        let clock = Clock()
        let state = HoverPopoverState(
            revealDelay: .seconds(60),
            hideGrace: .milliseconds(1),
            now: { clock.current }
        )
        state.presentForTap()
        // A programmatic close (data refresh, panel teardown) can precede a tap by moments; the
        // tap is that close's tail, not a fresh open request.
        state.dismiss()

        state.presentForTap()
        XCTAssertFalse(state.isPresented, "the pass-through click of a close must not re-open the popover")

        clock.current = clock.current.advanced(by: .milliseconds(300))
        state.presentForTap()
        XCTAssertTrue(state.isPresented, "the just-dismissed guard is a momentary race window, not a lockout")
    }

    private func sampleBreakdown() -> ModelUsageBreakdown {
        ModelUsageBreakdown(
            totalTokens: 300,
            totalCostUSD: 3,
            models: [
                ModelUsageEntry(model: "alpha", totalTokens: 100, costUSD: 1),
                ModelUsageEntry(model: "beta", totalTokens: 200, costUSD: 2)
            ],
            sourceNote: "From test logs"
        )
    }

    private func makeDefaults(_ name: String) -> UserDefaults {
        let suiteName = "OpenUsageTests.ModelUsageHover.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}
