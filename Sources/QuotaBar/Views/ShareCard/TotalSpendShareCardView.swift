import SwiftUI

/// The branded, off-screen PNG for the Total Spend card's share action — the aggregate counterpart to
/// `ShareCardView`. Static: the metric title and period are baked into the header (no menus in an
/// image), and the body reuses `TotalSpendHeroContent` so the exported figure, bar, and legend are exactly
/// what the popover shows. Same authored width, opaque tray background, forced appearance, and
/// watermark footer as the per-provider card, so shared images read as one family.
struct TotalSpendShareCardView: View {
    let projection: TotalSpendProjection
    /// The metric title ("Tokens") and the span it covers ("Today", "Last 30 Days").
    let title: String
    let subtitle: String
    let appearance: ColorScheme

    init(total: TotalSpend, metric: TotalSpendMetric, appearance: ColorScheme) {
        self.init(projection: total.dashboardProjection(for: metric), title: metric.title,
                  subtitle: total.period.shortLabel, appearance: appearance)
    }

    /// Any already-projected total — Usage History's card shares through this with its own span.
    init(projection: TotalSpendProjection, title: String, subtitle: String, appearance: ColorScheme) {
        self.projection = projection
        self.title = title
        self.subtitle = subtitle
        self.appearance = appearance
    }

    var body: some View {
        ShareCardChrome(appearance: appearance) {
            headerRow
            DashboardMetricCard {
                TotalSpendHeroContent(projection: projection)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }
}
