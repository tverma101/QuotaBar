import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

@MainActor
final class DashboardCompactDetailsTests: XCTestCase {
    func testDisclosureRetainsFullWidthAndMinimumTargetInBothDensities() throws {
        for density in DensitySetting.allCases {
            for expanded in [false, true] {
                let view = DashboardProviderDisclosure(isExpanded: expanded, density: density, action: {})
                    .frame(width: 292)
                let image = try XCTUnwrap(ImageRenderer(content: view).nsImage)
                XCTAssertEqual(image.size.width, 292)
                XCTAssertGreaterThanOrEqual(image.size.height, density.providerDisclosureMinHeight)
                XCTAssertLessThanOrEqual(image.size.height, 28, "The small label should not create a tall empty row")
            }
        }
    }
}
