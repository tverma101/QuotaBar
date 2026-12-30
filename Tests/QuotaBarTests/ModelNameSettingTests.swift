import Foundation
import SwiftUI
import XCTest
@testable import QuotaBar

final class ModelNameSettingTests: XCTestCase {
    func testOnlyModelRoutesAreShortened() {
        for name in ["DeepSeek V4.1 Flash 10/17", "Fast / Long", "https://example.test/flash",
                     "/local/models/fast", "../models/fast", "vendor//fast", "vendor/"] {
            XCTAssertEqual(UsageModelLabel.short(name), name)
        }
        XCTAssertEqual(UsageModelLabel.short("gateway/vendor/flash"), "flash")
    }

    func testChangingOneSourceDoesNotRenameOtherRoutesRequestedModelsOrProviders() throws {
        let model = "vendor/flash"
        var data = try ModelNameSetting.updating(Data(), source: "custom/freebuff-work", model: model, name: "  Work Model  ")
        data = try ModelNameSetting.updating(data, source: "freebuff", model: model, name: "Desktop")
        data = try ModelNameSetting.updating(data, source: "freebuff", model: "\t" + model, name: "Requested")
        let local = ModelNameSetting.read(data, source: "freebuff")
        XCTAssertEqual(local, [model: "Desktop", "\t" + model: "Requested"])
        let ids = [model, "other/flash", "a/slow"]
        XCTAssertEqual(UsageModelLabel.labels(for: ids, preferred: local),
                       [model: "Desktop", "other/flash": "flash", "a/slow": "slow"])
        data = try ModelNameSetting.updating(data, source: "freebuff", model: model, name: nil)
        XCTAssertNil(ModelNameSetting.read(data, source: "freebuff")[model])
        XCTAssertEqual(ModelNameSetting.read(data, source: "custom/freebuff-work")[model], "Work Model")
        XCTAssertEqual(UsageModelLabel.labels(for: ids)[model], model)
    }

    func testMalformedSavedNamesCannotBeOverwrittenAndInvalidEditsAreRejected() {
        for name in ["", " \n", "a\nb", String(repeating: "X", count: 81)] {
            XCTAssertThrowsError(try ModelNameSetting.updating(Data(), source: "codex", model: "one", name: name))
        }
        XCTAssertThrowsError(try ModelNameSetting.updating(Data([1, 2]), source: "codex", model: "one", name: "Test"))
    }

    @MainActor
    func testHeadlessSpeedCardShowsRecordedIDAndSavesAndResetsALocalName() async throws {
        let suite = "ModelNameSettingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = TestLocalInstant.date(2026, 10, 5, 12)
        let id = "vendor/model-fast"
        let totals = GenerationSpeedTotals(tokens: 160, seconds: 2, samples: 1)
        let reading = GenerationSpeedReading(
            today: totals, models: .init(today: [id: totals]),
            points: [.init(finishedMs: Int64(now.timeIntervalSince1970 * 1000) - 100, durationMs: 2_000, outputTokens: 160, model: 0)],
            pointModels: [id]
        )
        let analytics = GenerationSpeedAnalytics(reading: reading, period: .today, now: now, calendar: .current)
        let view = GenerationSpeedProviderCard(
            section: .init(id: .custom("fixture"), title: "Local Proxy", reading: reading),
            analytics: analytics, selection: .init(preset: .today), isHighlighted: false, density: .regular
        )
        .defaultAppStorage(defaults)
        .environment(\.colorScheme, .dark)
        .padding(14)
        .frame(width: 320, height: 420, alignment: .top)
        .background(Color(red: 0.09, green: 0.09, blue: 0.11))
        let clamp = MenuBarPopover.clampHeight, apply = MenuBarPopover.applyHeight
        let panel = HeadlessPanel(rootView: AnyView(view), timing: .fast) { _ in }
        defer {
            panel.screen.windows.forEach { $0.orderOut(nil) }
            panel.screen.stop()
            MenuBarPopover.clampHeight = clamp
            MenuBarPopover.applyHeight = apply
        }
        let folder = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"]
        let output = folder.map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        try await panel.settle()
        let window = try XCTUnwrap(panel.screen.windows.first)
        window.setContentSize(NSSize(width: 320, height: 420))
        try await panel.settle()
        func savedName() -> String? {
            ModelNameSetting.read(defaults.data(forKey: ModelNameSetting.key) ?? Data(), source: "custom/fixture")[id]
        }
        XCTAssertNil(savedName())
        try await panel.perform(.click("Edit Model Name"), output: output)
        XCTAssertTrue(panel.elements().contains { $0.label.contains(id) })
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Work Fast", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await panel.settle()
        if folder != nil { try await panel.perform(.shot("mac-speed-editor"), output: output) }
        try await panel.perform(.click("Save"), output: output)
        XCTAssertEqual(savedName(), "Work Fast")
        XCTAssertTrue(panel.elements().contains { $0.label.contains("Work Fast") })
        try await panel.perform(.click("Edit Model Name"), output: output)
        try await panel.perform(.click("Use Default"), output: output)
        XCTAssertNil(savedName())
        XCTAssertTrue(panel.elements().contains { $0.label.contains("model-fast") })
        XCTAssertEqual(analytics.models.first?.id, id)
        XCTAssertEqual(analytics.models.first?.value(.speed), 80)
    }

    @MainActor
    func testSpeedCardKeepsLongModelNameReadableAlongsideChangeBadge() async throws {
        let suite = "ModelNameSettingTests.width.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = TestLocalInstant.date(2026, 10, 5, 12)
        let id = "deepseek-v4.1-flash-1214"
        let todayTotals = GenerationSpeedTotals(tokens: 1_000, seconds: 10, samples: 12)
        let yesterdayTotals = GenerationSpeedTotals(tokens: 1_200, seconds: 10, samples: 12)
        let reading = GenerationSpeedReading(
            today: todayTotals,
            yesterday: yesterdayTotals,
            models: .init(today: [id: todayTotals], yesterday: [id: yesterdayTotals]),
            points: [
                .init(finishedMs: Int64(now.timeIntervalSince1970 * 1000) - 100, durationMs: 1_000, outputTokens: 100, model: 0)
            ],
            pointModels: [id]
        )
        let analytics = GenerationSpeedAnalytics(reading: reading, period: .today, now: now, calendar: .current)
        let view = GenerationSpeedProviderCard(
            section: .init(id: .custom("fixture"), title: "Factory", reading: reading),
            analytics: analytics, selection: .init(preset: .today), isHighlighted: false, density: .regular
        )
        .defaultAppStorage(defaults)
        .environment(\.colorScheme, .dark)
        .padding(14)
        .frame(width: 320, height: 360, alignment: .top)
        .background(Color(red: 0.09, green: 0.09, blue: 0.11))
        let clamp = MenuBarPopover.clampHeight, apply = MenuBarPopover.applyHeight
        let panel = HeadlessPanel(rootView: AnyView(view), timing: .fast) { _ in }
        defer {
            panel.screen.windows.forEach { $0.orderOut(nil) }
            panel.screen.stop()
            MenuBarPopover.clampHeight = clamp
            MenuBarPopover.applyHeight = apply
        }
        try await panel.settle()
        let window = try XCTUnwrap(panel.screen.windows.first)
        window.setContentSize(NSSize(width: 320, height: 360))
        try await panel.settle()

        let elements = panel.elements()
        let nameElement = try XCTUnwrap(elements.first { $0.label == id })
        let fullWidth = (id as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: DensitySetting.regular.supportingPointSize)
        ]).width
        XCTAssertGreaterThanOrEqual(
            nameElement.frame.width,
            fullWidth - 1,
            "model name should stay untruncated instead of collapsing beside the comparison badge"
        )
        XCTAssertTrue(elements.contains { $0.label == "Edit Model Name" })
        XCTAssertTrue(elements.contains { $0.label.contains("slower than Yesterday") })
    }
}
