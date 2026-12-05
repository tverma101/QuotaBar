import SwiftUI

/// The pooled quota section of a multi-account provider card. Each window (Session, Weekly) is one
/// row: the average remaining percent beside a segmented bar with one numbered segment per account,
/// followed by a legend row per account with its own reading and reset time. Every account is its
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

    /// One meter window of one account, flattened for pooling.
    private struct WindowEntry {
        let account: PooledAccountQuota
        let data: WidgetData
        let remainingFraction: Double
    }

    private func entries(for meterLabel: String) -> [WindowEntry] {
        accounts.compactMap { account in
            guard let meter = account.meters.first(where: { $0.label == meterLabel }),
                  case .progress(_, let used, let limit, .percent, let resetsAt, _, _, _) = meter, limit > 0
            else { return nil }
            let data = WidgetData(title: meterLabel, icon: .providerMark(iconID), kind: .percent,
                                  showsFractionalPercentAtEdges: true, used: used, limit: limit,
                                  displayMode: displayMode, resetDisplayMode: resetDisplayMode,
                                  resetsAt: resetsAt, sessionStartSignal: nil)
            return WindowEntry(account: account, data: data,
                               remainingFraction: 1 - min(max(used / limit, 0), 1))
        }
    }

    /// Label + pooled reading, the segmented bar, then one legend row per account. Accounts in a
    /// pool usually share a plan, so each counts equally toward the pooled reading.
    @ViewBuilder
    private func windowSection(_ window: Window) -> some View {
        let entries = entries(for: window.meterLabel)
        if !entries.isEmpty {
            let pooledRemaining = entries.reduce(0.0) { $0 + $1.remainingFraction } / Double(entries.count)
            let pooledPercent = Int(((displayMode == .remaining ? pooledRemaining : 1 - pooledRemaining) * 100).rounded())
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(window.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(displayMode == .remaining ? "\(pooledPercent)% left" : "\(pooledPercent)% used")
                        .font(.caption.monospacedDigit())
                }
                .accessibilityElement(children: .combine)
                HStack(spacing: 3) {
                    ForEach(entries, id: \.account.id) { entry in
                        PoolSegmentBar(remainingFraction: entry.remainingFraction,
                                       color: Self.accountColor(for: entry.account.id),
                                       number: entry.account.id)
                    }
                }
                ForEach(entries, id: \.account.id) { entry in
                    legendRow(entry)
                }
            }
        }
    }

    private func legendRow(_ entry: WindowEntry) -> some View {
        HStack(spacing: 5) {
            SegmentChip(number: entry.account.id, color: Self.accountColor(for: entry.account.id))
            AccountNameText(text: entry.account.name, font: .caption2, layoutPriority: 1)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 2)
            Text(entry.data.boundedHeadline)
                .font(.caption2.monospacedDigit())
                .fixedSize()
            if let reset = entry.data.boundedTrailingText() {
                Text(reset)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// A fixed palette keyed by pool position, so neighboring accounts never land on near-identical
    /// hues and a color stays put while the account list does.
    private static let palette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .yellow, .indigo]

    static func accountColor(for id: Int) -> Color {
        palette[(max(id, 1) - 1) % palette.count]
    }
}

/// One account's segment of a pooled bar: a muted track filled with the account's remaining share
/// in its keyed color, carrying the legend number.
private struct PoolSegmentBar: View {
    let remainingFraction: Double
    let color: Color
    let number: Int

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.08))
                RoundedRectangle(cornerRadius: 4)
                    .fill(color.opacity(0.55))
                    .frame(width: max(geometry.size.width * min(max(remainingFraction, 0), 1),
                                      remainingFraction > 0 ? 3 : 0))
                Text(String(number))
                    .font(.system(size: 8, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.7))
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 14)
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
    }
}

/// The numbered square that keys a legend row to its bar segment.
private struct SegmentChip: View {
    let number: Int
    let color: Color

    var body: some View {
        Text(String(number))
            .font(.system(size: 8, weight: .semibold).monospacedDigit())
            .foregroundStyle(.primary.opacity(0.75))
            .frame(width: 13, height: 13)
            .background(color.opacity(0.45), in: RoundedRectangle(cornerRadius: 3))
            .accessibilityHidden(true)
    }
}
