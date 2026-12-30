import OSLog
import SwiftUI

/// Inline editing avoids a second window and never resolves or reprices an ID.
struct ModelNameEditor: View {
    let source: String
    let model: String
    let automaticName: String
    var close: () -> Void
    @AppStorage(ModelNameSetting.key) private var data = Data()
    @State private var draft = ""
    @State private var errorText: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Recorded Model ID").fontWeight(.medium)
            Text(model.hasPrefix("\t") ? String(model.dropFirst()) : model)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Display Name", text: $draft)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { if ModelNameSetting.valid(draft) { save(draft) } }
                .onExitCommand(perform: close)
            Text("This name stays on this Mac. Usage and prices stay the same.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !draft.isEmpty && !ModelNameSetting.valid(draft) {
                Text("Use 1–80 characters on one line.").foregroundStyle(.secondary)
            }
            if let errorText { Text(errorText).foregroundStyle(.red) }
            HStack {
                Button("Use Default") { save(nil) }
                Spacer()
                Button("Cancel", action: close)
                Button("Save") { save(draft) }
                    .disabled(!ModelNameSetting.valid(draft))
            }
            .controlSize(.small)
        }
        .font(.system(size: 12))
        .padding(.vertical, 4)
        .onAppear {
            draft = ModelNameSetting.read(data, source: source)[model] ?? automaticName
            focused = true
        }
    }

    private func save(_ name: String?) {
        do {
            data = try ModelNameSetting.updating(data, source: source, model: model, name: name)
            close()
        } catch {
            Logger(subsystem: "QuotaBar", category: "Settings").error("Could not update local model names: \(error.localizedDescription, privacy: .private)")
            errorText = "Couldn’t save this name. The existing names are unchanged."
        }
    }
}
