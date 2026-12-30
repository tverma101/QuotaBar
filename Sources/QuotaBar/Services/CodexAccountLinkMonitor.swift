import Foundation

/// A linked account stays eligible for a quiet plan check until its link expires. These checks use
/// the Codex meter path and never publish usage or run local history accounting.
@MainActor
enum CodexAccountLinkMonitor {
    static func start(
        providers: [CodexProvider], identities: [String: String], policy: CodexAccountLinkPolicy,
        onDashboardChange: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        guard !providers.isEmpty else { return nil }
        return Task { @MainActor in
            while !Task.isCancelled {
                var hasLinks = false
                for provider in providers {
                    guard !Task.isCancelled else { return }
                    guard let identity = identities[provider.provider.id],
                          policy.status(identity: identity).state == .linkOnly else { continue }
                    hasLinks = true
                    guard policy.shouldProbe(identity: identity, now: Date()) else { continue }
                    let snapshot = await withThrottledPanelMeters { await provider.refresh() }
                    guard !Task.isCancelled else { return }
                    guard policy.status(identity: identity).state == .linkOnly else { continue }
                    if policy.observe(snapshot, identity: identity) {
                        onDashboardChange()
                        return
                    }
                }
                guard hasLinks else { return }
                do { try await Task.sleep(for: .seconds(3_600)) } catch { return }
            }
        }
    }
}
