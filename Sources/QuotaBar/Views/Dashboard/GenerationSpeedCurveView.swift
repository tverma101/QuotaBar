import SwiftUI

/// A Token Speed card's line: the period's readings across the full card width, with the fastest and
/// slowest moments named at their dots and the card's headline value as a dashed line. Gliding the
/// pointer across it reads the moment under the pointer. One canvas draws everything.
struct GenerationSpeedCurveView: View {
    let curve: GenerationSpeedCurve
    let focus: GenerationSpeedFocus
    /// The card's headline value for the focused measurement.
    let typical: Double

    @State private var hovered: Int?
    @Environment(\.calendar) private var calendar

    private static let height: CGFloat = 90

    var body: some View {
        GeometryReader { proxy in
            let plot = GenerationSpeedPlot(curve: curve, focus: focus, typical: typical, width: proxy.size.width)
            Canvas { context, _ in draw(plot, in: context) }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location): hovered = plot.index(atX: location.x)
                    case .ended: hovered = nil
                    }
                }
        }
        .frame(height: Self.height)
        .onChange(of: curve) { hovered = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(focus.title) Over Time")
        .accessibilityValue(summary)
    }

    private var summary: String {
        guard let extremes = curve.extremes(focus) else { return "" }
        let read = { (index: Int) in
            "\(format(curve.samples[index].value(focus) ?? 0)) \(when(curve.samples[index].date))"
        }
        return "Fastest \(read(extremes.fastest)), slowest \(read(extremes.slowest)), \(typicalName) \(format(typical))"
    }

    /// The headline speed is a median and the headline reply time an average.
    private var typicalName: String { focus == .speed ? "typical" : "average" }

    // MARK: - Drawing

    private func draw(_ plot: GenerationSpeedPlot, in context: GraphicsContext) {
        guard let extremes = curve.extremes(focus) else { return }
        var dashed = Path()
        dashed.move(to: CGPoint(x: 0, y: plot.typicalY))
        dashed.addLine(to: CGPoint(x: plot.width, y: plot.typicalY))
        context.stroke(dashed, with: .color(.primary.opacity(0.28)), style: .init(lineWidth: 1, dash: [2, 4]))

        for bridge in plot.bridges {
            context.stroke(bridge, with: .color(Theme.activityMark.opacity(0.6)),
                           style: .init(lineWidth: 1.5, lineCap: .round, dash: [1, 4]))
        }
        for run in plot.runs {
            if run.count == 1 {
                context.fill(dot(at: run[0], radius: 3), with: .color(Theme.activityMark))
            } else {
                context.stroke(plot.path(for: run), with: .color(Theme.activityMark),
                               style: .init(lineWidth: 2.25, lineCap: .round, lineJoin: .round))
            }
        }
        // When both ends read the same there is no fastest moment to point at.
        let varies = reads(extremes.fastest) != reads(extremes.slowest)
        if varies {
            mark(plot.point(extremes.slowest), color: .secondary, in: context)
            mark(plot.point(extremes.fastest), color: .primary, in: context)
        }
        if let hovered, curve.samples.indices.contains(hovered) {
            drawReading(at: hovered, plot: plot, in: context)
        } else if varies {
            drawLabels(extremes, plot: plot, in: context)
        }
        drawAxis(plot, in: context)
    }

    private func dot(at point: CGPoint, radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
    }

    /// A dot with a ring cut out of the line around it, so it reads on any card color.
    private func mark(_ point: CGPoint?, color: Color, in context: GraphicsContext) {
        guard let point else { return }
        var ring = context
        ring.blendMode = .destinationOut
        ring.fill(dot(at: point, radius: 5), with: .color(.black))
        context.fill(dot(at: point, radius: 3.25), with: .color(color))
    }

    private func drawReading(at index: Int, plot: GenerationSpeedPlot, in context: GraphicsContext) {
        let sample = curve.samples[index]
        let x = plot.x(index)
        var guide = Path()
        guide.move(to: CGPoint(x: x, y: GenerationSpeedPlot.top - 6))
        guide.addLine(to: CGPoint(x: x, y: GenerationSpeedPlot.bottom + 14))
        context.stroke(guide, with: .color(.primary.opacity(0.25)), lineWidth: 1)
        let moment = Text(when(sample.date)).foregroundStyle(.secondary)
        let text: Text
        if let value = sample.value(focus) {
            mark(plot.point(index), color: .primary, in: context)
            let reading = Text(format(value)).fontWeight(.semibold)
            text = Text("\(reading) \(moment)")
        } else {
            text = Text("No replies \(moment)").foregroundStyle(.secondary)
        }
        place(text, x: x, y: GenerationSpeedPlot.top - 13, plot: plot, in: context)
    }

    private func drawLabels(_ extremes: (fastest: Int, slowest: Int), plot: GenerationSpeedPlot, in context: GraphicsContext) {
        var taken: [CGRect] = []
        for (index, name, strong) in [(extremes.fastest, "fastest", true), (extremes.slowest, "slowest", false)] {
            guard let point = plot.point(index), let value = curve.samples[index].value(focus) else { continue }
            // Higher on the graph is fast for speed and slow for reply time, so side follows height.
            let above = (focus == .speed) == strong
            let number = Text(format(value)).fontWeight(strong ? .semibold : .regular)
                .foregroundStyle(strong ? .primary : .secondary)
            let label = Text("\(number) \(Text(name).foregroundStyle(.secondary))")
            taken.append(place(label, x: point.x, y: point.y + (above ? -12 : 12), plot: plot, in: context))
        }
        // On a steady line everything is typical, and the word would only crowd it.
        guard plot.lineHeight >= 12 else { return }
        let name = context.resolve(Text(typicalName).font(.system(size: 10)).foregroundStyle(.secondary))
        if let spot = plot.openSpot(for: name.measure(in: CGSize(width: 200, height: 40)), avoiding: taken) {
            context.draw(name, at: spot)
        }
    }

    private func drawAxis(_ plot: GenerationSpeedPlot, in context: GraphicsContext) {
        let ticks = GenerationSpeedAxis.ticks(for: curve, calendar: calendar)
        let active = hovered.flatMap { index in
            curve.samples.indices.contains(index) ? curve.samples[index].date : nil
        }
        for tick in ticks {
            let isActive = active.map(tick.span.contains) ?? false
            let text = Text(tick.label)
                .fontWeight(isActive ? .semibold : .regular)
                .foregroundStyle(isActive ? .primary : .secondary)
            var layer = context
            layer.opacity = tick.hasReplies || isActive ? 1 : 0.45
            place(text, x: plot.x(tick.position), y: Self.height - 6, plot: plot, in: layer)
        }
    }

    /// Draws text centered on `x`, kept inside the card.
    @discardableResult
    private func place(_ text: Text, x: CGFloat, y: CGFloat, plot: GenerationSpeedPlot, in context: GraphicsContext) -> CGRect {
        let resolved = context.resolve(text.font(.system(size: 10)).monospacedDigit())
        let size = resolved.measure(in: CGSize(width: plot.width, height: 40))
        let center = CGPoint(x: min(max(x, size.width / 2), plot.width - size.width / 2), y: y)
        context.draw(resolved, at: center)
        return CGRect(x: center.x - size.width / 2, y: y - size.height / 2, width: size.width, height: size.height)
    }

    // MARK: - Text

    private func reads(_ index: Int) -> String { curve.samples[index].value(focus).map(format) ?? "" }

    private func format(_ value: Double) -> String {
        focus == .speed ? GenerationSpeedFormat.rate(value, unit: false) : GenerationSpeedFormat.seconds(value)
    }

    private func when(_ date: Date) -> String {
        let days = GenerationSpeedAxis.days(in: curve.range)
        if days <= 1.1 { return date.formatted(.dateTime.hour().minute()) }
        if days <= 8 { return date.formatted(.dateTime.weekday(.abbreviated).hour()) }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

/// Places a curve's samples on the card. Kept off the view so the geometry stays testable.
struct GenerationSpeedPlot {
    static let top: CGFloat = 18
    static let bottom: CGFloat = 58
    private static let inset: CGFloat = 5
    /// The vertical range never covers less than this share of the typical value, so a steady source
    /// looks steady instead of having its noise stretched to full height.
    static let minimumSpan = 0.3

    let width: CGFloat
    let typicalY: CGFloat
    /// Consecutive samples with a reading, split where there were no replies.
    let runs: [[CGPoint]]
    private let points: [CGPoint?]

    init(curve: GenerationSpeedCurve, focus: GenerationSpeedFocus, typical: Double, width: CGFloat) {
        self.width = width
        let values = curve.samples.map { $0.value(focus) }
        let read = values.compactMap { $0 } + [typical]
        let low = read.min() ?? 0
        let high = read.max() ?? 0
        let span = max(high - low, typical * Self.minimumSpan, .leastNonzeroMagnitude)
        let middle = low + (high - low) / 2
        func y(_ value: Double) -> CGFloat {
            (Self.top + Self.bottom) / 2 - CGFloat((value - middle) / span) * (Self.bottom - Self.top)
        }
        typicalY = y(typical)
        let last = Double(max(1, values.count - 1))
        let usable = max(0, width - Self.inset * 2)
        points = values.enumerated().map { index, value in
            value.map { CGPoint(x: Self.inset + usable * CGFloat(Double(index) / last), y: y($0)) }
        }
        runs = points.split(whereSeparator: { $0 == nil }).map { $0.compactMap { $0 } }
    }

    func point(_ index: Int) -> CGPoint? { points.indices.contains(index) ? points[index] : nil }

    func x(_ index: Int) -> CGFloat { x(Double(index) / Double(max(1, points.count - 1))) }

    /// A fraction of the period as an x position.
    func x(_ fraction: Double) -> CGFloat { Self.inset + max(0, width - Self.inset * 2) * CGFloat(fraction) }

    func index(atX x: CGFloat) -> Int? {
        let usable = width - Self.inset * 2
        guard usable > 0, !points.isEmpty else { return nil }
        let position = (x - Self.inset) / usable * CGFloat(points.count - 1)
        return min(points.count - 1, max(0, Int(position.rounded())))
    }

    /// The line's own height, ignoring the dashed one.
    var lineHeight: CGFloat {
        let ys = runs.joined().map(\.y)
        return (ys.max() ?? 0) - (ys.min() ?? 0)
    }

    /// Links across spans without replies, drawn faintly so a gap reads as a gap.
    var bridges: [Path] {
        zip(runs, runs.dropFirst()).compactMap { before, after in
            guard let start = before.last, let end = after.first else { return nil }
            var path = Path()
            path.move(to: start)
            path.addLine(to: end)
            return path
        }
    }

    /// A monotone curve through every point: it never rises or dips past a real reading.
    func path(for run: [CGPoint]) -> Path {
        var path = Path()
        guard let first = run.first else { return path }
        path.move(to: first)
        guard run.count > 1 else { return path }
        let slopes = zip(run, run.dropFirst()).map { ($1.y - $0.y) / max($1.x - $0.x, .ulpOfOne) }
        let tangents = run.indices.map { index -> CGFloat in
            if index == 0 { return slopes[0] }
            if index == run.count - 1 { return slopes[index - 1] }
            let before = slopes[index - 1], after = slopes[index]
            return before * after <= 0 ? 0 : 2 * before * after / (before + after)
        }
        for index in 0..<(run.count - 1) {
            let start = run[index], end = run[index + 1]
            let third = (end.x - start.x) / 3
            path.addCurve(to: end,
                          control1: CGPoint(x: start.x + third, y: start.y + tangents[index] * third),
                          control2: CGPoint(x: end.x - third, y: end.y - tangents[index + 1] * third))
        }
        return path
    }

    /// Where the dashed line's name fits without touching the line or a label; nil when nowhere does.
    func openSpot(for size: CGSize, avoiding taken: [CGRect]) -> CGPoint? {
        let line = runs.joined()
        let half = size.width / 2
        guard width > size.width else { return nil }
        for x in stride(from: half, through: width - half, by: 6) {
            for offset in [-size.height / 2 - 1, size.height / 2 + 1] {
                let frame = CGRect(x: x - half, y: typicalY + offset - size.height / 2,
                                   width: size.width, height: size.height)
                let padded = frame.insetBy(dx: -4, dy: -2)
                if taken.contains(where: padded.intersects) || line.contains(where: padded.contains) { continue }
                if frame.maxY > Self.bottom + 12 { continue }
                return CGPoint(x: frame.midX, y: frame.midY)
            }
        }
        return nil
    }
}

/// The labels under the line: hours for one day, weekday letters for about a week, dates beyond that.
enum GenerationSpeedAxis {
    struct Tick {
        let label: String
        /// Where the label sits, as a fraction of the period.
        let position: Double
        let span: Range<Date>
        let hasReplies: Bool
    }

    static func days(in range: Range<Date>) -> Double {
        range.upperBound.timeIntervalSince(range.lowerBound) / 86_400
    }

    static func ticks(for curve: GenerationSpeedCurve, calendar: Calendar) -> [Tick] {
        let range = curve.range
        let days = days(in: range)
        let length = range.upperBound.timeIntervalSince(range.lowerBound)
        guard length > 0 else { return [] }
        let component: Calendar.Component
        let step: Int
        if days <= 1.1 {
            component = .hour
            step = max(1, Int((days * 24 / 5).rounded(.up)))
        } else {
            component = .day
            step = days <= 8 ? 1 : max(1, Int((days / 5).rounded(.up)))
        }
        var ticks: [Tick] = []
        var start = range.lowerBound
        while start < range.upperBound {
            guard let next = calendar.date(byAdding: component, value: step, to: start), next > start else { break }
            let span = start..<min(next, range.upperBound)
            // A weekday names its whole day, so it's centered; an hour or a date names where it starts.
            let isWeekday = component == .day && step == 1
            let anchor = isWeekday ? start.addingTimeInterval(span.upperBound.timeIntervalSince(start) / 2) : start
            ticks.append(Tick(
                label: label(start, byHour: component == .hour, isWeekday: isWeekday),
                position: anchor.timeIntervalSince(range.lowerBound) / length,
                span: span,
                hasReplies: curve.samples.contains { $0.speed != nil && span.contains($0.date) }
            ))
            start = next
        }
        return ticks
    }

    private static func label(_ date: Date, byHour: Bool, isWeekday: Bool) -> String {
        if byHour { return date.formatted(.dateTime.hour()) }
        if isWeekday { return date.formatted(.dateTime.weekday(.narrow)) }
        return date.formatted(.dateTime.month(.defaultDigits).day())
    }
}
