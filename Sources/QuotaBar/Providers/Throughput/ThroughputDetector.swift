import Foundation

/// Turns raw transcript observations into a defensible tokens-per-second summary.
///
/// The detector is pure and provider-agnostic: adapters decide what a turn is, and this type owns the
/// rules that must not drift between providers:
///
/// - one sample per response, with replayed/subagent copies folded into the canonical one,
/// - physically plausible windows only (positive, not sub-100 ms, not over 15 minutes),
/// - a rate ceiling that rejects a torn or nonsensical timestamp pair instead of publishing it,
/// - a rolling window applied to the response's end (not its start),
/// - a median headline plus interquartile range, weighted rate, and an optional fixed-overhead fit.
///
/// Rejections are counted rather than silently dropped, so a provider adapter or a future
/// transcript-format change is observable in tests and diagnostics.
enum ThroughputDetector {
    /// A response that finished faster than this cannot have produced a trustworthy stream window;
    /// the bound also protects against two records that share a millisecond.
    static let minimumTurnSeconds: TimeInterval = 0.05
    /// Matches the published Claude Code methodology: turns above fifteen minutes are treated as a
    /// sign the window included idle time, not generation.
    static let maximumTurnSeconds: TimeInterval = 900
    /// A generous ceiling for the fastest documented fast/priority modes. Anything above this is a
    /// measurement defect, not a real output rate.
    static let maximumTokensPerSecond: Double = 2_000
    /// Transcript timestamps may lead wall time slightly. Larger skew is not trusted.
    static let futureSkew: TimeInterval = 5 * 60
    /// Fewer samples than this cannot support the duration-vs-tokens fit.
    static let regressionMinimumSamples = 6
    /// The fit needs at least this many distinct output-token counts to estimate a slope.
    static let regressionMinimumDistinctTokenCounts = 3

    static func analyze(
        _ candidates: [ThroughputSample],
        now: Date,
        window: TimeInterval
    ) -> ThroughputAnalysis {
        let window = max(1, window)
        let earliest = now.addingTimeInterval(-window)
        let latest = now.addingTimeInterval(futureSkew)
        var rejections: [ThroughputRejection: Int] = [:]
        var best: [String: ThroughputSample] = [:]

        for candidate in candidates {
            func reject(_ reason: ThroughputRejection) {
                rejections[reason, default: 0] += 1
            }

            guard candidate.outputTokens > 0 else {
                reject(.noOutputTokens)
                continue
            }
            guard candidate.endedAt > candidate.startedAt else {
                reject(.nonPositiveDuration)
                continue
            }
            guard candidate.endedAt <= latest else {
                reject(.futureTimestamp)
                continue
            }
            guard candidate.endedAt >= earliest else {
                reject(.outsideWindow)
                continue
            }
            let duration = candidate.duration
            guard duration.isFinite, duration > 0 else {
                reject(.nonPositiveDuration)
                continue
            }
            guard duration >= minimumTurnSeconds else {
                reject(.tooShort)
                continue
            }
            guard duration <= maximumTurnSeconds else {
                reject(.tooLong)
                continue
            }
            guard candidate.tokensPerSecond.isFinite,
                  candidate.tokensPerSecond > 0,
                  candidate.tokensPerSecond <= maximumTokensPerSecond
            else {
                reject(.implausibleRate)
                continue
            }

            if let existing = best[candidate.identity] {
                best[candidate.identity] = outranks(candidate, existing) ? candidate : existing
                reject(.duplicate)
            } else {
                best[candidate.identity] = candidate
            }
        }

        let accepted = best.values.sorted { lhs, rhs in
            if lhs.endedAt == rhs.endedAt { return lhs.identity < rhs.identity }
            return lhs.endedAt < rhs.endedAt
        }
        return ThroughputAnalysis(
            samples: accepted,
            summary: summarize(accepted, now: now, window: window),
            rejections: rejections
        )
    }

    // MARK: - Deduplication

    /// A canonical copy is always better than a replayed one; otherwise the copy that measured more
    /// output wins, then the shorter window, then a stable identity comparison.
    private static func outranks(_ lhs: ThroughputSample, _ rhs: ThroughputSample) -> Bool {
        if lhs.isSidechain != rhs.isSidechain { return !lhs.isSidechain }
        if lhs.outputTokens != rhs.outputTokens { return lhs.outputTokens > rhs.outputTokens }
        if lhs.duration != rhs.duration { return lhs.duration < rhs.duration }
        if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
        return lhs.identity < rhs.identity
    }

    // MARK: - Statistics

    private static func summarize(
        _ samples: [ThroughputSample],
        now: Date,
        window: TimeInterval
    ) -> ThroughputSummary? {
        guard !samples.isEmpty else { return nil }
        let rates = samples.map(\.tokensPerSecond).sorted()
        let totalTokens = samples.reduce(0) { $0 + $1.outputTokens }
        let totalSeconds = samples.reduce(0.0) { $0 + $1.duration }
        guard totalSeconds > 0 else { return nil }
        let regression = streamingFit(samples)
        return ThroughputSummary(
            sampleCount: samples.count,
            outputTokens: totalTokens,
            measuredSeconds: totalSeconds,
            medianTokensPerSecond: percentile(rates, 0.5),
            p25TokensPerSecond: percentile(rates, 0.25),
            p75TokensPerSecond: percentile(rates, 0.75),
            weightedTokensPerSecond: Double(totalTokens) / totalSeconds,
            streamingTokensPerSecond: regression?.streaming,
            fixedOverheadSeconds: regression?.fixed,
            models: modelSummaries(samples),
            windowStart: now.addingTimeInterval(-window),
            windowEnd: now
        )
    }

    /// Linear interpolation between closest ranks. Defined for an empty input as 0 so callers never
    /// have to special-case a percentile.
    private static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        guard sorted.count > 1 else { return sorted[0] }
        let position = fraction * Double(sorted.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = Int(position.rounded(.up))
        guard lower != upper else { return sorted[lower] }
        let weight = position - Double(lower)
        return sorted[lower] * (1 - weight) + sorted[upper] * weight
    }

    /// Least-squares fit of measured seconds against output tokens. The slope's reciprocal is the
    /// model's streaming rate and the intercept is the fixed per-turn cost. Only published when the
    /// fit is physically plausible; a noisy window simply leaves both fields `nil`.
    private static func streamingFit(_ samples: [ThroughputSample]) -> (streaming: Double, fixed: Double)? {
        guard samples.count >= regressionMinimumSamples,
              Set(samples.map(\.outputTokens)).count >= regressionMinimumDistinctTokenCounts
        else { return nil }

        let tokenCounts = samples.map { Double($0.outputTokens) }
        let durations = samples.map(\.duration)
        let meanTokens = tokenCounts.reduce(0, +) / Double(tokenCounts.count)
        let meanDuration = durations.reduce(0, +) / Double(durations.count)
        var covariance = 0.0
        var variance = 0.0
        for index in tokenCounts.indices {
            let delta = tokenCounts[index] - meanTokens
            covariance += delta * (durations[index] - meanDuration)
            variance += delta * delta
        }
        guard variance > 0 else { return nil }
        let slope = covariance / variance
        let intercept = meanDuration - slope * meanTokens
        guard slope.isFinite, slope > 0, intercept.isFinite else { return nil }
        let streaming = 1 / slope
        guard streaming.isFinite, streaming > 0, streaming <= maximumTokensPerSecond else { return nil }
        // A negative intercept means the fit is not describing a fixed startup cost; keep the
        // streaming slope rather than inventing a negative duration.
        return (streaming, max(0, intercept))
    }

    private static func modelSummaries(_ samples: [ThroughputSample]) -> [ModelThroughputSummary] {
        let grouped = Dictionary(grouping: samples) { $0.model ?? "Unknown" }
        return grouped.map { model, rows in
            let rates = rows.map(\.tokensPerSecond).sorted()
            return ModelThroughputSummary(
                model: model,
                sampleCount: rows.count,
                outputTokens: rows.reduce(0) { $0 + $1.outputTokens },
                medianTokensPerSecond: percentile(rates, 0.5)
            )
        }
        .sorted { lhs, rhs in
            if lhs.sampleCount != rhs.sampleCount { return lhs.sampleCount > rhs.sampleCount }
            if lhs.outputTokens != rhs.outputTokens { return lhs.outputTokens > rhs.outputTokens }
            return lhs.model < rhs.model
        }
    }
}
