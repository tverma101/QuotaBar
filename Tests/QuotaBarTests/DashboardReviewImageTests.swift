import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

/// Renders the spend card and provider cards from made-up usage, so a review can show the dashboard
/// without anyone's real numbers. Set `QUOTABAR_REVIEW_IMAGE_DIR` to keep the image.
@MainActor
final class DashboardReviewImageTests: XCTestCase {
    func testDashboardRendersWithSyntheticUsage() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "quotabar.review.\(UUID().uuidString)"))
        let providers = [("claude", "Claude", 1.0), ("codex", "Codex", 0.55), ("grok", "Grok", 0.2)].map {
            (Provider(id: $0.0, displayName: $0.1, icon: .providerMark($0.0)), $0.2)
        }
        let descriptors = providers.flatMap { provider, _ -> [WidgetDescriptor] in
            Self.limits(provider).map { .percent(id: "\(provider.id).\($0)", provider: provider, title: $0) }
                + [.usageTrend(provider: provider)] + WidgetDescriptor.spendTiles(provider: provider)
        }
        let registry = WidgetRegistry(providers: providers.map(\.0), descriptors: descriptors)
        let layout = LayoutStore(
            registry: registry, defaults: defaults, defaultMetricIDs: descriptors.map(\.id)
        )
        let now = Date()
        let store = WidgetDataStore(registry: registry, providers: [], defaults: defaults, now: { now })
        store.snapshots = Dictionary(uniqueKeysWithValues: providers.map { provider, share in
            (provider.id, Self.snapshot(provider, share: share, now: now))
        })

        let dashboard = VStack(spacing: 12) {
            TotalSpendCard()
            WidgetGroupedListView(
                groups: layout.displayGroups, reorderSpaceName: "review", reorderLift: .constant(nil)
            )
        }
        .padding(14)
        .frame(width: 320)
        .background(PanelStyleSetting.fallback.trayColor)
        .environment(layout)
        .environment(store)
        .environment(ProviderEnablementStore(defaults: defaults))
        .environment(\.colorScheme, .dark)
        .defaultAppStorage(defaults)

        let host = NSHostingView(rootView: dashboard)
        host.appearance = NSAppearance(named: .darkAqua)
        host.setFrameSize(NSSize(width: 320, height: 900))
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        host.setFrameSize(NSSize(width: 320, height: host.fittingSize.height))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 300)

        let size = host.bounds.size
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let directory = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("dashboard-synthetic.png"))
        }
    }

    /// The last card has an odd number of longer names, which once left one cut short beside a gap.
    private static func limits(_ provider: Provider) -> [String] {
        provider.id == "grok" ? ["Total Usage", "Cursor Models", "Other Models"] : ["Session", "Weekly"]
    }

    private static func snapshot(_ provider: Provider, share: Double, now: Date) -> ProviderSnapshot {
        let calendar = Calendar.current
        let daily = (0..<30).compactMap { offset -> DailyUsageEntry? in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: now) else { return nil }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
            let tokens = Int(share * Double(40 + (offset * 37) % 90) * 1_000_000)
            return DailyUsageEntry(
                date: String(format: "%04d-%02d-%02d", year, month, day),
                totalTokens: tokens, costUSD: Double(tokens) / 1_000_000 * 0.8
            )
        }
        let series = DailyUsageSeries(daily: daily)
        var lines: [MetricLine] = limits(provider).enumerated().map { index, title in
            index == 0
                ? .progress(label: title, used: 62 * share, limit: 100, format: .percent,
                            resetsAt: now.addingTimeInterval(2 * 3_600), periodDurationMs: 5 * 3_600_000)
                : .progress(label: title, used: 81 * share, limit: 100, format: .percent,
                            resetsAt: now.addingTimeInterval(3 * 86_400), periodDurationMs: 7 * 86_400_000)
        }
        SpendTileMapper.appendTokenUsage(series, to: &lines, now: now)
        SpendTileMapper.appendUsageTrend(series, to: &lines, now: now, note: "Sample data")
        var snapshot = ProviderSnapshot.make(
            provider: provider, plan: "Sample", lines: lines, refreshedAt: now
        )
        snapshot.usageHistory = ProviderUsageHistory(series: series)
        return snapshot
    }
}
