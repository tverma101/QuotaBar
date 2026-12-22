import AppKit
import Observation

/// Owns the menu-bar strip's render loop, split out of `StatusItemController`: render the pinned-metrics
/// strip and re-render whenever anything it reads changes (pins, live data, meter style, menu-bar style).
///
/// `withObservationTracking`'s `onChange` is one-shot, so each render re-arms it. After the first change,
/// the next render waits briefly so a burst of snapshot writes collapses into one render with the latest
/// values — avoiding enough repeated work to make the menu-bar item disappear during a busy refresh.
/// Unchanged memoized images are not re-applied: setting the same `NSImage` still costs a WindowServer
/// redraw.
@MainActor
final class StatusItemImageUpdater {
    /// Applies a status-item image only when the instance changed. The renderer memoizes by content,
    /// so an identical instance means the button already shows this render — an unconditional set
    /// still costs a full status-item redraw through WindowServer on macOS 26+.
    struct ApplyGate {
        private var lastApplied: NSImage?

        mutating func apply(_ image: NSImage, using apply: (NSImage) -> Void) {
            guard image !== lastApplied else { return }
            lastApplied = image
            apply(image)
        }
    }

    private let container: AppContainer
    private let apply: (NSImage) -> Void
    private let updateTooltip: ((String?) -> Void)?
    private var applyGate = ApplyGate()
    /// A provider refresh can publish several observable fields in quick succession. Keep at most one
    /// delayed render queued so a multi-account batch does not turn every field write into a separate
    /// ImageRenderer + WindowServer update.
    private var pendingUpdateTask: Task<Void, Never>?
    /// Minute-boundary repaint for timer segments (see `scheduleTimerTickIfNeeded`). Idle (`nil`) for
    /// a strip with no countdown pinned, so ordinary setups keep their event-driven renders.
    private var timerTickTask: Task<Void, Never>?
    private var snoozeWakeTask: Task<Void, Never>?
    private var snoozeWakeAt: Date?

    /// - Parameters:
    ///   - apply: sets the rendered image onto the status-item button.
    ///   - updateTooltip: sets the tooltip onto the status-item button.
    init(
        container: AppContainer,
        apply: @escaping (NSImage) -> Void,
        updateTooltip: ((String?) -> Void)? = nil
    ) {
        self.container = container
        self.apply = apply
        self.updateTooltip = updateTooltip
    }

    deinit {
        pendingUpdateTask?.cancel()
        timerTickTask?.cancel()
        snoozeWakeTask?.cancel()
    }

    /// Render now and re-arm on the next observable change.
    func update() {
        let image = withObservationTracking {
            renderButtonImage()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleDelayedUpdate()
            }
        }
        applyGate.apply(image, using: apply)
        scheduleTimerTickIfNeeded()
    }

    /// The observation callback fires only once until `update()` reads and re-arms it. Waiting here lets
    /// any immediately-following writes land first; the eventual render then reads their latest values.
    private func scheduleDelayedUpdate() {
        guard pendingUpdateTask == nil else { return }
        pendingUpdateTask = Task { @MainActor [weak self] in
            defer { self?.pendingUpdateTask = nil }
            do {
                try await Task.sleep(for: .milliseconds(50), tolerance: .milliseconds(10))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.update()
        }
    }

    /// Re-render on the top of each minute while a timer segment is pinned.
    ///
    /// A countdown is the one strip value that goes stale simply by time passing: a refresh may be up
    /// to a minute away, so without this the segment would sit on "2h 14m" well past 2h 13m. The tick
    /// is a plain minute boundary (not a per-second loop) because the reading is minute-granular, and
    /// it only runs while at least one pinned metric actually requests a countdown — every other strip
    /// keeps its existing event-driven renders and costs nothing.
    private func scheduleTimerTickIfNeeded() {
        guard container.layout.showsMenuBarUsage, container.layout.pinnedGroups.contains(where: { group in
            group.metrics.contains { $0.sample.trayStyle.isCountdown }
        }) else {
            timerTickTask?.cancel()
            timerTickTask = nil
            return
        }
        guard timerTickTask == nil else { return }
        timerTickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // Sleep to just past the next minute boundary, so the redraw lands when the text
                // actually changes rather than up to 60s late.
                let now = Date()
                let secondsToBoundary = 60 - (now.timeIntervalSince1970.truncatingRemainder(dividingBy: 60))
                do {
                    try await Task.sleep(for: .seconds(max(1, secondsToBoundary)), tolerance: .seconds(1))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                // `self` is read fresh each pass (never captured across the sleep), so the updater can
                // still deallocate and end the loop instead of being pinned alive by its own task.
                guard let self else { return }
                self.update()
            }
        }
    }

    /// A hidden strip stays event-driven apart from one wake at the earliest snooze expiry.
    private func scheduleSnoozeWake(at due: Date?) {
        guard due != snoozeWakeAt else { return }
        snoozeWakeTask?.cancel()
        snoozeWakeTask = nil
        snoozeWakeAt = due
        guard let due else { return }
        snoozeWakeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(0.01, due.timeIntervalSinceNow)), tolerance: .seconds(1))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.snoozeWakeTask = nil
            self.snoozeWakeAt = nil
            self.update()
        }
    }

    /// The pinned-metrics strip in the chosen style, or the app icon when nothing is pinned.
    private func renderButtonImage() -> NSImage {
        autoreleasepool {
            if !container.layout.showsMenuBarUsage {
                scheduleSnoozeWake(at: nil)
                updateTooltip?("QuotaBar, menu bar metrics are off")
                return MenuBarIcon.image ?? MenuBarStripRenderer.fallbackIcon
            }
            // Screen-share privacy: while a capture is active (and the setting is on), the strip is
            // replaced with the wordmark so a shared screen never carries usage numbers. Read inside the
            // observation closure so the render re-arms on capture-state changes too.
            if container.privacy.concealUsage {
                scheduleSnoozeWake(at: nil)
                updateTooltip?("QuotaBar, usage hidden while the screen is shared")
                return MenuBarStripRenderer.privacyImage
                    ?? MenuBarIcon.image
                    ?? MenuBarStripRenderer.fallbackIcon
            }
            let dataStore = container.dataStore
            let widgetData: (WidgetDescriptor) -> WidgetData = {
                dataStore.widgetDataByDescriptorID[$0.id] ?? dataStore.data(for: $0)
            }
            let now = Date()
            let layout = container.layout
            let groups = layout.pinnedGroups
            let content = MenuBarPresentation(
                layout: layout, snooze: container.snooze, now: now, data: widgetData
            ).content
            let eligibleIDs = Set(groups.map(\.provider.id)).subtracting(layout.effectiveHiddenMenuBarProviderIDs)
            scheduleSnoozeWake(at: container.snooze.nextWake(
                groups: groups, visibleProviderIDs: eligibleIDs, data: widgetData, now: now
            ))
            let tooltip = content.accessibilityText.isEmpty ? "QuotaBar" : content.accessibilityText
            updateTooltip?(tooltip)
            return MenuBarStripRenderer.image(for: content, style: container.layout.menuBarStyle)
                ?? MenuBarIcon.image
                ?? MenuBarStripRenderer.fallbackIcon
        }
    }
}
