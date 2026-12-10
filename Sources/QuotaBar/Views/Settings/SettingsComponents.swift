import SwiftUI

// Shared building blocks for the Settings screen. Every section is a caption header over a rounded
// card of rows — the same block shape Customize uses — with each control on its row's trailing edge,
// like System Settings. Sections build from these pieces instead of re-declaring padding and fonts,
// so the whole screen keeps one rhythm and reads the density setting in one place.

/// A caption header (with an optional trailing accessory, such as a warning glyph) over a card of rows.
struct SettingsSection<Accessory: View, Rows: View>: View {
    let title: String
    let accessory: Accessory
    let rows: Rows
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    init(_ title: String, @ViewBuilder accessory: () -> Accessory, @ViewBuilder rows: () -> Rows) {
        self.title = title
        self.accessory = accessory()
        self.rows = rows()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: density.headerToCardSpacing) {
            HStack(spacing: 6) {
                Text(title)
                    .microLabel()
                    .accessibilityAddTraits(.isHeader)
                accessory
            }
            .groupHeaderInset()
            VStack(spacing: 0) {
                rows
            }
            .cardSurface()
        }
    }
}

extension SettingsSection where Accessory == EmptyView {
    init(_ title: String, @ViewBuilder rows: () -> Rows) {
        self.init(title, accessory: { EmptyView() }, rows: rows)
    }
}

/// One row: the label on the leading edge, the control on the trailing edge.
struct SettingsRow<Control: View>: View {
    let label: String
    let control: Control
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    init(_ label: String, @ViewBuilder control: () -> Control) {
        self.label = label
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
            Spacer(minLength: 8)
            control
        }
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
    }
}

/// A labeled switch. The toggle carries the same title so VoiceOver reads the setting by name.
struct SettingsToggleRow: View {
    let title: String
    @Binding var isOn: Bool

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        self._isOn = isOn
    }

    var body: some View {
        SettingsRow(title) {
            Toggle(title, isOn: $isOn)
                .settingsSwitchStyle()
        }
    }
}

/// A trailing popup picker that hugs its selection — segmented controls don't fit the 320pt
/// popover once options have real words in them.
struct SettingsMenuPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String

    init(_ title: String, selection: Binding<Value>, options: [Value], label: @escaping (Value) -> String) {
        self.title = title
        self._selection = selection
        self.options = options
        self.label = label
    }

    @Environment(\.popoverSurfaceTreatment) private var treatment
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback

    var body: some View {
        if treatment == .opaque, panelStyle.isSquare {
            // Square panel styles draw their own face; the native pop-up button is rounded glass.
            Menu {
                picker.pickerStyle(.inline)
            } label: {
                Text(label(selection))
                    .font(.system(size: 12, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .overlay(alignment: .trailing) {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .offset(x: 14)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .padding(.leading, 8)
            .padding(.trailing, 22)
            .padding(.vertical, 3)
            .panelControlSurface(in: Rectangle())
            .accessibilityLabel(title)
            .accessibilityValue(label(selection))
        } else {
            picker
                .pickerStyle(.menu)
                .fixedSize()
        }
    }

    private var picker: some View {
        Picker(title, selection: $selection) {
            ForEach(options, id: \.self) { option in
                Text(label(option)).tag(option)
            }
        }
        .labelsHidden()
    }
}

/// A secondary explanation under a row.
struct SettingsCaption: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// An orange caption under a row: an error from the row's action, or why a setting is paused.
struct SettingsNotice: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(Theme.notice)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A full-width button row. Glass on macOS 26+, bordered on macOS 15.
struct SettingsActionButton: View {
    let title: String
    var isDestructive = false
    let action: () -> Void
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    init(_ title: String, isDestructive: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.isDestructive = isDestructive
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Group {
                if isDestructive {
                    Text(title).foregroundStyle(.red)
                } else {
                    Text(title)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .panelButtonStyle()
        .controlSize(.regular)
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
    }
}

/// The hairline between rows of a settings or Customize group, inset to the rows' text so it never
/// runs past the content margin (the flat groups have no card edge to stop it).
struct SettingsDivider: View {
    var body: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(height: Theme.hairlineWidth)
            .padding(.horizontal, 12)
            .accessibilityHidden(true)
    }
}
