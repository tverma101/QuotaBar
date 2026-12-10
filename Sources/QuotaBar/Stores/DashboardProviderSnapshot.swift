import Observation

/// One mounted provider card observes its own values and spinner.
@MainActor
@Observable
final class DashboardProviderSnapshot {
    private(set) var value: ProviderSnapshot?
    var isRefreshing: Bool
    @ObservationIgnored let metrics = DashboardMetricCache()

    init(value: ProviderSnapshot?, isRefreshing: Bool) {
        self.value = value
        self.isRefreshing = isRefreshing
    }

    func update(_ next: ProviderSnapshot?) {
        guard value != next else { return }
        metrics.invalidateChangedInputs(from: value, to: next)
        value = next
    }
}
