import SwiftUI

struct PeriodPresetPopover: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: SpendPeriodSettings.Selection
    /// Bounds the custom field; Token Speed allows fewer days than the retained spend history.
    var dayRange: ClosedRange<Int> = SpendPeriodSettings.Selection.dayRange
    @State private var customDays = 14

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(SpendPeriodSettings.choices.filter { dayRange.contains($0.days) }, id: \.title) { choice in
                let isSelected = selection.isSamePeriod(as: choice)
                Button {
                    selection = choice
                    dismiss()
                } label: {
                    HStack {
                        Text(choice.title)
                        Spacer()
                        if isSelected {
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
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }

            Divider()
            HStack(spacing: 6) {
                TextField("Custom Days", value: $customDays, format: .number.grouping(.never))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 42)
                    .onSubmit(applyCustom)
                    // Apply silently disables outside this range; state the range where it bites.
                    .accessibilityHint("Enter a number of days from \(dayRange.lowerBound) to \(dayRange.upperBound)")
                // Visual unit only — the field's own name already says "Custom Days".
                Text("Days").font(.caption).accessibilityHidden(true)
                Spacer()
                Button("Apply", action: applyCustom)
                    .disabled(!dayRange.contains(customDays))
                    .accessibilityHint(dayRange.contains(customDays)
                        ? ""
                        : "Enter a number of days from \(dayRange.lowerBound) to \(dayRange.upperBound)")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .frame(width: 164)
        .padding(8)
        .onAppear { customDays = selection.customDays }
    }

    private func applyCustom() {
        guard dayRange.contains(customDays) else { return }
        selection = .init(preset: .custom, customDays: customDays)
        dismiss()
    }
}
