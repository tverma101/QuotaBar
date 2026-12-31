import AppKit
import SwiftUI

/// Renders a `ShareCardView` into a PNG and copies it to the clipboard. Mirrors `MenuBarStripRenderer`'s
/// `ImageRenderer` → `cgImage` → `NSImage` path (×4 for a crisp, large export), then PNG-encodes it and
/// writes it to the pasteboard.
@MainActor
enum ShareCardRenderer {
    /// Off-screen render scale. ×4 turns the popover-scale card into a crisp, large PNG — a 360pt card
    /// ships as a 1440px image — without authoring a separate large-format layout.
    static let scale: CGFloat = 4

    /// Keep the test harness silent: the invalid-image regression case intentionally exercises a
    /// failure path, and XCTest runs inside the user's logged-in audio session. Real user actions
    /// still receive the existing audible failure signal.
    static var isFailureSoundEnabled: Bool {
        !AppNotifications.isRunningUnderTests
    }

    private static func signalFailure() {
        guard isFailureSoundEnabled else { return }
        NSSound.beep()
    }

    /// The card rendered to an `NSImage`, or `nil` if `ImageRenderer` produces no CGImage. The image's
    /// point size is the card's natural (flexible) size; its pixel size is that times `scale`.
    static func image<Card: View>(for view: Card) -> NSImage? {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        guard let cgImage = renderer.cgImage else { return nil }
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: CGFloat(cgImage.width) / scale, height: CGFloat(cgImage.height) / scale)
        )
    }

    /// PNG-encodes an `NSImage`, or `nil` if the bitmap can't be formed.
    static func pngData(from image: NSImage) -> Data? {
        guard
            let tiff = image.tiffRepresentation,
            let rep = NSBitmapImageRep(data: tiff)
        else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    /// Writes the card's PNG onto the general pasteboard (replacing its contents). Signals and logs if
    /// the PNG can't be encoded or the pasteboard rejects it, so a failed copy isn't silently swallowed.
    /// Returns `true` only when the PNG actually landed on the pasteboard, so callers can gate a success
    /// confirmation on it (and not claim "copied" when nothing was written).
    @discardableResult
    static func copyToPasteboard(_ image: NSImage) -> Bool {
        guard let png = pngData(from: image) else {
            AppLog.error(.lifecycle, "share card: failed to encode PNG for clipboard")
            signalFailure()
            return false
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setData(png, forType: .png) else {
            AppLog.error(.lifecycle, "share card: pasteboard rejected the PNG")
            signalFailure()
            return false
        }
        return true
    }

    /// Orchestrates a Share Screenshot action end to end: resolve the provider's visible rows from the data
    /// store, build the card with the effective appearance, render it, and copy the PNG to the clipboard.
    /// On a successful copy it asks the layout store to surface a transient "Copied to clipboard" pill —
    /// a clipboard write gives no other signal that it landed.
    /// The rows mirror what the dashboard shows — always-shown plus expanded only when the provider's
    /// caret is open — so the export matches what the user sees.
    ///
    /// The render is pinned to the regular density regardless of the user's popover density slider: the
    /// rows read density via `@AppStorage`, so the saved value is swapped to `.regular` for the duration
    /// of the render and restored on exit (synchronously), keeping the exported card consistent without
    /// disturbing the live popover.
    /// Resolves the rows a shared card should export, matching what the dashboard shows:
    /// active spend tiles stay included even when placed On Demand (the dashboard surfaces them on
    /// the token line), empty spend/chart rows are excluded, and On Demand rows promote directly when
    /// nothing sits above the fold.
    static func visibleRows(
        for group: ProviderGroup,
        dataStore: WidgetDataStore,
        layout: LayoutStore,
        history: ProviderSnapshot? = nil
    ) -> (rows: [WidgetData], expandBoundaryIndex: Int?) {
        let isExpanded = layout.isProviderExpanded(group.provider.id)
        let data = { (widget: PlacedWidget) -> WidgetData? in
            guard let descriptor = layout.descriptor(for: widget) else { return nil }
            if let history, descriptor.isSpendTile || descriptor.historyResource != nil {
                return dataStore.dashboardData(
                    for: descriptor, in: dataStore.dashboardSnapshot(for: descriptor.providerID), history: history
                )
            }
            return dataStore.widgetDataByDescriptorID[descriptor.id] ?? dataStore.data(for: descriptor)
        }
        let kept = group.visibleRows {
            guard let descriptor = layout.descriptor(for: $0), let widgetData = data($0) else { return false }
            return ProviderSectionVisibility.shouldRenderMetricRow(
                providerID: descriptor.providerID,
                descriptorID: descriptor.id,
                hasData: widgetData.hasData,
                errorCategory: dataStore.errorCategory(for: descriptor.providerID),
                explicitlyEnabled: layout.explicitlyEnabledMetricIDs.contains(descriptor.id)
            ) && layout.showsRow(descriptor, hasData: widgetData.hasData)
        }
        let isActiveRow: (PlacedWidget) -> Bool = { widget in
            guard let descriptor = layout.descriptor(for: widget) else { return false }
            if descriptor.isSpendTile || descriptor.sample.isChart {
                return data(widget)?.hasData == true
            }
            return true
        }
        let isSpendWithData: (PlacedWidget) -> Bool = { widget in
            guard let descriptor = layout.descriptor(for: widget), descriptor.isSpendTile else { return false }
            return data(widget)?.hasData == true
        }
        let alwaysWidgets = kept.alwaysShown.filter(isActiveRow)
        let expandedWidgets = kept.expanded.filter(isActiveRow)
        if isExpanded {
            let alwaysRows = alwaysWidgets.compactMap(data)
            let expandedRows = expandedWidgets.compactMap(data)
            return (alwaysRows + expandedRows, alwaysRows.isEmpty ? nil : alwaysRows.count)
        }
        let promotedSpend = expandedWidgets.filter(isSpendWithData)
        let collapsedWidgets = alwaysWidgets.isEmpty ? expandedWidgets : alwaysWidgets + promotedSpend
        return (collapsedWidgets.compactMap(data), nil)
    }

    @discardableResult
    static func share(
        group: ProviderGroup,
        dataStore: WidgetDataStore,
        layout: LayoutStore,
        appearance: ColorScheme,
        history: ProviderSnapshot? = nil,
        displayProvider: Provider? = nil,
        planOverride: String?? = nil
    ) -> Bool {
        let resolved = visibleRows(for: group, dataStore: dataStore, layout: layout, history: history)
        // Every placed row can filter out (no data yet) while the header still offered Share Screenshot.
        // Copying then would put the "No metrics to show" placeholder on the clipboard behind a "Copied"
        // pill — refuse the way the total-spend and history exports refuse an empty projection.
        guard !resolved.rows.isEmpty else {
            AppLog.error(.lifecycle, "share card: no visible rows to export for \(group.provider.id)")
            signalFailure()
            return false
        }
        let plan = planOverride ?? dataStore.plan(for: group.provider.id)
        let view = ShareCardView(
            provider: displayProvider ?? group.provider,
            plan: plan,
            isOff: !layout.isProviderEnabled(group.provider.id),
            rows: resolved.rows,
            appearance: appearance,
            expandBoundaryIndex: resolved.expandBoundaryIndex
        )
        return renderAndCopy(view, label: group.provider.id, layout: layout)
    }

    /// The Total Spend counterpart to `share(group:…)`: renders the aggregate ring card for the
    /// currently selected period and focused metric and copies the PNG to the clipboard, with the same
    /// pinned-density render and the same "Copied to clipboard" confirmation. `total` is passed
    /// already aggregated — the card computed it for the on-screen ring, so the export can't drift
    /// from the display. Returns whether the PNG landed on the pasteboard, so the share button can
    /// gate its own "copied" micro-animation on actual success.
    @discardableResult
    static func shareTotalSpend(
        total: TotalSpend,
        metric: TotalSpendMetric,
        appearance: ColorScheme,
        selection: SpendPeriodSettings.Selection? = nil,
        layout: LayoutStore
    ) -> Bool {
        guard !total.pair(focusing: metric).isEmpty else {
            signalFailure()
            return false
        }
        let view = TotalSpendShareCardView(
            total: total, metric: metric, appearance: appearance, selection: selection
        )
        return renderAndCopy(view, label: metric.title.lowercased(), layout: layout)
    }

    /// Usage History's counterpart: the card's figure, share bar, and legend for the span on screen
    /// (a range, or one pinned day or week), titled with that span.
    @discardableResult
    static func shareHistoryTimeline(
        pair: TotalSpendPair,
        span: String,
        appearance: ColorScheme,
        layout: LayoutStore
    ) -> Bool {
        guard !pair.isEmpty else {
            signalFailure()
            return false
        }
        let view = TotalSpendShareCardView(pair: pair, subtitle: span, appearance: appearance)
        return renderAndCopy(view, label: "history \(pair.focused.metric.title.lowercased())", layout: layout)
    }

    /// Shared render→copy pipeline for both share actions. Pins the render to regular density (the rows
    /// read density via `@AppStorage`, so the saved value is swapped to `.regular` for the render and
    /// restored on exit) so the export ignores the user's popover density slider; rasterizes `view`;
    /// copies the PNG; and on a successful copy surfaces the transient "Copied to clipboard" pill (a
    /// clipboard write gives no other signal). Signals and logs (naming the card with `label`) on
    /// failure, so a failed export is never silently swallowed. Returns whether the PNG landed on the
    /// pasteboard.
    @discardableResult
    private static func renderAndCopy<Card: View>(_ view: Card, label: String, layout: LayoutStore) -> Bool {
        let densityKey = DensitySetting.key
        let savedDensity = UserDefaults.standard.string(forKey: densityKey)
        UserDefaults.standard.set(DensitySetting.regular.rawValue, forKey: densityKey)
        defer {
            if let savedDensity {
                UserDefaults.standard.set(savedDensity, forKey: densityKey)
            } else {
                UserDefaults.standard.removeObject(forKey: densityKey)
            }
        }
        guard let image = image(for: view) else {
            AppLog.error(.lifecycle, "share card: ImageRenderer produced no image for \(label)")
            signalFailure()
            return false
        }
        guard copyToPasteboard(image) else { return false }
        layout.presentShareConfirmation()
        return true
    }
}
