import AppKit
import SwiftUI

/// Legacy row of per-provider quick links (e.g. "Status", "Console"). The grouped dashboard no
/// longer uses this view; it remains only because the provider metadata cleanup is separate.
struct ProviderLinksView: View {
    let links: [ProviderLink]

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    var body: some View {
        // Plain underlined text links ("Status ↗  Dashboard ↗"), flush with the rows — the ledger
        // look uses links, not bordered buttons. Wraps if a provider ever ships more than fit.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { linkButtons }
            VStack(alignment: .leading, spacing: 6) { linkButtons }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, density.textRowPadding + 1)
    }

    @ViewBuilder
    private var linkButtons: some View {
        ForEach(links, id: \.self) { link in
            linkButton(link)
        }
    }

    private func linkButton(_ link: ProviderLink) -> some View {
        Button {
            if let url = URL(string: link.url) {
                NSWorkspace.shared.open(url)
            }
        } label: {
            HStack(spacing: 3) {
                Text(link.label)
                    .font(.system(size: density.supportingPointSize, weight: .medium))
                    .underline(true, color: Color.secondary.opacity(0.5))
                    .lineLimit(1)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: density.supportingPointSize - 2, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(link.label), opens in browser")
    }
}
