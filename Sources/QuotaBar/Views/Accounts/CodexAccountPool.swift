import Foundation

/// Presentation-only pooling of several Codex accounts into one dashboard card. Every `codex@…`
/// provider keeps refreshing, pinning and recording history on its own. The dashboard folds
/// their quota windows and spend history into the first card and hides the others.
@MainActor
enum CodexAccountPool {
    /// Settings toggle ("Combine Accounts on Dashboard"). On by default.
    static let settingKey = CodexAccountPoolSetting.key

    /// The metric rows the pooled section replaces on the host card.
    static func isPooledQuotaRow(_ descriptor: WidgetDescriptor) -> Bool {
        ProviderAccountID.family(of: descriptor.providerID) == "codex"
            && isPooledMetricID(descriptor.id, providerID: descriptor.providerID)
    }

    private static func isPooledMetricID(_ id: String, providerID: String) -> Bool {
        id == "\(providerID).session" || id == "\(providerID).weekly" || id == resetMetricID(for: providerID)
    }

    static func resetMetricID(for providerID: String) -> String {
        "\(providerID).rateLimitResets"
    }

    /// Codex card ids to pool, host first. Empty when pooling is off or there is only one account.
    static func poolIDs(in providerIDs: [String], enabled: Bool) -> [String] {
        guard enabled else { return [] }
        let ids = providerIDs.filter { ProviderAccountID.family(of: $0) == "codex" }
        return ids.count > 1 ? ids : []
    }

    static func accounts(
        poolIDs: [String],
        displayNames: [String: String],
        dataStore: WidgetDataStore,
        isMetricEnabled: (String) -> Bool,
        maskAccountNames: Bool = AccountNamePrivacySetting.isBlurEnabled()
    ) -> [PooledAccountQuota] {
        poolIDs.filter { !dataStore.isCodexHistoryOnly(providerID: $0) }.enumerated().map { index, id in
            let snapshot = dataStore.dashboardSnapshot(for: id).value
            let meters = snapshot?.lines.filter { line in
                if case .progress(let label, _, _, .percent, _, _, _, _) = line {
                    return label == "Session" || label == "Weekly"
                }
                return false
            } ?? []
            let name = accountName(for: id, index: index, displayNames: displayNames, dataStore: dataStore)
            let noticeName = maskAccountNames ? "Account \(index + 1)" : name
            // A broken sign-in must not hide behind stale cached meters, so its notice always shows.
            // A transport failure asks for a retry, never a browser sign-in: signing in again can't
            // fix a network error.
            let liveError = dataStore.codexLiveQuotaError(for: id)
            let requiresBrowser = liveError == nil && CodexReloginRunner.needsSignIn(snapshot)
            let home = dataStore.codexReloginHome(for: id)
            let hasActivity = home.map { CodexReloginRunner.shared.hasActivity(home: $0) } ?? false
            let notice = liveError
                ?? (requiresBrowser ? "\(noticeName) needs to sign in again." : snapshot?.warning)
                ?? (hasActivity ? "Checking \(noticeName)'s sign-in…" : meters.isEmpty ? "\(noticeName): no limits read yet." : nil)
            let actionable = requiresBrowser || liveError != nil || snapshot?.warning != nil || hasActivity
            let metricID = resetMetricID(for: id)
            let credits = isMetricEnabled(metricID) ? dataStore.dashboardResetCredits(for: id) : nil
            return PooledAccountQuota(
                id: index + 1,
                name: name,
                plan: snapshot?.plan,
                meters: meters,
                notice: notice,
                reauthProviderID: actionable ? id : nil,
                reauthRequiresBrowser: requiresBrowser,
                providerID: id,
                resetCredits: credits,
                quotaObservedAt: liveError == nil ? (snapshot?.quotaRefreshedAt ?? snapshot?.refreshedAt) : nil
            )
        }
    }

    /// A sibling card is named "Codex — Work"; the legend shows just "Work".
    private static func accountName(
        for id: String,
        index: Int,
        displayNames: [String: String],
        dataStore: WidgetDataStore
    ) -> String {
        let displayName = displayNames[id] ?? dataStore.displayName(for: id) ?? id
        if let range = displayName.range(of: "Codex — ") {
            let suffix = String(displayName[range.upperBound...])
            if !suffix.isEmpty { return suffix }
        }
        return "Account \(index + 1)"
    }
}
