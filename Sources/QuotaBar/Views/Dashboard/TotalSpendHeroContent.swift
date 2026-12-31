import SwiftUI

/// The Total Spend body, shared by the live card and the share-card export so the PNG can't drift
/// from what's on screen: the combined figure set large and light, an optional accessory under it (the
/// live card's period control), a segmented share bar, and a ranked one-column legend. Slices come
/// ranked by the focused metric, so the bar reads left to right in the same order the legend reads top
/// to bottom.
///
/// Both metrics show at once: the other total sits small under the focused one, and each legend row
/// carries both amounts. Usage History's top card is the same view over its own range.
///
/// A period or metric switch animates each provider's segment to its new width. Segments are keyed by
/// provider ID, so a segment never changes color mid-animation.
struct TotalSpendHeroContent<Accessory: View>: View {
    private let pair: TotalSpendPair
    private let onSwap: (() -> Void)?
    private let allowsAccountDisclosure: Bool
    /// Caller-supplied colors keyed by provider ID, so a surrounding chart can share this bar's and
    /// legend's exact colors. Nil keeps the standard per-provider palette.
    private let paletteOverride: [String: Color]?
    private let accessory: Accessory

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    /// `onSwap` makes the figures a button that trades their places.
    init(pair: TotalSpendPair, allowsAccountDisclosure: Bool = true, paletteOverride: [String: Color]? = nil,
         onSwap: (() -> Void)? = nil, @ViewBuilder accessory: () -> Accessory) {
        self.pair = pair
        self.onSwap = onSwap
        self.allowsAccountDisclosure = allowsAccountDisclosure
        self.paletteOverride = paletteOverride
        self.accessory = accessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            figures
            accessory
            TotalSpendShareBarView(projection: pair.focused, palette: palette, height: 6)
            TotalSpendLegend(pair: pair, palette: palette, allowsAccountDisclosure: allowsAccountDisclosure)
        }
    }

    // MARK: - Figures

    @ViewBuilder
    private var figures: some View {
        if let onSwap {
            FocusSwapButton(
                label: "\(pair.focused.accessibilitySummary). \(pair.companion.accessibilitySummary)",
                hint: "Swaps focus to \(pair.companion.metric.title)",
                action: onSwap
            ) {
                figureStack
            }
        } else {
            figureStack
        }
    }

    /// Keyed by metric, so a swap moves and resizes each figure instead of rewriting its digits.
    private var figureStack: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach([pair.focused, pair.companion], id: \.metric) { item in
                figure(item, isFocused: item.metric == pair.focused.metric)
            }
        }
    }

    private func figure(_ item: TotalSpendProjection, isFocused: Bool) -> some View {
        FocusFigure(main: item.compactTotal, minor: item.metric.unit, isFocused: isFocused, density: density)
            .hoverTooltip(item.exactTotalNote)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.accessibilitySummary)
    }

    private var palette: [String: Color] { paletteOverride ?? TotalSpendPalette.palette(for: pair) }
}

extension TotalSpendHeroContent where Accessory == EmptyView {
    init(pair: TotalSpendPair) {
        self.init(pair: pair, allowsAccountDisclosure: false) { EmptyView() }
    }
}

/// Share math for the Total Spend bar, kept off the generic view so it stays testable.
enum TotalSpendShareBar {
    struct Segment: Identifiable, Equatable {
        let providerID: String
        let share: Double
        var id: String { providerID }
    }

    /// Every segment keeps at least this share of the bar, so a tiny provider next to a dominant one
    /// still shows a visible sliver. Presentation-only — the figure and legend keep the true amounts.
    static let minimumSegmentShare = 0.02

    /// The ranked slices as bar shares, with the minimum-sliver floor applied and renormalized so the
    /// segments always fill the bar exactly.
    static func segments(for projection: TotalSpendProjection) -> [Segment] {
        // Normalize before summing so very large, still-finite values cannot make the denominator
        // infinite and collapse every segment to zero.
        guard let normalized = normalizedShares(for: projection) else { return [] }
        let floored = normalized.map { max($0, minimumSegmentShare) }
        let sum = floored.reduce(0, +)
        guard sum.isFinite, sum > 0 else { return [] }
        return zip(projection.slices, floored).map { slice, share in
            Segment(providerID: slice.provider.id, share: share / sum)
        }
    }

    private static func normalizedShares(for projection: TotalSpendProjection) -> [Double]? {
        let largest = projection.slices.map(\.displayAmount).max() ?? 0
        guard largest.isFinite, largest > 0 else { return nil }
        let normalized = projection.slices.map { $0.displayAmount / largest }
        let total = normalized.reduce(0, +)
        guard total.isFinite, total > 0 else { return nil }
        return normalized.map { $0 / total }
    }
}
