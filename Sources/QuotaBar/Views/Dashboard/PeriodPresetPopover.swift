import SwiftUI

struct PeriodPresetPopover: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: SpendPeriodSettings.Selection
    @State private var customDays = 14

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(SpendPeriodSettings.Preset.allCases.filter { $0 != .custom }) { preset in
                Button {
                    selection.preset = preset
                    dismiss()
                } label: {
                    HStack {
                        Text(preset.displayTitle)
                        Spacer()
                        if selection.preset == preset {
                            Image(systemName: "checkmark")
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection.preset == preset ? .isSelected : [])
            }

            Divider()
            HStack(spacing: 6) {
                TextField("Custom Days", value: $customDays, format: .number.grouping(.never))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 42)
                    .onSubmit(applyCustom)
                    // Apply silently disables outside this range; state the range where it bites.
                    .accessibilityHint("Enter a number of days from \(SpendPeriodSettings.Selection.dayRange.lowerBound) to \(SpendPeriodSettings.Selection.dayRange.upperBound)")
                // Visual unit only — the field's own name already says "Custom Days".
                Text("Days").font(.caption).accessibilityHidden(true)
                Spacer()
                Button("Apply", action: applyCustom)
                    .disabled(!SpendPeriodSettings.Selection.dayRange.contains(customDays))
                    .accessibilityHint(SpendPeriodSettings.Selection.dayRange.contains(customDays)
                        ? ""
                        : "Enter a number of days from \(SpendPeriodSettings.Selection.dayRange.lowerBound) to \(SpendPeriodSettings.Selection.dayRange.upperBound)")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .frame(width: 164)
        .padding(8)
        .onAppear { customDays = selection.customDays }
    }

    private func applyCustom() {
        guard SpendPeriodSettings.Selection.dayRange.contains(customDays) else { return }
        selection = .init(preset: .custom, customDays: customDays)
        dismiss()
    }
}
