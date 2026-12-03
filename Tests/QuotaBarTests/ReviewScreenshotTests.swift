import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

/// Renders synthetic values only, for PR review without exposing a user's account data.
@MainActor
final class ReviewScreenshotTests: XCTestCase {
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
        }.frame(width: 320).padding(14).background(Theme.traySurface).defaultAppStorage(defaults)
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
        let snoozeView = SnoozeControls(snooze: snooze) { EmptyView() }
            .frame(width: 320).padding(14).background(Theme.traySurface).defaultAppStorage(defaults)
        let snoozeImage = try XCTUnwrap(ImageRenderer(content: snoozeView).nsImage)
        XCTAssertGreaterThan(snoozeImage.size.height, 20)
        let provider = Provider(id: "zai", displayName: "Z.ai", icon: .providerMark("zai"))
        let row = WidgetData(title: "Session", icon: provider.icon, kind: .percent, used: 35, limit: 100)
        let card = VStack(alignment: .leading, spacing: 6) {
            ProviderSectionHeader(provider: provider, cardIsHovered: true, onCopyScreenshot: { true })
            DashboardMetricCard { WidgetRowView(data: row) }
        }
        .frame(width: 320).padding(14).background(Theme.traySurface).defaultAppStorage(defaults)
        let cardImage = try XCTUnwrap(ImageRenderer(content: card).nsImage)
        XCTAssertGreaterThan(cardImage.size.height, 20)
        let sampleProviders = ["Claude", "Codex", "Cursor", "Freebuff", "Z.ai"].map {
            Provider(id: $0.lowercased(), displayName: $0, icon: .providerMark($0.lowercased()))
        }
        let registry = WidgetRegistry(providers: sampleProviders, descriptors: [])
        let layout = LayoutStore(registry: registry, defaults: defaults, storageKey: "review.layout")
        let providerList = ProviderReorderListView(reorderSpaceName: "review", reorderLift: .constant(nil),
                                                  frameStore: ReorderFrameStore())
            .frame(width: 320).padding(14).background(Theme.traySurface).environment(layout)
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
            .frame(width: 320).padding(14).background(Theme.traySurface)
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
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = Date(timeIntervalSince1970: 1_795_262_400)
        var zcode: [GenerationSpeedSample] = []
        var antigravity: [GenerationSpeedSample] = []
        for _ in 0..<2 {
            zcode.append(.init(finishedAt: now, seconds: 2, outputTokens: 60, model: "glm-flash"))
        }
        for _ in 0..<4 {
            zcode.append(.init(finishedAt: now, seconds: 5, outputTokens: 250, model: "glm-standard"))
        }
        for _ in 0..<6 {
            antigravity.append(.init(finishedAt: now, seconds: 5, outputTokens: 200, model: "gemini-pro"))
        }
        let report = try RustEngine.generationSpeedAggregate(
            zcodeSamples: zcode,
            antigravitySamples: antigravity,
            now: now,
            calendar: GenerationSpeedEngineCalendar.make(now: now, calendar: calendar)
        )

        let cards = GenerationSpeedResults(report: report, window: .today)
            .frame(width: 292).padding(14).background(Theme.traySurface)
            .defaultAppStorage(defaults)
        for (name, scheme) in [("generation-speed-light.png", ColorScheme.light),
                               ("generation-speed-dark.png", ColorScheme.dark)] {
            let image = try XCTUnwrap(ImageRenderer(content: cards.environment(\.colorScheme, scheme)).nsImage)
            XCTAssertGreaterThan(image.size.height, 100)
            if let dir = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
                let png = try XCTUnwrap(ShareCardRenderer.pngData(from: image))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
    }
}
