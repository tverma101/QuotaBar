import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PortableLayoutSettingsSection: View {
    @Environment(AppContainer.self) private var container
    @State private var pending: CustomizationDocument?
    @State private var preview: PortableLayoutProfile.Preview?
    @State private var notice: String?
    @State private var failure: String?

    var body: some View {
        SettingsSection("Customization Profile") {
            SettingsCaption("Save or transfer appearance, spend periods, and supported provider layouts.")
                .padding(.top, 8)
            SettingsActionButton("Export Profile…", action: exportProfile)
            SettingsActionButton("Import Profile…", action: chooseProfile)
            if let preview {
                if preview.canApply {
                    SettingsCaption(previewSummary(preview))
                } else {
                    SettingsCaption("This profile has no compatible settings or provider layouts.")
                }
                if preview.skipped > 0 {
                    SettingsCaption("\(preview.skipped) local or unsupported entries will be skipped.")
                }
                if preview.canApply {
                    SettingsActionButton("Apply Profile", action: applyProfile)
                }
                SettingsActionButton("Cancel Import") {
                    clearPreview()
                    failure = nil
                }
            }
            if let failure { SettingsNotice(failure) }
            if let notice { SettingsCaption(notice) }
        }
    }

    private func previewSummary(_ preview: PortableLayoutProfile.Preview) -> String {
        let counts = [(preview.settings, "setting"), (preview.providers, "provider"), (preview.metrics, "metric row")]
        let entries = counts.filter { $0.0 > 0 }.map { count, name in "\(count) \(name)\(count == 1 ? "" : "s")" }
        return entries.joined(separator: ", ") + " ready to apply."
    }

    private func exportProfile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "QuotaBar Profile.json"
        selectURL(with: panel, then: writeProfile)
    }

    private func writeProfile(to url: URL) {
        failure = nil
        notice = nil
        do {
            let data = try PortableLayoutProfile.export(from: CustomizationStores(container: container))
            try data.write(to: url, options: .atomic)
            notice = "Profile exported."
        } catch {
            AppLog.warn(.config, "Could not export customization profile")
            failure = "Couldn't write the profile. Choose a writable folder and try again."
        }
    }

    private func chooseProfile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        selectURL(with: panel, then: previewProfile)
    }

    private func previewProfile(at url: URL) {
        clearPreview()
        failure = nil
        notice = nil
        do {
            let document = try PortableLayoutProfile.read(url)
            preview = try PortableLayoutProfile.preview(document, for: CustomizationStores(container: container))
            pending = document
        } catch {
            AppLog.warn(.config, "Could not read customization profile")
            failure = (error as? PortableLayoutProfile.Failure)?.localizedDescription
                ?? "Couldn't read the profile. Choose a readable JSON file and try again."
        }
    }

    private func selectURL(with picker: NSSavePanel, then select: @escaping @MainActor (URL) -> Void) {
        guard !HeadlessPanelSandbox.isActive else { return }
        if let window = NSApp.keyWindow as? MenuBarPanel {
            // A sheet keeps the popover and the prospective import visible while picking a file.
            picker.beginSheetModal(for: window) { response in
                if response == .OK, let url = picker.url { select(url) }
            }
        } else if picker.runModal() == .OK, let url = picker.url {
            select(url)
        }
    }

    private func applyProfile() {
        guard let pending, let preview else { return }
        let stores = CustomizationStores(container: container)
        do {
            let current = try PortableLayoutProfile.preview(pending, for: stores)
            guard current.document == preview.document, current.skipped == preview.skipped else {
                self.preview = current
                failure = "Available providers changed. Review the updated preview."
                return
            }
            _ = try current.document.apply(to: stores)
            clearPreview()
            failure = nil
            notice = "Profile applied."
        } catch {
            AppLog.warn(.config, "Could not apply customization profile")
            failure = (error as? PortableLayoutProfile.Failure)?.localizedDescription
                ?? "Couldn't apply the profile. Try again."
        }
    }

    private func clearPreview() {
        pending = nil
        preview = nil
    }
}
