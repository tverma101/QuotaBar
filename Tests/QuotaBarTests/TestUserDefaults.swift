import Foundation
import XCTest

/// Real UserDefaults persistence without creating random domains in ~/Library/Preferences.
final class TestUserDefaults: UserDefaults, @unchecked Sendable {
    private final class Sandbox {
        let directory: URL
        let suiteName: String

        init(label: String) {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("quotabar-test-defaults-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            } catch {
                fatalError("Could not create UserDefaults fixture (\(label)): \(error)")
            }
            // macOS treats an absolute suite name as the path to its plist, minus the extension.
            suiteName = directory.appendingPathComponent("preferences").path
        }

        deinit {
            let defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
            _ = defaults.synchronize()
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                XCTFail("Could not remove UserDefaults fixture at \(directory.path): \(error)")
            }
        }
    }

    private let sandbox: Sandbox

    var suiteName: String { sandbox.suiteName }

    convenience init(_ label: String = #function) {
        self.init(sandbox: Sandbox(label: label))
    }

    private init(sandbox: Sandbox) {
        self.sandbox = sandbox
        super.init(suiteName: sandbox.suiteName)!
    }

    func reopen() -> TestUserDefaults {
        TestUserDefaults(sandbox: sandbox)
    }
}
