import SwiftUI

/// The shared screenshot-copy control used by dashboard headers. The glyph stays compact, but the
/// button owns a larger pointer target; a successful copy swaps it for a green, bouncing checkmark
/// before returning to the copy symbol (the bounce is omitted under Reduce Animations). Keeping the
/// state and timer here makes every copy action use the same feedback instead of rebuilding the
/// interaction at each call site.
struct CopyFeedbackButton: View {
    let accessibilityLabel: String
    var isRevealed = true
    let action: () -> Bool

    @State private var copied = false
    @State private var failed = false
    @FocusState private var isFocused: Bool
    @State private var resetTask: Task<Void, Never>?
    @Environment(\.reduceAnimations) private var reduceAnimations

    var body: some View {
        Button {
            let didCopy = action()
            withAnimation(Motion.spring) {
                copied = didCopy
                failed = !didCopy
            }
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(for: .seconds(1.4))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.18)) {
                    copied = false
                    failed = false
                }
            }
        } label: {
            Image(systemName: copied ? "checkmark" : failed ? "exclamationmark.circle" : "doc.on.doc")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(copied ? Color.green : failed ? Color.orange : Color.secondary)
                .symbolEffect(.bounce, value: reduceAnimations ? false : copied)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Preserve the header's compact 16pt layout slot while the button's 28pt hit rectangle extends
        // around it. The visible glyph therefore aligns with the old provider-mark position instead of
        // being pushed inward by the larger interaction target.
        .padding(-6)
        .focused($isFocused)
        .opacity(isRevealed || isFocused || copied || failed ? 1 : 0)
        .allowsHitTesting(isRevealed || isFocused || copied || failed)
        .animation(.easeOut(duration: 0.12), value: isRevealed)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(copied ? "Copied to clipboard" : failed ? "Copy failed" : "")
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
            copied = false
            failed = false
        }
    }
}
