import XCTest
@testable import QuotaBar

@MainActor
final class NotificationSettingsStoreTests: XCTestCase {
    func testResetToDefaultsTurnsAllTriggersOffAndPersists() {
        let defaults = TestUserDefaults()
        let store = NotificationSettingsStore(defaults: defaults)
        store.underTenPercent = true
        store.healthyToClose = true
        store.closeToRunningOut = true

        store.resetToDefaults()

        XCTAssertFalse(store.anyEnabled)
        // A second store on the same suite must load the defaults back, not the pre-reset values.
        let reloaded = NotificationSettingsStore(defaults: defaults)
        XCTAssertFalse(reloaded.underTenPercent)
        XCTAssertFalse(reloaded.healthyToClose)
        XCTAssertFalse(reloaded.closeToRunningOut)
    }
}
