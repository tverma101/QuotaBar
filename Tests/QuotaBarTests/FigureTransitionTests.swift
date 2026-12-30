import Foundation
import XCTest

/// Rolling digits cost memory that never comes back: CoreGraphics caches every font size an animation
/// passes through, for the life of the process. Figures crossfade through `figureTransition()` instead.
final class FigureTransitionTests: XCTestCase {
    func testNoViewUsesTheRollingDigitTransition() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/QuotaBar")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)

        let offenders = try files
            .filter { try String(contentsOf: $0, encoding: .utf8).contains(".numericText(") }
            .map(\.lastPathComponent)
        XCTAssertEqual(offenders, [], "use figureTransition() instead of numericText")
    }
}
