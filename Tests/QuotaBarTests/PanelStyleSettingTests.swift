import XCTest
@testable import QuotaBar

final class PanelStyleSettingTests: XCTestCase {
    func testOffsetIsTheDefaultAndListedFirst() {
        XCTAssertEqual(PanelStyleSetting.fallback, .offset)
        XCTAssertEqual(PanelStyleSetting.allCases.first, .offset)
    }

    func testLabelsAreTitleCase() {
        XCTAssertEqual(PanelStyleSetting.allCases.map(\.label), ["Offset", "Outlined", "Ruled", "Flat", "Soft"])
    }

    func testOnlyFlatAndRuledLetRowsMeetThePanelMargin() {
        XCTAssertEqual(PanelStyleSetting.allCases.filter(\.isOpen), [.ruled, .flat])
    }

    func testFlatKeepsTheWarmTrayAndOthersUseThePage() {
        XCTAssertEqual(PanelStyleSetting.flat.trayHex.light, 0xF6F6F4)
        for style in PanelStyleSetting.allCases where style != .flat {
            XCTAssertEqual(style.trayHex.light, 0xFFFFFF, "\(style)")
        }
    }

    func testCurrentFallsBackToOffsetAndReloadsSavedStyle() throws {
        let domain = "quotabar.panel-style-test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        XCTAssertEqual(PanelStyleSetting.current(in: defaults), .offset)
        defaults.set("unknown", forKey: PanelStyleSetting.key)
        XCTAssertEqual(PanelStyleSetting.current(in: defaults), .offset)
        defaults.set("ruled", forKey: PanelStyleSetting.key)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: domain))
        XCTAssertEqual(PanelStyleSetting.current(in: reopened), .ruled)
    }

    func testShadowColorDefaultsToLimeWithTitleCaseLabels() {
        XCTAssertEqual(OffsetShadowColorSetting.fallback, .lime)
        XCTAssertEqual(OffsetShadowColorSetting.allCases.map(\.label),
                       ["Lime", "Mono", "Cobalt", "Violet", "Mint", "Amber"])
    }

    func testMonoShadowFlipsBetweenInkAndWhite() {
        XCTAssertEqual(OffsetShadowColorSetting.mono.hex.light, 0x0A0E0C)
        XCTAssertEqual(OffsetShadowColorSetting.mono.hex.dark, 0xEFF3F0)
    }

    func testSquareStylesUseSquareCornersAndSoftRoundsMore() {
        XCTAssertEqual(PanelStyleSetting.offset.shape(cornerRadius: 8).cornerRadius, 0)
        XCTAssertEqual(PanelStyleSetting.flat.shape(cornerRadius: 8).cornerRadius, 8)
        XCTAssertEqual(PanelStyleSetting.soft.shape(cornerRadius: 8).cornerRadius, 12)
    }
}
