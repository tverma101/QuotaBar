import AppKit
import Foundation
import Observation

/// Checks for updates, holds the downloaded one, and applies the user's choice. One per app launch: it
/// outlives `AppContainer`, which is rebuilt when accounts change.
@MainActor
@Observable
final class AppUpdateStore {
    enum Status: Equatable {
        case idle, checking, upToDate, downloading, installing
        case ready(String)
        case failed(String)
    }

    static let shared = AppUpdateStore()
    static let alwaysUpdateKey = "alwaysUpdateQuotaBar"
    static let attemptedVersionKey = "lastAutomaticUpdateVersion"
    static let checkInterval: Duration = .seconds(15 * 60)

    /// False in source and owner builds, which show no update controls.
    let isAvailable: Bool
    private(set) var status = Status.idle
    private var dismissedVersion: String?

    /// Installs ready updates without asking, once the panel is closed.
    var alwaysUpdate: Bool {
        didSet {
            guard alwaysUpdate != oldValue else { return }
            defaults.set(alwaysUpdate, forKey: Self.alwaysUpdateKey)
            installAutomaticallyIfPossible()
        }
    }

    @ObservationIgnored private let channel: AppUpdateChannel?
    @ObservationIgnored private let installer: any AppUpdateInstalling
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let quit: @MainActor () -> Void
    @ObservationIgnored private var isPanelOpen: @MainActor () -> Bool
    @ObservationIgnored private var staged: StagedAppUpdate?
    private(set) var isBusy = false
    @ObservationIgnored private var loop: Task<Void, Never>?

    init(
        channel: AppUpdateChannel? = AppUpdateChannel(infoDictionary: Bundle.main.infoDictionary),
        installer: any AppUpdateInstalling = AppUpdateInstaller(),
        defaults: UserDefaults = .standard,
        quit: @escaping @MainActor () -> Void = { NSApp.terminate(nil) },
        isPanelOpen: @escaping @MainActor () -> Bool = { false }
    ) {
        self.channel = channel
        self.installer = installer
        self.defaults = defaults
        self.quit = quit
        self.isPanelOpen = isPanelOpen
        isAvailable = channel != nil
        alwaysUpdate = defaults.bool(forKey: Self.alwaysUpdateKey)
    }

    /// The version the panel should ask about, or nil when there is nothing to ask.
    var promptVersion: String? {
        guard case .ready(let version) = status, version != dismissedVersion else { return nil }
        return version
    }

    var readyVersion: String? {
        if case .ready(let version) = status { version } else { nil }
    }

    func start(isPanelOpen: @escaping @MainActor () -> Bool) {
        self.isPanelOpen = isPanelOpen
        guard isAvailable, loop == nil else { return }
        installer.removeLeftovers()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(for: Self.checkInterval, tolerance: .seconds(60))
            }
        }
    }

    func check() async {
        guard let channel, !isBusy else { return }
        isBusy = true
        // A downloaded update stays offered while a later check runs or fails.
        if staged == nil { status = .checking }
        do {
            guard let feed = try await installer.latest(for: channel) else {
                if let previous = staged { installer.discard(previous) }
                staged = nil
                status = .upToDate
                isBusy = false
                return
            }
            if staged?.version.description != feed.version {
                if staged == nil { status = .downloading }
                let activeInstaller = installer
                let next = try await Task.detached(priority: .utility) {
                    try await activeInstaller.stage(feed, for: channel)
                }.value
                if let previous = staged { activeInstaller.discard(previous) }
                staged = next
                AppLog.info(.lifecycle, "Update \(feed.version) is ready")
            }
            status = .ready(feed.version)
        } catch {
            let detail = (error as? AppUpdateError)?.logDetail ?? error.localizedDescription
            AppLog.error(.lifecycle, "Update check failed: \(detail)")
            if staged == nil {
                status = .failed((error as? AppUpdateError)?.localizedDescription
                    ?? "Couldn't check for updates. QuotaBar will try again later.")
            }
        }
        isBusy = false
        installAutomaticallyIfPossible()
    }

    func remindLater() { dismissedVersion = readyVersion }

    func chooseAlwaysUpdate() {
        guard !isBusy else { return }
        alwaysUpdate = true
        install()
    }

    func panelDidClose() { installAutomaticallyIfPossible() }

    func install() {
        guard let staged, !isBusy else { return }
        isBusy = true
        status = .installing
        let activeInstaller = installer
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try await activeInstaller.install(staged) }.value
                AppLog.info(.lifecycle, "Installed update \(staged.version); restarting")
                quit()
            } catch {
                let detail = (error as? AppUpdateError)?.logDetail ?? error.localizedDescription
                AppLog.error(.lifecycle, "Update install failed: \(detail)")
                self.staged = nil
                activeInstaller.discard(staged)
                isBusy = false
                status = .failed(error.localizedDescription)
            }
        }
    }

    /// Each version is tried once on its own. If it is offered again, the panel asks instead, so an
    /// update that does not stick cannot restart QuotaBar in a loop.
    private func installAutomaticallyIfPossible() {
        guard alwaysUpdate, !isBusy, let version = readyVersion, !isPanelOpen(),
              defaults.string(forKey: Self.attemptedVersionKey) != version
        else { return }
        defaults.set(version, forKey: Self.attemptedVersionKey)
        install()
    }
}
