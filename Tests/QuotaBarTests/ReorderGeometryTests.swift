import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

final class ReorderGeometryTests: XCTestCase {
    @MainActor
    func testScrollingMovesTheContentOriginWithoutChangingRowFrames() async throws {
        let frameStore = ReorderFrameStore()
        let panelSpace = "test-panel"
        let view = PopoverScrollView {
            VStack(spacing: 0) {
                ForEach(0..<20) { index in
                    Color.clear.frame(width: 100, height: 40)
                        .reorderFrame(id: String(index), in: frameStore)
                }
            }
            .reorderContent(in: panelSpace, frameStore: frameStore)
        }
        .frame(width: 100, height: 120)
        .coordinateSpace(name: panelSpace)
        let host = NSHostingView(rootView: view)
        host.setFrameSize(NSSize(width: 100, height: 120))
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(Self.findScrollView(in: host))
        let original = try XCTUnwrap(frameStore.panelFrame(for: "5"))
        let rowFrames = frameStore.frames
        XCTAssertEqual(rowFrames.count, 20)

        let clipView = scroll.contentView
        let scrolledOrigin = CGPoint(x: clipView.bounds.minX, y: clipView.bounds.minY + 160)
        clipView.scroll(to: scrolledOrigin)
        scroll.reflectScrolledClipView(clipView)
        // AppKit forwards the native bounds change to SwiftUI on the next update.
        let deadline = ContinuousClock.now + .seconds(TestLimit.hang)
        while frameStore.panelFrame(for: "5") == original, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }

        XCTAssertEqual(clipView.bounds.minY, scrolledOrigin.y, accuracy: 1)
        XCTAssertEqual(frameStore.frames, rowFrames)
        let moved = try XCTUnwrap(frameStore.panelFrame(for: "5"))
        XCTAssertEqual(moved.minY, original.minY - 160, accuracy: 1)
        XCTAssertEqual(reorderTarget(
            at: frameStore.contentPoint(for: CGPoint(x: moved.midX, y: moved.midY)),
            in: frameStore.frames,
            excluding: "4",
            orderedIDs: ["4", "5"]
        ), "5")
    }

    @MainActor
    private static func findScrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { findScrollView(in: $0) }.first
    }

    @MainActor
    func testLazyRowRegistersAgainWhenItReturnsToView() async throws {
        let frameStore = ReorderFrameStore()
        let panelSpace = "lazy-panel"
        let view = PopoverScrollView {
            LazyVStack(spacing: 0) {
                ForEach(0..<80) { index in
                    Color.clear.frame(width: 100, height: 40)
                        .reorderFrame(id: String(index), in: frameStore)
                }
            }
            .reorderContent(in: panelSpace, frameStore: frameStore)
        }
        .frame(width: 100, height: 120)
        .coordinateSpace(name: panelSpace)
        let host = NSHostingView(rootView: view)
        host.setFrameSize(NSSize(width: 100, height: 120))
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(Self.findScrollView(in: host))
        let beginning = try XCTUnwrap(frameStore.frames["0"])

        func scrollAndWait(to y: CGFloat, until condition: () -> Bool) async throws {
            let clipView = scroll.contentView
            clipView.scroll(to: CGPoint(x: clipView.bounds.minX, y: y))
            scroll.reflectScrolledClipView(clipView)
            let deadline = ContinuousClock.now + .seconds(TestLimit.hang)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertTrue(condition())
        }

        try await scrollAndWait(to: 1_200) {
            frameStore.frames["0"] == nil && frameStore.frames["30"] != nil
        }
        try await scrollAndWait(to: 0) {
            frameStore.frames["0"] == beginning
        }
    }

    func testSlidingPageMovesTheLiftAndHitTestingWithItsContent() {
        let frameStore = ReorderFrameStore()
        frameStore.update(CGRect(x: 10, y: 40, width: 100, height: 40), for: "target", owner: UUID())
        frameStore.contentOriginInPanel = CGPoint(x: 160, y: -24)

        XCTAssertEqual(frameStore.panelFrame(for: "target"), CGRect(x: 170, y: 16, width: 100, height: 40))
        XCTAssertEqual(frameStore.contentPoint(for: CGPoint(x: 180, y: 24)), CGPoint(x: 20, y: 48))
        XCTAssertNil(frameStore.panelFrame(for: "missing"))
    }

    func testOutgoingRowCannotRemoveItsReplacementFrame() {
        let frameStore = ReorderFrameStore()
        let outgoing = UUID()
        let incoming = UUID()
        let oldFrame = CGRect(x: 0, y: 0, width: 100, height: 40)
        let newFrame = oldFrame.offsetBy(dx: 0, dy: 40)
        frameStore.update(oldFrame, for: "row", owner: outgoing)
        frameStore.update(newFrame, for: "row", owner: incoming)
        frameStore.removeFrame(for: "row", owner: outgoing)
        XCTAssertEqual(frameStore.frames["row"], newFrame)
        frameStore.removeFrame(for: "row", owner: incoming)
        XCTAssertNil(frameStore.frames["row"])
    }

    func testCrossingThresholdWhenDraggingDown() {
        let frames = [
            "dragged": CGRect(x: 0, y: 0, width: 100, height: 40),
            "target": CGRect(x: 0, y: 40, width: 100, height: 40)
        ]

        XCTAssertNil(reorderTarget(
            at: CGPoint(x: 20, y: 44),
            in: frames,
            excluding: "dragged",
            orderedIDs: ["dragged", "target"]
        ))
        XCTAssertEqual(reorderTarget(
            at: CGPoint(x: 20, y: 48),
            in: frames,
            excluding: "dragged",
            orderedIDs: ["dragged", "target"]
        ), "target")
    }

    func testCrossingThresholdWhenDraggingUp() {
        let frames = [
            "above": CGRect(x: 0, y: 0, width: 100, height: 40),
            "divider": CGRect(x: 0, y: 40, width: 100, height: 40),
            "dragged": CGRect(x: 0, y: 80, width: 100, height: 40)
        ]

        XCTAssertNil(reorderTarget(
            at: CGPoint(x: 20, y: 76),
            in: frames,
            excluding: "dragged",
            orderedIDs: ["above", "divider", "dragged"],
        ))
        XCTAssertEqual(reorderTarget(
            at: CGPoint(x: 20, y: 72),
            in: frames,
            excluding: "dragged",
            orderedIDs: ["above", "divider", "dragged"],
        ), "divider")
    }

    func testCrossingThresholdHorizontallyForSideBySideLimitTiles() {
        let frames = [
            "left": CGRect(x: 14, y: 50, width: 100, height: 36),
            "right": CGRect(x: 128, y: 50, width: 100, height: 36)
        ]

        // Dragging right along the top edge (within top 20% of y) still crosses horizontally at 20% of x.
        XCTAssertNil(reorderTarget(
            at: CGPoint(x: 140, y: 52),
            in: frames,
            excluding: "left",
            orderedIDs: ["left", "right"]
        ))
        XCTAssertEqual(reorderTarget(
            at: CGPoint(x: 150, y: 52),
            in: frames,
            excluding: "left",
            orderedIDs: ["left", "right"]
        ), "right")

        // Dragging left along the bottom edge (within bottom 20% of y) still crosses horizontally.
        XCTAssertNil(reorderTarget(
            at: CGPoint(x: 104, y: 84),
            in: frames,
            excluding: "right",
            orderedIDs: ["left", "right"]
        ))
        XCTAssertEqual(reorderTarget(
            at: CGPoint(x: 92, y: 84),
            in: frames,
            excluding: "right",
            orderedIDs: ["left", "right"]
        ), "left")
    }
}
