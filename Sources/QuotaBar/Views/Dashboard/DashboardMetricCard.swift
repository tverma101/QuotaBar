import SwiftUI

/// The metric-card body shared by the live dashboard list, its lifted drag preview, and the share
/// renders: an optional header row (the provider's mark, name, and plan chip) inside the card, then a
/// spacing-0 stack of rows (separated by row padding, never dividers), the density gutter that keeps
/// the first/last row off the card edge, and the shared card surface. Every surface builds the card
/// through this so the floating preview can't drift from the live card.
///
/// The live list threads per-row gestures/opacity/frames through `rows`; the preview passes plain
/// `WidgetRowView`s; the preview's shadow supplies its lifted depth.
struct DashboardMetricCard<Header: View, Rows: View>: View {
    @ViewBuilder var header: Header
    @ViewBuilder var rows: Rows

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    init(@ViewBuilder header: () -> Header, @ViewBuilder rows: () -> Rows) {
        self.header = header()
        self.rows = rows()
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            rows
        }
        .padding(.vertical, density.cardGutter)
        .cardSurface()
    }
}

extension DashboardMetricCard where Header == EmptyView {
    init(@ViewBuilder rows: () -> Rows) {
        self.init(header: { EmptyView() }, rows: rows)
    }
}
