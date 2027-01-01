import SwiftUI

/// Asks what to do with a downloaded update, above the dashboard's footer.
struct AppUpdatePrompt: View {
    let updates: AppUpdateStore

    var body: some View {
        if let version = updates.promptVersion {
            VStack(alignment: .leading, spacing: 8) {
                Text("QuotaBar \(version) is ready. Updating restarts QuotaBar.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Button("Update Now") { updates.install() }
                    if !updates.alwaysUpdate {
                        Button("Always Update") { updates.chooseAlwaysUpdate() }
                    }
                    Button("Later") { withAnimation(Motion.spring) { updates.remindLater() } }
                }
                .panelButtonStyle()
                .controlSize(.small)
                .disabled(updates.isBusy)
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Update Ready")
        }
    }
}
