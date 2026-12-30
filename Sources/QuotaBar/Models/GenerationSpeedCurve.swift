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
    private static let smallMedianLimit = 24

    let range: Range<Date>
    let samples: [Sample]

    init(replies: [Reply], range: Range<Date>) {
        self.range = range
        let span = range.upperBound.timeIntervalSince(range.lowerBound)
        let count = replies.count
        guard span > 0, count > 0 else {
            samples = []
            return
        }
        var alreadySorted = true
        for index in 1..<count where replies[index].finishedAt < replies[index - 1].finishedAt {
            alreadySorted = false
            break
        }
        let sorted = alreadySorted ? replies : replies.sorted { $0.finishedAt < $1.finishedAt }
        let minimum = count >= Self.busyReplyCount ? Self.busyMinimum : 1
        // Prefix sums make each window's average response time O(1), and one scratch buffer
        // eliminates 57 per-window slice/sort allocations.
        var secondsPrefix = [Double](repeating: 0, count: count + 1)
        for index in 0..<count {
            secondsPrefix[index + 1] = secondsPrefix[index] + sorted[index].seconds
        }
        var scratch: [(rate: Double, weight: Double)] = []
        scratch.reserveCapacity(count)

        let step = span / Double(Self.intervals)
        let reachSpan = Self.reach * step
        var built: [Sample] = []
        built.reserveCapacity(Self.intervals + 1)
        var low = 0
        var high = 0
        for index in 0...Self.intervals {
            let date = range.lowerBound.addingTimeInterval(Double(index) * step)
            let from = date.addingTimeInterval(-reachSpan)
            let to = date.addingTimeInterval(reachSpan)
            while low < count, sorted[low].finishedAt < from { low += 1 }
            if high < low { high = low }
            while high < count, sorted[high].finishedAt <= to { high += 1 }
            let nearCount = high - low
            guard nearCount >= minimum else {
                built.append(Sample(date: date, speed: nil, responseTime: nil))
                continue
            }
            scratch.removeAll(keepingCapacity: true)
            var totalWeight = 0.0
            for offset in low..<high {
                let reply = sorted[offset]
                scratch.append((reply.rate, reply.weight))
                totalWeight += reply.weight
            }
            let speed = Self.weightedMedianInPlace(&scratch, totalWeight: totalWeight)
            let responseTime = (secondsPrefix[high] - secondsPrefix[low]) / Double(nearCount)
            built.append(Sample(date: date, speed: speed, responseTime: responseTime))
        }
        samples = built
    }

    /// Indices of the fastest and slowest samples. Fastest is the highest speed or the shortest reply.
    func extremes(_ focus: GenerationSpeedFocus) -> (fastest: Int, slowest: Int)? {
        let read = samples.indices.compactMap { index in samples[index].value(focus).map { (index, $0) } }
        guard read.count > 1, let low = read.min(by: { $0.1 < $1.1 }), let high = read.max(by: { $0.1 < $1.1 })
        else { return nil }
        return focus == .speed ? (high.0, low.0) : (low.0, high.0)
    }

    /// The median rate: half of the replies' weight is at or below it, halfway between two replies when
    /// they split it evenly. Uses O(N) 3-way weighted quickselect instead of sorting the entire slice.
    static func typicalRate(_ replies: some Collection<Reply>) -> Double? {
        let count = replies.count
        guard count > 0 else { return nil }
        if count == 1, let first = replies.first { return first.rate }
        var buffer: [(rate: Double, weight: Double)] = []
        buffer.reserveCapacity(count)
        var totalWeight = 0.0
        for reply in replies {
            buffer.append((reply.rate, reply.weight))
            totalWeight += reply.weight
        }
        return weightedMedianInPlace(&buffer, totalWeight: totalWeight)
    }

    private static func insertionSort(_ items: inout [(rate: Double, weight: Double)], lo: Int, hi: Int) {
        guard hi - lo > 1 else { return }
        for i in (lo + 1)..<hi {
            let current = items[i]
            var j = i - 1
            while j >= lo && items[j].rate > current.rate {
                items[j + 1] = items[j]
                j -= 1
            }
            items[j + 1] = current
        }
    }

    private static func medianOfThree(_ items: [(rate: Double, weight: Double)], lo: Int, hi: Int) -> Double {
        let mid = lo + (hi - lo) / 2
        let a = items[lo].rate
        let b = items[mid].rate
        let c = items[hi - 1].rate
        if a < b {
            if b < c { return b }
            return a < c ? c : a
        }
        if a < c { return a }
        return b < c ? c : b
    }

    private static func weightedMedianInPlace(_ items: inout [(rate: Double, weight: Double)], totalWeight: Double) -> Double? {
        let count = items.count
        guard count > 0 else { return nil }
        if count == 1 { return items[0].rate }
        let half = totalWeight / 2
        if count <= smallMedianLimit || !(totalWeight > 0) {
            insertionSort(&items, lo: 0, hi: count)
            var covered = 0.0
            for i in 0..<count {
                covered += items[i].weight
                if covered > half { return items[i].rate }
                if covered == half {
                    let next = i + 1 < count ? items[i + 1].rate : items[i].rate
                    return items[i].rate + (next - items[i].rate) / 2
                }
            }
            return nil
        }

        var lo = 0
        var hi = count
        var belowWeight = 0.0
        var nextAbove: Double?

        while lo < hi {
            if hi - lo <= smallMedianLimit {
                insertionSort(&items, lo: lo, hi: hi)
                var covered = belowWeight
                for i in lo..<hi {
                    covered += items[i].weight
                    if covered > half { return items[i].rate }
                    if covered == half {
                        let next = i + 1 < hi ? items[i + 1].rate : (nextAbove ?? items[i].rate)
                        return items[i].rate + (next - items[i].rate) / 2
                    }
                }
                return nil
            }

            let pivot = medianOfThree(items, lo: lo, hi: hi)
            var lt = lo
            var i = lo
            var gt = hi
            var wLt = 0.0
            var wEq = 0.0
            var maxLt = -Double.infinity

            while i < gt {
                let current = items[i]
                if current.rate < pivot {
                    wLt += current.weight
                    if current.rate > maxLt { maxLt = current.rate }
                    if i != lt { items.swapAt(i, lt) }
                    lt += 1
                    i += 1
                } else if current.rate > pivot {
                    gt -= 1
                    if i != gt { items.swapAt(i, gt) }
                } else {
                    wEq += current.weight
                    i += 1
                }
            }

            let afterLt = belowWeight + wLt
            if afterLt > half {
                nextAbove = pivot
                hi = lt
            } else if afterLt == half {
                return maxLt + (pivot - maxLt) / 2
            } else {
                let afterEq = afterLt + wEq
                if afterEq > half {
                    return pivot
                }
                if afterEq == half {
                    let next: Double
                    if gt < hi {
                        var minGt = items[gt].rate
                        for k in (gt + 1)..<hi where items[k].rate < minGt {
                            minGt = items[k].rate
                        }
                        next = minGt
                    } else {
                        next = nextAbove ?? pivot
                    }
                    return pivot + (next - pivot) / 2
                }
                belowWeight = afterEq
                lo = gt
            }
        }
        return nil
    }
}
