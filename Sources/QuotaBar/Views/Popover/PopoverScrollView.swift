import SwiftUI

/// The panel keeps a vertical scroller for the native edge blur while hiding its thumb.
/// Each page measures its content directly so layout doesn't have to collect a preference
/// across every provider card and model row. A vertical scroll view proposes nil height
/// to its children, keeping their measured height independent of the window height.
struct PopoverScrollView<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.panelMeasurement) private var measurement

    var body: some View {
        ScrollView(.vertical) {
            content
                .invisibleOverlayScroller()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    guard let measurement, height > 0 else { return }
                    measurement.coordinator.setScrollContent(height, for: measurement.screen)
                }
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// A slide can have two pages on screen. Route each measurement to the page that
/// produced it, even if the user has already switched destinations.
struct PanelMeasurement {
    let coordinator: PanelHeightCoordinator
    let screen: PopoverScreen
}

extension EnvironmentValues {
    @Entry var panelMeasurement: PanelMeasurement?
}
