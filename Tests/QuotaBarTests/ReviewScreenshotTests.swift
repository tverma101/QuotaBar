import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

/// Renders synthetic values only, for PR review without exposing a user's account data.
@MainActor
final class ReviewScreenshotTests: XCTestCase {
    func testCustomizeGroupsRenderForReview() throws {
        let suiteName = "quotabar.review.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let groups = [("claude", "Claude", "2 of 2 sources enabled"), ("codex", "Codex", "1 of 3 accounts enabled")]
        let view = VStack(alignment: .leading, spacing: 12) {
            SettingsSection("Enabled Providers") {
                ForEach(groups, id: \.0) { id, name, summary in
                    ProviderListRow(
                        provider: Provider(id: id, displayName: name, icon: .providerMark(id)),
                        isEnabled: true, metricCount: 4, accountSummary: summary, handle: { $0 }
                    )
                }
            }
            SettingsSection("Available Providers") {
                ProviderListRow(
                    provider: Provider(id: "devin", displayName: "Devin", icon: .providerMark("devin")),
                    isEnabled: false, metricCount: 7, hasLocalSetup: true, handle: { $0 }
                )
            }
        }
        .frame(width: 292)
        .padding(14)
        .background(PanelStyleSetting.fallback.trayColor)
        .environment(\.hoverTooltipsDisabled, true)
        .defaultAppStorage(defaults)
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .light))
        host.appearance = NSAppearance(named: .aqua)
        try capture(host, named: "macos-customize-groups.png", minimumHeight: 130)
        XCTAssertEqual(host.bounds.width, 320)
    }

    func testProviderHealthRendersAWarningAndARetry() throws {
        let provider = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
        let view = SettingsSection("Provider Health") {
            ProviderHealthSection.row(
                provider: provider, message: "Your session has expired. Sign in again.",
                canRetry: true, refreshing: false, density: .regular, retry: {}
            )
        }
        .frame(width: 292)
        .padding(14)
        .background(Color(nsColor: .windowBackgroundColor))
        let image = try XCTUnwrap(ImageRenderer(content: view).nsImage)
        let png = try XCTUnwrap(ShareCardRenderer.pngData(from: image))
        XCTAssertGreaterThan(png.count, 2_000)
        if let dir = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("provider-health.png"))
        }
    }

    func testGrokBuildKeychainRequestRendersForReview() throws {
        let provider = Provider(id: "cursor", displayName: "Grok Build", icon: .providerMark("cursor"))
        let view = VStack(alignment: .leading, spacing: 14) {
            SettingsSection("Provider Health") {
                ProviderHealthSection.row(
                    provider: provider, message: CursorAuthError.credentialPermissionRequired.localizedDescription,
                    canRetry: true, refreshing: false, density: .regular,
                    retryTitle: "Request Keychain Access", retry: {}
                )
            }
            DashboardMetricCard {
                AccountNameText(text: provider.displayName).padding(WidgetRowView.horizontalInset)
            } rows: {
                GrokBuildKeychainAccessRow(refreshing: false) {}
            }
        }
        .frame(width: 292)
        .padding(14)
        .background(PanelStyleSetting.fallback.trayColor)
        .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .darkAqua)
        try capture(host, named: "grok-build-keychain.png", minimumHeight: 160)
    }

    func testMenuBarMetricsControlsRenderAtPopoverWidth() throws {
        let suite = "quotabar.review.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let providers = [("freebuff", "Freebuff"), ("codex", "Codex"), ("claude", "Claude")].map { id, name in
            Provider(id: id, displayName: name, icon: .providerMark(id))
        }
        let metrics = providers.map { provider in
            WidgetDescriptor(
                id: "\(provider.id).session", providerID: provider.id, metricLabel: "Session",
                sample: WidgetData(title: "Session", icon: provider.icon, kind: .percent, used: 30, limit: 100)
            )
        }
        let layout = LayoutStore(
            registry: WidgetRegistry(providers: providers, descriptors: metrics),
            defaults: defaults,
            defaultPinnedMetricIDs: metrics.map(\.id),
            isProviderEnabled: { $0 != "claude" }
        )
        layout.setMenuBarProviderVisible(false, for: "codex")
        let view = MenuBarProviderControls(
            layout: layout, snooze: MenuBarSnoozeStore(defaults: defaults), concealUsage: false, data: { $0.sample }
        )
        .frame(width: 292).padding(14)
        .background(PanelStyleSetting.fallback.trayColor)
        .defaultAppStorage(defaults)
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
        host.appearance = NSAppearance(named: .darkAqua)
        try capture(host, named: "menu-bar-metrics.png", minimumHeight: 220)
        XCTAssertEqual(host.bounds.width, 320)
    }

    func testPooledCodexAccountsDisclosureRendersAllThreeAccounts() throws {
        let accounts = [
            PooledAccountQuota(id: 1, name: "Work", plan: "Pro", meters: [
                .progress(label: "Session", used: 40, limit: 100, format: .percent),
                .progress(label: "Weekly", used: 100, limit: 100, format: .percent)
            ], notice: nil, providerID: "codex@work", resetCredits: WidgetData(
                title: "Rate Limit Resets", icon: .providerMark("codex"), kind: .count,
                used: 2, showsResetExpiries: true, values: [.init(number: 2, kind: .count, label: "available")]
            )),
            PooledAccountQuota(id: 2, name: "Personal", plan: "Plus", meters: [
                .progress(label: "Weekly", used: 75, limit: 100, format: .percent)
            ], notice: nil),
            PooledAccountQuota(id: 3, name: "C3", plan: nil, meters: [],
                               notice: "C3 needs to sign in again.")
        ]
        func render(expanded: Bool) throws -> NSImage {
            let card = DashboardMetricCard {
                PooledAccountQuotaView(accounts: accounts, isExpanded: .constant(expanded),
                                       displayMode: .remaining, resetDisplayMode: .relative)
            }.frame(width: 292)
            return try XCTUnwrap(ImageRenderer(content: card).nsImage)
        }
        let collapsed = try render(expanded: false)
        let expanded = try render(expanded: true)
        XCTAssertEqual(expanded.size.width, collapsed.size.width)
        XCTAssertGreaterThan(expanded.size.height, collapsed.size.height + 80)
        try writeReviewImage(expanded, named: "pooled-codex-quotas.png")
    }

    func testHistoryTimelineMatchesHistoryCardsForReview() throws {
        let suiteName = "quotabar.review.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let layout = LayoutStore(registry: WidgetRegistry(providers: [], descriptors: []), defaults: defaults)
        let now = TestLocalInstant.date(2026, 12, 11, 12)
        let calendar = Calendar.current
        // Eight providers at dashboard-like magnitudes, so the Token Activity card's ranked legend,
        // share bar, and stacked columns render at real proportions.
        let providers: [(id: String, name: String, dailyTokens: Int)] = [
            ("freebuff", "Freebuff", 420_000_000),
            ("muse", "Muse Code", 380_000_000),
            ("opencode", "OpenCode", 210_000_000),
            ("codex", "Codex", 150_000_000),
            ("cursor", "Grok Build", 90_000_000),
            ("claude", "Claude", 60_000_000),
            ("devin", "Devin", 38_000_000),
            ("antigravity", "Antigravity", 22_000_000),
        ]
        var histories: [String: ProviderUsageHistory] = [:]
        for (index, provider) in providers.enumerated() {
            var daily: [DailyUsageEntry] = []
            var estimates: [String: Double] = [:]
            for offset in 0...170 where (offset * (index + 3)) % 13 < 11 {
                let date = try XCTUnwrap(calendar.date(byAdding: .day, value: -offset, to: now))
                let key = DailyUsageAccumulator.dayKey(from: date, calendar: calendar)
                let amount = provider.dailyTokens * ((offset * (index + 2)) % 5 + 3) / 5
                daily.append(.init(date: key, totalTokens: amount, costUSD: Double(4 + index)))
                estimates[key] = Double(amount) / 1_000_000 * (0.4 + Double(index) * 0.07)
            }
            histories[provider.id] = ProviderUsageHistory(
                series: .init(daily: daily), unknownModelsByDay: [:], apiEstimateByDay: estimates)
        }
        var report = HistoryDashboardAggregator.report(.init(
            enabledProviderIDs: providers.map { $0.0 },
            displayNameByProviderID: Dictionary(uniqueKeysWithValues: providers.map { ($0.0, $0.1) }),
            historyByProviderID: histories
        ), now: now, range: .allTime)
        XCTAssertEqual(report.tokenSeries.count, 8)
        // One saturated day marks Freebuff (and the combined figure) as a ≥ lower bound, like the
        // dashboard's Tokens card. Synthetic flag on a modest synthetic count: a real saturated day
        // is Int.max and would flatten every other provider's column.
        let todayKey = DailyUsageAccumulator.dayKey(from: now, calendar: calendar)
        if let freebuff = report.tokenSeries.firstIndex(where: { $0.id == "freebuff" }) {
            report.tokenSeries[freebuff].saturatedDays.insert(todayKey)
        }
        // Dark mode in both panel styles, at the panel's real width (320pt), clipped to the top of
        // the screen: the Tokens card and the period totals under it.
        defaults.set(TotalSpendMetric.tokens.rawValue, forKey: TotalSpendSetting.metricKey)
        for style in [PanelStyleSetting.offset, PanelStyleSetting.soft] {
            defaults.set(style.rawValue, forKey: PanelStyleSetting.key)
            // Natural height first, then clipped: a fixed-height frame would squeeze the stack and
            // shrink the big figure (it may scale down to fit), which the scrolling panel never does.
            let view = HistoryDashboardContent(report: report)
                .frame(width: 320)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 320, height: 820, alignment: .top)
                .background(style.trayColor)
                .clipped()
                .environment(layout)
                .environment(\.hoverTooltipsDisabled, true)
                .environment(\.colorScheme, .dark)
                .defaultAppStorage(defaults)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: .darkAqua)
            try capture(host, named: "history-token-activity-\(style.rawValue).png", minimumHeight: 250)
        }
        // The same card with API cost in focus.
        defaults.set(TotalSpendMetric.cost.rawValue, forKey: TotalSpendSetting.metricKey)
        let costView = HistoryTokenTimelineView(report: report, density: .regular, calendar: calendar,
                                                derivedCache: HistoryTimelineDerivedCache())
            .padding(14)
            .frame(width: 320)
            .background(PanelStyleSetting.offset.trayColor)
            .environment(layout)
            .environment(\.hoverTooltipsDisabled, true)
            .environment(\.colorScheme, .dark)
            .defaultAppStorage(defaults)
        let costHost = NSHostingView(rootView: costView)
        costHost.appearance = NSAppearance(named: .darkAqua)
        try capture(costHost, named: "history-cost.png", minimumHeight: 250)
    }

    func testReconciledHistoryAndProviderCardsRenderForReview() throws {
        let suiteName = "quotabar.review.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let layout = LayoutStore(registry: WidgetRegistry(providers: [], descriptors: []), defaults: defaults)
        let now = TestLocalInstant.date(2026, 10, 5, 12)
        let day = DailyUsageAccumulator.dayKey(from: now)
        let tokens = 184_000_000
        let history = ProviderUsageHistory(series: .init(daily: [
            .init(date: day, totalTokens: tokens, costUSD: 12.0, costIsComplete: false)
        ]), modelUsage: .init(daily: [.init(date: day, models: [
            .init(model: "demo-free", totalTokens: 160_000_000, costUSD: 0),
            .init(model: "demo-unpriced", totalTokens: 20_000_000, costUSD: nil),
            .init(model: "demo-paid", totalTokens: 4_000_000, costUSD: 12)
        ])]), unknownModelsByDay: [day: ["demo-unpriced"]], estimatedCostDays: [day])
        let report = HistoryDashboardAggregator.report(.init(
            enabledProviderIDs: ["opencode"], displayNameByProviderID: ["opencode": "OpenCode"],
            historyByProviderID: ["opencode": history]
        ), now: now, range: .allTime)
        let historyView = HistoryDashboardContent(report: report)
            .frame(width: 360).background(PanelStyleSetting.fallback.trayColor)
            .environment(layout).environment(\.hoverTooltipsDisabled, true).defaultAppStorage(defaults)
        try writeReviewImage(XCTUnwrap(ImageRenderer(content: historyView).nsImage), named: "history-by-tokens.png")

        let muse = MuseProvider().provider
        let factory = FactoryProvider().provider
        func quotaRows(_ provider: Provider) -> [WidgetData] {
            [WidgetData(title: "Session", icon: provider.icon, kind: .percent, used: 22, limit: 100),
             WidgetData(title: "Weekly", icon: provider.icon, kind: .percent, used: 38, limit: 100)]
        }
        let today = WidgetData(title: "Today", icon: muse.icon, kind: .count, used: 18_200_000,
                               values: [.init(number: 18_200_000, kind: .count, label: "tokens")], isUsagePeriod: true)
        let newCards = VStack(spacing: 0) {
            ShareCardView(provider: muse, rows: quotaRows(muse) + [today], appearance: .dark)
            ShareCardView(provider: factory, rows: quotaRows(factory), appearance: .dark)
        }
        try writeReviewImage(XCTUnwrap(ImageRenderer(content: newCards).nsImage), named: "muse-factory-cards.png")

        let grouped = TotalSpend(period: .today, slices: ["claude@work", "claude@personal", "opencode"].enumerated().map { index, id in
            TotalSpendSlice(provider: Provider(id: id, displayName: id.hasPrefix("claude") ? "Claude" : "OpenCode",
                                               icon: .providerMark(ProviderAccountID.family(of: id))),
                            amountUSD: Double(index + 1), hasDollarAmount: true, tokenCount: Double(index + 1) * 4_000_000,
                            tokenCountSaturated: false, estimated: false, isPartial: false, hasIncompleteCost: false)
        })
        let totalView = VStack(spacing: 28) {
            ForEach(TotalSpendMetric.allCases) { metric in
                TotalSpendHeroContent(pair: grouped.pair(focusing: metric), onSwap: {}) { EmptyView() }
            }
        }
            .frame(width: 320).padding(14).background(PanelStyleSetting.fallback.trayColor)
            .environment(\.hoverTooltipsDisabled, true)
        try writeReviewImage(XCTUnwrap(ImageRenderer(content: totalView).nsImage), named: "spend-by-provider-family.png")
    }

    private func writeReviewImage(_ image: NSImage, named name: String) throws {
        let png = try XCTUnwrap(ShareCardRenderer.pngData(from: image))
        XCTAssertGreaterThan(png.count, 2_000)
        if let directory = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
        }
    }

    func testClaudeBillingCurrencyRendersForReview() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "quotabar.review.\(UUID().uuidString)"))
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        var row = WidgetData(title: "Extra Usage", icon: provider.icon, kind: .dollars, used: 12.34, limit: 50)
        row.currencyCode = "EUR"
        row.currencyFractionDigits = 2
        row.displayMode = .used
        XCTAssertEqual(row.boundedHeadline, "€12.34 used")
        let card = VStack(alignment: .leading, spacing: 6) {
            ProviderSectionHeader(provider: provider, cardIsHovered: false, onCopyScreenshot: { true })
            DashboardMetricCard { WidgetRowView(data: row) }
        }.frame(width: 320).padding(14).background(PanelStyleSetting.fallback.trayColor).defaultAppStorage(defaults)
        let image = try XCTUnwrap(ImageRenderer(content: card).nsImage)
        XCTAssertGreaterThan(image.size.height, 20)
        if let dir = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
            let png = try XCTUnwrap(ShareCardRenderer.pngData(from: image))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("claude-billing-currency.png"))
        }
    }

    func testSnoozeAndSessionStripRenderWithSyntheticData() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "quotabar.review.\(UUID().uuidString)"))
        let snooze = MenuBarSnoozeStore(defaults: defaults)
        snooze.isEnabled = true
        snooze.threshold = .tenPercent
        let snoozeView = SnoozeControls(snooze: snooze)
            .frame(width: 320).padding(14).background(PanelStyleSetting.fallback.trayColor).defaultAppStorage(defaults)
        let snoozeImage = try XCTUnwrap(ImageRenderer(content: snoozeView).nsImage)
        XCTAssertGreaterThan(snoozeImage.size.height, 20)
        let provider = Provider(id: "zai", displayName: "Z.ai", icon: .providerMark("zai"))
        let row = WidgetData(title: "Session", icon: provider.icon, kind: .percent, used: 35, limit: 100)
        let card = VStack(alignment: .leading, spacing: 6) {
            ProviderSectionHeader(provider: provider, cardIsHovered: true, onCopyScreenshot: { true })
            DashboardMetricCard { WidgetRowView(data: row) }
        }
        .frame(width: 320).padding(14).background(PanelStyleSetting.fallback.trayColor).defaultAppStorage(defaults)
        let cardImage = try XCTUnwrap(ImageRenderer(content: card).nsImage)
        XCTAssertGreaterThan(cardImage.size.height, 20)
        let sampleProviders = ["Claude", "Codex", "Cursor", "Freebuff", "Z.ai"].map {
            Provider(id: $0.lowercased(), displayName: $0, icon: .providerMark($0.lowercased()))
        }
        let registry = WidgetRegistry(providers: sampleProviders, descriptors: [])
        let layout = LayoutStore(registry: registry, defaults: defaults, storageKey: "review.layout")
        let providerList = ProviderReorderListView(reorderSpaceName: "review", reorderLift: .constant(nil),
                                                  frameStore: ReorderFrameStore())
            .frame(width: 320).padding(14).background(PanelStyleSetting.fallback.trayColor).environment(layout)
            .coordinateSpace(name: "review").defaultAppStorage(defaults)
        let orderImage = try XCTUnwrap(ImageRenderer(content: providerList).nsImage)
        XCTAssertGreaterThan(orderImage.size.height, 100)
        let icon = IconSource.providerMark("freebuff")
        func metric(_ id: String, _ value: String) -> MenuBarContent.Metric {
            MenuBarContent.Metric(id: id, label: id, value: value, fraction: 0, isBounded: false, hasData: true)
        }
        let clocks = MenuBarContent(groups: [
            .init(providerID: "freebuff", displayName: "Freebuff", icon: icon,
                  metrics: [metric("Session 1", "18m"), metric("Session 2", "51m"), metric("Session 3", "1h 15m")],
                  usesCompactValues: true)
        ], bars: [])
        let strip = try XCTUnwrap(MenuBarStripRenderer.textImage(for: clocks))
        let sessionImage = try XCTUnwrap(ImageRenderer(content: Image(nsImage: strip).renderingMode(.original)
            .padding(12).background(Color.white)).nsImage)
        if let dir = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
            for (name, render) in [("sessions.png", sessionImage), ("snooze.png", snoozeImage), ("dashboard.png", cardImage), ("reorder.png", orderImage)] {
                let data = try XCTUnwrap(ShareCardRenderer.pngData(from: render))
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
    }
}

@MainActor
extension ReviewScreenshotTests {
    func testAccountNameBlurRendersForReview() throws {
        func card(_ suite: String, blurred: Bool) throws -> NSImage {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: "quotabar.review.\(UUID().uuidString)"))
            defaults.removeObject(forKey: AccountNamePrivacySetting.key)
            if !blurred { defaults.set(false, forKey: AccountNamePrivacySetting.key) }
            let provider = Provider(id: "codex", displayName: "Codex — alice@example.com",
                                    icon: .providerMark("codex"))
            let row = WidgetData(title: "Weekly", icon: provider.icon, kind: .percent, used: 35, limit: 100)
            let card = VStack(alignment: .leading, spacing: 6) {
                ProviderSectionHeader(provider: provider, cardIsHovered: false, onCopyScreenshot: { true })
                DashboardMetricCard { WidgetRowView(data: row) }
            }
            .frame(width: 320).padding(14).background(PanelStyleSetting.fallback.trayColor)
            .defaultAppStorage(defaults)
            return try XCTUnwrap(ImageRenderer(content: card).nsImage)
        }

        let blurred = try card("blurred", blurred: true)
        let plain = try card("plain", blurred: false)
        XCTAssertGreaterThan(blurred.size.height, 20)
        XCTAssertGreaterThan(plain.size.height, 20)

        if let dir = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
            for (name, image) in [("account-blur-on.png", blurred), ("account-blur-off.png", plain)] {
                let png = try XCTUnwrap(ShareCardRenderer.pngData(from: image))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
    }

    func testGenerationSpeedCardsRenderForReview() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "quotabar.review.\(UUID().uuidString)"))
        let now = TestLocalInstant.date(2026, 10, 5, 12)
        let start = Int64(Calendar.current.startOfDay(for: now).timeIntervalSince1970 * 1_000)
        let points = [48, 65, 85, 112, 140, 178].enumerated().map { index, tokens in
            GenerationSpeedReading.Point(finishedMs: start + Int64(index + 5) * 3_600_000,
                                         durationMs: 3_300, outputTokens: Int64(tokens), model: index < 4 ? 0 : 1)
        }
        let freebuffTotals: [(count: Int, tokens: Int, durationMs: Int)] = [(78, 4_590, 54_000), (50, 3_000, 46_000)]
        var freebuffPoints: [GenerationSpeedReading.Point] = []
        for (model, total) in freebuffTotals.enumerated() {
            for index in 0..<total.count {
                let duration = total.durationMs / total.count + (index < total.durationMs % total.count ? 1 : 0)
                let tokens = total.tokens / total.count + (index < total.tokens % total.count ? 1 : 0)
                let finish = start + 18_000_000 + Int64(index) * 275_000
                freebuffPoints.append(.init(finishedMs: finish, durationMs: Int64(duration), outputTokens: Int64(tokens), model: model,
                                            writingMs: model == 0 ? Int64(duration) * 7 / 10 : nil))
            }
        }
        let report = GenerationSpeedReport(
            claude: GenerationSpeedReading(
                today: .init(tokens: 628, seconds: 20, samples: 6),
                models: .init(today: [
                    "claude-opus-4-8": .init(tokens: 400, seconds: 12, samples: 4),
                    "claude-sonnet-4-6": .init(tokens: 228, seconds: 8, samples: 2)
                ]),
                points: points, pointModels: ["claude-opus-4-8", "claude-sonnet-4-6"]
            ),
            codex: GenerationSpeedReading(
                today: .init(tokens: 1_040, seconds: 20, samples: 8),
                models: .init(today: ["gpt-5.5": .init(tokens: 1_040, seconds: 20, samples: 8)])
            ),
            antigravity: GenerationSpeedReading(today: .init(tokens: 400, seconds: 10, samples: 1), issue: .unavailable),
            freebuff: GenerationSpeedReading(
                today: .init(tokens: 7_590, seconds: 100, samples: 128),
                models: .init(today: [
                    "DeepSeek V4.1 Flash Fast": .init(tokens: 4_590, seconds: 54, samples: 78),
                    "DeepSeek V4 Flash": .init(tokens: 3_000, seconds: 46, samples: 50),
                ], yesterday: ["DeepSeek V4.1 Flash Fast": .init(tokens: 2_400, seconds: 40, samples: 38)]),
                writing: ["DeepSeek V4.1 Flash Fast": .init(tokensPerSecond: 121, startSeconds: 0.2, calls: 120)],
                points: freebuffPoints, pointModels: ["DeepSeek V4.1 Flash Fast", "DeepSeek V4 Flash"]
            ),
            opencode: GenerationSpeedReading(today: .init(tokens: 5_700, seconds: 100, samples: 42)),
            zcode: GenerationSpeedReading(),
            scannedAt: now
        )
        let registry = WidgetRegistry(providers: [], descriptors: [])
        let layout = LayoutStore(registry: registry, defaults: defaults, storageKey: "review.tokenSpeed")
        layout.screen = .generationSpeed
        let cards = VStack(spacing: 10) {
            PopoverTopBar(
                layout: layout,
                height: 44,
                horizontalPadding: 0,
                onResetAll: {},
                isPresentingResetAllConfirm: .constant(false)
            )
            PeriodSegmentedControl(periods: GenerationSpeedPeriodSlot.allCases, selection: .constant(.first)) {
                GenerationSpeedPeriodSettings()[$0].shortTitle
            }
            GenerationSpeedResults(report: report, selection: .init(preset: .today))
        }
        .frame(width: 292).padding(14).background(PanelStyleSetting.fallback.trayColor)
        .defaultAppStorage(defaults)
        let section = try XCTUnwrap(GenerationSpeedReport.sections(for: report).first { $0.title == "Freebuff" })
        let freebuff = GenerationSpeedProviderCard(
            section: section, analytics: GenerationSpeedAnalytics(reading: report.freebuff, period: .today, now: now),
            selection: .init(preset: .today), isHighlighted: false, density: .regular
        )
        let comparison = NSHostingView(rootView: freebuff.padding(14).frame(width: 360)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .dark).defaultAppStorage(defaults))
        comparison.appearance = NSAppearance(named: .darkAqua)
        try capture(comparison, named: "freebuff-model-speed.png", minimumHeight: 100)
        for (name, scheme) in [("generation-speed-light.png", ColorScheme.light),
                               ("generation-speed-dark.png", ColorScheme.dark)] {
            let host = NSHostingView(rootView: cards.environment(\.colorScheme, scheme))
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            try capture(host, named: name, minimumHeight: 100)
        }
    }

    func testWeekOfSpeedAndSharedHistoryCardRenderForReview() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "quotabar.review.\(UUID().uuidString)"))
        let now = TestLocalInstant.date(2026, 10, 5, 15)
        let today = Calendar.current.startOfDay(for: now)
        var points: [GenerationSpeedReading.Point] = []
        let dailyRates: [Double] = [108, 0, 106, 133, 147, 110, 130]
        for (day, base) in dailyRates.enumerated() where base > 0 {
            for reply in 0..<120 {
                let finish = today.addingTimeInterval(Double(day - 6) * 86_400 + 32_400 + Double(reply) * 330)
                guard finish < now else { continue }
                let rate = base + Double((reply * 37) % 21) - 10 + Double(reply) / 12
                let seconds = 5 + Double((reply * 13) % 60) / 10
                points.append(.init(finishedMs: Int64(finish.timeIntervalSince1970 * 1000), durationMs: Int64(seconds * 1000),
                                    outputTokens: Int64(rate * seconds), model: reply % 6 == 0 ? 1 : 0))
            }
        }
        func total(_ model: Int?) -> GenerationSpeedTotals {
            points.reduce(into: .init()) { if model == nil || $1.model == model { $0.add($1.totals) } }
        }
        let week = SpendPeriodSettings.Selection(preset: .week)
        let two = GenerationSpeedReading(week: total(nil), models: .init(week: ["claude-opus-5-5": total(0), "claude-opus-5-6": total(1)]),
                                         points: points, pointModels: ["claude-opus-5-5", "claude-opus-5-6"])
        let steady = points.map { GenerationSpeedReading.Point(finishedMs: $0.finishedMs, durationMs: 10_300,
                                                                outputTokens: 515 + $0.outputTokens % 9, model: 0) }
        let steadyTotals = steady.reduce(into: GenerationSpeedTotals()) { $0.add($1.totals) }
        let one = GenerationSpeedReading(week: steadyTotals, models: .init(week: ["gpt-6.2-sol": steadyTotals]),
                                         points: steady, pointModels: ["gpt-6.2-sol"])
        let report = GenerationSpeedReport(claude: two, codex: one, scannedAt: now)
        for focus in GenerationSpeedFocus.allCases {
            defaults.set(focus.rawValue, forKey: GenerationSpeedFocus.key)
            let host = NSHostingView(rootView: GenerationSpeedResults(report: report, selection: week)
                .frame(width: 292).padding(14).background(PanelStyleSetting.fallback.trayColor)
                .environment(\.colorScheme, .dark).defaultAppStorage(defaults))
            host.appearance = NSAppearance(named: .darkAqua)
            try capture(host, named: "speed-week-\(focus.rawValue).png", minimumHeight: 200)
        }

        let models: [(String, Int, Double?)] = [("gpt-6.2-sol", 3_400_000_000, 612.4), ("gpt-6-luna", 2_100_000_000, 418.1),
                                                ("gpt-5.5", 1_200_000_000, 196.75), ("gpt-5.5-codex-mini-latest", 300_000_000, 31.2),
                                                ("gpt-5.4", 200_000_000, nil)]
        let rows = models.map {
            HistoryModelRow(providerID: "codex", slug: $0.0, tokens: $0.1, cost: $0.2, hasIncompleteCost: false, tokenCountSaturated: false)
        }
        let accounts = ["codex", "codex@two", "codex@three"].map {
            HistoryProviderSection(providerID: $0, displayName: "Codex — demo@example.com", tokens: 2_400_000_000,
                                   tokenCountSaturated: false, cost: 440, hasEstimatedCost: true, hasIncompleteCost: $0 == "codex",
                                   apiEstimate: nil, rows: rows)
        }
        let combined = HistoryProviderSection(providerID: "codex", displayName: "Codex", tokens: 7_200_000_000,
                                              tokenCountSaturated: false, cost: 1_320, hasEstimatedCost: true,
                                              hasIncompleteCost: true, apiEstimate: nil, rows: rows)
        let layout = LayoutStore(registry: WidgetRegistry(providers: [], descriptors: []), defaults: defaults)
        let shared = VStack(spacing: 16) {
            ForEach([false, true], id: \.self) { open in
                HistoryProviderCard(section: combined, accounts: accounts, periodCost: nil, density: .regular,
                                    range: .allTime, showsAccounts: open)
            }
        }
        let host = NSHostingView(rootView: shared.frame(width: 292).padding(14).background(PanelStyleSetting.fallback.trayColor)
            .environment(layout).defaultAppStorage(defaults))
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            host.appearance = NSAppearance(named: appearance)
            try capture(host, named: "history-shared-card-\(name).png", minimumHeight: 200)
        }
    }

    func testSettingsIndexRendersAtPopoverWidth() throws {
        let view = SettingsIndexView { _ in }
            .frame(width: 292)
            .padding(14)
            .background(Color(nsColor: .windowBackgroundColor))
        let image = try XCTUnwrap(ImageRenderer(content: view).nsImage)
        XCTAssertEqual(image.size.width, 320)
        XCTAssertGreaterThan(image.size.height, 200)
        let png = try XCTUnwrap(ShareCardRenderer.pngData(from: image))
        if let dir = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("settings-index.png"))
        }
    }

    func testPeriodEditorRendersForReview() throws {
        let editor = PeriodPresetPopover(selection: .constant(.init(preset: .yesterday)))
            .background(PanelStyleSetting.fallback.trayColor)
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: editor)
        host.appearance = NSAppearance(named: .darkAqua)
        try capture(host, named: "period-editor.png", minimumHeight: 120)
    }

    private func capture<Content: View>(
        _ host: NSHostingView<Content>,
        named name: String,
        minimumHeight: CGFloat
    ) throws {
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertGreaterThan(host.bounds.height, minimumHeight)
        if let directory = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
        }
    }
}
