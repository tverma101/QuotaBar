import Foundation

/// The app-owned stores a customization command can read and change.
@MainActor
struct CustomizationStores {
    let registry: WidgetRegistry
    let layout: LayoutStore
    let enablement: ProviderEnablementStore
    let dataStore: WidgetDataStore
    let defaults: UserDefaults
    let snooze: MenuBarSnoozeStore
    let transparency: PopoverTransparencyStore
    let privacy: MenuBarPrivacyStore
    let notifications: NotificationSettingsStore
    let launchAtLogin: LaunchAtLoginSetting
    var analytics: (get: () -> Bool, set: (Bool) -> Void)
    /// Called after an alert turns on; macOS may still have to ask the user.
    var requestNotificationPermission: () -> Void

    var names: CustomizationNames { CustomizationNames(registry: registry, spendPeriods: dataStore.spendPeriods) }
}

extension CustomizationStores {
    init(container: AppContainer) {
        self.init(
            registry: container.registry, layout: container.layout, enablement: container.enablement,
            dataStore: container.dataStore, defaults: .standard, snooze: container.snooze,
            transparency: container.transparency, privacy: container.privacy,
            notifications: container.notificationSettings, launchAtLogin: LaunchAtLoginSetting(),
            analytics: ({ container.telemetry.isEnabled }, { container.telemetry.setEnabled($0) }),
            requestNotificationPermission: { _ = AppNotifications.shared.requestAuthorization() }
        )
    }
}

/// One row of `quotabar settings list`. Names and values follow the labels in Settings.
@MainActor
struct CustomizationSetting {
    typealias Failure = ProviderCustomizationCLI.Failure

    enum ProfilePolicy {
        case portable
        case localOnly
        /// Old exports included these choices. Skip them with a note when opening those files.
        case previouslyPortable
    }

    let title: String
    let options: [String]
    var profilePolicy = ProfilePolicy.portable
    let read: () -> String
    /// Checks a value and returns the change, so an import can check every value before making any.
    let prepare: (String) throws -> () throws -> Void

    var name: String { Self.slug(title) }
    var portable: Bool { profilePolicy == .portable }

    static func slug(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "%" }.joined(separator: "-")
    }

    static func find(_ text: String, in settings: [Self]) throws -> Self {
        let wanted = CustomizationNames.key(text)
        if let match = settings.first(where: { CustomizationNames.key($0.name) == wanted }) { return match }
        throw Failure("Unknown setting \"\(text)\". " + CustomizationNames.hint(
            for: text, among: settings.map(\.name), list: "quotabar settings list"
        ))
    }

    // MARK: - Kinds of setting

    private static func toggle(
        _ title: String, profile: ProfilePolicy = .portable,
        get: @escaping () -> Bool, set: @escaping (Bool) throws -> Void
    ) -> Self {
        Self(title: title, options: ["on", "off"], profilePolicy: profile, read: { get() ? "on" : "off" }) { text in
            switch text.lowercased() {
            case "on", "true", "yes": { try set(true) }
            case "off", "false", "no": { try set(false) }
            default: throw Failure("\(title) is on or off.")
            }
        }
    }

    private static func choice<Value: CaseIterable & RawRepresentable & Equatable>(
        _ title: String, _ type: Value.Type = Value.self, profile: ProfilePolicy = .portable,
        label: @escaping (Value) -> String,
        key: @escaping (String) -> String = CustomizationNames.key,
        get: @escaping () -> Value, set: @escaping (Value) -> Void
    ) -> Self {
        let options = Value.allCases.map { slug(label($0)) }
        return Self(title: title, options: options, profilePolicy: profile, read: { slug(label(get())) }) { text in
            let wanted = key(text)
            guard let value = Value.allCases.first(where: {
                key(label($0)) == wanted || key("\($0.rawValue)") == wanted
            }) else { throw Failure("\(title) can be \(options.joined(separator: ", ")), not \"\(text)\".") }
            return { set(value) }
        }
    }

    private static func period(
        _ title: String, maxDays: Int = SpendPeriodSettings.Selection.dayRange.upperBound,
        get: @escaping () -> SpendPeriodSettings.Selection, set: @escaping (SpendPeriodSettings.Selection) -> Void
    ) -> Self {
        Self(title: title, options: ["today", "yesterday", "7-days", "30-days", "<number>-days"],
             read: { slug(get().title) }) { text in
            let key = text.trimmingCharacters(in: .whitespaces).lowercased()
            let days = key.firstMatch(of: /^(?:last(?: +|-))?([0-9]+)(?:(?: +|-)?days?)?$/)
                .flatMap { Int($0.1) }
            let preset: SpendPeriodSettings.Preset
            switch (key, days) {
            case ("today", _), (_, 1): preset = .today
            case ("yesterday", _): preset = .yesterday
            case (_, 7): preset = .week
            case (_, 30): preset = .month
            case (_, let count?) where (1...maxDays).contains(count): preset = .custom
            default:
                throw Failure("\(title) accepts today, yesterday, or a whole number from 1 to \(maxDays) days.")
            }
            return {
                var next = get()
                next.preset = preset
                if preset == .custom, let days { next.customDays = days }
                set(next)
            }
        }
    }

    // MARK: - The list, in Settings order

    static func all(_ stores: CustomizationStores) -> [Self] {
        let (defaults, layout, data) = (stores.defaults, stores.layout, stores.dataStore)
        func saved<Value: CaseIterable & RawRepresentable & Equatable>(
            _ title: String, _ key: String, _ fallback: Value, label: @escaping (Value) -> String,
            then apply: @escaping () -> Void = {}
        ) -> Self where Value.RawValue == String {
            choice(title, label: label, get: { defaults.enumValue(forKey: key, default: fallback) },
                   set: { defaults.set($0.rawValue, forKey: key); apply() })
        }
        func savedToggle(_ title: String, _ key: String, _ fallback: Bool, profile: ProfilePolicy = .portable) -> Self {
            toggle(title, profile: profile, get: { defaults.bool(forKey: key, default: fallback) },
                   set: { defaults.set($0, forKey: key) })
        }
        func modelLimit(_ title: String, _ key: String, _ fallback: ModelListLimit) -> Self {
            choice(title, label: { String($0.rawValue) }, key: { $0.trimmingCharacters(in: .whitespaces) },
                   get: { ModelListLimit(rawValue: defaults.integer(forKey: key)) ?? fallback },
                   set: { defaults.set($0.rawValue, forKey: key) })
        }
        func spendPeriod(_ title: String, _ slot: WritableKeyPath<SpendPeriodSettings, SpendPeriodSettings.Selection>) -> Self {
            period(title, get: { data.spendPeriods[keyPath: slot] }, set: { data.spendPeriods[keyPath: slot] = $0 })
        }
        func speedPeriod(_ title: String, _ slot: GenerationSpeedPeriodSlot) -> Self {
            period(title, maxDays: GenerationSpeedPeriodSettings.maxDays,
                   get: { GenerationSpeedPeriodSettings.load(defaults)[slot] }, set: {
                       var settings = GenerationSpeedPeriodSettings.load(defaults)
                       settings[slot] = $0
                       settings.save(defaults)
                   })
        }
        func alert(_ milestone: PaceMilestone, _ path: ReferenceWritableKeyPath<NotificationSettingsStore, Bool>) -> Self {
            toggle(milestone.settingLabel, profile: .previouslyPortable, get: { stores.notifications[keyPath: path] }, set: {
                stores.notifications[keyPath: path] = $0
                if $0 { stores.requestNotificationPermission() }
            })
        }
        return [
            saved("Theme", AppearanceSetting.key, AppearanceSetting.system, label: \.label,
                  then: AppearanceSetting.applyCurrent),
            saved("Panel Style", PanelStyleSetting.key, PanelStyleSetting.fallback, label: \.label),
            saved("Shadow Color", OffsetShadowColorSetting.key, OffsetShadowColorSetting.fallback, label: \.label),
            saved("Density", DensitySetting.key, DensitySetting.regular, label: \.label),
            saved("Time Format", TimeFormatSetting.key, TimeFormatSetting.auto, label: \.label),
            savedToggle("Reduce Animations", ReduceAnimationsSetting.key, ReduceAnimationsSetting.fallback),
            toggle("Increase Transparency", get: { stores.transparency.increaseTransparency },
                   set: { stores.transparency.increaseTransparency = $0 }),
            saved("Popover Opening Screen", PopoverOpeningScreen.key, PopoverOpeningScreen.fallback, label: \.rawValue),
            choice("Icon Style", label: \.label, get: { layout.menuBarStyle }, set: { layout.menuBarStyle = $0 }),
            toggle("Snooze Low Usage", get: { stores.snooze.isEnabled }, set: { stores.snooze.isEnabled = $0 }),
            choice("Snooze Threshold", SnoozeThreshold.self, label: { "\(Int(($0.rawValue * 100).rounded()))%" },
                   key: { $0.replacing(/%$/, with: "") },
                   get: { stores.snooze.threshold }, set: { stores.snooze.threshold = $0 }),
            choice("Show Usage As", label: \.label, get: { data.meterStyle }, set: { data.meterStyle = $0 }),
            choice("Reset Times", label: \.label, get: { data.resetDisplayMode }, set: { data.resetDisplayMode = $0 }),
            toggle("Always Show Pacing", get: { data.alwaysShowPacing }, set: { data.alwaysShowPacing = $0 }),
            toggle("Show Turned-Off Providers", get: { layout.showsDisabledProviderUsage },
                   set: { layout.showsDisabledProviderUsage = $0 }),
            savedToggle("Show Total Spend", TotalSpendSetting.key, true),
            savedToggle("Show Provider Breakdown", TotalSpendSetting.breakdownKey, false),
            saved("Spend Focus", TotalSpendSetting.metricKey, TotalSpendSetting.metricFallback, label: \.title),
            choice("Spend Period Slot", label: { slot in
                switch slot {
                case .today: "First"
                case .yesterday: "Middle"
                case .last30: "Last"
                }
            }, get: { defaults.enumValue(forKey: TotalSpendSetting.periodKey, default: TotalSpendPeriod.today) },
                   set: { defaults.set($0.rawValue, forKey: TotalSpendSetting.periodKey) }),
            spendPeriod("First Period", \.first),
            spendPeriod("Middle Period", \.middle),
            spendPeriod("Last Period", \.last),
            // Each card's trend follows that card now; this name stays so older exports still open.
            choice("Usage Trend Unit", profile: .previouslyPortable, label: { $0 == .tokens ? "Tokens" : "Daily Cost" },
                   get: { defaults.enumValue(forKey: TotalSpendSetting.metricKey, default: TotalSpendSetting.metricFallback) },
                   set: { defaults.set($0.rawValue, forKey: TotalSpendSetting.metricKey) }),
            saved("History Chart Range", HistoryTimelineRange.key, HistoryTimelineRange.all, label: \.rawValue),
            modelLimit("History Model Limit", UsagePresentationSettings.historyModelLimitKey, UsagePresentationSettings.historyModelLimit),
            savedToggle("Show Full Model IDs", UsagePresentationSettings.fullModelIDsKey, false),
            saved("Token Speed Focus", GenerationSpeedFocus.key, GenerationSpeedFocus.speed, label: \.title),
            choice("Token Speed Period Slot", label: { String(describing: $0) },
                   get: { GenerationSpeedPeriodSettings.selectedSlot(defaults) },
                   set: { defaults.set($0.rawValue, forKey: GenerationSpeedPeriodSettings.slotKey) }),
            speedPeriod("Token Speed First Period", .first),
            speedPeriod("Token Speed Middle Period", .middle),
            speedPeriod("Token Speed Last Period", .last),
            modelLimit("Token Speed Model Limit", UsagePresentationSettings.speedModelLimitKey, UsagePresentationSettings.speedModelLimit),
            savedToggle("Combine Codex Accounts", CodexAccountPoolSetting.key, CodexAccountPoolSetting.defaultValue),
            alert(.underTenPercent, \.underTenPercent),
            alert(.healthyToClose, \.healthyToClose),
            alert(.closeToRunningOut, \.closeToRunningOut),
            toggle("Hide From Screen Share", profile: .previouslyPortable, get: { stores.privacy.hideUsageWhileScreenSharing },
                   set: { stores.privacy.hideUsageWhileScreenSharing = $0 }),
            savedToggle("Hide Account Names", AccountNamePrivacySetting.key, AccountNamePrivacySetting.defaultValue, profile: .previouslyPortable),
            toggle("Share Anonymous Analytics", profile: .localOnly, get: stores.analytics.get, set: stores.analytics.set),
            toggle("Launch at Login", profile: .localOnly, get: { stores.launchAtLogin.isRequested }, set: {
                stores.launchAtLogin.update(to: $0)
                if let message = stores.launchAtLogin.errorMessage { throw Failure(message) }
            }),
            saved("Log Level", LogLevelSetting.key, LogLevelSetting.fallback, label: \.label, then: AppLog.reloadLevel),
        ]
    }
}
