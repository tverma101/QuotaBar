import XCTest
@testable import QuotaBar

final class ProviderCustomizationTests: XCTestCase {
    @MainActor
    func testCustomizationUsesTheRegisteredProvidersAndTheirSavedLayout() async throws {
        let name = "ProviderCustomizationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let muse = MuseProvider()
        let factory = FactoryProvider()
        let registry = WidgetRegistry.from([muse, factory])
        let enablement = ProviderEnablementStore(defaults: defaults)
        enablement.seedEnabledProviders([])
        let layout = LayoutStore(registry: registry, defaults: defaults, isProviderEnabled: enablement.isEnabled)
        let run = { (args: [String]) in
            try ProviderCustomizationCLI.apply(.parse(args), to: .testing(
                registry: registry, layout: layout, enablement: enablement, defaults: defaults)).providers
        }
        XCTAssertEqual(try run(["list"]).map(\.id), registry.providers.map(\.id))
        XCTAssertEqual(try run(["show", "muse"]).first?.enabled, false)
        XCTAssertEqual(try run(["enable", "muse"]).first?.enabled, true)
        XCTAssertEqual(try run(["menu-bar", "muse", "hide"]).first?.menuBarVisible, false)
        let metricID = try XCTUnwrap(muse.widgetDescriptors.first(where: { $0.isSpendTile }).map(\.id))
        XCTAssertEqual(try run(["metric", metricID, "hide"]).first?.metrics?.first(where: { $0.id == metricID })?.visible, false)
        XCTAssertEqual(try run(["metric", metricID, "show"]).first?.metrics?.first(where: { $0.id == metricID })?.visible, true)
        XCTAssertEqual(try run(["metric", metricID, "on-demand"]).first?.metrics?.first(where: { $0.id == metricID })?.onDemand, true)
        let trend = try XCTUnwrap(muse.widgetDescriptors.first(where: { !$0.pinnable }))
        XCTAssertThrowsError(try run(["metric", trend.id, "pin"]))
        XCTAssertThrowsError(try run(["enable", "unknown"]))
        XCTAssertEqual(ProviderEnablementStore(defaults: defaults).isEnabled("muse"), true)
        XCTAssertEqual(ProviderEnablementStore(defaults: defaults).isEnabled("factory"), false)
        XCTAssertEqual(LayoutStore(registry: registry, defaults: defaults).isMenuBarProviderVisible(for: "muse"), false)
    }
}

extension CustomizationStores {
    /// Real stores on throwaway defaults, with nothing that reaches macOS.
    @MainActor
    static func testing(registry: WidgetRegistry, layout: LayoutStore, enablement: ProviderEnablementStore,
                        dataStore: WidgetDataStore? = nil, defaults: UserDefaults) -> Self {
        Self(
            registry: registry, layout: layout, enablement: enablement,
            dataStore: dataStore ?? WidgetDataStore(registry: registry, providers: [], defaults: defaults),
            defaults: defaults, snooze: MenuBarSnoozeStore(defaults: defaults),
            transparency: PopoverTransparencyStore(defaults: defaults),
            privacy: MenuBarPrivacyStore(defaults: defaults, probe: { false }, installChangeNotifications: { _ in }),
            notifications: NotificationSettingsStore(defaults: defaults),
            launchAtLogin: LaunchAtLoginSetting(currentStatus: { false }, setEnabled: { _ in throw CocoaError(.featureUnsupported) }),
            analytics: ({ true }, { _ in }), requestNotificationPermission: {}
        )
    }
}
