import SwiftUI

/// Individual limits for accounts returned by the provider runtime.
struct ProviderAccountQuotaView: View {
    let accounts: [ProviderAccountQuota]
    let icon: IconSource
    @State private var isExpanded = true
    let displayMode: WidgetDisplayMode
    let resetDisplayMode: ResetDisplayMode

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                    accountSection(account, number: index + 1)
                }
            }
            .padding(.top, 8)
        } label: {
            Text("Accounts (\(accounts.count))")
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .accessibilityIdentifier("provider-account-quotas")
    }

    private func accountSection(_ account: ProviderAccountQuota, number: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                AccountNameText(
                    text: account.name,
                    font: .subheadline.weight(.semibold),
                    layoutPriority: 1,
                    masksEntireText: account.name != "Account \(number)",
                    maskedAccessibilityLabel: "Account \(number)"
                )
                Spacer(minLength: 0)
                if let plan = account.plan {
                    Text(plan).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            ForEach(account.meters, id: \.label) { meter in
                meterRow(meter)
            }
            if let notice = account.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func meterRow(_ meter: MetricLine) -> some View {
        if case .progress(let label, let used, let limit, let format, let resetsAt, _, _, _) = meter, limit > 0 {
            let data = WidgetData(
                title: label,
                icon: icon,
                kind: format.metricKind,
                currencyCode: format.currencyCode,
                showsFractionalPercentAtEdges: true,
                used: format == .percent ? ProviderParse.clampPercent(used) : used,
                limit: limit,
                countSuffix: format.countSuffix,
                displayMode: displayMode,
                resetDisplayMode: resetDisplayMode,
                resetsAt: resetsAt
            )
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).foregroundStyle(.secondary)
                    if let reset = data.boundedTrailingText() {
                        Text(reset).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 6)
                Text(data.boundedHeadline).monospacedDigit()
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
        }
    }
}
