import SwiftUI

/// Whether the hosting popover is on-screen. Defaults to false for windowless share renders and
/// non-popover hosts; the status item controller updates the value when the panel shows/hides.
private struct PopoverIsVisibleKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var popoverIsVisible: Bool {
        get { self[PopoverIsVisibleKey.self] }
        set { self[PopoverIsVisibleKey.self] = newValue }
    }
}

/// Renders time-sensitive content on a low-frequency periodic clock only while the hosting popover is
/// visible. The closed branch renders one current frame and mounts no `TimelineView`, which matters
/// because the AppKit panel stays alive after `orderOut` so it can reopen without rebuilding the view
/// hierarchy. This is for countdown/age labels, not decorative motion: Reduce Animations does not
/// disable it while the panel is open because the values still need to stay truthful.
struct VisibilityGatedPeriodicTimeline<Content: View>: View {
    @Environment(\.popoverIsVisible) private var shown
    private let interval: TimeInterval
    private let content: (Date) -> Content

    init(
        every interval: TimeInterval,
        @ViewBuilder content: @escaping (Date) -> Content
    ) {
        self.interval = interval
        self.content = content
    }

    var body: some View {
        switch PeriodicTimelineMode.resolve(popoverShown: shown) {
        case .live:
            TimelineView(.periodic(from: .now, by: interval)) { timeline in
                content(timeline.date)
            }
            .transition(.identity)
        case .currentStatic:
            content(Date())
                .transition(.identity)
        }
    }
}

/// Pure mount policy for low-frequency clocks; closed popovers mount no live clock.
enum PeriodicTimelineMode: Equatable {
    case live
    case currentStatic

    static func resolve(popoverShown: Bool) -> Self {
        popoverShown ? .live : .currentStatic
    }
}
