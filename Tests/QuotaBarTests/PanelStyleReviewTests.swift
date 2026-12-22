import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

/// Renders the dashboard and a Settings section in every panel style, light and dark, so the styles can
/// be reviewed side by side. Set `QUOTABAR_REVIEW_IMAGE_DIR` to write the PNGs.
@MainActor
final class PanelStyleReviewTests: XCTestCase {
    private func row(_ title: String, used: Double, hoursLeft: Double, windowHours: Double, now: Date) -> WidgetData {
        var data = WidgetData(title: title, icon: .providerMark("claude"), kind: .percent, used: used, limit: 100)
        data.displayMode = .remaining
        data.resetsAt = now.addingTimeInterval(hoursLeft * 3600)
        data.periodDurationMs = Int(windowHours * 3600 * 1000)
        return data
    }

    private func panel(_ style: PanelStyleSetting, defaults: UserDefaults) -> some View {
        let now = Date(timeIntervalSince1970: 1_796_800_000)
        let claude = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let codex = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
        var today = WidgetData(title: "Today", icon: claude.icon, kind: .dollars, used: 49.85, limit: nil)
        today.valueTextOverride = "$49.85 · 35.8M tokens"
        var yesterday = WidgetData(title: "Yesterday", icon: claude.icon, kind: .dollars, used: 1.31, limit: nil)
        yesterday.valueTextOverride = "$1.31 · 738.5K tokens"
        var month = WidgetData(title: "30 Days", icon: claude.icon, kind: .dollars, used: 293.37, limit: nil)
        month.valueTextOverride = "$293.37 · 31.9B tokens"
        let slices = [("cursor", "Cursor", 7121.12, 2.1e9), ("claude", "Claude", 6042.64, 4.1e8),
                      ("codex", "Codex", 134.46, 9.2e7)].map { id, name, usd, tokens in
            TotalSpendSlice(provider: Provider(id: id, displayName: name, icon: .providerMark(id)), amountUSD: usd,
                            hasDollarAmount: true, tokenCount: tokens, tokenCountSaturated: false,
                            estimated: false, isPartial: false, hasIncompleteCost: false)
        }
        let total = TotalSpend(period: .last30, slices: slices)
        return VStack(alignment: .leading, spacing: 14) {
            Text(style.label).font(.headline)
            VStack(alignment: .leading, spacing: 10) {
                Text("API Cost").font(.caption.weight(.semibold))
                TotalSpendHeroContent(pair: total.pair(focusing: .cost), onSwap: {}) {
                    PeriodSegmentedControl(periods: TotalSpendPeriod.allCases, selection: .constant(.today)) {
                        SpendPeriodSettings().selection(for: $0).shortTitle
                    }
                }
            }
            .padding(16)
            .cardSurface()
            VStack(alignment: .leading, spacing: 4) {
                ProviderSectionHeader(provider: claude, plan: "Team 5x")
                    .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
                DashboardMetricCard {
                    WidgetRowView(data: row("Session", used: 20, hoursLeft: 3, windowHours: 5, now: now))
                    WidgetRowView(data: row("Weekly", used: 64, hoursLeft: 30, windowHours: 168, now: now))
                    WidgetRowView(data: today)
                    WidgetRowView(data: yesterday)
                    WidgetRowView(data: month)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                ProviderSectionHeader(provider: codex, plan: "Pro")
                    .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
                DashboardMetricCard {
                    WidgetRowView(data: row("Weekly", used: 11, hoursLeft: 52, windowHours: 168, now: now))
                }
            }
            SettingsSection("Appearance") {
                SettingsToggleRow("Reduce Animations", isOn: .constant(true))
                SettingsDivider()
                SettingsRow("Density") {
                    SettingsMenuPicker("Density", selection: .constant("Default"), options: ["Default", "Compact"], label: { $0 })
                }
            }
        }
        .frame(width: 292)
        .padding(14)
        .background(style.trayColor)
        .defaultAppStorage(defaults)
    }

    func testEveryPanelStyleRenders() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "quotabar.review.\(UUID().uuidString)"))
        let dir = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"]
        for (suffix, appearanceName, scheme) in [("light", NSAppearance.Name.aqua, ColorScheme.light),
                                                 ("dark", NSAppearance.Name.darkAqua, ColorScheme.dark)] {
            for style in PanelStyleSetting.allCases {
                defaults.set(style.rawValue, forKey: PanelStyleSetting.key)
                let host = NSHostingView(rootView: panel(style, defaults: defaults).environment(\.colorScheme, scheme))
                host.appearance = NSAppearance(named: appearanceName)
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                XCTAssertGreaterThan(host.bounds.height, 400, "\(style) rendered nothing")
                if let dir {
                    let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("style-\(style.rawValue)-\(suffix).png"))
                }
            }
        }
    }
}
