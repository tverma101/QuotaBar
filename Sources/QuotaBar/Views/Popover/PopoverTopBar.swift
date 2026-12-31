import SwiftUI

/// Fixed popover navigation chrome. It always reads the destination screen, so both pages mounted
/// during a slide draw the same bar and only the scrolling content moves.
///
/// The three read-only views — Usage (the dashboard), History, and Speed — share one tab bar with a
/// direct Customize and Settings buttons. Both configuration screens use a back/title bar.
struct PopoverTopBar: View {
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    let layout: LayoutStore
    let height: CGFloat
    let horizontalPadding: CGFloat
    let onResetAll: () -> Void

    @Binding var isPresentingResetAllConfirm: Bool

    @Namespace private var tabSelection

    @ViewBuilder
    var body: some View {
        switch layout.screen {
        case .dashboard, .history, .generationSpeed:
            tabBar
        case .customize:
            if layout.isProviderReorderMode {
                navigationBar(title: "Reorder Providers", back: goBack) {
                    Button("Done") { goBack() }.buttonStyle(.plain)
                }
            } else if let providerID = layout.customizeProviderID {
                navigationBar(title: customizeTitle, back: goBack) {
                    ProviderMetricResetButton(layout: layout, providerID: providerID)
                        .id(providerID)
                }
            } else {
                navigationBar(title: customizeTitle, back: goBack) {
                    resetAllButton
                }
                .alert("Reset All Customization?", isPresented: $isPresentingResetAllConfirm) {
                    Button("Reset All", role: .destructive) {
                        withAnimation(Motion.spring) { onResetAll() }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Turns on Claude, Codex, Grok Build, and registered Codex accounts. Turns off other providers and restores default metrics, order, and menu bar stars. Layout changes can be undone with ⌘Z.")
                }
            }
        case .settings:
            navigationBar(title: layout.settingsPage?.rawValue ?? "Settings", back: goBack) {
                EmptyView()
            }
        }
    }

    private static let tabs: [(title: String, screen: PopoverScreen)] = [
        ("Usage", .dashboard),
        ("History", .history),
        ("Speed", .generationSpeed),
    ]

    private var tabBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                ForEach(Self.tabs, id: \.screen) { tab in
                    tabButton(tab.title, screen: tab.screen)
                }
            }
            .padding(3)
            .background {
                panelStyle.shape(cornerRadius: 999)
                    .fill(panelStyle.isSquare ? panelStyle.trayColor : Theme.insetFill)
                    .overlay { panelStyle.shape(cornerRadius: 999).strokeBorder(panelStyle.controlLine, lineWidth: 1) }
            }
            Spacer(minLength: 4)
            Button {
                withAnimation(Motion.modeSwitch) { layout.screen = .customize }
            } label: {
                Text("Customize")
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
            }
            .panelButtonStyle()
            .controlSize(.small)
            settingsButton
        }
        .padding(.horizontal, horizontalPadding)
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .panelBar(edge: .top)
    }

    private func tabButton(_ title: String, screen: PopoverScreen) -> some View {
        let isSelected = layout.screen == screen
        return Button {
            guard !isSelected else { return }
            withAnimation(Motion.modeSwitch) { layout.screen = screen }
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(isSelected ? AnyShapeStyle(panelStyle.trayColor) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background {
                    if isSelected {
                        panelStyle.shape(cornerRadius: 999)
                            .fill(Color.primary)
                            .matchedGeometryEffect(id: "selectedTab", in: tabSelection)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var settingsButton: some View {
        Button {
            withAnimation(Motion.modeSwitch) { layout.screen = .settings }
        } label: {
            Label("Settings", systemImage: "gearshape")
                .labelStyle(.iconOnly)
                .frame(width: 16, height: 16)
        }
        .panelButtonStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .accessibilityLabel("Settings")
    }

    private var customizeTitle: String {
        layout.customizeProviderID.flatMap { CustomizeAccountFamily.label(for: $0) ?? layout.provider(id: $0)?.displayName }
            ?? "Customize"
    }

    private func goBack() {
        _ = withAnimation(Motion.modeSwitch) { layout.navigateBack() }
    }

    private func navigationBar<Trailing: View>(
        title: String,
        back: @escaping () -> Void,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        ZStack {
            AccountNameText(text: title, font: .headline, foregroundStyle: AnyShapeStyle(.primary))
                .accessibilityAddTraits(.isHeader)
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

private struct ProviderMetricResetButton: View {
    let layout: LayoutStore
    let providerID: String
    @State private var isConfirming = false

    private var isAvailable: Bool {
        layout.customizeDetail(for: providerID) != nil
    }

    var body: some View {
        Button {
            isConfirming = true
        } label: {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .panelButtonStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .disabled(!isAvailable)
        .hoverTooltip("Reset Metrics")
        .accessibilityLabel("Reset Metrics")
        .alert("Reset Metrics?", isPresented: $isConfirming) {
            Button("Reset Metrics", role: .destructive) {
                withAnimation(Motion.spring) { layout.resetProvider(providerID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Restore this provider's default metrics, order, menu bar stars, and Always Visible or On Demand placement. You can undo this change with ⌘Z.")
        }
    }
}
