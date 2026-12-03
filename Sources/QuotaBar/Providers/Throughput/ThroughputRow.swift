import Foundation

/// Builds the dashboard's TPS row from a measurement.
///
/// The row carries the median rate plus the number of turns behind it. The sample count is not
/// decoration: a 95 tok/s reading from two turns and one from two hundred deserve different trust,
/// and the row is narrow enough that both numbers still fit without a tooltip.
enum ThroughputRow {
    static let label = "TPS"

    static func line(for analysis: ThroughputAnalysis, label: String = ThroughputRow.label) -> MetricLine? {
        guard let summary = analysis.summary, summary.sampleCount > 0 else { return nil }
        return .values(
            label: label,
            values: [
                MetricValue(
                    number: summary.medianTokensPerSecond,
                    kind: .count,
                    label: "tok/s"
                ),
                MetricValue(
                    number: Double(summary.sampleCount),
                    kind: .count,
                    label: summary.sampleCount == 1 ? "turn" : "turns"
                )
            ]
        )
    }
}
