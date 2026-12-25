import SwiftUI

/// Fixed popover footer chrome: app identity, refresh status, dashboard actions, and copy confirmation.
/// It uses the destination screen so both pages mounted during a slide draw the same footer.
struct PopoverFooter: View {
    let screen: PopoverScreen
    let layout: LayoutStore
    let dataStore: WidgetDataStore
    let horizontalPadding: CGFloat
    var updates = AppUpdateStore.shared
    let onHeightChange: (PopoverScreen, CGFloat) -> Void

    @ViewBuilder
    var body: some View {
        Group {
            if screen.isConfiguration || screen == .generationSpeed {
                EmptyView()
            } else {
                VStack(spacing: 10) {
                    if screen == .dashboard { AppUpdatePrompt(updates: updates) }
                    HStack(alignment: .center, spacing: 8) {
                        footerIdentity
                        Spacer(minLength: 8)
                        HeaderView(screen: screen)
                    }
                }
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .panelBar(edge: .bottom)
        .onGeometryChange(for: CGFloat.self) { proxy in proxy.size.height } action: { height in
            onHeightChange(screen, height)
        }
        .overlay(alignment: .top) {
            if screen == .dashboard, layout.shareConfirmation {
                shareCopiedPill
                    .offset(y: -34)
            }
        }
        .animation(Motion.spring, value: layout.shareConfirmation)
        .animation(Motion.spring, value: layout.shareConfirmationTrigger)
    }

    private var shareCopiedPill: some View {
        TransientPill(
            systemImage: "checkmark.circle.fill",
            text: "Copied to clipboard",
            tint: Theme.positive,
            trigger: layout.shareConfirmationTrigger
        )
    }

    private var footerIdentity: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("QuotaBar \(AppInfo.version)")
            if let notice = layout.pinLimitNotice {
                Text(notice)
                    .foregroundStyle(Theme.notice)
                    .denyShake(trigger: layout.pinNoticeShakeTrigger, shakeOnAppear: true)
            } else {
                nextUpdateButton
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .animation(Motion.spring, value: layout.pinLimitNotice)
    }

    private var nextUpdateButton: some View {
        Button {
            refreshNow()
        } label: {
            // The label shows whole seconds below a minute, so the 1s tick is the cadence the
            // content needs — slower would freeze the countdown mid-display. The per-second
            // numeric transition was gratuitous, though: it ran a digit-roll animation every tick.
            VisibilityGatedPeriodicTimeline(every: 1) { now in
                HStack(spacing: 5) {
                    Text(updateStatusText(now: now))
                        .monospacedDigit()
                    if isUpdating {
                        MotionAwareProgressView(controlSize: .mini)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("r", modifiers: .command)
        .hoverTooltip("Refresh now (⌘R)")
        // The label reads as a status readout ("Next update in 4m"); say what activating
        // it does, since the tooltip text never reaches VoiceOver or keyboard users.
        .accessibilityHint("Refresh now")
        .disabled(isUpdating)
    }

    private var isUpdating: Bool {
        !dataStore.refreshingProviderIDs.isEmpty
    }

    private func refreshNow() {
        guard !isUpdating else { return }
        guard PopoverRefreshPolicy.decision(for: .manualRefresh) == .forceFullRefresh else { return }
        Task {
            await withManualRefresh {
                await withThrottledFullAccounting {
                    await dataStore.refreshAll(force: true)
                }
            }
        }
    }

    private func updateStatusText(now: Date) -> String {
        if isUpdating { return "Updating…" }
        let base = dataStore.lastQuotaRefreshAt ?? now
        let remaining = max(0, base.addingTimeInterval(dataStore.scheduledQuotaInterval).timeIntervalSince(now))
        let totalSeconds = Int(remaining.rounded(.up))
        if totalSeconds >= 60 {
            let minutes = Int((Double(totalSeconds) / 60).rounded(.up))
            return "Next update in \(minutes)m"
        }
        return "Next update in \(totalSeconds)s"
    }
}
