import SwiftUI

/// The pooled quota section of a multi-account provider card. Each window (Session, Weekly) is one
/// `PooledQuotaWindowSection`: the average remaining percent over a bar with one segment per account,
/// followed by a numbered legend row per account with its own reading and reset time. Every account is its
/// own quota pool, so this bundles them instead of repeating a full card per sign-in.
struct PooledAccountQuotaView: View {
    struct Window: Hashable {
        let title: String
        let meterLabel: String
    }

    static let codexWindows = [
        Window(title: "Session", meterLabel: "Session"),
        Window(title: "Weekly", meterLabel: "Weekly")
    ]

    let accounts: [PooledAccountQuota]
    var windows: [Window] = Self.codexWindows
    var iconID = "codex"
    @Binding var isExpanded: Bool
    let displayMode: WidgetDisplayMode
    let resetDisplayMode: ResetDisplayMode

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(windows, id: \.self) { window in
                    windowSection(window)
                }
                ForEach(accounts) { account in
                    if let providerID = account.providerID, let data = account.resetCredits {
                        VStack(alignment: .leading, spacing: 0) {
                            AccountNameText(text: "Codex — \(account.name)", font: .caption)
                                .padding(.leading, WidgetRowView.horizontalInset)
                            WidgetRowView(data: data, providerID: providerID)
                        }
                    }
                }
                ForEach(accounts.filter { $0.notice != nil }) { account in
                    if let providerID = account.reauthProviderID, let notice = account.notice {
                        CodexSignInRow(providerID: providerID, accountName: account.name, notice: notice,
                                       requiresBrowser: account.reauthRequiresBrowser)
                    } else if let notice = account.notice {
                        Text(notice)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.top, 6)
        } label: {
            Text("Accounts (\(accounts.count))")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .accessibilityIdentifier("pooled-account-quotas")
    }

    private func entries(for meterLabel: String) -> [PooledQuotaEntry] {
        accounts.compactMap { account in
            guard let meter = account.meters.first(where: { $0.label == meterLabel }),
                  case .progress(_, let used, let limit, .percent, let resetsAt, _, _, _) = meter, limit > 0
            else { return nil }
            let data = WidgetData(title: meterLabel, icon: .providerMark(iconID), kind: .percent,
                                  showsFractionalPercentAtEdges: true, used: used, limit: limit,
                                  displayMode: displayMode, resetDisplayMode: resetDisplayMode,
                                  resetsAt: resetsAt, sessionStartSignal: nil)
            return PooledQuotaEntry(id: account.id, number: account.id, name: account.name,
                                    color: PooledQuotaWindowSection.color(forAccountNumber: account.id), data: data,
                                    remainingFraction: 1 - min(max(used / limit, 0), 1))
        }
    }

    /// Accounts in a pool usually share a plan, so each counts equally toward the pooled reading.
    private func windowSection(_ window: Window) -> some View {
        PooledQuotaWindowSection(title: window.title, entries: entries(for: window.meterLabel), displayMode: displayMode)
    }
}
