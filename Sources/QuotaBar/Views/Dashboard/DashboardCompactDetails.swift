import SwiftUI

/// The card's full-width disclosure doubles as its section divider. A pair of rules beside the
/// label replaces the separate rule over the button, without making the label itself the hit area.
struct DashboardProviderDisclosure: View {
    let isExpanded: Bool
    let density: DensitySetting
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                DashboardDetailsRule()
                HStack(spacing: 4) {
                    Text(isExpanded ? "Less" : "More")
                        .microLabel(size: 9)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .fixedSize()
                DashboardDetailsRule()
            }
            .padding(.horizontal, WidgetRowView.horizontalInset)
            .frame(maxWidth: .infinity, minHeight: density.providerDisclosureMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A run of spend cells. Align them to the other metrics, but wrap cells rather than compress
/// their contents into a fixed number of columns at every width.
struct DashboardSpendStrip<Content: View>: View {
    let count: Int
    let density: DensitySetting
    let followsDisclosure: Bool
    private let content: Content

    init(count: Int, density: DensitySetting, followsDisclosure: Bool, @ViewBuilder content: () -> Content) {
        self.count = count
        self.density = density
        self.followsDisclosure = followsDisclosure
        self.content = content()
    }

    var body: some View {
        LazyVGrid(
            columns: [
                GridItem(.adaptive(minimum: density.spendTileMinimumWidth(count: count), maximum: 160),
                         spacing: 10, alignment: .topLeading)
            ],
            alignment: .leading,
            spacing: density.spendStripPadding
        ) { content }
        .padding(.horizontal, WidgetRowView.horizontalInset)
        .padding(.top, followsDisclosure ? density.rowInnerSpacing : density.spendStripPadding)
        .padding(.bottom, density.spendStripPadding)
        .overlay(alignment: .top) {
            // The disclosure already divides the card. A second line here creates a visually
            // empty band in front of the first row of expanded spend values.
            if !followsDisclosure {
                DashboardDetailsRule()
                    .padding(.horizontal, WidgetRowView.horizontalInset)
            }
        }
    }
}

private struct DashboardDetailsRule: View {
    var body: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}
