import SwiftUI

/// Synthetic accounts exercise the same meter and pooled legend as the dashboard.
struct CodexLimitSpeedFixture: View {
    @State private var isExpanded = true
    private let now = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Codex").font(.subheadline.weight(.semibold)).padding(.horizontal, 16)
                WidgetRowView(
                    data: WidgetData(
                        title: "Session", icon: .providerMark("codex"), kind: .percent,
                        used: 48, limit: 100, displayMode: .remaining,
                        resetsAt: now.addingTimeInterval(11_400), periodDurationMs: 18_000_000,
                        boundedDetail: "~1.5× faster · Moderate evidence\nOther usage may contribute."
                    ),
                    providerID: "codex"
                )
            }
            Divider().padding(.horizontal, 14)
            PooledAccountQuotaView(
                accounts: [
                    account(id: 1, used: 48, detail: "~1.5× faster · Moderate evidence\nOther usage may contribute."),
                    account(id: 2, used: 31, detail: nil)
                ],
                isExpanded: $isExpanded, displayMode: .remaining, resetDisplayMode: .relative
            )
        }
        .padding(.vertical, 12)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func account(id: Int, used: Double, detail: String?) -> PooledAccountQuota {
        PooledAccountQuota(
            id: id, name: "Account \(id)", plan: "Pro",
            meters: [
                .progress(
                    label: "Session", used: used, limit: 100, format: .percent,
                    resetsAt: now.addingTimeInterval(11_400), periodDurationMs: 18_000_000,
                    detail: detail
                )
            ],
            notice: nil, quotaObservedAt: now
        )
    }
}
