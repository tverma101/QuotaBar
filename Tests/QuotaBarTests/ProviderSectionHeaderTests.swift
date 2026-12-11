import SwiftUI
import XCTest
@testable import QuotaBar

@MainActor
final class ProviderSectionHeaderTests: XCTestCase {
    func testRefreshingHeaderReservesSpaceForSpinner() throws {
        let provider = Provider(id: "test", displayName: "Test", icon: .providerMark("codex"))
        func width(refreshing: Bool) throws -> CGFloat {
            let header = ProviderSectionHeader(provider: provider, refreshing: refreshing)
                .fixedSize()
            return try XCTUnwrap(ImageRenderer(content: header).nsImage).size.width
        }
        XCTAssertGreaterThan(try width(refreshing: true), try width(refreshing: false))
    }
}
