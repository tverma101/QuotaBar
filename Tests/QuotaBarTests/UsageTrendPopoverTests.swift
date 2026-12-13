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
        private(set) var showCount = 0
        private(set) var closeCount = 0
        override var isShown: Bool { presented }

        override func show(relativeTo positioningRect: NSRect, of positioningView: NSView, preferredEdge: NSRectEdge) {
            position = positioningRect
            edge = preferredEdge
            presented = true
            showCount += 1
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

    private func makeVisibleWindow(anchoring anchor: NSView) -> NSWindow {
        let window = makeHiddenWindow(anchoring: anchor)
        window.orderFrontRegardless()
        XCTAssertTrue(window.isVisible)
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
        let window = makeVisibleWindow(anchoring: anchor)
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
    }

    /// A show requested while the anchor's window is still ordered out — the dashboard panel
    /// mounts and lays out its rows before it orders front — must not be dropped: real
    /// `NSPopover.show` silently no-ops there, and ordering the window front afterwards fires
    /// no `viewDidMoveToWindow` and no guaranteed SwiftUI update to retry it.
    func testShowDeferredUntilAnchorWindowBecomesVisible() async {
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
        XCTAssertEqual(popover.showCount, 0, "no show attempt while the anchor window is hidden")

        // The enclosing dashboard opens. No further update arrives — the retry must land it.
        window.orderFrontRegardless()
        await waitUntil({ popover.isShown }, timeout: .seconds(2), "deferred show lands once the window is visible")
        XCTAssertEqual(popover.showCount, 1)
        XCTAssertEqual(popover.position, anchor.bounds)
        XCTAssertEqual(popover.edge, .minY)
    }

    /// A deferred show must respect dismissal: flipping the binding (the hover coordinator's
    /// close) or dismantling the anchor (`dismissWithoutUpdatingBinding`, which bypasses the
    /// binding) cancels the pending request instead of showing it when the window opens.
    func testDeferredShowDoesNotLandAfterDismiss() async {
        for dismiss in ["binding", "dismantle"] {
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
            XCTAssertEqual(popover.showCount, 0, "[\(dismiss)] deferred while hidden")

            if dismiss == "binding" {
                isPresented = false
            } else {
                controller.dismissWithoutUpdatingBinding()
            }
            window.orderFrontRegardless()
            try? await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(popover.showCount, 0, "[\(dismiss)] a dismissed pending show never lands")
        }
    }

    /// A windowless anchor (the representable's first pass, before SwiftUI inserts it) must
    /// defer without calling `show` — AppKit throws for a windowless positioning view — and
    /// the pending content applies once the anchor lands in a visible window.
    func testWindowlessAnchorDefersUntilItLandsInAVisibleWindow() {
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

        controller.update(
            content: AnyView(Text("Detail").frame(width: 100, height: 50)),
            reduceAnimations: true,
            anchor: anchor
        )
        XCTAssertEqual(popover.showCount, 0, "no show attempt without a window")

        let window = makeVisibleWindow(anchoring: anchor)
        defer { window.close() }
        controller.synchronize(with: anchor)
        XCTAssertTrue(popover.isShown, "the pending show applies once the anchor is in a visible window")
        XCTAssertEqual(popover.position, anchor.bounds)
    }
}
