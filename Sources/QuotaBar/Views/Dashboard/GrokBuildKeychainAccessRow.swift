import SwiftUI

/// Shown on the Grok Build card while macOS blocks its sign-in. Only a manual retry may show the
/// Keychain dialog, so background refreshes cannot recover on their own.
struct GrokBuildKeychainAccessRow: View {
    let refreshing: Bool
    let request: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Allow QuotaBar in the macOS prompt to load your Grok Build usage.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Request Keychain Access", action: request)
                .controlSize(.small)
                .disabled(refreshing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, WidgetRowView.horizontalInset)
        .padding(.vertical, 6)
    }
}
