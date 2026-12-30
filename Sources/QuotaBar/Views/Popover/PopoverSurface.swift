import SwiftUI

/// The popover's opaque backdrop tray, painted behind all content so the popover reads as one solid
/// panel — the data region never shows the desktop through it. Matches the AppKit panel backdrop
/// (`PopoverBackdropView`'s `NSBox`): SwiftUI uses `Theme.traySurface` here while AppKit uses the
/// matching `Theme.trayNSColor`. The footer draws its own frosted glass bar on top of this (in-window),
/// so glass stays chrome over solid content. Never hit-tests, so it can't steal clicks from the content
/// above it.
struct PopoverSurface: View {
    @Environment(\.popoverSurfaceTreatment) private var treatment
    /// Observed so the tray repaints when the panel style (which picks the tray color) changes.
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback

    var body: some View {
        Group {
            switch treatment {
            case .opaque:
                panelStyle.trayColor
                    .overlay(alignment: .top) { DotGridBackdrop() }
            case .translucent:
                // Clear so what's behind the page shows through: the behind-window vibrancy backdrop —
                // the blurred desktop for increased/drunk, and the same desktop tinted by the party
                // gradient for party mode.
                Color.clear
            }
        }
        .allowsHitTesting(false)
    }
}

/// A faint dot grid across the top of the tray that fades out within the first couple of cards — a
/// texture cue behind the chrome, never behind the data people read. Static, drawn once per size.
struct DotGridBackdrop: View {
    private static let spacing: CGFloat = 12
    private static let fadeHeight: CGFloat = 180

    var body: some View {
        Canvas { context, size in
            let dot = Path(ellipseIn: CGRect(x: 0, y: 0, width: 1.2, height: 1.2))
            var y: CGFloat = Self.spacing / 2
            while y < size.height {
                var x: CGFloat = Self.spacing / 2
                while x < size.width {
                    context.fill(dot.offsetBy(dx: x, dy: y), with: .color(Theme.hairline))
                    x += Self.spacing
                }
                y += Self.spacing
            }
        }
        .frame(height: Self.fadeHeight)
        .mask(LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
