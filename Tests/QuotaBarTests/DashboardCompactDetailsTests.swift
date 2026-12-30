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

    func testSpendGridWrapsAtNarrowWidthAndSharesDisclosureSpacing() throws {
        func height(width: CGFloat, density: DensitySetting, followsDisclosure: Bool) throws -> CGFloat {
            let strip = DashboardSpendStrip(count: 3, density: density, followsDisclosure: followsDisclosure) {
                ForEach(0..<3) { _ in Rectangle().fill(Color.red).frame(height: 20) }
            }
            .frame(width: width)
            let image = try XCTUnwrap(ImageRenderer(content: strip).nsImage)
            XCTAssertEqual(image.size.width, width)
            return image.size.height
        }

        for density in DensitySetting.allCases {
            let ordinary = try height(width: 286, density: density, followsDisclosure: false)
            let adjacent = try height(width: 286, density: density, followsDisclosure: true)
            let narrow = try height(width: 212, density: density, followsDisclosure: true)
            XCTAssertEqual(ordinary, 20 + 2 * density.spendStripPadding, accuracy: 1,
                           "A card in the 320-point panel is about 288 points wide; its three cells occupy one row")
            XCTAssertEqual(ordinary - adjacent,
                           density.spendStripPadding - density.rowInnerSpacing, accuracy: 1,
                           "The disclosure replaces the separate strip divider's top spacing")
            XCTAssertGreaterThan(narrow, adjacent + 15, "Narrow strips should wrap instead of squeezing all three figures")
        }
    }

    /// Synthetic review images from the same production views, not a screenshot of anyone's account.
    /// Set QUOTABAR_REVIEW_IMAGE_DIR to inspect native rendering at the ordinary and narrower widths.
    func testExpandedSpendFiguresRenderForReview() throws {
        let suite = "quotabar.review.compact-details.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let icon: IconSource = .providerMark("devin")
        let figures: [WidgetData] = [
            WidgetData(title: "Today", icon: icon, kind: .dollars, used: 0,
                       values: [.init(number: 0, kind: .dollars),
                                .init(number: 0, kind: .count, label: "tokens")], isUsagePeriod: true),
            WidgetData(title: "Yesterday", icon: icon, kind: .dollars, used: 216.15,
                       values: [.init(number: 216.15, kind: .dollars),
                                .init(number: 1_800_000_000, kind: .count, label: "tokens")], isUsagePeriod: true),
            WidgetData(title: "30 Days", icon: icon, kind: .dollars, used: 1_500,
                       values: [.init(number: 1_500, kind: .dollars, isLowerBound: true),
                                .init(number: 12_900_000_000, kind: .count, label: "tokens")], isUsagePeriod: true)
        ]
        let zero = WidgetRowView.statParts(of: figures[0].unboundedDetail)
        XCTAssertEqual(zero.primary, "$0.00")
        XCTAssertEqual(zero.secondary, "0 tokens")
        XCTAssertTrue(WidgetRowView.statParts(of: figures[2].unboundedDetail).primary.hasPrefix("≥"))
        for density in DensitySetting.allCases {
            defaults.set(density.rawValue, forKey: DensitySetting.key)
            for width in [CGFloat(292), CGFloat(212)] {
                let card = DashboardMetricCard {
                    WidgetRowView(data: WidgetData(title: "Weekly", icon: icon,
                                                   kind: .percent, used: 85, limit: 100))
                    DashboardProviderDisclosure(isExpanded: true, density: density, action: {})
                    DashboardSpendStrip(count: figures.count, density: density, followsDisclosure: true) {
                        ForEach(figures.indices, id: \.self) { index in
                            WidgetRowView(data: figures[index], presentation: .stat)
                        }
                    }
                }
                .frame(width: width)
                .padding(14)
                .background(PanelStyleSetting.fallback.trayColor)
                .environment(\.colorScheme, .dark)
                .defaultAppStorage(defaults)
                let image = try XCTUnwrap(ImageRenderer(content: card).nsImage)
                XCTAssertEqual(image.size.width, width + 28)
                let png = try XCTUnwrap(ShareCardRenderer.pngData(from: image))
                XCTAssertGreaterThan(png.count, 2_000)
                if let directory = ProcessInfo.processInfo.environment["QUOTABAR_REVIEW_IMAGE_DIR"] {
                    try png.write(to: URL(fileURLWithPath: directory)
                        .appendingPathComponent("compact-spend-\(density.rawValue)-\(Int(width + 28)).png"))
                }
            }
        }
    }
}
