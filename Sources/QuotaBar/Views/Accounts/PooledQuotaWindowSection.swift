import SwiftUI

/// One account's reading in a pooled quota window.
struct PooledQuotaEntry: Identifiable {
    let id: Int
    /// The legend number shown on the chip: the account's stable number, the same in every window.
    let number: Int
    let name: String
    let color: Color
    let data: WidgetData
    let remainingFraction: Double
    var weeklyBlockText: String? = nil
}

/// A pooled quota window: a micro-label title with the pooled reading, one thin meter segment per
/// account in its keyed color, then a legend row per account. The reset time sits on its own line
/// under the account name so long resets never truncate the name.
struct PooledQuotaWindowSection: View {
    let title: String
    let entries: [PooledQuotaEntry]
    let displayMode: WidgetDisplayMode

    /// Accent palette keyed by account number, matching the panel's accent tokens; a fixed order keeps
    /// neighboring accounts on clearly different hues.
    static let palette: [Color] = [
        Color(nsColor: .adaptive(light: 0x2F6FFF, dark: 0x4F86FF)),   // cobalt
        Color(nsColor: .adaptive(light: 0xF2780C, dark: 0xFF8A2A)),   // orange
        Color(nsColor: .adaptive(light: 0x10B985, dark: 0x17D69E)),   // mint
        Color(nsColor: .adaptive(light: 0x9147F0, dark: 0xB077FF)),   // violet
        Color(nsColor: .adaptive(light: 0xE5407A, dark: 0xFF5C8A)),   // pink
        Color(nsColor: .adaptive(light: 0x0E9FCC, dark: 0x22B8E6)),   // cyan
        Color(nsColor: .adaptive(light: 0xD9A400, dark: 0xFFC81F)),   // amber
        Color(nsColor: .adaptive(light: 0x7FA61C, dark: 0xB4DC2C))    // lime
    ]

    static func color(forAccountNumber number: Int) -> Color {
        palette[(max(number, 1) - 1) % palette.count]
    }

    var body: some View {
        if !entries.isEmpty {
            let pooledRemaining = entries.reduce(0.0) { $0 + $1.remainingFraction } / Double(entries.count)
            let pooledPercent = Int(((displayMode == .remaining ? pooledRemaining : 1 - pooledRemaining) * 100).rounded())
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).microLabel()
                    Spacer(minLength: 4)
                    Text(displayMode == .remaining ? "\(pooledPercent)% left" : "\(pooledPercent)% used")
                        .font(.caption.weight(.semibold).monospacedDigit())
                }
                .accessibilityElement(children: .combine)
                HStack(spacing: 3) {
                    ForEach(entries) { entry in
                        PooledQuotaSegment(remainingFraction: entry.remainingFraction, color: entry.color)
                    }
                }
                .padding(.bottom, 2)
                ForEach(entries) { entry in
                    PooledQuotaLegendRow(entry: entry)
                }
            }
        }
    }
}

/// One account's slice of the pooled bar: a thin track filled with the remaining share.
private struct PooledQuotaSegment: View {
    let remainingFraction: Double
    let color: Color
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                panelStyle.shape(cornerRadius: 3).fill(Color.primary.opacity(0.1))
                panelStyle.shape(cornerRadius: 3)
                    .fill(color)
                    .frame(width: max(geometry.size.width * min(max(remainingFraction, 0), 1),
                                      remainingFraction > 0 ? 3 : 0))
            }
        }
        .frame(height: 5)
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
    }
}

private struct PooledQuotaLegendRow: View {
    let entry: PooledQuotaEntry

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            PooledQuotaChip(number: entry.number, color: entry.color)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    AccountNameText(
                        text: entry.name,
                        font: .caption.weight(.medium),
                        layoutPriority: 1,
                        masksEntireText: entry.name != "Account \(entry.number)",
                        maskedAccessibilityLabel: "Account \(entry.number)"
                    )
                    .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(entry.data.boundedHeadline)
                        .font(.caption.monospacedDigit())
                        .fixedSize()
                }
                if let reset = entry.weeklyBlockText ?? entry.data.boundedTrailingText() {
                    Text(reset)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(entry.weeklyBlockText == nil ? 1 : 2)
                }
                if let detail = entry.data.visibleBoundedDetail() {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The numbered tag that keys a legend row to its bar segment.
struct PooledQuotaChip: View {
    let number: Int
    let color: Color
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback

    var body: some View {
        Text(String(number))
            .font(.system(size: 8.5, weight: .bold).monospacedDigit())
            .foregroundStyle(color)
            .frame(width: 14, height: 14)
            .background(color.opacity(0.14), in: panelStyle.shape(cornerRadius: 3.5))
            .overlay { panelStyle.shape(cornerRadius: 3.5).strokeBorder(color.opacity(0.55), lineWidth: 1) }
            .accessibilityHidden(true)
    }
}
