import XCTest
import AppKit
@testable import QuotaBar

/// The SwiftUI and AppKit tray use the same fully opaque color under the opaque treatment.
final class PopoverSurfaceOpacityTests: XCTestCase {
    private let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]

    func testEveryTrayIsFullyOpaqueInBothAppearances() {
        for style in PanelStyleSetting.allCases {
            assertOpaque(style.trayNSColor, label: style.label)
        }
    }

    /// Resolves the dynamic (light/dark) color in each appearance and asserts it is fully opaque.
    private func assertOpaque(_ color: NSColor, label: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        for name in appearances {
            guard let appearance = NSAppearance(named: name) else {
                XCTFail("missing appearance \(name.rawValue)", file: file, line: line)
                continue
            }
            appearance.performAsCurrentDrawingAppearance {
                guard let resolved = color.usingColorSpace(.sRGB) else {
                    XCTFail("could not resolve \(label) color in \(name.rawValue)", file: file, line: line)
                    return
                }
                XCTAssertEqual(resolved.alphaComponent, 1, accuracy: 0.0001,
                               "\(label) surface must be fully opaque in \(name.rawValue)",
                               file: file, line: line)
            }
        }
    }
}
