import AppKit

/// Owns the optional local diagnostic bridge alongside the existing status-item controller.
@MainActor
final class DiagnosticDashboardController {
    private let dataStore: WidgetDataStore
    private let show: () -> Void
    private let close: () -> Void
    private let peek: (DiagnosticPanelMode) -> Void
    private let capture: (UUID) throws -> DiagnosticPanelSnapshot
    private var captureTask: Task<Void, Never>?
    private var control: DiagnosticControl?
    private var refreshTask: Task<Void, Never>?
    private var refreshGate = BackgroundRefreshGate(minimumInterval: 5.0)

    init(
        dataStore: WidgetDataStore,
        show: @escaping () -> Void,
        close: @escaping () -> Void,
        peek: @escaping (DiagnosticPanelMode) -> Void,
        capture: @escaping (UUID) throws -> DiagnosticPanelSnapshot
    ) {
        self.dataStore = dataStore
        self.show = show
        self.close = close
        self.peek = peek
        self.capture = capture
        control = DiagnosticControl { [weak self] in self?.handle($0) }
    }

    func stop() {
        control = nil
        refreshTask?.cancel()
        refreshTask = nil
        captureTask?.cancel()
        captureTask = nil
    }

    private func handle(_ request: DiagnosticRequest) {
        switch request {
        case .show(let providerID):
            show()
            if let providerID {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    NotificationCenter.default.post(name: Notification.Name("com.quotabar.diagnostics.focus"),
                                                    object: providerID)
                }
            }
            AppLog.info(.statusItem, "diagnostic dashboard opened")
        case .close: close()
        case .panelSnapshot(let id, let mode):
            capturePanel(id: id, mode: mode)
        case .refresh(let providerID):
            guard refreshGate.shouldAccept(at: Date()) else {
                AppLog.debug(.refresh, "ignored rate-limited diagnostic refresh command")
                return
            }
            guard refreshTask == nil else { return }
            refreshTask = ProviderRefreshContext.withBackgroundContext {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.refreshTask = nil }
                    AppLog.info(.refresh, "diagnostic forced refresh started (Keychain UI disabled)")
                    if let providerID {
                        _ = await self.dataStore.refresh(providerID: providerID, force: true)
                    } else {
                        await self.dataStore.refreshAll(force: true)
                    }
                    AppLog.info(.refresh, "diagnostic forced refresh completed")
                }
            }
        }
    }

    private func capturePanel(id: UUID, mode: DiagnosticPanelMode?) {
        guard ProcessInfo.processInfo.environment["QUOTABAR_PANEL_DIAGNOSTICS"] == "1" else {
            DiagnosticPanelSnapshot.reply(id: id, error: "Panel capture requires QUOTABAR_PANEL_DIAGNOSTICS=1 on the running app.")
            return
        }
        guard captureTask == nil else {
            DiagnosticPanelSnapshot.reply(id: id, error: "A panel capture is already in progress.")
            return
        }
        if let mode { peek(mode) }
        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.captureTask = nil }
            do {
                if mode != nil {
                    // Let the existing view measure and finish its mode transition.
                    try await Task.sleep(for: .milliseconds(350))
                }
                let snapshot = try self.capture(id)
                snapshot.reply(id: id)
            } catch is CancellationError {
                return
            } catch {
                AppLog.error(.statusItem, "Panel snapshot failed: \(error.localizedDescription)")
                DiagnosticPanelSnapshot.reply(id: id, error: error.localizedDescription)
            }
        }
    }
}
