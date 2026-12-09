import SwiftUI

struct HistoryActivityMonth {
    let id: String
    let title: String
    let weekdays: [String]
    let leadingBlanks: Int
    let dayCount: Int
    let days: [Int: HistoryDayPoint]
    let latestDay: Int
    let peakTokens: Int

    init?(id: String, points: [HistoryDayPoint], calendar: Calendar) {
        let parts = id.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 2,
              let start = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: 1)),
              let range = calendar.range(of: .day, in: .month, for: start) else { return nil }
        let days = Dictionary(uniqueKeysWithValues: points.compactMap { point -> (Int, HistoryDayPoint)? in
            guard let day = Int(point.date.suffix(2)), range.contains(day) else { return nil }
            return (day, point)
        })
        guard let latestDay = days.keys.max() else { return nil }
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let offset = calendar.firstWeekday - 1
        var style = Date.FormatStyle().month(.wide).year()
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        self.id = id
        title = start.formatted(style)
        weekdays = (0..<7).map { symbols[($0 + offset) % 7] }
        leadingBlanks = (calendar.component(.weekday, from: start) - calendar.firstWeekday + 7) % 7
        dayCount = range.count
        self.days = days
        self.latestDay = latestDay
        peakTokens = days.values.map(\.tokens).max() ?? 0
    }

    func selectedNumber(_ selection: String?) -> Int {
        if let selection, let number = Int(selection.suffix(2)), days[number]?.id == selection {
            return number
        }
        return latestDay
    }

    /// Read relatively within this month; unrecorded and zero-token days use the neutral fill.
    func level(for number: Int) -> Int {
        guard let point = days[number], point.tokens > 0, peakTokens > 0 else { return 0 }
        let share = Double(point.tokens) / Double(peakTokens)
        return share >= 0.66 ? 3 : share >= 0.33 ? 2 : 1
    }
}

struct HistoryActivityAtlas: View {
    let density: DensitySetting
    private let months: [HistoryActivityMonth]
    @State private var selectedMonth: String?
    @State private var selectedDay: String?

    init(days: [HistoryDayPoint], density: DensitySetting, calendar: Calendar) {
        let groups = Dictionary(grouping: days) { String($0.date.prefix(7)) }
        months = groups.keys.sorted(by: >).compactMap { id in
            groups[id].flatMap { HistoryActivityMonth(id: id, points: $0, calendar: calendar) }
        }
        self.density = density
    }

    var body: some View {
        if let month = months.first(where: { $0.id == selectedMonth }) ?? months.first {
            let selected = month.selectedNumber(selectedDay)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Activity Calendar")
                        .font(.system(size: density.supportingPointSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    Picker("Month", selection: Binding(
                        get: {
                            selectedMonth.flatMap { id in
                                months.contains(where: { $0.id == id }) ? id : nil
                            } ?? month.id
                        },
                        set: { selectedMonth = $0; selectedDay = nil }
                    )) {
                        ForEach(months, id: \.id) { option in
                            Text(option.title).tag(option.id)
                        }
                    }
                    .labelsHidden()
                    .accessibilityLabel("Month")
                    .pickerStyle(.menu)
                    .controlSize(.small)
                }
                calendarGrid(month, selected: selected)
                legend
                if let point = month.days[selected] {
                    readout(point)
                }
            }
            .padding(12)
            .cardSurface()
        }
    }

    private func calendarGrid(_ month: HistoryActivityMonth, selected: Int) -> some View {
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 4), count: 7)
        return LazyVGrid(columns: columns, spacing: 4) {
            ForEach(month.weekdays.indices, id: \.self) { index in
                Text(month.weekdays[index])
                    .font(.system(size: density.supportingPointSize - 2, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            ForEach(0..<42, id: \.self) { index in
                let number = index - month.leadingBlanks + 1
                if let point = month.days[number] {
                    Button {
                        selectedDay = point.id
                    } label: {
                        tile(number, level: month.level(for: number), selected: number == selected, hasRecord: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(point.label)
                    .accessibilityValue(detailLabel(point))
                    .accessibilityAddTraits(number == selected ? .isSelected : [])
                } else if (1...month.dayCount).contains(number) {
                    tile(number, level: 0, selected: false, hasRecord: false)
                        .accessibilityHidden(true)
                } else {
                    Color.clear.frame(height: 22).accessibilityHidden(true)
                }
            }
        }
    }

    private func tile(_ number: Int, level: Int, selected: Bool, hasRecord: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 4)
        return Text(number, format: .number)
            .font(.system(size: density.supportingPointSize - 1, weight: hasRecord ? .semibold : .regular))
            .monospacedDigit()
            .foregroundStyle(hasRecord ? .primary : .secondary)
            .frame(maxWidth: .infinity, minHeight: 22)
            .background(activityLevel(level), in: shape)
            .overlay {
                if selected { shape.strokeBorder(.primary, lineWidth: 2) }
            }
            .overlay(alignment: .bottomTrailing) {
                if hasRecord && level == 0 {
                    Circle().fill(.primary).frame(width: 3, height: 3).padding(3)
                }
            }
            .contentShape(Rectangle())
    }

    private var legend: some View {
        HStack(spacing: 4) {
            Spacer(minLength: 0)
            Text("Less")
            ForEach(0..<4, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2)
                    .fill(activityLevel(level))
                    .frame(width: 9, height: 9)
            }
            Text("More Tokens")
        }
        .font(.system(size: density.supportingPointSize - 2))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("A stronger color indicates more tokens relative to the busiest day in this month.")
    }

    private func activityLevel(_ level: Int) -> Color {
        level == 0 ? Color.secondary.opacity(0.12) : Color.accentColor.opacity(Double(level) * 0.20)
    }

    private func tokenLabel(_ day: HistoryDayPoint) -> String {
        MetricFormatter.string(for: MetricValue(
            number: Double(day.tokens), kind: .count, label: "tokens", tokenCountSaturated: day.tokenCountSaturated
        ), style: .row)
    }

    private func costLabel(_ day: HistoryDayPoint) -> String {
        guard let cost = day.cost else { return "—" }
        let amount = MetricFormatter.number(cost, kind: .dollars, style: .row)
        return day.hasIncompleteCost ? "≥\(amount)" : amount
    }

    private func detailLabel(_ day: HistoryDayPoint) -> String {
        let tokens = tokenLabel(day)
        guard day.cost != nil else { return "\(tokens), no cost data" }
        let cost = costLabel(day)
        return "\(tokens), \(cost)"
    }

    private func readout(_ day: HistoryDayPoint) -> some View {
        HStack(spacing: 6) {
            Text(day.label).fontWeight(.semibold)
            Spacer(minLength: 0)
            Text(tokenLabel(day))
                .foregroundStyle(.secondary)
            Text(costLabel(day))
                .fontWeight(.semibold)
        }
        .font(.system(size: density.supportingPointSize - 1))
        .monospacedDigit()
        .padding(8)
        .background(activityLevel(1), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(day.label), \(detailLabel(day))")
    }
}
