import SwiftUI

extension View {
    /// How a figure changes from one value to the next: a crossfade.
    ///
    /// Avoid SwiftUI's rolling-digit `numericText` transition, which can retain font-size-specific
    /// drawing caches during repeated figure updates. A crossfade avoids that transition path.
    func figureTransition() -> some View {
        contentTransition(.opacity)
    }
}
