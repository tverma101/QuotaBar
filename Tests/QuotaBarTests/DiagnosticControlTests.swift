import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

final class DiagnosticControlTests: XCTestCase {
    func testCommandsAreExplicitAndProviderInputIsTyped() {
        XCTAssertEqual(DiagnosticRequest(command: "show", providerID: nil), .show(providerID: nil))
        XCTAssertEqual(DiagnosticRequest(command: "show", providerID: "freebuff"), .show(providerID: "freebuff"))
        XCTAssertEqual(DiagnosticRequest(command: "close", providerID: nil), .close)
        XCTAssertEqual(DiagnosticRequest(command: "refresh", providerID: " freebuff "), .refresh(providerID: "freebuff"))
        XCTAssertEqual(DiagnosticRequest(command: "refresh", providerID: " "), .refresh(providerID: nil))
        XCTAssertNil(DiagnosticRequest(command: "refresh", providerID: 17))
        XCTAssertNil(DiagnosticRequest(command: "reset", providerID: nil))
    }

    func testCaptureAcceptsOnlyANonceAndKnownMode() {
        let id = UUID()
        XCTAssertEqual(
            DiagnosticRequest(command: "panelSnapshot", providerID: nil, requestID: id.uuidString, mode: "tps"),
            .panelSnapshot(id: id, mode: .tps)
        )
        XCTAssertNil(DiagnosticRequest(command: "panelSnapshot", providerID: nil, requestID: "../capture"))
        XCTAssertNil(DiagnosticRequest(command: "panelSnapshot", providerID: nil, requestID: id.uuidString, mode: "settings"))
    }

    @MainActor
    func testCaptureUsesTheOrderedPanelWithoutMakingItKey() throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSScreen.screens.isEmpty, "The panel capture requires a WindowServer session.")
        let panel = NSPanel(
            contentRect: .init(x: -10_000, y: -10_000, width: 120, height: 70),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = NSHostingView(rootView: Text("QuotaBar Fixture")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.blue))
        panel.alphaValue = 0
        let focusBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }

        let snapshot = try DiagnosticPanelSnapshot.capture(id: UUID(), panel: panel, screen: .generationSpeed)
        defer { try? FileManager.default.removeItem(atPath: snapshot.png) }

        XCTAssertEqual(snapshot.screen, "tps")
        XCTAssertFalse(snapshot.panelIsKey)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, focusBefore)
        let png = try Data(contentsOf: URL(fileURLWithPath: snapshot.png))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertGreaterThan(bitmap.pixelsWide, 0)
        XCTAssertEqual(bitmap.pixelsWide, snapshot.width)
        XCTAssertEqual(bitmap.pixelsHigh, snapshot.height)
        let pixel = try XCTUnwrap(bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(pixel.blueComponent, pixel.redComponent)
    }
}
