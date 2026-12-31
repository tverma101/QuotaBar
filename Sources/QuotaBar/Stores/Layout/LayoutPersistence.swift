import Foundation

/// Full persisted layout payload stored inside a Rust-checksummed `CustomizationEnvelope` so a
/// corrupted or torn legacy `UserDefaults` key can be recovered cleanly instead of wiping to defaults.
struct DurableLayoutSnapshot: Codable, Equatable, Sendable {
    var placed: [PlacedWidget]
    var providerOrder: [String]
    var metricOrderByProvider: [String: [String]]
    var pinnedMetricIDs: [String]
    var expandedMetricIDs: [String]
    var expandOnEnableIDs: [String]
    var expandedProviderIDs: [String]
    var explicitlyEnabledMetricIDs: [String]
    var hiddenMenuBarProviderIDs: [String]
    var menuBarStyle: String
    var suppressCodexMenuBar: Bool
    var showsMenuBarUsage: Bool
    var showsDisabledProviderUsage: Bool
    var seededDefaults: [String]?
    var seededAccountPins: [String]?
    var seededAccountLayouts: [String]?
    var seededDefaultPins: [String]?
    var seededExpandOnEnable: [String]?
}

enum LayoutBackupReason: String, Codable, Sendable {
    case preReset
    case preImport
    case preMigration
}

/// The saved half of `LayoutStore`. It owns the key names, encoding, corruption quarantine,
/// Rust-checksummed envelope backup ring, and `UserDefaults` access so the live store can focus on
/// layout rules and user actions.
@MainActor
final class LayoutPersistence {
    private static let maxBackupSnapshots = 3

    private struct BackupRingEntry: Codable, Sendable {
        let reason: LayoutBackupReason
        let createdAt: String
        let envelopeData: Data
    }

    private let defaults: UserDefaults
    private let keys: Keys

    init(defaults: UserDefaults, storageKey: String) {
        self.defaults = defaults
        self.keys = Keys(storageKey: storageKey)
    }

    /// Presence is separate from successful decoding. Existing-but-unreadable data is still an existing
    /// layout, so startup must not mistake corruption for a fresh install and apply fresh-only defaults.
    var hasStoredLayout: Bool {
        defaults.object(forKey: keys.placed) != nil || defaults.data(forKey: keys.envelope) != nil
    }
    var hasStoredSeededDefaults: Bool { defaults.object(forKey: keys.seededDefaults) != nil }
    var hasStoredSeededAccountPins: Bool { defaults.object(forKey: keys.seededAccountPins) != nil }
    var hasStoredExplicitlyEnabledMetrics: Bool { defaults.object(forKey: keys.explicitlyEnabledMetrics) != nil }

    func loadPlaced() -> [PlacedWidget]? {
        loadEncoded([PlacedWidget].self, forKey: keys.placed, recover: \.placed)
    }

    func loadProviderOrder() -> [String]? {
        loadEncoded([String].self, forKey: keys.providerOrder, recover: \.providerOrder)
    }

    func loadMetricOrder() -> [String: [String]]? {
        loadEncoded([String: [String]].self, forKey: keys.metricOrder, recover: \.metricOrderByProvider)
    }

    func loadSeededDefaults() -> [String]? {
        loadEncoded([String].self, forKey: keys.seededDefaults, recover: \.seededDefaults)
    }

    func loadSeededAccountPins() -> [String]? {
        loadEncoded([String].self, forKey: keys.seededAccountPins, recover: \.seededAccountPins)
    }

    func loadSeededAccountLayouts() -> [String]? {
        loadEncoded([String].self, forKey: keys.seededAccountLayouts, recover: \.seededAccountLayouts)
    }

    func loadSeededDefaultPins() -> [String]? {
        loadEncoded([String].self, forKey: keys.seededDefaultPins, recover: \.seededDefaultPins)
    }

    func loadSeededExpandOnEnable() -> [String]? {
        loadEncoded([String].self, forKey: keys.seededExpandOnEnable, recover: \.seededExpandOnEnable)
    }

    func loadPins() -> [String]? {
        loadStringArray(forKey: keys.pins, recover: \.pinnedMetricIDs)
    }

    func loadExpandedMetrics() -> [String]? {
        loadStringArray(forKey: keys.expandedMetrics, recover: \.expandedMetricIDs)
    }

    func loadExpandOnEnable() -> [String]? {
        loadStringArray(forKey: keys.expandOnEnable, recover: \.expandOnEnableIDs)
    }

    func loadExpandedProviders() -> [String]? {
        loadStringArray(forKey: keys.expandedProviders, recover: \.expandedProviderIDs)
    }

    /// Metrics the user enabled by hand, as opposed to ones seeded from the default layout.
    func loadExplicitlyEnabledMetrics() -> Set<String> {
        Set(loadStringArray(forKey: keys.explicitlyEnabledMetrics, recover: \.explicitlyEnabledMetricIDs) ?? [])
    }

    func loadMenuBarStyle() -> MenuBarStyle {
        if let raw = defaults.string(forKey: keys.menuBarStyle), let style = MenuBarStyle(rawValue: raw) {
            return style
        }
        guard defaults.object(forKey: keys.menuBarStyle) != nil else { return .text }
        quarantineCorruptValue(forKey: keys.menuBarStyle)
        if let raw = loadRecoverableSnapshot()?.menuBarStyle, let style = MenuBarStyle(rawValue: raw) {
            defaults.set(style.rawValue, forKey: keys.menuBarStyle)
            AppLog.error(.config, "saved layout '\(keys.menuBarStyle)' had invalid value; quarantined and recovered from verified envelope")
            return style
        }
        AppLog.error(.config, "saved layout '\(keys.menuBarStyle)' had invalid value; quarantined and fell back to default")
        return .text
    }

    /// Pure read: never mutates UserDefaults during load. Legacy values are written to the new key
    /// on the next explicit persistence save.
    func loadHiddenMenuBarProviderIDs() -> Set<String> {
        if defaults.object(forKey: keys.hiddenMenuBarProviderIDs) != nil {
            return Set(loadStringArray(forKey: keys.hiddenMenuBarProviderIDs, recover: \.hiddenMenuBarProviderIDs) ?? [])
        }
        guard defaults.object(forKey: keys.legacyHiddenMenuBarIconProviderIDs) != nil else { return [] }
        return Set(loadStringArray(forKey: keys.legacyHiddenMenuBarIconProviderIDs, recover: \.hiddenMenuBarProviderIDs) ?? [])
    }

    func loadSuppressCodexMenuBar() -> Bool {
        loadBool(forKey: keys.suppressCodexMenuBar, default: false, recover: \.suppressCodexMenuBar)
    }

    func loadShowsMenuBarUsage() -> Bool {
        loadBool(forKey: keys.showsMenuBarUsage, default: true, recover: \.showsMenuBarUsage)
    }

    func loadShowsDisabledProviderUsage() -> Bool {
        loadBool(forKey: keys.showsDisabledProviderUsage, default: true, recover: \.showsDisabledProviderUsage)
    }

    func savePlaced(_ value: [PlacedWidget]) { encode(value, forKey: keys.placed) }
    func saveProviderOrder(_ value: [String]) { encode(value, forKey: keys.providerOrder) }
    func saveMetricOrder(_ value: [String: [String]]) { encode(value, forKey: keys.metricOrder) }
    func saveSeededDefaults(_ value: Set<String>) {
        encode(Array(value).sorted(), forKey: keys.seededDefaults)
    }
    func saveSeededAccountPins(_ value: Set<String>) {
        encode(Array(value).sorted(), forKey: keys.seededAccountPins)
    }
    func saveSeededAccountLayouts(_ value: Set<String>) {
        encode(Array(value).sorted(), forKey: keys.seededAccountLayouts)
    }
    func saveSeededDefaultPins(_ value: Set<String>) {
        encode(Array(value).sorted(), forKey: keys.seededDefaultPins)
    }
    func saveSeededExpandOnEnable(_ value: Set<String>) {
        encode(Array(value).sorted(), forKey: keys.seededExpandOnEnable)
    }

    func restoreSeededDefaults(_ value: Set<String>?) {
        if let value { saveSeededDefaults(value) } else { defaults.removeObject(forKey: keys.seededDefaults) }
    }
    func restoreSeededAccountPins(_ value: Set<String>?) {
        if let value { saveSeededAccountPins(value) } else { defaults.removeObject(forKey: keys.seededAccountPins) }
    }
    func restoreSeededAccountLayouts(_ value: Set<String>?) {
        if let value { saveSeededAccountLayouts(value) } else { defaults.removeObject(forKey: keys.seededAccountLayouts) }
    }
    func restoreSeededDefaultPins(_ value: Set<String>?) {
        if let value { saveSeededDefaultPins(value) } else { defaults.removeObject(forKey: keys.seededDefaultPins) }
    }
    func restoreSeededExpandOnEnable(_ value: Set<String>?) {
        if let value { saveSeededExpandOnEnable(value) } else { defaults.removeObject(forKey: keys.seededExpandOnEnable) }
    }

    func savePins(_ value: Set<String>) { defaults.set(Array(value).sorted(), forKey: keys.pins) }
    func saveExpandedMetrics(_ value: Set<String>) {
        defaults.set(Array(value).sorted(), forKey: keys.expandedMetrics)
    }
    func saveExpandOnEnable(_ value: Set<String>) {
        defaults.set(Array(value).sorted(), forKey: keys.expandOnEnable)
    }
    func saveExpandedProviders(_ value: Set<String>) {
        defaults.set(Array(value).sorted(), forKey: keys.expandedProviders)
    }
    func saveExplicitlyEnabledMetrics(_ value: Set<String>) {
        defaults.set(Array(value).sorted(), forKey: keys.explicitlyEnabledMetrics)
    }
    func saveMenuBarStyle(_ value: MenuBarStyle) {
        defaults.set(value.rawValue, forKey: keys.menuBarStyle)
    }
    func saveHiddenMenuBarProviderIDs(_ value: Set<String>) {
        defaults.set(Array(value).sorted(), forKey: keys.hiddenMenuBarProviderIDs)
    }

    func saveSuppressCodexMenuBar(_ value: Bool) { defaults.set(value, forKey: keys.suppressCodexMenuBar) }
    func saveShowsMenuBarUsage(_ value: Bool) { defaults.set(value, forKey: keys.showsMenuBarUsage) }
    func saveShowsDisabledProviderUsage(_ value: Bool) {
        defaults.set(value, forKey: keys.showsDisabledProviderUsage)
    }

    // MARK: - Durable Checksummed Envelope & Rolling Backup Ring

    /// Persist a single Rust-checksummed envelope capturing the coherent layout state so any
    /// later corruption in an individual legacy UserDefaults key can recover intact.
    func saveDurableEnvelope(_ snapshot: DurableLayoutSnapshot) {
        do {
            let encoded = try CustomizationEngine.encodeEnvelope(payload: snapshot)
            defaults.set(encoded, forKey: keys.envelope)
        } catch {
            AppLog.warn(.config, "failed to encode durable layout envelope: \(error.localizedDescription)")
        }
    }

    /// Push a pre-reset / pre-import / pre-migration snapshot onto the bounded 3-slot backup ring.
    func recordBackupSnapshot(reason: LayoutBackupReason, snapshot: DurableLayoutSnapshot) {
        do {
            let envelopeData = try CustomizationEngine.encodeEnvelope(payload: snapshot)
            var ring = loadBackupRing()
            let stamp = ISO8601DateFormatter().string(from: Date())
            ring.append(BackupRingEntry(reason: reason, createdAt: stamp, envelopeData: envelopeData))
            if ring.count > Self.maxBackupSnapshots {
                ring.removeFirst(ring.count - Self.maxBackupSnapshots)
            }
            defaults.set(try JSONEncoder().encode(ring), forKey: keys.backupRing)
        } catch {
            AppLog.warn(.config, "failed to record layout backup snapshot (\(reason.rawValue)): \(error.localizedDescription)")
        }
    }

    /// Return the newest verified checksummed layout snapshot (current envelope first, then backup ring).
    func loadRecoverableSnapshot() -> DurableLayoutSnapshot? {
        if let envelopeData = defaults.data(forKey: keys.envelope),
           let recovered = decodeVerifiedEnvelope(envelopeData, label: keys.envelope) {
            return recovered
        }
        for entry in loadBackupRing().reversed() {
            if let recovered = decodeVerifiedEnvelope(entry.envelopeData, label: "\(keys.backupRing)(\(entry.reason.rawValue))") {
                AppLog.warn(.config, "recovered layout snapshot from rolling backup ring (\(entry.reason.rawValue))")
                return recovered
            }
        }
        return nil
    }

    func backupSnapshotCount() -> Int { loadBackupRing().count }

    private func loadBackupRing() -> [BackupRingEntry] {
        guard let data = defaults.data(forKey: keys.backupRing) else { return [] }
        do {
            return try JSONDecoder().decode([BackupRingEntry].self, from: data)
        } catch {
            AppLog.warn(.config, "layout backup ring failed to decode: \(error.localizedDescription)")
            return []
        }
    }

    private func decodeVerifiedEnvelope(_ data: Data, label: String) -> DurableLayoutSnapshot? {
        do {
            let result = try CustomizationEngine.decodeEnvelope(data, as: DurableLayoutSnapshot.self)
            if result.valid, let payload = result.payload {
                return payload
            }
            if let error = result.error {
                AppLog.error(.config, "durable layout envelope '\(label)' rejected [\(error.code)]: \(error.message)")
            }
            return nil
        } catch {
            AppLog.error(.config, "durable layout envelope '\(label)' decode failed: \(error.localizedDescription)")
            return nil
        }
    }

    private enum DecodeOutcome<T> {
        case absent
        case decoded(T)
        case quarantined
    }

    /// Copy the corrupt raw value to `<key>.quarantine` and remove the corrupt primary key so
    /// recovery is one-shot rather than re-quarantining on every subsequent launch.
    private func quarantineCorruptValue(forKey key: String) {
        guard let raw = defaults.object(forKey: key) else { return }
        let quarantineKey = "\(key).quarantine"
        defaults.set(raw, forKey: quarantineKey)
        defaults.removeObject(forKey: key)
    }

    private func loadEncoded<T: Codable>(
        _ type: T.Type,
        forKey key: String,
        recover: (DurableLayoutSnapshot) -> T?
    ) -> T? {
        switch decode(type, forKey: key) {
        case .absent:
            return nil
        case .decoded(let value):
            return value
        case .quarantined:
            if let snapshot = loadRecoverableSnapshot(), let recovered = recover(snapshot) {
                encode(recovered, forKey: key)
                return recovered
            }
            return nil
        }
    }

    private func loadBool(
        forKey key: String,
        default defaultValue: Bool,
        recover: (DurableLayoutSnapshot) -> Bool
    ) -> Bool {
        guard let raw = defaults.object(forKey: key) else { return defaultValue }
        if let value = raw as? Bool { return value }
        if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        quarantineCorruptValue(forKey: key)
        if let snapshot = loadRecoverableSnapshot() {
            let recovered = recover(snapshot)
            defaults.set(recovered, forKey: key)
            AppLog.error(.config, "saved layout '\(key)' had wrong type; quarantined corrupt value and recovered from verified envelope")
            return recovered
        }
        AppLog.error(.config, "saved layout '\(key)' had wrong type; quarantined corrupt value and fell back to default")
        return defaultValue
    }

    private func loadStringArray(
        forKey key: String,
        recover: (DurableLayoutSnapshot) -> [String]
    ) -> [String]? {
        if let values = defaults.stringArray(forKey: key) {
            return values
        }
        guard defaults.object(forKey: key) != nil else { return nil }
        quarantineCorruptValue(forKey: key)
        if let snapshot = loadRecoverableSnapshot() {
            let recovered = recover(snapshot)
            defaults.set(recovered, forKey: key)
            AppLog.error(.config, "saved layout '\(key)' had wrong type; quarantined corrupt value and recovered from verified envelope")
            return recovered
        }
        AppLog.error(.config, "saved layout '\(key)' had wrong type; quarantined corrupt value and fell back to default")
        return nil
    }

    /// Fail loudly: a swallowed encode would silently lose a layout change with no signal.
    private func encode<T: Encodable>(_ value: T, forKey key: String) {
        do {
            defaults.set(try JSONEncoder().encode(value), forKey: key)
        } catch {
            AppLog.warn(.config, "failed to persist layout '\(key)': \(error.localizedDescription)")
        }
    }

    /// Missing data is a normal first launch. Present-but-unreadable data is quarantined, removed,
    /// and logged before startup checks the verified envelope or falls back to defaults.
    private func decode<T: Decodable>(_ type: T.Type, forKey key: String) -> DecodeOutcome<T> {
        guard defaults.object(forKey: key) != nil else { return .absent }
        guard let data = defaults.data(forKey: key) else {
            quarantineCorruptValue(forKey: key)
            AppLog.error(.config, "saved layout '\(key)' is not Data; quarantined corrupt value")
            return .quarantined
        }
        do {
            return .decoded(try JSONDecoder().decode(type, from: data))
        } catch {
            quarantineCorruptValue(forKey: key)
            AppLog.error(.config, "saved layout '\(key)' failed to decode; quarantined corrupt value: \(error.localizedDescription)")
            return .quarantined
        }
    }

    private struct Keys {
        let placed: String
        let providerOrder: String
        let metricOrder: String
        let seededDefaults: String
        let seededAccountPins: String
        let seededAccountLayouts: String
        let seededDefaultPins: String
        let seededExpandOnEnable: String
        let pins: String
        let expandedMetrics: String
        let expandOnEnable: String
        let expandedProviders: String
        let explicitlyEnabledMetrics: String
        let menuBarStyle: String
        let hiddenMenuBarProviderIDs: String
        let suppressCodexMenuBar: String
        let showsMenuBarUsage: String
        let showsDisabledProviderUsage: String
        let legacyHiddenMenuBarIconProviderIDs: String
        let envelope: String
        let backupRing: String

        init(storageKey: String) {
            placed = storageKey
            providerOrder = "\(storageKey).providerOrder"
            metricOrder = "\(storageKey).metricOrderByProvider"
            seededDefaults = "\(storageKey).seededDefaults"
            seededAccountPins = "\(storageKey).seededAccountPins"
            seededAccountLayouts = "\(storageKey).seededAccountLayouts"
            seededDefaultPins = "\(storageKey).seededDefaultPins"
            seededExpandOnEnable = "\(storageKey).seededExpandOnEnable"
            pins = "\(storageKey).menuBarPins"
            expandedMetrics = "\(storageKey).expandedMetrics"
            expandOnEnable = "\(storageKey).expandOnEnable"
            expandedProviders = "\(storageKey).expandedProviders"
            explicitlyEnabledMetrics = "\(storageKey).explicitlyEnabledMetrics"
            menuBarStyle = "\(storageKey).menuBarStyle"
            hiddenMenuBarProviderIDs = "\(storageKey).hiddenMenuBarProviderIDs"
            suppressCodexMenuBar = "\(storageKey).suppressCodexMenuBar"
            showsMenuBarUsage = "\(storageKey).showsMenuBarUsage"
            showsDisabledProviderUsage = "\(storageKey).showsDisabledProviderUsage"
            legacyHiddenMenuBarIconProviderIDs = "\(storageKey).hiddenMenuBarIconProviderIDs"
            envelope = "\(storageKey).envelope.v1"
            backupRing = "\(storageKey).backupRing.v1"
        }
    }
}
