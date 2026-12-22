import Observation
import ServiceManagement

/// Keeps the Launch at Login switch aligned with macOS without treating a failed rollback as a
/// second user action.
@MainActor
@Observable
final class LaunchAtLoginSetting {
    static let failureMessage = "macOS wouldn't update Launch at Login. Check System Settings → Login Items."

    private(set) var status: SMAppService.Status
    var isEnabled: Bool { status == .enabled }
    var needsApproval: Bool { status == .requiresApproval }
    var isRequested: Bool { isEnabled || needsApproval }
    private(set) var errorMessage: String?

    private let currentStatus: () -> SMAppService.Status
    private let setSystemEnabled: (Bool) throws -> Void

    init(
        systemStatus: @escaping () -> SMAppService.Status = { SMAppService.mainApp.status },
        setEnabled: @escaping (Bool) throws -> Void = { enabled in
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        }
    ) {
        self.currentStatus = systemStatus
        self.setSystemEnabled = setEnabled
        self.status = systemStatus()
    }

    convenience init(
        currentStatus: @escaping () -> Bool,
        setEnabled: @escaping (Bool) throws -> Void
    ) {
        self.init(systemStatus: { currentStatus() ? .enabled : .notRegistered }, setEnabled: setEnabled)
    }

    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// Reconcile changes made in System Settings without registering or unregistering the login item.
    func refreshStatus() {
        let latest = currentStatus()
        guard latest != status else { return }
        status = latest
        errorMessage = nil
    }

    func update(to enabled: Bool) {
        guard enabled != isRequested else { return }
        do {
            try setSystemEnabled(enabled)
            status = currentStatus()
            errorMessage = nil
        } catch {
            AppLog.error(
                .config,
                "Launch at Login \(enabled ? "register" : "unregister") failed: \(error.localizedDescription)"
            )
            status = currentStatus()
            errorMessage = Self.failureMessage
        }
    }
}
