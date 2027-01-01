import SwiftUI

/// Renders a provider display name with its account-identifying suffix masked by default.
///
/// Managed multi-account cards build names as `"Family — Account"` (see `ProviderAccountAssembly`),
/// so the suffix after the first `" — "` is the account. With the setting on (the default), the
/// account suffix is masked and tap-to-reveal. With the setting
/// off, the name renders exactly as before. The name split is centralized here so every display
/// surface (dashboard, Customize, reorder previews, history, share card, menus) masks identically.
/// Menu surfaces (NSMenu-backed) cannot deliver taps to their items, so they pass
/// `interactiveReveal: false` so they stay masked and carry no button semantics.
struct AccountNameText: View {
    let text: String
    var font: Font = .system(size: 13, weight: .semibold)
    var foregroundStyle: AnyShapeStyle = AnyShapeStyle(.primary)
    var lineLimit: Int = 1
    var truncationMode: Text.TruncationMode = .tail
    var layoutPriority: Double = 0
    /// Tap-to-reveal on the suffix. False inside menu labels, where the gesture can never fire.
    var interactiveReveal: Bool = true
    /// Masks the entire string when it is already a bare account label (no `"Family — "` prefix),
    /// such as an account legend row inside a pooled card.
    var masksEntireText: Bool = false
    /// VoiceOver label used when `masksEntireText` hides the text.
    var maskedAccessibilityLabel: String = "Account name hidden"
    /// Shares one reveal state between rows, so a tap on any of them reveals them all.
    var sharedReveal: Binding<Bool>?

    @AppStorage(AccountNamePrivacySetting.key) private var maskEnabled = AccountNamePrivacySetting.defaultValue
    @State private var ownReveal = false

    private var revealed: Bool { sharedReveal?.wrappedValue ?? ownReveal }

    private func toggleReveal() {
        if let sharedReveal { sharedReveal.wrappedValue.toggle() } else { ownReveal.toggle() }
    }

    /// Splits `"Family — Account"` into the prefix to keep visible and the account suffix to mask.
    /// Returns nil when the name carries no account suffix (ordinary single-account cards).
    /// Splits at the *first* `" — "` so an account label containing its own dashes stays intact
    /// in the masked part.
    nonisolated static func splitAccountSuffix(_ text: String) -> (family: String, account: String)? {
        guard let range = text.range(of: " — ") else { return nil }
        let account = String(text[range.upperBound...])
        guard !account.isEmpty else { return nil }
        return (String(text[..<range.lowerBound]), account)
    }

    /// Labels synthesized by surrounding controls must honor the same privacy setting.
    nonisolated static func accessibleName(
        _ text: String,
        maskEnabled: Bool,
        masksEntireText: Bool = false,
        maskedLabel: String = "Account name hidden"
    ) -> String {
        guard maskEnabled else { return text }
        // A bare label can contain its own " — ", and no part of it may stay readable.
        if masksEntireText, !text.isEmpty {
            return maskedLabel
        }
        if let split = splitAccountSuffix(text) {
            return "\(split.family), account name hidden"
        }
        return text
    }

    private var split: (family: String, account: String)? {
        guard maskEnabled, !masksEntireText else { return nil }
        return Self.splitAccountSuffix(text)
    }

    var body: some View {
        if let split {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                // The provider name gets its width first; a long account name gives way instead.
                Text("\(split.family) — ")
                    .font(font)
                    .foregroundStyle(foregroundStyle)
                    .lineLimit(lineLimit)
                    .layoutPriority(1)
                suffixText(split.account)
            }
            .layoutPriority(layoutPriority)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(interactiveReveal && revealed ? text : Self.accessibleName(text, maskEnabled: maskEnabled))
            .accessibilityAddTraits(interactiveReveal ? .isButton : [])
            .accessibilityHint(accessibilityHintText)
        } else if maskEnabled, masksEntireText, !text.isEmpty {
            suffixText(text)
                .layoutPriority(layoutPriority)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(interactiveReveal && revealed ? text : maskedAccessibilityLabel)
                .accessibilityAddTraits(interactiveReveal ? .isButton : [])
                .accessibilityHint(accessibilityHintText)
        } else {
            Text(text)
                .font(font)
                .foregroundStyle(foregroundStyle)
                .lineLimit(lineLimit)
                .truncationMode(truncationMode)
                .layoutPriority(layoutPriority)
        }
    }

    private var accessibilityHintText: String {
        guard interactiveReveal else { return "" }
        return revealed
            ? "Double tap to hide the account name"
            : "Double tap to reveal the account name"
    }

    private func suffixText(_ account: String) -> some View {
        let label = Text(account)
            .font(font)
            .foregroundStyle(foregroundStyle)
            .lineLimit(lineLimit)
            .truncationMode(truncationMode)
        return Group {
            if interactiveReveal && revealed {
                label
            } else {
                // Keep the reveal target at the text's natural size without a software blur
                // on each redraw of the scrolling dashboard.
                label.hidden()
                    .overlay {
                        Capsule()
                            .fill(Color.secondary.opacity(0.45))
                            .frame(height: 6)
                    }
            }
        }
        .contentShape(Rectangle())
        .gesture(TapGesture().onEnded { toggleReveal() }, including: interactiveReveal ? .all : .none)
    }
}
