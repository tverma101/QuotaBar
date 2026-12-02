import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

@MainActor
final class UsageTrendPopoverTests: XCTestCase {
    @MainActor
    private final class RecordingPopover: NSPopover {
        private var presented = false
        private(set) var position: NSRect?
        private(set) var edge: NSRectEdge?
        private(set) var closeCount = 0
        override var isShown: Bool { presented }

        override func show(relativeTo positioningRect: NSRect, of positioningView: NSView, preferredEdge: NSRectEdge) {
            position = positioningRect
            edge = preferredEdge
            presented = true
        }

        override func performClose(_ sender: Any?) {
            closeCount += 1
            presented = false
        }
    }

    private func makeHiddenWindow(anchoring anchor: NSView) -> NSWindow {
        let window = NSWindow(contentRect: anchor.bounds, styleMask: .borderless, backing: .buffered, defer: true)
        // A programmatically created NSWindow releases itself on close, which over-releases it under
        // ARC and crashes the test's autorelease pool drain.
        window.isReleasedWhenClosed = false
        window.contentView = anchor
        return window
    }

    func testHoverPopoverOwnsDismissalAndHonorsReduceMotion() {
        var isPresented = true
        let popover = RecordingPopover()
        let controller = HoverPopoverController(
            isPresented: Binding(
                get: { isPresented },
                set: { isPresented = $0 }
            ),
            makePopover: { popover }
        )
        // Application-owned dismissal: taps elsewhere in the panel must not tear the popover down.
        XCTAssertEqual(controller.popover.behavior, .applicationDefined)
        let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 20))
        let window = makeHiddenWindow(anchoring: anchor)
        defer { window.close() }

        controller.update(
            content: AnyView(Text("Detail").frame(width: 100, height: 50)),
            reduceAnimations: true,
            anchor: anchor
        )
        XCTAssertFalse(controller.popover.animates, "reduced motion presents without the fade")

        controller.update(
            content: AnyView(Text("Detail").frame(width: 100, height: 50)),
            reduceAnimations: false,
            anchor: anchor
        )
        XCTAssertTrue(controller.popover.animates, "the standard motion setting keeps the fade")
        XCTAssertFalse(window.isVisible)
    }

    func testClosedPopoverSkipsHiddenContentSizing() {
        var isPresented = false
        let controller = HoverPopoverController(isPresented: Binding(
            get: { isPresented },
            set: { isPresented = $0 }
        ))
        let originalSize = NSSize(width: 17, height: 19)
        controller.popover.contentSize = originalSize

        controller.update(
            content: AnyView(Color.clear.frame(width: 300, height: 200)),
            reduceAnimations: true,
            anchor: NSView()
        )

        XCTAssertEqual(controller.popover.contentSize, originalSize)
    }

    func testDismissAllClosesPresentedPopoverImmediately() {
        var isPresented = true
        let popover = RecordingPopover()
        let controller = HoverPopoverController(
            isPresented: Binding(
                get: { isPresented },
                set: { isPresented = $0 }
            ),
            makePopover: { popover }
        )
        let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 20))
        let window = makeHiddenWindow(anchoring: anchor)
        defer { window.close() }

        controller.update(
            content: AnyView(Text("Detail").frame(width: 100, height: 50)),
            reduceAnimations: true,
            anchor: anchor
        )
        XCTAssertTrue(popover.isShown)
        XCTAssertEqual(popover.position, anchor.bounds)
        XCTAssertEqual(popover.edge, .minY)

        isPresented = false
        HoverPopoverController.dismissAll()

        XCTAssertEqual(popover.closeCount, 1)
        XCTAssertFalse(popover.isShown)
        XCTAssertFalse(window.isVisible)
    }
}
