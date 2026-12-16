import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

@MainActor
final class FreebuffSessionTimerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testDailyResetWithoutAnActiveSessionNeverBecomesATimer() throws {
        let (content, daily) = try content(payload: ["status": "none"])
        XCTAssertTrue(content.isEmpty)
        XCTAssertEqual(daily.used, 3)
        XCTAssertEqual(daily.limit, 33)
        XCTAssertEqual(daily.resetsAt, now.addingTimeInterval(4 * 3600))
        XCTAssertNil(MenuBarStripRenderer.textImage(for: content))
    }

    func testOneSessionUsesItsExpiryInsteadOfDailyResetAndPreservesDashboard() throws {
        let (content, daily) = try content(payload: [
            "status": "active", "instanceId": "cli", "expiresAt": iso(42 * 60)
        ])
        XCTAssertEqual(content.groups.first?.metrics.map(\.value), ["42m"])
        XCTAssertTrue(content.groups[0].usesCompactValues)
        let image = try XCTUnwrap(MenuBarStripRenderer.textImage(for: content))
        XCTAssertLessThan(image.size.width, 38, "one session must keep the compact percentage-row type size")
        XCTAssertLessThanOrEqual(image.size.height, 14)
        XCTAssertTrue(content.bars.isEmpty, "a clock must not draw the daily-budget bar")
        XCTAssertEqual(daily.used, 3)
        XCTAssertEqual(daily.limit, 33)
        XCTAssertTrue(daily.expiriesAt.isEmpty, "menu-bar timers must not add dashboard expiry tooltips")
    }

    func testTwoDesktopSessionsStackAndUnoccupiedOrExpiredPurchasesDisappear() throws {
        let (content, daily) = try content(payload: [
            "status": "none",
            "desktopPurchases": [
                ["holderInstanceId": "b", "model": "fast", "expiresAt": iso(51 * 60)],
                ["holderInstanceId": "a", "model": "fast", "expiresAt": iso(18 * 60)],
                ["model": "fast", "expiresAt": iso(55 * 60)],
                ["holderInstanceId": "expired", "expiresAt": iso(-60)]
            ]
        ])
        XCTAssertEqual(content.groups.first?.metrics.map(\.value), ["18m", "51m"])
        XCTAssertEqual(daily.activeSessions.count, 2, "expired session must not be present in activeSessions")
        XCTAssertEqual(daily.traySessionExpiriesAt.count, 2, "expired session expiry must be excluded from traySessionExpiriesAt")
        XCTAssertEqual(Set(content.groups[0].metrics.map(\.id)).count, 2)
        let image = try XCTUnwrap(MenuBarStripRenderer.textImage(for: content))
        XCTAssertLessThanOrEqual(image.size.height, 22)
        XCTAssertLessThan(image.size.width, 60)
        XCTAssertEqual(image.accessibilityDescription, "Freebuff Session 1 18m, Session 2 51m")
        if let directory = ProcessInfo.processInfo.environment["QUOTABAR_RENDER_EVIDENCE_DIR"] {
            let tiff = try XCTUnwrap(image.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("freebuff-two-session-render.png"))
        }
    }

    func testDuplicateHolderIsCountedOnceButEqualExpirySessionsStaySeparate() throws {
        let (content, _) = try content(payload: [
            "status": "active", "instanceId": "a", "expiresAt": iso(30 * 60),
            "desktopPurchases": [
                ["holderInstanceId": "a", "expiresAt": iso(30 * 60)],
                ["holderInstanceId": "b", "expiresAt": iso(30 * 60)]
            ]
        ])
        XCTAssertEqual(content.groups.first?.metrics.map(\.value), ["30m", "30m"])
    }

    func testThreeDesktopSessionsShareOneIcon() throws {
        let (content, _) = try content(payload: [
            "status": "active", "instanceId": "cli", "expiresAt": iso(18 * 60),
            "desktopPurchases": [
                ["holderInstanceId": "b", "model": "fast", "expiresAt": iso(51 * 60)],
                ["holderInstanceId": "c", "model": "fast", "expiresAt": iso(75 * 60)]
            ]
        ])
        XCTAssertEqual(content.groups.count, 1)
        XCTAssertEqual(content.groups[0].metrics.map(\.value), ["18m", "51m", "1h 15m"])
        XCTAssertTrue(content.groups[0].showsProviderIcon)
        XCTAssertTrue(content.groups[0].usesCompactValues)
        XCTAssertEqual(content.accessibilityText, "Freebuff Session 1 18m, Session 2 51m, Session 3 1h 15m")
        let image = try XCTUnwrap(MenuBarStripRenderer.textImage(for: content))
        let pair = try self.content(payload: [
            "status": "none",
            "desktopPurchases": [
                ["holderInstanceId": "a", "expiresAt": iso(18 * 60)],
                ["holderInstanceId": "b", "expiresAt": iso(51 * 60)]
            ]
        ])
        let pairImage = try XCTUnwrap(MenuBarStripRenderer.textImage(for: pair.0))
        XCTAssertEqual(image.size.height, pairImage.size.height, "a third clock must not grow the strip")
        XCTAssertLessThanOrEqual(image.size.height, 22)
        XCTAssertLessThan(image.size.width, pairImage.size.width + 36, "the extra clock sits in a second column, not a second icon")
    }

    func testFourDesktopSessionsStayUnderOneIcon() throws {
        let (content, _) = try content(payload: [
            "status": "active", "instanceId": "cli", "expiresAt": iso(18 * 60),
            "desktopPurchases": [
                ["holderInstanceId": "b", "model": "fast", "expiresAt": iso(25 * 60)],
                ["holderInstanceId": "c", "model": "fast", "expiresAt": iso(50 * 60)],
                ["holderInstanceId": "d", "model": "fast", "expiresAt": iso(80 * 60)]
            ]
        ])
        XCTAssertEqual(content.groups.count, 1)
        XCTAssertEqual(content.groups[0].metrics.map(\.value), ["18m", "25m", "50m", "1h 20m"])
        XCTAssertTrue(content.groups[0].showsProviderIcon)
        XCTAssertEqual(content.accessibilityText, "Freebuff Session 1 18m, Session 2 25m, Session 3 50m, Session 4 1h 20m")
        let image = try XCTUnwrap(MenuBarStripRenderer.textImage(for: content))
        XCTAssertLessThanOrEqual(image.size.height, 22)
    }

    func testSessionSubtitleDropsRepeatedModelRoutes() {
        XCTAssertNil(FreebuffActiveSession.subtitleModel(from: "deepseek/deepseek-v4-flash"))
        XCTAssertNil(FreebuffActiveSession.subtitleModel(from: "Deepseek/Deepseek-V4-Flash"))
        XCTAssertNil(FreebuffActiveSession.subtitleModel(from: "m-096e75164d"))
        XCTAssertNil(FreebuffActiveSession.subtitleModel(from: " "))
        XCTAssertEqual(FreebuffActiveSession.subtitleModel(from: "fast"), "Fast")
        XCTAssertEqual(FreebuffActiveSession.subtitleModel(from: "Claude"), "Claude")
    }

    func testTimersAdvanceAndDisappearWithoutAnotherNetworkResponse() throws {
        let (advanced, _) = try content(payload: [
            "status": "active", "instanceId": "cli", "expiresAt": iso(42 * 60)
        ], elapsed: 60)
        XCTAssertEqual(advanced.groups.first?.metrics.map(\.value), ["41m"])
        let (expired, _) = try content(payload: [
            "status": "active", "instanceId": "cli", "expiresAt": iso(42 * 60)
        ], elapsed: 42 * 60)
        XCTAssertTrue(expired.isEmpty)
    }

    func testInvalidActiveExpiryIsReportedAsUnreadableData() {
        XCTAssertThrowsError(try content(payload: ["status": "active", "expiresAt": "bad"])) {
            XCTAssertEqual($0 as? FreebuffUsageError, .invalidResponse)
        }
    }

    func testSuccessfulIdlePollClearsPreviouslyActiveExpiryAfterMenuBarMerge() throws {
        let active = try snapshot(payload: [
            "status": "active", "instanceId": "cli", "expiresAt": iso(42 * 60)
        ])
        let idle = try snapshot(payload: ["status": "none"]).mergingMenuBarUpdate(over: active)
        guard case .values(_, _, _, let expiries, _, _) = idle.line(label: "Active Sessions") else {
            return XCTFail("missing explicit idle session metadata")
        }
        XCTAssertTrue(expiries.isEmpty)
    }

    func testActiveSessionWithLinkedChatTitleAppearsInAccessibilityText() throws {
        let (content, daily) = try content(
            payload: [
                "status": "none",
                "desktopPurchases": [
                    ["holderInstanceId": "sess-a", "model": "fast", "expiresAt": iso(18 * 60)],
                    ["holderInstanceId": "sess-b", "model": "fast", "expiresAt": iso(51 * 60)]
                ]
            ],
            sessions: [
                FreebuffActiveSession(instanceID: "sess-a", expiresAt: now.addingTimeInterval(18 * 60), model: "fast",
                                      chatTitle: "MathNotes Chat"),
                FreebuffActiveSession(instanceID: "sess-b", expiresAt: now.addingTimeInterval(51 * 60), model: "fast",
                                      chatTitle: "Backlog Fixes")
            ]
        )
        XCTAssertEqual(content.groups.first?.metrics.map(\.value), ["18m", "51m"])
        let image = try XCTUnwrap(MenuBarStripRenderer.textImage(for: content))
        XCTAssertEqual(image.accessibilityDescription, "Freebuff Session 1 (MathNotes Chat) 18m, Session 2 (Backlog Fixes) 51m")
        XCTAssertEqual(daily.activeSessions.count, 2)
        XCTAssertEqual(daily.activeSessions[0].chatTitle, "MathNotes Chat")
    }

    /// The Daily Hours footer (pace warning + "2 sessions" badge + absolute reset label)
    /// overflows the ~255pt line inside the 320pt panel, which used to truncate the badge
    /// ("2 sess…") and the reset ("Resets to…") together. The footer must stack instead:
    /// same copy, one extra line. The control row (no warning, relative reset) fits one
    /// line, so the stacked render is exactly one footer line taller.
    func testDailyHoursFooterStacksResetUnderSessionsBadgeAtPanelWidth() throws {
        let suiteName = "quotabar.review.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let current = Date()
        // Overflow fixture: spent (flame "Limit reached") + badge + "Resets tomorrow at …".
        // Tomorrow at noon keeps the absolute label on the "tomorrow" branch at any run time.
        let calendar = Calendar.current
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: current))
        let tomorrowNoon = try XCTUnwrap(calendar.date(bySettingHour: 12, minute: 0, second: 0, of: tomorrow))
        let overflow = dailyHoursRow(current: current, used: 33, resetsAt: tomorrowNoon, mode: .absolute)
        XCTAssertEqual(overflow.meterState(now: current), .spent)
        XCTAssertTrue(overflow.boundedTrailingText(now: current)?.hasPrefix("Resets tomorrow at ") == true)
        // Control fixture: same badge, but no warning and a short relative reset — one line.
        let control = dailyHoursRow(current: current, used: 3, resetsAt: current.addingTimeInterval(5 * 3600 + 12 * 60), mode: .relative)
        XCTAssertTrue(control.boundedTrailingText(now: current)?.hasPrefix("Resets in ") == true)

        let overflowHeight = try renderedDailyHoursHeight(overflow, defaults: defaults)
        let controlHeight = try renderedDailyHoursHeight(control, defaults: defaults)
        XCTAssertGreaterThan(controlHeight, 20)
        XCTAssertGreaterThan(overflowHeight, controlHeight + 8,
                             "overflowing footer must gain a second line instead of truncating badge and reset")
    }

    private func dailyHoursRow(current: Date, used: Double, resetsAt: Date, mode: ResetDisplayMode) -> WidgetData {
        var row = WidgetData(title: "Daily Hours", icon: .providerMark("freebuff"), kind: .count, used: used, limit: 33)
        row.countSuffix = "hours"
        row.resetsAt = resetsAt
        row.resetDisplayMode = mode
        row.periodDurationMs = MetricPeriod.dayMs
        row.activeSessions = [
            FreebuffActiveSession(instanceID: "a", expiresAt: current.addingTimeInterval(30 * 60), model: "fast"),
            FreebuffActiveSession(instanceID: "b", expiresAt: current.addingTimeInterval(50 * 60), model: "fast")
        ]
        return row
    }

    private func renderedDailyHoursHeight(_ row: WidgetData, defaults: UserDefaults) throws -> CGFloat {
        let card = DashboardMetricCard { WidgetRowView(data: row, providerID: "freebuff") }
            .padding(.horizontal, 14)
            .frame(width: 320)
            .background(PanelStyleSetting.fallback.trayColor)
            .environment(\.hoverTooltipsDisabled, true)
            .defaultAppStorage(defaults)
        return try XCTUnwrap(ImageRenderer(content: card).nsImage).size.height
    }

    private func iso(_ seconds: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: now.addingTimeInterval(seconds))
    }

    private func snapshot(payload: [String: Any], sessions: [FreebuffActiveSession]? = nil) throws -> ProviderSnapshot {
        var payload = payload
        payload["freebucks"] = ["balance": 215, "wallet": ["balance": 65], "daily": [
            "spent": 15, "limit": 165, "resetAt": iso(4 * 3600)
        ]] as [String: Any]
        let mapped = try FreebuffUsageMapper.map(response: HTTPResponse(
            statusCode: 200, headers: [:], body: JSONSerialization.data(withJSONObject: payload)
        ))
        return ProviderSnapshot(providerID: "freebuff", displayName: "Freebuff", lines: mapped.lines,
                                refreshedAt: now, clearsPriorMenuBarQuotaState: true,
                                activeSessions: sessions ?? mapped.activeSessions)
    }

    private func content(payload: [String: Any], elapsed: TimeInterval = 0, sessions: [FreebuffActiveSession]? = nil) throws -> (MenuBarContent, WidgetData) {
        let provider = FreebuffProvider()
        let descriptors = provider.widgetDescriptors
        let daily = try XCTUnwrap(descriptors.first { $0.id == "freebuff.freebucksDaily" })
        let balance = try XCTUnwrap(descriptors.first { $0.id == "freebuff.freebucksBalance" })
        let defaults = UserDefaults(suiteName: "FreebuffSessionTimerTests.\(UUID())")!
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [provider.provider], descriptors: descriptors),
            providers: [],
            defaults: defaults,
            now: { [now] in now }
        )
        store.snapshots["freebuff"] = try snapshot(payload: payload, sessions: sessions)
        let group = ProviderMetrics(provider: provider.provider, alwaysShownMetrics: [daily, balance], expandedMetrics: [])
        let content = MenuBarContentBuilder.build(groups: [group], now: now.addingTimeInterval(elapsed)) {
            store.data(for: $0)
        }
        return (content, store.data(for: daily))
    }
}
