import XCTest
@testable import QuotaBar

final class PopoverTransparencyStyleTests: XCTestCase {
    private func resolve(
        increase: Bool = false,
        reduceTransparency: Bool = false,
        increaseContrast: Bool = false
    ) -> PopoverTransparencyStyle {
        PopoverTransparencyStyle.resolve(
            increaseTransparency: increase,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )
    }

    func testReadableStylesFollowTransparencyPreference() {
        XCTAssertEqual(resolve(), .opaque)
        XCTAssertEqual(resolve(increase: true), .increased)
    }

    func testEitherAccessibilitySettingOverridesTranslucency() {
        for (reduce, contrast) in [(true, false), (false, true), (true, true)] {
            for increase in [false, true] {
                XCTAssertEqual(
                    resolve(increase: increase, reduceTransparency: reduce, increaseContrast: contrast),
                    .opaque
                )
            }
        }
    }

    func testSurfaceTreatmentAndChromeBackingPerStyle() {
        XCTAssertEqual(PopoverTransparencyStyle.opaque.surfaceTreatment, .opaque)
        XCTAssertEqual(PopoverTransparencyStyle.increased.surfaceTreatment, .translucent)
        XCTAssertFalse(PopoverTransparencyStyle.opaque.needsChromeLegibilityBacking)
        XCTAssertTrue(PopoverTransparencyStyle.increased.needsChromeLegibilityBacking)
    }

    func testBothStylesKeepTextFullyOpaqueAndWindowShadow() {
        for style in [PopoverTransparencyStyle.opaque, .increased] {
            XCTAssertEqual(style.windowAlpha, 1)
            XCTAssertTrue(style.wantsShadow)
        }
    }
}
