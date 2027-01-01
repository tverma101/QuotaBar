import Foundation

/// Production Antigravity runtime. The official `agy usage --json` command and the
/// conversation-database accounting fold run in
/// `Rust/quotabar-engine/src/providers/antigravity`; this type owns only the SwiftUI identity and
/// widget descriptors. `AntigravityProvider` remains the Swift test oracle.
@MainActor
final class RustAntigravityProvider: ProviderRuntime {
    let provider = Provider(
        id: "antigravity",
        displayName: "Antigravity",
        icon: .providerMark("antigravity")
    )

    /// Used only when the user registered extra accounts; each window then lists every account.
    let accountQuotaWindows: [ProviderAccountQuotaWindow] = [
        .init(title: "Session", meterLabel: AntigravityMetric.sessionLabel),
        .init(title: "Weekly", meterLabel: AntigravityMetric.weeklyLabel),
        .init(title: "Claude", meterLabel: AntigravityMetric.claudeLabel, hidesWhenUnused: true),
        .init(title: "Claude Weekly", meterLabel: AntigravityMetric.claudeWeeklyLabel, hidesWhenUnused: true)
    ]

    private static let usageSourceNote = "From your Antigravity conversations"

    var widgetDescriptors: [WidgetDescriptor] {
        let history = WidgetDescriptor.usageTrend(provider: provider)
            .exportingHistory(
                scope: .machineLocal,
                estimatedCost: true,
                sourceNote: Self.usageSourceNote
            )
        // Limits come from `agy usage --json`; the rows hide while `agy` is missing.
        return [
            .percent(id: AntigravityMetric.geminiID, provider: provider, title: AntigravityMetric.sessionLabel, sessionStartSignal: .zeroUsage)
                .exportingLimit("geminiSession", unit: "percent")
                .hidingWhenEmpty()
                .showingFractionalPercentAtEdges(),
            .percent(id: AntigravityMetric.geminiWeeklyID, provider: provider, title: AntigravityMetric.weeklyLabel)
                .exportingLimit("geminiWeekly", unit: "percent")
                .hidingWhenEmpty()
                .showingFractionalPercentAtEdges(),
            .percent(id: AntigravityMetric.argonWeeklyID, provider: provider, title: AntigravityMetric.argonWeeklyLabel)
                .exportingLimit("argonWeekly", unit: "percent")
                .hidingWhenEmpty()
                .showingFractionalPercentAtEdges(),
            .percent(id: AntigravityMetric.claudeID, provider: provider, title: AntigravityMetric.claudeLabel, sessionStartSignal: .zeroUsage)
                .exportingLimit("nonGeminiSession", unit: "percent")
                .hidingWhenEmpty()
                .showingFractionalPercentAtEdges(),
            .percent(id: AntigravityMetric.claudeWeeklyID, provider: provider, title: AntigravityMetric.claudeWeeklyLabel)
                .exportingLimit("nonGeminiWeekly", unit: "percent")
                .hidingWhenEmpty()
                .showingFractionalPercentAtEdges(),
            history
        ] + WidgetDescriptor.spendTiles(provider: provider)
    }

    func hasLocalCredentials() async -> Bool {
        await RustEngine.hasLocalCredentials(providerID: provider.id)
    }

    func refresh() async -> ProviderSnapshot {
        await RustEngine.refresh(provider: provider)
    }
}
