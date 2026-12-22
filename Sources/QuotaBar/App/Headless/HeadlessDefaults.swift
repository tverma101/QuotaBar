import Foundation
import ObjectiveC
import os

/// The app's saved settings, copied into memory. Reads see the user's real choices; writes stay in this
/// process and disappear with it.
final class HeadlessDefaults: UserDefaults, @unchecked Sendable {
    private let values: OSAllocatedUnfairLock<[String: Any]>

    init(copying settings: [String: Any]) {
        values = OSAllocatedUnfairLock(uncheckedState: settings)
        // Nothing is ever saved under this name; it keeps `super` away from the process's own domain.
        super.init(suiteName: "com.quotabar.headless-panel")!
    }

    /// The settings `domain` has saved, read without opening it for writing.
    static func saved(in domain: String) -> [String: Any] {
        UserDefaults().persistentDomain(forName: domain) ?? [:]
    }

    /// Makes `UserDefaults.standard` return these settings, for `@AppStorage` and every store default.
    /// Only the headless process calls this, before anything reads a setting.
    func installAsStandard() {
        guard let method = class_getClassMethod(UserDefaults.self, #selector(getter: UserDefaults.standard)) else {
            fatalError("UserDefaults no longer exposes its shared instance")
        }
        let shared: @convention(block) (AnyObject) -> UserDefaults = { _ in self }
        method_setImplementation(method, imp_implementationWithBlock(shared))
    }

    override func object(forKey defaultName: String) -> Any? {
        values.withLockUnchecked { $0[defaultName] } ?? super.object(forKey: defaultName)
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        willChangeValue(forKey: defaultName)
        values.withLockUnchecked { $0[defaultName] = value }
        didChangeValue(forKey: defaultName)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override func removeObject(forKey defaultName: String) { set(nil, forKey: defaultName) }
    override func set(_ value: Int, forKey defaultName: String) { set(value as NSNumber, forKey: defaultName) }
    override func set(_ value: Float, forKey defaultName: String) { set(value as NSNumber, forKey: defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { set(value as NSNumber, forKey: defaultName) }
    override func set(_ value: Bool, forKey defaultName: String) { set(value as NSNumber, forKey: defaultName) }
    override func dictionaryRepresentation() -> [String: Any] { values.withLockUnchecked { $0 } }
    override func persistentDomain(forName domainName: String) -> [String: Any]? { dictionaryRepresentation() }
    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {}
    override func removePersistentDomain(forName domainName: String) {}
    override func synchronize() -> Bool { true }
}
