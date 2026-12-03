import Foundation

/// Where a sample's generation window came from.
///
/// Transcripts differ: Claude Code records no duration at all, so the window is derived from the
/// triggering record and the last streamed block. Codex writes native turn/item spans. Keeping the
/// provenance on the sample means the UI and diagnostics never present a derived number as if the
/// provider had measured it.
enum ThroughputTimingSource: String, Codable, Sendable {
    /// Both boundaries were written by the provider itself.
    case native
    /// The window runs from the triggering transcript record to the last streamed block.
    case derived
}

/// One completed model response with enough evidence to measure output throughput.
///
/// The unit is deliberately end-to-end: from the request's trigger to the last generated token. That
/// includes time to first token, because that is the latency a person waits through. Native samples
/// also carry `timeToFirstToken` when the provider reports it, but it is never subtracted from the
/// displayed rate — subtracting would silently turn a wall-clock measurement into a different metric.
struct ThroughputSample: Codable, Sendable, Equatable {
    /// Provider-qualified dedupe key (request id, turn id, …). Replayed copies of one response share it.
    var identity: String
    var model: String?
    var outputTokens: Int
    var startedAt: Date
    var endedAt: Date
    /// Explicit model-active duration when the transcript records per-item spans that exclude tool
    /// waits (Codex). `nil` uses `endedAt - startedAt`.
    var measuredSeconds: TimeInterval?
    var timeToFirstToken: TimeInterval?
    var timingSource: ThroughputTimingSource
    /// True for a subagent/fork transcript copy. The canonical (non-sidechain) copy wins deduplication.
    var isSidechain: Bool
    /// The transcript's own speed setting (`standard` / `fast`), when recorded.
    var speed: String?

    init(
        identity: String,
        model: String? = nil,
        outputTokens: Int,
        startedAt: Date,
        endedAt: Date,
        measuredSeconds: TimeInterval? = nil,
        timeToFirstToken: TimeInterval? = nil,
        timingSource: ThroughputTimingSource,
        isSidechain: Bool = false,
        speed: String? = nil
    ) {
        self.identity = identity
        self.model = model
        self.outputTokens = outputTokens
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.measuredSeconds = measuredSeconds
        self.timeToFirstToken = timeToFirstToken
        self.timingSource = timingSource
        self.isSidechain = isSidechain
        self.speed = speed
    }

    /// The duration the rate divides by. Explicit model-active time when present, else wall clock.
    var duration: TimeInterval {
        if let measuredSeconds, measuredSeconds > 0 { return measuredSeconds }
        return endedAt.timeIntervalSince(startedAt)
    }

    var tokensPerSecond: Double {
        guard outputTokens > 0, duration > 0 else { return 0 }
        return Double(outputTokens) / duration
    }
}

/// One model's share of a measurement window, for diagnostics and the hover/detail surfaces.
struct ModelThroughputSummary: Codable, Sendable, Equatable, Identifiable {
    var model: String
    var sampleCount: Int
    var outputTokens: Int
    var medianTokensPerSecond: Double

    var id: String { model }
}

/// The robust statistics behind one displayed TPS row.
///
/// `medianTokensPerSecond` is the headline because a handful of unusually long or short turns must
/// not move it. `streamingTokensPerSecond` and `fixedOverheadSeconds` come from a least-squares fit
/// of duration against output tokens (the method the published Claude Code measurement uses to
/// separate per-turn overhead from streaming speed); they are present only when the window has
/// enough samples and token spread to support the fit.
struct ThroughputSummary: Codable, Sendable, Equatable {
    var sampleCount: Int
    var outputTokens: Int
    var measuredSeconds: TimeInterval
    var medianTokensPerSecond: Double
    var p25TokensPerSecond: Double
    var p75TokensPerSecond: Double
    /// Total tokens divided by total measured seconds. What a long autonomous run experiences.
    var weightedTokensPerSecond: Double
    var streamingTokensPerSecond: Double?
    var fixedOverheadSeconds: Double?
    var models: [ModelThroughputSummary]
    var windowStart: Date
    var windowEnd: Date

    var isEmpty: Bool { sampleCount == 0 }
}

/// Why a candidate was not allowed to influence the displayed number.
enum ThroughputRejection: String, Codable, Sendable, CaseIterable {
    case noOutputTokens
    case nonPositiveDuration
    case tooShort
    case tooLong
    case implausibleRate
    case futureTimestamp
    case outsideWindow
    case duplicate
}

/// The accepted samples, the summary built from them, and per-reason rejection counts.
struct ThroughputAnalysis: Sendable, Equatable {
    var samples: [ThroughputSample]
    var summary: ThroughputSummary?
    var rejections: [ThroughputRejection: Int]

    static let empty = ThroughputAnalysis(samples: [], summary: nil, rejections: [:])

    var isEmpty: Bool { summary == nil || samples.isEmpty }
}
