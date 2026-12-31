import SwiftUI

/// One of a card's two headline figures: large when it has the focus, small when it's the companion.
struct FocusFigure: View {
    let main: String
    let minor: String?
    let isFocused: Bool
    let density: DensitySetting

    var body: some View {
        let compact = density == .compact
        let mainSize: CGFloat = isFocused ? (compact ? 32 : 40) : (compact ? 15 : 18)
        let minorSize: CGFloat = isFocused ? (compact ? 13 : 15) : (compact ? 11 : 12)
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(main)
                .font(.system(size: mainSize, weight: isFocused ? .light : .regular))
                .tracking(isFocused ? -1.2 : 0)
                .monospacedDigit()
                .foregroundStyle(isFocused ? .primary : .secondary)
                .figureTransition()
            if let minor {
                Text(minor)
                    .font(.system(size: minorSize, weight: .regular))
                    .foregroundStyle(.secondary)
                    .padding(.leading, isFocused ? 3 : 0)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        // Only a narrow card may shrink a figure, never a tall one.
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The mark that says a card's figures trade places when clicked.
struct FocusSwapGlyph: View {
    var body: some View {
        Image(systemName: "arrow.up.arrow.down")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
    }
}

/// Makes a card's figures one button that trades their places, marked with a small swap glyph.
struct FocusSwapButton<Figures: View>: View {
    let label: String
    let hint: String
    /// Off when the figures place their own `FocusSwapGlyph`, so the large one can use the full width.
    var showsGlyph = true
    let action: () -> Void
    @ViewBuilder let figures: Figures

    var body: some View {
        Button(action: action) {
            HStack(alignment: .bottom, spacing: 8) {
                figures
                if showsGlyph {
                    Spacer(minLength: 0)
                    FocusSwapGlyph().padding(.bottom, 3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
    }
}
