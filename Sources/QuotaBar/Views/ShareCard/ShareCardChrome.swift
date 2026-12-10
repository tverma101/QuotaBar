import SwiftUI

/// Shared chrome for the branded, off-screen share-card PNGs (`ShareCardView`, `TotalSpendShareCardView`):
/// the authored width, opaque tray background (an `ImageRenderer` has no window backdrop), forced
/// appearance, tooltip suppression (the tooltips' AppKit anchors rasterize as yellow boxes otherwise),
/// and the centered watermark footer. Callers supply just their header + body; wrapping them here keeps
/// every exported card one family and these settings in one place.
struct ShareCardChrome<Content: View>: View {
    let appearance: ColorScheme
    @AppStorage(PanelStyleSetting.key) private var style = PanelStyleSetting.fallback
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
            watermarkFooter
        }
        .padding(16)
        .frame(width: ShareCardView.width, alignment: .topLeading)
        .background(style.trayColor)
        .environment(\.colorScheme, appearance)
        .environment(\.hoverTooltipsDisabled, true)
    }

    /// The brand mark + tagline, centered at the bottom. Quiet (secondary) so it reads as a watermark.
    private var watermarkFooter: some View {
        HStack(spacing: 6) {
            ProviderIcon(source: .providerMark("quotabar"), inset: 0)
                .frame(width: 14, height: 14)
            Text("Monitor Your AI Subscriptions with QuotaBar")
                .font(.system(size: 12))
                .foregroundStyle(Theme.activityInk)
        }
        .frame(maxWidth: .infinity)
    }
}
