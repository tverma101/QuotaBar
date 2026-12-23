import AppKit
import SwiftUI
import UserNotifications

/// Quota pace notifications: three per-trigger toggles (no master switch — turn all three off to
/// silence), each with an (i) tooltip. A warning glyph on the header and an action row under the
/// toggles appear when macOS permission isn't authorized and at least one trigger is on. Defaults are
/// all off; the app requests authorization the first time a trigger is turned on.
struct NotificationsSettingsSection: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    /// macOS notification authorization for QuotaBar. Refreshed on appear, when a trigger turns on,
    /// when Settings opens, and when the app becomes active again (e.g. the user returns from
    /// System Settings after re-enabling).
    private enum AuthState { case authorized, denied, notDetermined }
    @State private var auth: AuthState = .authorized

    var body: some View {
        @Bindable var notifications = container.notificationSettings
        let needsAttention = auth != .authorized && anyToggleOn
        SettingsSection("Notifications") {
            if needsAttention {
                Image(systemName: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .hoverTooltip(auth == .denied
                        ? "Notifications are turned off for QuotaBar. Enable them in System Settings."
                        : "QuotaBar needs permission to send alerts.")
            }
        } rows: {
            triggerRow(.underTenPercent, isOn: $notifications.underTenPercent)
            triggerRow(.healthyToClose, isOn: $notifications.healthyToClose)
            triggerRow(.closeToRunningOut, isOn: $notifications.closeToRunningOut)
            if needsAttention {
                SettingsDivider()
                Button {
                    if auth == .denied {
                        AppNotifications.shared.openSystemNotificationsSettings()
                    } else {
                        requestPermissionAndRefresh()
                    }
                } label: {
                    Text(auth == .denied ? "Open System Settings" : "Allow Notifications")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .padding(.horizontal, 12)
                .padding(.vertical, density.controlRowPadding)
            }
        }
        .task { await refreshAuth() }
        .onChange(of: anyToggleOn) { _, on in
            guard on else { return }
            // Concurrent requests share the same authorization attempt.
            requestPermissionAndRefresh()
        }
        .onChange(of: layout.screen) { _, screen in
            if screen == .settings { Task { await refreshAuth() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard layout.screen == .settings else { return }
            Task { await refreshAuth() }
        }
    }

    /// One trigger: the setting label, an (i) icon with a one-sentence tooltip, and the toggle.
    private func triggerRow(_ milestone: PaceMilestone, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 6) {
            Text(milestone.settingLabel)
            Image(systemName: "info.circle")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .hoverTooltip(milestone.tooltip)
            Spacer(minLength: 8)
            Toggle(milestone.settingLabel, isOn: isOn)
                .settingsSwitchStyle()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
    }

    private var anyToggleOn: Bool {
        container.notificationSettings.anyEnabled
    }

    private func requestPermissionAndRefresh() {
        let request = AppNotifications.shared.requestAuthorization()
        Task {
            _ = await request.value
            await refreshAuth()
        }
    }

    /// Reads the live macOS authorization, but only while a trigger is on so no warning shows while
    /// every alert is off.
    private func refreshAuth() async {
        guard anyToggleOn else {
            auth = .authorized
            return
        }
        let status = await AppNotifications.shared.authorizationStatus()
        guard anyToggleOn else {
            auth = .authorized
            return
        }
        switch status {
        case .denied: auth = .denied
        case .notDetermined: auth = .notDetermined
        default: auth = .authorized
        }
    }
}
