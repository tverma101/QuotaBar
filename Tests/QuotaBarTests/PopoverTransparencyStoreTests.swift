import XCTest
@testable import QuotaBar

@MainActor
final class PopoverTransparencyStoreTests: XCTestCase {
    private func makeDefaults(_ name: String) -> UserDefaults {
        let suiteName = "QuotaBarTests.Transparency.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func makeStore(
        _ defaults: UserDefaults,
        reduceTransparency: Bool = false,
        increaseContrast: Bool = false
    ) -> PopoverTransparencyStore {
        PopoverTransparencyStore(defaults: defaults,
                                 reduceTransparency: reduceTransparency,
                                 increaseContrast: increaseContrast)
    }

    func testIncreaseTransparencyDefaultsOffAndPersistsBothTransitions() {
        let defaults = makeDefaults("persist")
        let store = makeStore(defaults)
        XCTAssertFalse(store.increaseTransparency)
        XCTAssertEqual(store.effectiveStyle, .opaque)

        store.increaseTransparency = true
        let reloaded = makeStore(defaults)
        XCTAssertTrue(reloaded.increaseTransparency)
        XCTAssertEqual(reloaded.effectiveStyle, .increased)
        XCTAssertEqual(reloaded.surfaceTreatment, .translucent)

        store.increaseTransparency = false
        XCTAssertFalse(makeStore(defaults).increaseTransparency)
        XCTAssertEqual(store.effectiveStyle, .opaque)
    }

    func testExistingReadablePreferenceAndUnrelatedSettingsSurviveUpgrade() {
        // The removed visual states were runtime-only; the existing persisted base preference
        // is the complete fallback on relaunch. Opening the store must not rewrite any setting.
        for increased in [false, true] {
            let defaults = makeDefaults("existing")
            defaults.set(increased, forKey: PopoverTransparencyStore.key)
            defaults.set("compact", forKey: "fixture-density")
            let store = makeStore(defaults)
            XCTAssertEqual(store.increaseTransparency, increased)
            XCTAssertEqual(store.effectiveStyle, increased ? .increased : .opaque)
            XCTAssertEqual(defaults.bool(forKey: PopoverTransparencyStore.key), increased)
            XCTAssertEqual(defaults.string(forKey: "fixture-density"), "compact")
        }
    }

    func testSystemAccessibilityOverridesTransparencyWithoutResettingPreference() {
        for (reduce, contrast) in [(true, false), (false, true), (true, true)] {
            let defaults = makeDefaults("accessibility")
            defaults.set(true, forKey: PopoverTransparencyStore.key)
            let store = makeStore(defaults, reduceTransparency: reduce, increaseContrast: contrast)
            XCTAssertTrue(store.increaseTransparency)
            XCTAssertTrue(store.isPaused)
            XCTAssertEqual(store.effectiveStyle, .opaque)
            XCTAssertEqual(store.surfaceTreatment, .opaque)
            XCTAssertTrue(defaults.bool(forKey: PopoverTransparencyStore.key))
            XCTAssertEqual(makeStore(defaults).effectiveStyle, .increased)
        }
    }

    func testPopoverShownIsNeverPersistedOrChangesAppearance() {
        let defaults = makeDefaults("shown")
        let store = makeStore(defaults)
        store.increaseTransparency = true
        store.setPopoverShown(true)
        XCTAssertTrue(store.popoverShown)
        XCTAssertEqual(store.effectiveStyle, .increased)
        XCTAssertFalse(makeStore(defaults).popoverShown, "not persisted")
        store.setPopoverShown(false)
        XCTAssertFalse(store.popoverShown)
        XCTAssertEqual(store.effectiveStyle, .increased)
    }

    func testResetToDefaultsOnlyResetsTransparency() {
        let defaults = makeDefaults("reset")
        defaults.set("compact", forKey: "fixture-density")
        let store = makeStore(defaults)
        store.increaseTransparency = true
        store.resetToDefaults()
        XCTAssertFalse(store.increaseTransparency)
        XCTAssertEqual(store.effectiveStyle, .opaque)
        XCTAssertFalse(makeStore(defaults).increaseTransparency)
        XCTAssertEqual(defaults.string(forKey: "fixture-density"), "compact")
    }
}
