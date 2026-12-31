import SwiftUI

/// The pooled quota section of a multi-account provider card. Each window (Session, Weekly) is one
/// `PooledQuotaWindowSection`: the average remaining percent over a bar with one segment per account,
/// followed by a numbered legend row per account with its own reading and reset time. Every account is its
/// own quota pool, so this bundles them instead of repeating a full card per sign-in.
struct PooledAccountQuotaView: View {
    typealias Window = ProviderAccountQuotaWindow

    static let codexWindows = [
        Window(title: "Session", meterLabel: "Session"),
        Window(title: "Weekly", meterLabel: "Weekly")
    ]

    let accounts: [PooledAccountQuota]
    var windows: [Window] = Self.codexWindows
    var iconID = "codex"
    @Binding var isExpanded: Bool
    @State private var selectedResetProviderID: String?
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    let displayMode: WidgetDisplayMode
    let resetDisplayMode: ResetDisplayMode

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(windows, id: \.self) { window in
                    windowSection(window)
                }
                resetCreditsStrip
                ForEach(accounts.filter { $0.notice != nil }) { account in
                    if let providerID = account.reauthProviderID, let notice = account.notice {
                        CodexSignInRow(providerID: providerID, accountName: account.name,
                                       maskedAccountName: "Account \(account.id)",
                                       notice: notice, requiresBrowser: account.reauthRequiresBrowser)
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

    @ViewBuilder
    private var resetCreditsStrip: some View {
        let creditAccounts = accounts.filter { $0.providerID != nil && $0.resetCredits?.hasData == true }
        if !creditAccounts.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Resets").microLabel()
                    ViewThatFits(in: .horizontal) {
                        resetButtons(creditAccounts)
                            .fixedSize(horizontal: true, vertical: false)
                        ScrollView(.horizontal) { resetButtons(creditAccounts) }
                            .scrollIndicators(.never)
                    }
                    Spacer(minLength: 0)
                }
                if let selectedResetProviderID,
                   let selected = creditAccounts.first(where: { $0.providerID == selectedResetProviderID }),
                   let providerID = selected.providerID, let data = selected.resetCredits {
                    WidgetRowView(data: data, providerID: providerID, presentation: .resetDetail)
                        .id(providerID)
                        .accessibilityIdentifier("codex-reset-details")
                }
            }
            .onChange(of: creditAccounts.compactMap(\.providerID)) { _, ids in
                if let selectedResetProviderID, !ids.contains(selectedResetProviderID) {
                    self.selectedResetProviderID = nil
                }
            }
        }
    }

    private func resetButtons(_ accounts: [PooledAccountQuota]) -> some View {
        HStack(spacing: 4) {
            ForEach(accounts) { account in
                if let providerID = account.providerID, let data = account.resetCredits {
                    let selected = selectedResetProviderID == providerID
                    Button {
                        selectedResetProviderID = selected ? nil : providerID
                    } label: {
                        HStack(spacing: 4) {
                            PooledQuotaChip(number: account.id,
                                            color: PooledQuotaWindowSection.color(forAccountNumber: account.id))
                            Text(String(data.resetCreditCount))
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(data.resetCreditCount == 0 ? Color.secondary : Color.primary)
                            if let severity = data.expirySeverity() {
                                Circle().fill(Theme.meterFill(severity)).frame(width: 5, height: 5)
                            }
                        }
                        .padding(.horizontal, 4)
                        .frame(minHeight: 22)
                        .contentShape(Rectangle())
                        .background(Color.secondary.opacity(selected ? 0.22 : 0.10),
                                    in: panelStyle.shape(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Account \(account.id): \(data.resetCreditCount) reset credits available")
                    .accessibilityValue(selected ? "Details open" : "Details closed")
                }
            }
        }
    }

    private func entries(for meterLabel: String) -> [PooledQuotaEntry] {
        accounts.compactMap { account in
            guard let meter = account.meters.first(where: { $0.label == meterLabel }),
                  case .progress(_, let used, let limit, .percent, let resetsAt, _, _, let detail) = meter, limit > 0
            else { return nil }
            var weeklyBlockText: String?
            if iconID == "codex",
               case .progress(_, _, _, _, let weeklyReset, _, _, _)? = account.blockingWeeklyMeter(for: meterLabel) {
                let reset = weeklyReset.flatMap { Formatters.deadlineLabel("Resets", at: $0, mode: resetDisplayMode) }
                weeklyBlockText = reset.map { "Weekly limit reached · \($0)" } ?? "Weekly limit reached"
            }
            var data = WidgetData(title: meterLabel, icon: .providerMark(iconID), kind: .percent,
                                  showsFractionalPercentAtEdges: true, used: used, limit: limit,
                                  displayMode: displayMode, resetDisplayMode: resetDisplayMode,
                                  resetsAt: resetsAt, sessionStartSignal: nil)
            if iconID == "codex", let detail, let quotedAt = account.quotaObservedAt {
                data.boundedDetail = detail
                data.boundedDetailExpiresAt = WidgetData.quotaComparisonExpiry(quotedAt: quotedAt, resetsAt: resetsAt)
            }
            return PooledQuotaEntry(id: account.id, number: account.id, name: account.name,
                                    color: PooledQuotaWindowSection.color(forAccountNumber: account.id), data: data,
                                    remainingFraction: 1 - min(max(used / limit, 0), 1),
                                    weeklyBlockText: weeklyBlockText)
        }
    }

    /// Accounts in a pool usually share a plan, so each counts equally toward the pooled reading.
    @ViewBuilder
    private func windowSection(_ window: Window) -> some View {
        let entries = entries(for: window.meterLabel)
        if !window.hidesWhenUnused || entries.contains(where: { $0.remainingFraction <= 0.9995 }) {
            PooledQuotaWindowSection(title: window.title, entries: entries, displayMode: displayMode)
        }
    }
}
