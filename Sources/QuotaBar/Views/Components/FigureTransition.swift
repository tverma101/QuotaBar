import SwiftUI

extension View {
    /// How a figure changes from one value to the next: a crossfade.
    ///
    /// Not SwiftUI's rolling-digit `numericText` transition. That redraws the digits at a new font size
    /// on every animation frame, and CoreGraphics keeps a cache entry for each size until the app quits.
    /// Every refresh or period change grew the app by several megabytes that never came back.
    func figureTransition() -> some View {
        contentTransition(.opacity)
    }
}
