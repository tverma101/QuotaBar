import Foundation

/// Keeps provider identity and freshness visible even when every optional metric row is empty.
enum ProviderSectionVisibility {
    /// A collapsed card with no visible main rows still needs a caret if it has an available
    /// On Demand metric. In that case, stop as soon as one eligible row is found.
    static func resolveMetrics<Row>(
        always: [PlacedWidget],
        onDemand: [PlacedWidget],
        isExpanded: Bool,
        inlineOnDemand: ([Row]) -> Bool = { _ in false },
        resolve: (PlacedWidget) -> Row?
    ) -> (always: [Row], expanded: [Row], hasVisibleMetric: Bool, showsDisclosure: Bool) {
        let alwaysRows = always.compactMap(resolve)
        if !onDemand.isEmpty, inlineOnDemand(alwaysRows) {
            let rows = alwaysRows + onDemand.compactMap(resolve)
            return (rows, [], !rows.isEmpty, false)
        }
        let expandedRows = isExpanded ? onDemand.compactMap(resolve) : []
        let hasVisibleMetric = !alwaysRows.isEmpty || !expandedRows.isEmpty
            || (!isExpanded && onDemand.contains { resolve($0) != nil })
        return (alwaysRows, expandedRows, hasVisibleMetric, !onDemand.isEmpty)
    }

    /// A usage chart and up to three spend tiles are one compact summary. Keep saved placement
    /// available for rearranging in Customize and skip the caret in this card.
    static func isCompactSpendSummary(always: [WidgetDescriptor], onDemand: [WidgetDescriptor]) -> Bool {
        always.count == 1 && always[0].sample.isChart
            && (1...3).contains(onDemand.count) && onDemand.allSatisfy(\.isSpendTile)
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
        hasStaleness: Bool,
        hasRecoveryAction: Bool = false
    ) -> Bool {
        hasVisibleMetric || hasPlan || isRefreshing || hasStaleness || hasRecoveryAction
    }
}
