import Foundation

/// Production Antigravity runtime. Language-server discovery, Keychain/Cloud Code credentials,
/// quota summary parsing, and the conversation-database accounting fold all run in
/// `Rust/quotabar-engine/src/providers/antigravity`; this type owns only the SwiftUI identity and
/// widget descriptors. `AntigravityProvider` remains the Swift test oracle.
@MainActor
final class RustAntigravityProvider: ProviderRuntime {
    let provider = Provider(
        id: "antigravity",
        displayName: "Antigravity",
        icon: .providerMark("antigravity")
    )

    private static let usageSourceNote = "From your Antigravity conversations"

    var widgetDescriptors: [WidgetDescriptor] {
        let history = WidgetDescriptor.usageTrend(provider: provider)
            .exportingHistory(
                scope: .machineLocal,
                estimatedCost: true,
                sourceNote: Self.usageSourceNote
            )
        // Match the Swift oracle: a build that cannot read live limits offers no limit rows.
        guard AntigravityQuotaAccess.current.readsLiveQuota else {
            return [history] + WidgetDescriptor.spendTiles(provider: provider)
        }
        return [
            .percent(id: AntigravityMetric.geminiID, provider: provider, title: AntigravityMetric.sessionLabel, sessionStartSignal: .zeroUsage)
                .exportingLimit("geminiSession", unit: "percent")
                .showingFractionalPercentAtEdges(),
            .percent(id: AntigravityMetric.geminiWeeklyID, provider: provider, title: AntigravityMetric.weeklyLabel)
                .exportingLimit("geminiWeekly", unit: "percent")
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

    func unloadLocalAccountingCachesForMemoryPressure() async {
        await RustEngine.unloadCaches(providerID: provider.id)
    }
}
