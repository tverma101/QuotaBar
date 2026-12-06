import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

/// A tall panel leaves hovered spend rows near the bottom of the screen. Expanding Other in the
/// model breakdown then pushed the popover past the screen edge, because NSPopover neither shrinks
/// nor scrolls content that fits on neither side. The popover now sizes to the room on screen.
@MainActor
final class HoverPopoverFitTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1512, height: 944)

    func testBudgetUsesTheRoomierSideOfTheAnchor() {
        let nearBottom = CGRect(x: 100, y: 200, width: 200, height: 24)
        XCTAssertEqual(HoverPopoverController.availableContentHeight(anchor: nearBottom, visibleFrame: screen),
                       944 - 224 - 28, "room above wins when the row sits low")

        let nearTop = CGRect(x: 100, y: 800, width: 200, height: 24)
        XCTAssertEqual(HoverPopoverController.availableContentHeight(anchor: nearTop, visibleFrame: screen),
                       800 - 28, "room below wins when the row sits high")
    }

    func testBudgetKeepsAUsableFloor() {
        let cramped = CGRect(x: 0, y: 0, width: 200, height: 944)
        XCTAssertEqual(HoverPopoverController.availableContentHeight(anchor: cramped, visibleFrame: screen), 120)
    }

    func testContributorListShrinksToTheRoomLeftOnScreen() {
        XCTAssertEqual(ModelUsageDetail.contributorListHeight(available: nil, foldedHeight: 300), 260)
        XCTAssertEqual(ModelUsageDetail.contributorListHeight(available: 900, foldedHeight: 300), 260)
        XCTAssertEqual(ModelUsageDetail.contributorListHeight(available: 500, foldedHeight: 300), 192)
        XCTAssertEqual(ModelUsageDetail.contributorListHeight(available: 320, foldedHeight: 300), 96,
                       "never collapses below a few rows")
        XCTAssertEqual(ModelUsageDetail.contributorListHeight(available: 500, foldedHeight: 0), 260,
                       "an unmeasured popover keeps the usual cap")
    }

    func testContributorListHugsShortListsAndCapsLongOnes() {
        let short = fittingHeight(contributors: 2, maxHeight: 260)
        XCTAssertGreaterThan(short, 20)
        XCTAssertLessThan(short, 120, "a short list hugs its rows instead of reserving the cap")

        let long = fittingHeight(contributors: 40, maxHeight: 150)
        XCTAssertEqual(long, 150, accuracy: 1, "a long list scrolls inside the cap")
    }

    private func fittingHeight(contributors count: Int, maxHeight: CGFloat) -> CGFloat {
        let contributors = (0..<count).map {
            ModelUsageVariant(model: "model-\($0)", totalTokens: 1_000 * ($0 + 1), costUSD: Double($0))
        }
        let host = NSHostingView(rootView: ModelContributorList(contributors: contributors, maxHeight: maxHeight)
            .frame(width: 250))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }
}
