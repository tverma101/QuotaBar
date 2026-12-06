import AppKit

/// An opt-in capture of the app's own hosted view. The window and any other apps keep their focus.
struct DiagnosticPanelSnapshot: Encodable {
    private static let replyName = Notification.Name("com.quotabar.diagnostics.panelSnapshot")
    let screen: String
    let panelIsKey: Bool
    let width: Int
    let height: Int
    let png: String

    enum CaptureError: LocalizedError {
        case panelUnavailable
        case renderFailed

        var errorDescription: String? {
            switch self {
            case .panelUnavailable: "The QuotaBar panel is closed. Open it first or pass --peek."
            case .renderFailed: "Could not draw the current QuotaBar panel."
            }
        }
    }

    @MainActor
    static func capture(id: UUID, panel: NSPanel, screen: PopoverScreen) throws -> Self {
        guard panel.isVisible, let content = panel.contentView else { throw CaptureError.panelUnavailable }
        content.layoutSubtreeIfNeeded()
        guard !content.bounds.isEmpty,
              let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds)
        else { throw CaptureError.renderFailed }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CaptureError.renderFailed }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotabar-panel-diagnostics", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let png = folder.appendingPathComponent(id.uuidString).appendingPathExtension("png")
        try data.write(to: png, options: .withoutOverwriting)
        return Self(
            screen: screen == .generationSpeed ? "tps" : screen == .dashboard ? "quota" : String(describing: screen),
            panelIsKey: panel.isKeyWindow,
            width: bitmap.pixelsWide,
            height: bitmap.pixelsHigh,
            png: png.path
        )
    }

    func reply(id: UUID) {
        do {
            let data = try JSONEncoder().encode(self)
            let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            DistributedNotificationCenter.default().postNotificationName(
                Self.replyName, object: id.uuidString, userInfo: fields, deliverImmediately: true
            )
        } catch {
            Self.reply(id: id, error: error.localizedDescription)
        }
    }

    static func reply(id: UUID, error: String) {
        DistributedNotificationCenter.default().postNotificationName(
            replyName, object: id.uuidString, userInfo: ["error": error], deliverImmediately: true
        )
    }
}
