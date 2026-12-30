import XCTest
@testable import QuotaBar

@MainActor
final class SavedLayoutsTests: XCTestCase {
    func testNamedLayoutSurvivesReloadAndRecoveryRestoresTheReplacedLayout() throws {
        let suite = "SavedLayoutsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let custom = Provider(id: "custom-fixture", displayName: "Custom Fixture", icon: .providerMark("codex"))
        let registry = WidgetRegistry(providers: [custom], descriptors: [
            .percent(id: "custom-fixture.session", provider: custom, title: "Session")
        ])
        let enablement = ProviderEnablementStore(defaults: defaults)
        let layout = LayoutStore(registry: registry, defaults: defaults, isProviderEnabled: enablement.isEnabled)
        let stores = CustomizationStores.testing(registry: registry, layout: layout, enablement: enablement, defaults: defaults)
        let layouts = SavedLayouts(stores: stores)

        enablement.setEnabled(true, for: custom.id)
        layout.setMetricEnabled("custom-fixture.session", true)
        defaults.set(DensitySetting.compact.rawValue, forKey: DensitySetting.key)
        let entry = try XCTUnwrap(layouts.save(name: " Work ").entries.first)
        XCTAssertEqual(entry.name, "Work")
        XCTAssertThrowsError(try layouts.save(name: "work"))

        defaults.set(DensitySetting.regular.rawValue, forKey: DensitySetting.key)
        defaults.set(false, forKey: AccountNamePrivacySetting.key)
        layout.setMetricEnabled("custom-fixture.session", false)
        let reopened = SavedLayouts(stores: stores)
        let review = try reopened.preview(entry.id)
        XCTAssertFalse(layout.isMetricEnabled("custom-fixture.session"))
        XCTAssertEqual(review.providers, 1)
        XCTAssertNotNil(try reopened.apply(entry.id, reviewed: review).previous)
        XCTAssertTrue(layout.isMetricEnabled("custom-fixture.session"))
        XCTAssertEqual(defaults.string(forKey: DensitySetting.key), DensitySetting.compact.rawValue)
        XCTAssertFalse(defaults.bool(forKey: AccountNamePrivacySetting.key))

        _ = try reopened.apply(nil, reviewed: reopened.preview(nil))
        XCTAssertFalse(layout.isMetricEnabled("custom-fixture.session"))
        XCTAssertEqual(defaults.string(forKey: DensitySetting.key), DensitySetting.regular.rawValue)
        XCTAssertEqual(try reopened.remove(entry.id).entries.count, 0)
    }

    func testHistoryScopesDistinguishAccountsWithoutPublishingTheirNames() {
        let accounts = [(id: "codex@second", name: "Codex — Private Work"), (id: "codex", name: "Codex — Private Home")]
        let options = HistorySourceScope.choices(accounts, hideAccountNames: true)
        XCTAssertEqual(Set(options.map(\.label)), ["All Providers", "Codex · All Accounts", "Codex · Account 1", "Codex · Account 2"])
        XCTAssertTrue(HistorySourceScope.provider("codex").matches("codex@second"))
        XCTAssertFalse(HistorySourceScope.source("codex").matches("codex@second"))
    }
}
