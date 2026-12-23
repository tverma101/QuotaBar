import SwiftUI

struct ICloudSyncSettingsSection: View {
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    @Bindable var sync: ICloudUsageSyncStore
    @State private var isAvailable: Bool?
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    var body: some View {
        SettingsSection("iCloud Sync") {
            Image(systemName: "info.circle")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .hoverTooltip(
                    "QuotaBar calculates costs and tokens for Claude, Codex, and other providers "
                        + "from files stored on each Mac. Account limits, credentials, and logs are "
                        + "never shared."
                )
        } rows: {
            HStack(spacing: 7) {
                Text("Sync Across Macs")
                if sync.enabled, sync.isSyncing, sync.serviceError == nil {
                    MotionAwareProgressView(controlSize: .small)
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                        .accessibilityLabel("Syncing usage history")
                }
                Spacer(minLength: 8)
                Toggle("Sync Across Macs", isOn: $sync.enabled)
                    .settingsSwitchStyle()
                    .disabled(!sync.enabled && isAvailable != true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, density.controlRowPadding)
            .animation(Motion.spring, value: sync.isSyncing)
            SettingsCaption("Shares usage history through iCloud, so you can see one combined summary for all your Macs.")

            if sync.enabled {
                enabledContent
            } else if isAvailable == nil {
                SettingsCaption("Checking iCloud availability…")
            } else if isAvailable == false {
                SettingsNotice("QuotaBar can’t access its iCloud container. Check iCloud Drive and use a build with iCloud support.")
                SettingsActionButton("Check Availability Again") {
                    Task { await refreshAvailability() }
                }
            }
        }
        .task { await refreshAvailability() }
    }

    private func refreshAvailability() async {
        isAvailable = nil
        do {
            try await sync.checkAvailability()
            guard !Task.isCancelled else { return }
            isAvailable = true
        } catch {
            guard !Task.isCancelled else { return }
            isAvailable = false
        }
    }

    @ViewBuilder
    private var enabledContent: some View {
        SettingsDivider()
        if let error = sync.serviceError {
            SettingsNotice(error).padding(.top, 8)
        }

        if sync.displayedDocuments.isEmpty, !sync.isSyncing, sync.serviceError == nil {
            SettingsCaption("Waiting for this Mac’s first iCloud update…")
        } else {
            ForEach(sync.displayedDocuments) { document in
                deviceRow(document, isThisMac: document.deviceID == sync.deviceID)
            }
        }
    }

    private func deviceRow(_ document: UsageHistoryDocument, isThisMac: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isThisMac ? "laptopcomputer" : "desktopcomputer")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(document.deviceName)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if isThisMac {
                        Text("This Mac")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.secondary.opacity(0.12), in: panelStyle.shape(cornerRadius: 999))
                            .fixedSize()
                    }
                }
                VisibilityGatedPeriodicTimeline(every: 60) { now in
                    Text("Updated \(relativeAge(document.updatedAt, now: now))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
    }

    private func relativeAge(_ date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        if seconds < 3_600 { return "\(max(1, Int(seconds / 60)))m ago" }
        if seconds < 86_400 { return "\(max(1, Int(seconds / 3_600)))h ago" }
        return "\(max(1, Int(seconds / 86_400)))d ago"
    }
}
