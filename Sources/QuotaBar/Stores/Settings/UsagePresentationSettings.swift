enum UsagePresentationSettings {
    static let fullModelIDsKey = "quotabar.models.fullIDs"
    static let historyModelLimitKey = "quotabar.history.modelLimit"
    static let speedModelLimitKey = "quotabar.tps.modelLimit"
    static let historyModelLimit = ModelListLimit.four
    static let speedModelLimit = ModelListLimit.three
}

enum ModelListLimit: Int, CaseIterable {
    case three = 3
    case four = 4
    case five = 5
    case ten = 10
    case twenty = 20
}

enum PopoverOpeningScreen: String, CaseIterable, UserDefaultsBacked {
    case dashboard = "Dashboard"
    case history = "History"
    case tokenSpeed = "Token Speed"

    static let key = "quotabar.popover.openingScreen"
    static let fallback = Self.dashboard

    var screen: PopoverScreen {
        switch self {
        case .dashboard: .dashboard
        case .history: .history
        case .tokenSpeed: .generationSpeed
        }
    }
}
