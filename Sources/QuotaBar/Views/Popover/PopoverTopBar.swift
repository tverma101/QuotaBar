import SwiftUI

/// Fixed popover navigation chrome. It always reads the destination screen, so both pages mounted
/// during a slide draw the same bar and only the scrolling content moves.
struct PopoverTopBar: View {
    @Environment(\.colorScheme) private var colorScheme

    let layout: LayoutStore
    let height: CGFloat
    let horizontalPadding: CGFloat
    let onResetAll: () -> Void

    @Binding var isPresentingResetAllConfirm: Bool

    @ViewBuilder
    var body: some View {
        switch layout.screen {
        case .dashboard:
            EmptyView()
        case .customize:
            if layout.isProviderReorderMode {
                navigationBar(title: "Reorder Providers", back: customizeBack) {
                    Button("Done") { customizeBack() }.panelButtonStyle().controlSize(.small)
                }
            } else if let providerID = layout.customizeProviderID {
                navigationBar(title: customizeTitle, back: customizeBack) {
                    resetButton(for: providerID)
                }
            } else {
                navigationBar(title: customizeTitle, back: customizeBack) {
                    resetAllButton
                }
                .alert("Reset All Customization?", isPresented: $isPresentingResetAllConfirm) {
                    Button("Reset All", role: .destructive) {
                        withAnimation(Motion.spring) { onResetAll() }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Turns on Claude, Codex, Cursor, Freebuff, and registered Codex accounts, turns other providers off, and resets every provider's metrics and order. Are you sure?")
                }
            }
        case .settings:
            navigationBar(title: "Settings") {
                withAnimation(Motion.modeSwitch) { layout.screen = .dashboard }
            } trailing: {
                EmptyView()
            }
        case .history:
            navigationBar(title: "Usage History") {
                withAnimation(Motion.modeSwitch) { layout.screen = .dashboard }
            } trailing: {
                EmptyView()
            }
        case .generationSpeed:
            navigationBar(
                title: "Token Speed",
                titleStyle: AnyShapeStyle(colorScheme == .dark ? Color.white : Color.black)
            ) {
                withAnimation(Motion.modeSwitch) { layout.screen = .dashboard }
            } trailing: {
                EmptyView()
            }
        }
    }

    private var customizeTitle: String {
        layout.customizeProviderID.flatMap { layout.provider(id: $0)?.displayName } ?? "Customize"
    }

    private func customizeBack() {
        if layout.customizeProviderID != nil {
            withAnimation(Motion.spring) { layout.customizeProviderID = nil }
        } else {
            withAnimation(Motion.modeSwitch) { layout.screen = .dashboard }
        }
    }

    private func navigationBar<Trailing: View>(
        title: String,
        titleStyle: AnyShapeStyle = AnyShapeStyle(.primary),
        back: @escaping () -> Void,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        ZStack {
            AccountNameText(text: title, font: .headline, foregroundStyle: titleStyle)
                .frame(maxWidth: .infinity)

            HStack(spacing: 0) {
                backButton(action: back)
                Spacer(minLength: 8)
                trailing()
            }
        }
        .padding(.horizontal, horizontalPadding)
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .panelBar(edge: .top)
    }

    private func backButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label("Back", systemImage: "chevron.backward")
                .labelStyle(.iconOnly)
                .frame(width: 16, height: 16)
        }
        .panelButtonStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .hoverTooltip("Back")
        .accessibilityLabel("Back")
    }

    private func resetButton(for providerID: String) -> some View {
        Button {
            withAnimation(Motion.spring) { layout.resetProvider(providerID) }
        } label: {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .panelButtonStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .hoverTooltip("Reset \(AccountNamePrivacySetting.displayName(for: layout.provider(id: providerID)?.displayName ?? providerID))")
        .accessibilityLabel("Reset")
    }

    private var resetAllButton: some View {
        Button {
            isPresentingResetAllConfirm = true
        } label: {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .panelButtonStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .hoverTooltip("Reset All Customization")
        .accessibilityLabel("Reset All Customization")
    }
}
