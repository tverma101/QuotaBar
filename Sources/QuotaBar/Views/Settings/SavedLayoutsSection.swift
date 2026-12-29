import SwiftUI

struct SavedLayoutsSection: View {
    @Environment(AppContainer.self) private var container
    @State private var library = SavedLayouts.Library()
    @State private var name = ""
    @State private var selected: SavedLayouts.Entry?
    @State private var review: PortableLayoutProfile.Preview?
    @State private var confirmRemoval = false
    @State private var error: String?
    @State private var message: String?

    private var layouts: SavedLayouts { SavedLayouts(stores: CustomizationStores(container: container)) }

    var body: some View {
        SettingsSection("Saved Layouts") {
            SettingsRow("Layout Name") {
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Layout Name")
                    .frame(maxWidth: 140)
            }
            SettingsActionButton("Save Current Layout") {
                run {
                    library = try layouts.save(name: name)
                    name = ""
                    message = "Layout saved on this Mac."
                }
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            ForEach(library.entries) { entry in
                SettingsRow(entry.name) {
                    Button("Review") { open(entry) }
                        .accessibilityLabel("Review \(entry.name)")
                        .panelButtonStyle()
                }
            }
            if library.previous != nil {
                SettingsActionButton("Review Previous Layout") { open(nil) }
            }
            if let review {
                SettingsCaption(selected?.name ?? "Previous Layout")
                SettingsCaption("\(review.settings) settings, \(review.providers) providers, \(review.metrics) metric rows ready to apply.")
                if review.skipped > 0 {
                    SettingsCaption("\(review.skipped) unavailable entries will be skipped.")
                }
                SettingsActionButton("Apply Saved Layout") {
                    run {
                        library = try layouts.apply(selected?.id, reviewed: review)
                        self.review = nil
                        message = "Layout applied. The layout it replaced is available under Previous Layout."
                    }
                }
                .disabled(!review.canApply)
                if selected != nil {
                    SettingsActionButton("Remove Saved Layout…", isDestructive: true) { confirmRemoval = true }
                }
                SettingsActionButton("Cancel Review") { reviewReset() }
            }
            if let error { SettingsNotice(error) }
            if let message { SettingsCaption(message) }
        }
        .onAppear { reload() }
        .alert("Remove Saved Layout?", isPresented: $confirmRemoval) {
            Button("Remove", role: .destructive) {
                guard let id = selected?.id else { return }
                run {
                    library = try layouts.remove(id)
                    reviewReset()
                    message = "Saved layout removed."
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the saved copy of \(selected?.name ?? "the layout").")
        }
    }

    private func reload() {
        run { library = try layouts.load() }
    }

    private func open(_ entry: SavedLayouts.Entry?) {
        reviewReset()
        run {
            review = try layouts.preview(entry?.id)
            selected = entry
        }
    }

    private func reviewReset() {
        review = nil
        selected = nil
    }

    private func run(_ action: () throws -> Void) {
        error = nil
        message = nil
        do { try action() } catch {
            AppLog.warn(.config, "Saved layout action failed")
            self.error = (error as? CustomizationDocument.Failure)?.localizedDescription
                ?? "Couldn’t read or save your layouts."
        }
    }
}
