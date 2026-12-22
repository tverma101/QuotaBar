/// Order changes made by name instead of by dragging: `quotabar customize move` and `import`.
extension LayoutStore {
    enum Placement: Equatable {
        case first, last
        case before(Set<String>), after(Set<String>)
    }

    /// Moves providers to a spot in the full order. Accounts of one family travel together, as they
    /// do in Customize; moving one next to a fellow account reorders them inside the family.
    /// Returns nil when a provider would have to move next to itself.
    func providerOrder(moving moved: Set<String>, to placement: Placement) -> [String]? {
        let units = ProviderBundles.units(orderedProviderIDs(), key: CustomizeAccountFamily.label)
        func family(_ ids: Set<String>) -> Set<String> {
            Set(units.filter { !ids.isDisjoint(with: $0) }.joined())
        }
        let order = Array(units.joined())
        var moving = family(moved)
        var place = placement
        switch placement {
        case .first, .last: break
        case .before(let target), .after(let target):
            guard moved.isDisjoint(with: target) else { return nil }
            var anchor = family(target)
            if !moving.isDisjoint(with: anchor) { (moving, anchor) = (moved, target) }
            if case .before = placement { place = .before(anchor) } else { place = .after(anchor) }
        }
        return Self.moving(moving, in: order, to: place)
    }

    func applyProviderOrder(_ order: [String]) {
        recordingUndoStep {
            guard order != orderedProviderIDs() else { return }
            providerOrder = order
            persistProviderOrder()
            syncPlacedOrder()
        }
    }

    /// A provider's metrics in on-screen order: Always Visible, then On Demand. The saved order can mix them.
    func displayedMetrics(for providerID: String) -> [WidgetDescriptor] {
        let metrics = orderedSupportedMetrics(for: providerID)
        return metrics.filter { !expandedMetricIDs.contains($0.id) } + metrics.filter { expandedMetricIDs.contains($0.id) }
    }

    /// Moves a metric next to another, joining its section, or to the edge of the section it is in.
    func moveMetric(_ id: String, to placement: Placement, in providerID: String) {
        let divider = "\(providerID)::expanded-divider"
        let order = metricOrderWithDivider(for: providerID, dividerID: divider)
        let onDemand = expandedMetricIDs.contains(id)
        let place: Placement = switch placement {
        case .first: onDemand ? .after([divider]) : .first
        case .last: onDemand ? .last : .before([divider])
        case .before, .after: placement
        }
        guard let next = Self.moving([id], in: order, to: place) else { return }
        applyMetricDividerOrder(next, dragged: id, dividerID: divider, in: providerID)
    }

    /// Sets both sections of a provider at once. Metrics left out keep their section.
    func arrangeMetrics(alwaysVisible: [String], onDemand: [String], in providerID: String) {
        let divider = "\(providerID)::expanded-divider"
        let listed = Set(alwaysVisible + onDemand)
        let current = metricOrder(for: providerID).filter { !listed.contains($0) }
        let order = alwaysVisible + current.filter { !expandedMetricIDs.contains($0) } + [divider]
            + onDemand + current.filter(expandedMetricIDs.contains)
        applyMetricDividerOrder(order, dragged: "", dividerID: divider, in: providerID)
    }

    private static func moving(_ moved: Set<String>, in order: [String], to placement: Placement) -> [String]? {
        var rest = order.filter { !moved.contains($0) }
        let index: Int? = switch placement {
        case .first: 0
        case .last: rest.count
        case .before(let target): rest.firstIndex(where: target.contains)
        case .after(let target): rest.lastIndex(where: target.contains).map { $0 + 1 }
        }
        guard let index else { return nil }
        rest.insert(contentsOf: order.filter(moved.contains), at: index)
        return rest
    }
}
