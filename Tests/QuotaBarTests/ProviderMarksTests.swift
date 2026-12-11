import XCTest
@testable import QuotaBar

@MainActor
final class ProviderMarksTests: XCTestCase {
    func testProviderVectorMarksLoadWithoutFallbacks() throws {
        for id in ["claude", "codex", "cursor", "devin", "factory", "grok", "muse"] {
            let mark = try XCTUnwrap(ProviderMarks.mark(for: id), "\(id) should load a vector mark")
            XCTAssertFalse(mark.path.isEmpty, "\(id) mark must carry SVG path data")
            XCTAssertGreaterThan(mark.bounds.width, 0, "\(id) mark must draw a visible path")
            XCTAssertGreaterThan(mark.bounds.height, 0, "\(id) mark must draw a visible path")
        }
    }
}
