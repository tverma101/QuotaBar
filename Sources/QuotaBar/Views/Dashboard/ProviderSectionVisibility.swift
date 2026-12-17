import Foundation

/// Keeps provider identity and freshness visible even when every optional metric row is empty.
enum ProviderSectionVisibility {
    /// A disclosure must reveal something. A collapsed card only probes until the first
    /// renderable On Demand row; expanded cards reuse the rows they already resolved.
    static func resolveMetrics<Row>(
        always: [PlacedWidget],
        onDemand: [PlacedWidget],
        isExpanded: Bool,
        resolve: (PlacedWidget) -> Row?
    ) -> (always: [Row], expanded: [Row], hasOnDemandMetric: Bool, hasVisibleMetric: Bool) {
        let alwaysRows = always.compactMap(resolve)
        let expandedRows = isExpanded ? onDemand.compactMap(resolve) : []
        let hasOnDemandMetric = isExpanded ? !expandedRows.isEmpty : onDemand.contains { resolve($0) != nil }
        return (alwaysRows, expandedRows, hasOnDemandMetric, !alwaysRows.isEmpty || hasOnDemandMetric)
    }

    static func shouldRenderMetricRow(
        providerID: String,
        descriptorID: String,
        hasData: Bool,
        errorCategory: ErrorCategory?,
        explicitlyEnabled: Bool
    ) -> Bool {
        guard providerID == "zai" else { return true }
        return shouldRenderZAIQuotaRow(
            descriptorID: descriptorID,
            hasData: hasData,
            errorCategory: errorCategory,
            explicitlyEnabled: explicitlyEnabled
        )
    }

    static func shouldRenderZAIQuotaRow(
        descriptorID: String,
        hasData: Bool,
        errorCategory: ErrorCategory?,
        explicitlyEnabled: Bool
    ) -> Bool {
        let isCoreQuotaRow = descriptorID == "zai.session" || descriptorID == "zai.weekly"
        guard isCoreQuotaRow, !hasData, (errorCategory == .notAvailable || errorCategory == .notLoggedIn) else { return true }
        return explicitlyEnabled
    }

    static func shouldRender(
        hasVisibleMetric: Bool,
        hasPlan: Bool,
        isRefreshing: Bool,
        hasStaleness: Bool
    ) -> Bool {
        hasVisibleMetric || hasPlan || isRefreshing || hasStaleness
    }
}
