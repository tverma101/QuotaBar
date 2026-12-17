import AppKit

/// Presents the standard macOS About panel for the footer menu's "About QuotaBar" item.
///
/// As a menu-bar accessory app, QuotaBar is not the active app while the popover is showing, so the
/// app is activated first — otherwise the panel would open behind whatever app currently owns the
/// foreground. The panel pulls the app icon, name, and version (`CFBundleShortVersionString` — the
/// same string `AppInfo.version` surfaces in the footer) straight from the bundle; we only supply the
/// credits line, naming the maintainers and linking the GitHub repo.
enum AboutPanel {
    static let releasesURL = "https://github.com/tverma101/QuotaBar/releases"

    @MainActor
    static func openReleases() {
        guard let url = URL(string: releasesURL) else { return }
        NSWorkspace.shared.open(url)
    }

    @MainActor
    static func present() {
        NSApp.activate(ignoringOtherApps: true)
        NSApplication.shared.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    /// The standard panel renders `.link`-attributed runs as clickable.
    private static var credits: NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center

        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]

        let credits = NSMutableAttributedString()
        credits.append(NSAttributedString(string: "Created by ", attributes: base))
        credits.append(link("Robin Ebers", "https://itsbyrob.in/x", base: base))
        credits.append(NSAttributedString(string: "\nMaintained also by ", attributes: base))
        credits.append(link("Mert", "https://github.com/validatedev", base: base))
        credits.append(NSAttributedString(string: " & ", attributes: base))
        credits.append(link("David", "https://github.com/davidarny", base: base))
        credits.append(NSAttributedString(string: "\n\n", attributes: base))
        credits.append(link("Downloads and Updates", releasesURL, base: base))
        credits.append(NSAttributedString(string: "\n", attributes: base))
        credits.append(link("Upstream Source", "https://github.com/robinebers/openusage", base: base))
        return credits
    }

    private static func link(_ text: String, _ urlString: String, base: [NSAttributedString.Key: Any]) -> NSAttributedString {
        var attributes = base
        if let url = URL(string: urlString) {
            attributes[.link] = url
        }
        return NSAttributedString(string: text, attributes: attributes)
    }
}
