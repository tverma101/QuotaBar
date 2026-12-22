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

    let title: String
    let options: [String]
    /// Settings tied to this Mac or to a privacy choice stay out of exported layouts.
    var portable = true
    let read: () -> String
    /// Checks a value and returns the change, so an import can check every value before making any.
    let prepare: (String) throws -> () throws -> Void

    var name: String { Self.slug(title) }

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
        _ title: String, portable: Bool = true, get: @escaping () -> Bool, set: @escaping (Bool) throws -> Void
    ) -> Self {
        Self(title: title, options: ["on", "off"], portable: portable, read: { get() ? "on" : "off" }) { text in
            switch text.lowercased() {
            case "on", "true", "yes": { try set(true) }
            case "off", "false", "no": { try set(false) }
            default: throw Failure("\(title) is on or off.")
            }
        }
    }

    private static func choice<Value: CaseIterable & RawRepresentable & Equatable>(
        _ title: String, _ type: Value.Type = Value.self, label: @escaping (Value) -> String,
        get: @escaping () -> Value, set: @escaping (Value) -> Void
    ) -> Self {
        let options = Value.allCases.map { slug(label($0)) }
        return Self(title: title, options: options, read: { slug(label(get())) }) { text in
            let wanted = CustomizationNames.key(text)
            guard let value = Value.allCases.first(where: {
                CustomizationNames.key(label($0)) == wanted || CustomizationNames.key("\($0.rawValue)") == wanted
            }) else { throw Failure("\(title) can be \(options.joined(separator: ", ")), not \"\(text)\".") }
            return { set(value) }
        }
    }

    private static func period(
        _ title: String, _ slot: WritableKeyPath<SpendPeriodSettings, SpendPeriodSettings.Selection>, in store: WidgetDataStore
    ) -> Self {
        Self(title: title, options: ["today", "yesterday", "7-days", "30-days", "<number>-days"],
             read: { slug(store.spendPeriods[keyPath: slot].title) }) { text in
            var next = store.spendPeriods[keyPath: slot]
            let key = CustomizationNames.key(text)
            // The key drops punctuation, so -5 and 1.5 would otherwise read as 5 and 15.
            let isWhole = text.firstMatch(of: /^\s*-|\d[.,]\d/) == nil
            let number = isWhole ? Int(key.replacing(/days?$/, with: "").replacing(/^last/, with: "")) : nil
            switch (key, number) {
            case ("today", _), (_, 1): next.preset = .today
            case ("yesterday", _): next.preset = .yesterday
            case (_, 7): next.preset = .week
            case (_, 30): next.preset = .month
            case (_, let days?) where SpendPeriodSettings.Selection.dayRange.contains(days):
                next.preset = .custom
                next.customDays = days
            default:
                throw Failure("\(title) can be today, yesterday or 1 to "
                              + "\(SpendPeriodSettings.Selection.dayRange.upperBound) days, not \"\(text)\".")
            }
            return { store.spendPeriods[keyPath: slot] = next }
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
        func savedToggle(_ title: String, _ key: String, _ fallback: Bool) -> Self {
            toggle(title, get: { defaults.bool(forKey: key, default: fallback) }, set: { defaults.set($0, forKey: key) })
        }
        func alert(_ milestone: PaceMilestone, _ path: ReferenceWritableKeyPath<NotificationSettingsStore, Bool>) -> Self {
            toggle(milestone.settingLabel, get: { stores.notifications[keyPath: path] }, set: {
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
            choice("Icon Style", label: \.label, get: { layout.menuBarStyle }, set: { layout.menuBarStyle = $0 }),
            toggle("Snooze Low Usage", get: { stores.snooze.isEnabled }, set: { stores.snooze.isEnabled = $0 }),
            choice("Snooze Threshold", SnoozeThreshold.self, label: { "\(Int(($0.rawValue * 100).rounded()))%" },
                   get: { stores.snooze.threshold }, set: { stores.snooze.threshold = $0 }),
            choice("Show Usage As", label: \.label, get: { data.meterStyle }, set: { data.meterStyle = $0 }),
            choice("Reset Times", label: \.label, get: { data.resetDisplayMode }, set: { data.resetDisplayMode = $0 }),
            toggle("Always Show Pacing", get: { data.alwaysShowPacing }, set: { data.alwaysShowPacing = $0 }),
            toggle("Show Turned-Off Providers", get: { layout.showsDisabledProviderUsage },
                   set: { layout.showsDisabledProviderUsage = $0 }),
            savedToggle("Show Total Spend", TotalSpendSetting.key, true),
            saved("Spend Focus", TotalSpendSetting.metricKey, TotalSpendMetric.cost, label: \.title),
            period("First Period", \.first, in: data),
            period("Middle Period", \.middle, in: data),
            period("Last Period", \.last, in: data),
            savedToggle("Combine Codex Accounts", CodexAccountPoolSetting.key, CodexAccountPoolSetting.defaultValue),
            alert(.underTenPercent, \.underTenPercent),
            alert(.healthyToClose, \.healthyToClose),
            alert(.closeToRunningOut, \.closeToRunningOut),
            toggle("Hide From Screen Share", get: { stores.privacy.hideUsageWhileScreenSharing },
                   set: { stores.privacy.hideUsageWhileScreenSharing = $0 }),
            savedToggle("Hide Account Names", AccountNamePrivacySetting.key, AccountNamePrivacySetting.defaultValue),
            toggle("Share Anonymous Analytics", portable: false, get: stores.analytics.get, set: stores.analytics.set),
            toggle("Launch at Login", portable: false, get: { stores.launchAtLogin.isRequested }, set: {
                stores.launchAtLogin.update(to: $0)
                if let message = stores.launchAtLogin.errorMessage { throw Failure(message) }
            }),
            saved("Log Level", LogLevelSetting.key, LogLevelSetting.fallback, label: \.label, then: AppLog.reloadLevel),
        ]
    }
}
