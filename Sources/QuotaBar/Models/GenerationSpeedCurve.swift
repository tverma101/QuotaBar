import Foundation

/// Which measurement leads a Token Speed card; the other stays visible beside it. Tapping a card's
/// figures swaps every card at once and persists the choice.
enum GenerationSpeedFocus: String, CaseIterable, Sendable {
    case speed
    case responseTime

    static let key = "quotabar.tps.focus"

    var other: GenerationSpeedFocus { self == .speed ? .responseTime : .speed }
    var title: String { self == .speed ? "Speed" : "Response Time" }
}

/// A source's speed across a period, read from the replies themselves: each sample sums up the replies
/// that finished around that moment, so any spot on the line is a measurement rather than a value drawn
/// between two daily totals.
struct GenerationSpeedCurve: Equatable, Sendable {
    struct Sample: Equatable, Sendable {
        let date: Date
        /// Median tokens per second of the nearby replies; nil when there were too few to read.
        let speed: Double?
        /// Average reply time of the same replies, in seconds.
        let responseTime: Double?

        func value(_ focus: GenerationSpeedFocus) -> Double? { focus == .speed ? speed : responseTime }
    }

    struct Reply {
        let finishedAt: Date
        let rate: Double
        let seconds: Double
        /// How much the reply counts towards a typical speed: equally, or by its output when the
        /// wait before it was estimated.
        var weight = 1.0
    }

    static let intervals = 56
    /// How many sample steps on each side of a moment count as "around" it.
    private static let reach = 2.0
    /// One odd reply must not become the fastest moment of a busy period.
    private static let busyReplyCount = 30
    private static let busyMinimum = 3

    let range: Range<Date>
    let samples: [Sample]

    init(replies: [Reply], range: Range<Date>) {
        self.range = range
        let span = range.upperBound.timeIntervalSince(range.lowerBound)
        guard span > 0, !replies.isEmpty else {
            samples = []
            return
        }
        let sorted = replies.sorted { $0.finishedAt < $1.finishedAt }
        let minimum = sorted.count >= Self.busyReplyCount ? Self.busyMinimum : 1
        let step = span / Double(Self.intervals)
        var low = 0
        var high = 0
        samples = (0...Self.intervals).map { index in
            let date = range.lowerBound.addingTimeInterval(Double(index) * step)
            let from = date.addingTimeInterval(-Self.reach * step)
            let to = date.addingTimeInterval(Self.reach * step)
            while low < sorted.count, sorted[low].finishedAt < from { low += 1 }
            high = max(high, low)
            while high < sorted.count, sorted[high].finishedAt <= to { high += 1 }
            let near = sorted[low..<high]
            guard near.count >= minimum else { return Sample(date: date, speed: nil, responseTime: nil) }
            return Sample(date: date, speed: Self.typicalRate(near),
                          responseTime: near.reduce(0) { $0 + $1.seconds } / Double(near.count))
        }
    }

    /// Indices of the fastest and slowest samples. Fastest is the highest speed or the shortest reply.
    func extremes(_ focus: GenerationSpeedFocus) -> (fastest: Int, slowest: Int)? {
        let read = samples.indices.compactMap { index in samples[index].value(focus).map { (index, $0) } }
        guard read.count > 1, let low = read.min(by: { $0.1 < $1.1 }), let high = read.max(by: { $0.1 < $1.1 })
        else { return nil }
        return focus == .speed ? (high.0, low.0) : (low.0, high.0)
    }

    /// The median rate: half of the replies' weight is at or below it, halfway between two replies when
    /// they split it evenly.
    static func typicalRate(_ replies: some Collection<Reply>) -> Double? {
        let sorted = replies.sorted { $0.rate < $1.rate }
        let half = sorted.reduce(0) { $0 + $1.weight } / 2
        var covered = 0.0
        for (index, reply) in sorted.enumerated() {
            covered += reply.weight
            if covered > half { return reply.rate }
            if covered == half {
                let next = index + 1 < sorted.count ? sorted[index + 1].rate : reply.rate
                return reply.rate + (next - reply.rate) / 2
            }
        }
        return nil
    }
}
