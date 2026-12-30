import SwiftUI
import XCTest
@testable import QuotaBar

@MainActor
final class QuickActionTests: XCTestCase {
    private let providers = [
        (id: "codex", name: "Codex — Personal"),
        (id: "codex@private", name: "Codex — work@example.test"),
        (id: "muse", name: "Músé"),
    ]

    private func layout(defaults: UserDefaults) -> LayoutStore {
        let registry = WidgetRegistry(providers: providers.map {
            Provider(id: $0.id, displayName: $0.name, icon: .providerMark("codex"))
        }, descriptors: [])
        return LayoutStore(registry: registry, defaults: defaults, storageKey: "quick-actions")
    }

    func testRanksTitlesAndAliasesWithoutMakingHiddenIdentitiesSearchable() {
        let actions = QuickAction.actions(providers: providers, maskNames: true, enabled: { $0 != "codex@private" })
        func first(_ query: String) -> QuickAction.Target? { QuickAction.matches(actions, query: query).first?.id }
        XCTAssertEqual(first("tps"), .screen(.generationSpeed))
        XCTAssertEqual(first("Tokens cost History"), .screen(.history))
        XCTAssertEqual(first("restore profile"), .savedLayouts)
        XCTAssertEqual(first("theme"), .settings(.appearance))
        XCTAssertEqual(first("muse"), .provider("muse"))
        XCTAssertEqual(first("2    CODEx"), .provider("codex@private"))
        XCTAssertNil(first("work@example"))
        XCTAssertNil(first("private"))
        XCTAssertNil(first("Personal"))
        let unmasked = QuickAction.actions(providers: providers, maskNames: false, enabled: { _ in true })
        XCTAssertEqual(QuickAction.matches(unmasked, query: "work@example").first?.id, .provider("codex@private"))
    }

    func testKeyboardRoutesPreserveTheSourceAndNeverEnableProvidersOrApplyLayouts() {
        let suite = "QuickActionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let layout = layout(defaults: defaults)
        layout.screen = .generationSpeed
        layout.showsQuickActions = true
        let enabled = layout.isProviderEnabled("codex@private")
        layout.openQuickAction(.provider("codex@private"))
        XCTAssertEqual(layout.screen, .customize)
        XCTAssertEqual(layout.customizeProviderID, "codex@private")
        XCTAssertFalse(layout.showsQuickActions)
        XCTAssertEqual(layout.isProviderEnabled("codex@private"), enabled)
        XCTAssertTrue(layout.navigateBack())
        XCTAssertNil(layout.customizeProviderID)
        XCTAssertTrue(layout.navigateBack())
        XCTAssertEqual(layout.screen, .generationSpeed)
        layout.openQuickAction(.savedLayouts)
        XCTAssertEqual(layout.screen, .settings)
        XCTAssertEqual(layout.settingsPage, .tools)
        layout.showsQuickActions = true
        layout.resetForPopoverClose()
        XCTAssertEqual(layout.screen, .dashboard)
        XCTAssertFalse(layout.showsQuickActions)
    }

    func testHeadlessSearchActivatesTheSelectedResultAndEscapeDismissesOnlyTheOverlay() async throws {
        let suite = "QuickActionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AccountNamePrivacySetting.key)
        let layout = layout(defaults: defaults)
        layout.screen = .history
        layout.showsQuickActions = true
        let root = Probe(layout: layout).defaultAppStorage(defaults)
            .environment(\.colorScheme, .dark)
            .frame(width: 320, height: 430)
            .background(Color(red: 0.09, green: 0.09, blue: 0.11))
        let clamp = MenuBarPopover.clampHeight, apply = MenuBarPopover.applyHeight
        let panel = HeadlessPanel(rootView: AnyView(root), timing: .fast) { _ in }
        defer {
            panel.screen.windows.forEach { $0.orderOut(nil) }
            panel.screen.stop()
            MenuBarPopover.clampHeight = clamp
            MenuBarPopover.applyHeight = apply
        }
        try await panel.settle(timeout: .seconds(6))
        let window = try XCTUnwrap(panel.screen.windows.first)
        window.setContentSize(NSSize(width: 320, height: 430))
        try await panel.settle(timeout: .seconds(6))
        if let folder = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
            try await panel.perform(.shot("mac-quick-actions"), output: URL(fileURLWithPath: folder))
        }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("codex", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await panel.settle(timeout: .seconds(6))
        let items = panel.elements().map(\.label)
        XCTAssertFalse(items.contains { $0.contains("work@example") })
        XCTAssertTrue(items.contains { $0.contains("Account 2") })
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        try await panel.settle(timeout: .seconds(6))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await panel.settle(timeout: .seconds(6))
        XCTAssertEqual(layout.customizeProviderID, "codex@private")
        XCTAssertFalse(layout.showsQuickActions)
        layout.showsQuickActions = true
        try await panel.settle(timeout: .seconds(6))
        let fresh = try XCTUnwrap(window.firstResponder as? NSTextView)
        fresh.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await panel.settle(timeout: .seconds(6))
        XCTAssertFalse(layout.showsQuickActions)
        XCTAssertEqual(layout.screen, .customize)
    }

    private struct Probe: View {
        let layout: LayoutStore
        var body: some View {
            Text(layout.screen == .history ? "Usage History" : "Customize")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(layout.showsQuickActions)
                .overlay {
                    if layout.showsQuickActions { QuickActionsView().environment(layout) }
                }
        }
    }
}
