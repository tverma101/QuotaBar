import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

/// Renders the popover chrome (back bar, period switch, buttons, menu pickers and the
/// footer bar) in every panel style, light and dark, plus each Offset shadow color. Set
/// `QUOTABAR_REVIEW_IMAGE_DIR` to write the PNGs.
@MainActor
final class PanelChromeReviewTests: XCTestCase {
    private func topBar(_ screen: PopoverScreen, defaults: UserDefaults) -> PopoverTopBar {
        let layout = LayoutStore(registry: WidgetRegistry(providers: [], descriptors: []), defaults: defaults,
                                 storageKey: "review.chrome.\(screen)")
        layout.screen = screen
        return PopoverTopBar(layout: layout, height: 44, horizontalPadding: 0, onResetAll: {},
                             isPresentingResetAllConfirm: .constant(false))
    }

    private func chrome(_ title: String, defaults: UserDefaults) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            topBar(.settings, defaults: defaults)
            PeriodSegmentedControl(periods: GenerationSpeedPeriodSlot.allCases, selection: .constant(.first)) { GenerationSpeedPeriodSettings()[$0].shortTitle }
            SettingsSection("Appearance") {
                SettingsRow("Panel Style") {
                    SettingsMenuPicker(
                        "Panel Style", selection: .constant(PanelStyleSetting.current(in: defaults)),
                        options: PanelStyleSetting.allCases, label: \.label
                    )
                }
                SettingsDivider()
                SettingsRow("Accounts") {
                    HStack(spacing: 6) {
                        Button("Remove") {}.panelButtonStyle().controlSize(.small)
                        Button("Add Account") {}.panelButtonStyle(prominent: true).controlSize(.small)
                    }
                }
            }
            HStack {
                Text("QuotaBar 0.7.0").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Label("Options", systemImage: "chevron.down").labelStyle(.titleAndIcon)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12).frame(height: 28)
                    .panelControlSurface(in: Capsule())
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .panelBar(edge: .bottom)
            .padding(.horizontal, -14)
        }
        .frame(width: 292)
        .padding(14)
        .background(PanelStyleSetting.current(in: defaults).trayColor)
        .defaultAppStorage(defaults)
    }

    private func render(_ view: some View, scheme: ColorScheme, name: String, dir: String?) throws {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        XCTAssertGreaterThan(host.bounds.height, 200, name)
        if let dir {
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
    }

    func testChromeRendersInEveryStyleAndShadowColor() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "quotabar.review.\(UUID().uuidString)"))
        let dir = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"]
        for (suffix, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            for style in PanelStyleSetting.allCases {
                defaults.set(style.rawValue, forKey: PanelStyleSetting.key)
                try render(chrome(style.label, defaults: defaults), scheme: scheme,
                           name: "chrome-\(style.rawValue)-\(suffix).png", dir: dir)
            }
            defaults.set(PanelStyleSetting.offset.rawValue, forKey: PanelStyleSetting.key)
            for color in OffsetShadowColorSetting.allCases {
                defaults.set(color.rawValue, forKey: OffsetShadowColorSetting.key)
                try render(chrome("Offset · \(color.label)", defaults: defaults), scheme: scheme,
                           name: "shadow-\(color.rawValue)-\(suffix).png", dir: dir)
            }
            defaults.removeObject(forKey: OffsetShadowColorSetting.key)
        }
    }

    /// The pooled account breakdown (long reference names, absolute resets) in Offset and Flat.
    func testPooledAccountBreakdownRendersForReview() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "quotabar.review.\(UUID().uuidString)"))
        let dir = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"]
        let now = Date()
        func account(_ id: Int, _ name: String, session: Double, weekly: Double, claude: Double?) -> PooledAccountQuota {
            var meters: [MetricLine] = [
                .progress(label: "Session", used: session, limit: 100, format: .percent,
                          resetsAt: now.addingTimeInterval(3.5 * 3600)),
                .progress(label: "Weekly", used: weekly, limit: 100, format: .percent,
                          resetsAt: now.addingTimeInterval(Double(60 + id * 7) * 3600))
            ]
            if let claude {
                meters.append(.progress(label: "Additional Weekly", used: claude, limit: 100,
                                        format: .percent, resetsAt: now.addingTimeInterval(Double(30 + id * 20) * 3600)))
            }
            return PooledAccountQuota(id: id, name: name, plan: "Pro", meters: meters, notice: nil)
        }
        let accounts = [account(1, "Main Account", session: 0, weekly: 55, claude: 23),
                        account(2, "G2", session: 0, weekly: 50, claude: nil),
                        account(3, "Work Account", session: 0, weekly: 62, claude: 36)]
        for (suffix, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            for style in [PanelStyleSetting.offset, .flat] {
                defaults.set(style.rawValue, forKey: PanelStyleSetting.key)
                let view = DashboardMetricCard {
                    PooledAccountQuotaView(
                        accounts: accounts,
                        windows: PooledAccountQuotaView.codexWindows + [.init(title: "Additional Weekly", meterLabel: "Additional Weekly")],
                        isExpanded: .constant(true), displayMode: .remaining, resetDisplayMode: .absolute
                    )
                }
                .frame(width: 292).padding(14).background(style.trayColor)
                .defaultAppStorage(defaults)
                try render(view, scheme: scheme, name: "pool-\(style.rawValue)-\(suffix).png", dir: dir)
            }
        }
    }
}
