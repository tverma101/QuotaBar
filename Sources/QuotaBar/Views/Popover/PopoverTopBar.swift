import SwiftUI

/// Fixed popover navigation chrome. It always reads the destination screen, so both pages mounted
/// during a slide draw the same bar and only the scrolling content moves.
///
/// The three read-only views — Usage (the dashboard), History, and Speed — share one tab bar with a
/// Settings button; Customize and Settings keep a back/title bar.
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
                navigationBar(title: "Reorder Providers", back: customizeBack) {
                    Button("Done") { customizeBack() }.buttonStyle(.plain)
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
        }
    }

    private static let tabs: [(title: String, screen: PopoverScreen)] = [
        ("Usage", .dashboard),
        ("History", .history),
        ("Speed", .generationSpeed),
    ]

    private var tabBar: some View {
        HStack(spacing: 8) {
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
            Spacer(minLength: 8)
            if layout.screen == .generationSpeed {
                GenerationSpeedRefreshButton()
            }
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
                .padding(.horizontal, 10)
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

    private func customizeBack() {
        if layout.customizeProviderID != nil {
            withAnimation(Motion.spring) { layout.customizeProviderID = nil }
        } else {
            withAnimation(Motion.modeSwitch) { layout.screen = .dashboard }
        }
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

/// Rescans Token Speed's timing history (⌘R), showing progress in place of the glyph.
private struct GenerationSpeedRefreshButton: View {
    private let store = GenerationSpeedStore.shared

    var body: some View {
        Button {
            store.requestRefresh()
        } label: {
            ZStack {
                if store.isLoading {
                    MotionAwareProgressView(controlSize: .mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                }
            }
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
        }
        .panelButtonStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .keyboardShortcut("r", modifiers: .command)
        .disabled(store.isLoading)
        .accessibilityLabel(store.isLoading ? "Reading Local Timing" : "Refresh Token Speed")
    }
}
