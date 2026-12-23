import AppKit
import SwiftUI
import XCTest
@testable import QuotaBar

final class DashboardScrollBehaviorTests: XCTestCase {
    /// Scroll-position writes from the scroll view must stay confined to `DashboardScrollBehavior`
    /// instead of re-evaluating the content it wraps. Owning the position binding on the content
    /// view re-ran its body — and every mounted provider card under it — on scroll updates.
    @MainActor
    func testScrollingDoesNotReevaluateContentBody() async throws {
        let counter = ScrollBodyCounter()
        let activity = DashboardScrollActivity()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "QuotaBarTests.ScrollBehavior.\(UUID())"))
        let transparency = PopoverTransparencyStore(
            defaults: defaults, reduceTransparency: false, increaseContrast: false)
        let view = PopoverScrollView {
            CountingScrollContent(counter: counter)
        }
        .modifier(DashboardScrollBehavior(activity: activity, onScrollingChanged: { _ in }))
        .environment(transparency)
        .frame(width: 120, height: 120)
        let host = NSHostingView(rootView: view)
        host.setFrameSize(NSSize(width: 120, height: 120))
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(Self.findScrollView(in: host))
        let baseline = counter.count
        XCTAssertGreaterThan(baseline, 0)

        for step in 1...10 {
            let clipView = scroll.contentView
            clipView.scroll(to: CGPoint(x: clipView.bounds.minX, y: CGFloat(step) * 40))
            scroll.reflectScrolledClipView(clipView)
            // AppKit forwards the native bounds change to SwiftUI on the next update.
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }

        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0, "the scroll must actually move")
        XCTAssertLessThanOrEqual(
            counter.count, baseline + 2,
            "scroll position writes must not re-evaluate the wrapped content body per scroll step")
    }

    @MainActor
    private static func findScrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { findScrollView(in: $0) }.first
    }
}

private final class ScrollBodyCounter {
    var count = 0
}

private struct CountingScrollContent: View {
    let counter: ScrollBodyCounter

    var body: some View {
        counter.count += 1
        return LazyVStack(spacing: 0) {
            ForEach(0..<80) { index in
                Text("Row \(index)")
                    .frame(width: 100, height: 40)
            }
        }
    }
}
