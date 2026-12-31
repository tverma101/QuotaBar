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

private struct DashboardDetailsRule: View {
    var body: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}
