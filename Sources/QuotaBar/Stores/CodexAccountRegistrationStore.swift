import Foundation
import Observation

/// Persists the additional Codex homes that the user explicitly registered in QuotaBar.
///
/// The store contains paths only. Authentication remains owned by the Codex CLI and its `auth.json`
/// file, so QuotaBar never handles a password, token, or browser callback. Homes created by the
/// built-in sign-in flow are registered only after Codex reports identifiable account metadata;
/// homes authenticated outside QuotaBar can be registered explicitly from Settings.
@MainActor
@Observable
final class CodexAccountRegistrationStore {
    static let storageKey = "openusage.codexRegisteredHomes.v1"

    private let defaults: UserDefaults
    private let storage: ProviderCacheStorage
    private let homeDirectory: URL
    private(set) var registeredHomes: [String]

    init(
        defaults: UserDefaults = .standard,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        preNormalizedHomes: [String]? = nil,
        storageFile: URL? = nil
    ) {
        self.defaults = defaults
        let defaultDomain = defaults === UserDefaults.standard ? Bundle.main.bundleIdentifier : nil
        let storage = ProviderCacheStorage(
            defaults: defaults, key: Self.storageKey, file: storageFile ?? defaultDomain.flatMap(Self.file(for:))
        )
        self.storage = storage
        self.homeDirectory = homeDirectory
        if let preNormalizedHomes {
            self.registeredHomes = preNormalizedHomes
        } else {
            self.registeredHomes = Self.normalizedUniqueHomes(
                Self.savedHomes(defaults: defaults, file: storage.file), homeDirectory: homeDirectory
            )
        }
    }

    static func file(for domain: String) -> URL? {
        ProviderCacheStorage.file(for: domain, named: "codex-registered-homes")
    }

    static func savedHomes(defaults: UserDefaults, file: URL?) -> [String] {
        do {
            return try readHomes(defaults: defaults, file: file)
        } catch {
            AppLog.error(.config, "could not read Codex registrations: \(error.localizedDescription)")
            return []
        }
    }

    static func readHomes(defaults: UserDefaults, file: URL?) throws -> [String] {
        let storage = ProviderCacheStorage(defaults: defaults, key: storageKey, file: file)
        if let data = try storage.read() {
            return try JSONDecoder().decode([String].self, from: data)
        }
        return defaults.stringArray(forKey: storageKey) ?? []
    }

    /// Add one explicit Codex home. Returns `false` when the path is empty or already registered.
    @discardableResult
    func register(home: String) -> Bool {
        guard let normalized = Self.normalizedHome(home, homeDirectory: homeDirectory) else { return false }
        return (try? register(normalizedAbsoluteHome: normalized)) == true
    }

    /// Persist a path that has already been canonicalized off the MainActor. This avoids repeating
    /// the filesystem-backed symlink lookup after an account identity read returns to Settings.
    @discardableResult
    func register(normalizedAbsoluteHome home: String) throws -> Bool {
        guard home.hasPrefix("/"), try updateHomes({ homes in
            guard !homes.contains(home) else { return false }
            homes.append(home)
            return true
        }) else { return false }
        AppLog.info(.config, "registered Codex home (\(displayPath(home)))")
        return true
    }

    /// Remove the QuotaBar registration only. The Codex home and its credentials remain untouched.
    @discardableResult
    func remove(home: String) throws -> Bool {
        guard let normalized = Self.normalizedHome(home, homeDirectory: homeDirectory),
              try updateHomes({ homes in
                  guard let index = homes.firstIndex(of: normalized) else { return false }
                  homes.remove(at: index)
                  return true
              })
        else { return false }
        AppLog.info(.config, "unregistered Codex home (\(displayPath(normalized)))")
        return true
    }

    /// Reset removes QuotaBar's path registrations without deleting any Codex data.
    func reset() {
        let didReset = try? updateHomes { homes in
            guard !homes.isEmpty else { return false }
            homes.removeAll()
            return true
        }
        guard didReset == true else { return }
        AppLog.info(.config, "cleared registered Codex homes")
    }

    /// One canonical spelling used by both persisted registrations and environment configuration.
    /// Existing symlinks resolve to their real directory so `/path`, `/path/`, and a symlink to the
    /// same home cannot register duplicate sources. Nonexistent paths stay absolute and standardized;
    /// this is important for a newly-created home before its first login.
    nonisolated static func normalizedHome(_ raw: String, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded: String
        if trimmed == "~" {
            expanded = homeDirectory.path
        } else if trimmed.hasPrefix("~/") {
            expanded = homeDirectory.path + String(trimmed.dropFirst())
        } else {
            expanded = trimmed
        }

        guard expanded.hasPrefix("/") else {
            return expanded.trimmingTrailingSlashes.nilIfEmpty
        }
        return URL(fileURLWithPath: expanded)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
            .trimmingTrailingSlashes
            .nilIfEmpty
    }

    private static func normalizedUniqueHomes(_ homes: [String], homeDirectory: URL) -> [String] {
        var seen = Set<String>()
        return homes.compactMap { normalizedHome($0, homeDirectory: homeDirectory) }
            .filter { seen.insert($0).inserted }
    }

    private func updateHomes(_ body: (inout [String]) -> Bool) throws -> Bool {
        func update() throws -> Bool {
            var current = Self.normalizedUniqueHomes(
                try Self.readHomes(defaults: defaults, file: storage.file), homeDirectory: homeDirectory
            )
            guard body(&current) else {
                registeredHomes = current
                return false
            }
            if storage.file == nil {
                defaults.set(current, forKey: Self.storageKey)
            } else {
                try storage.write(JSONEncoder().encode(current))
            }
            registeredHomes = current
            return true
        }

        do {
            if storage.file == nil { return try update() }
            var result: Result<Bool, any Error>?
            guard PersistentStoreLock.withLock({ result = Result { try update() } }), let result else {
                throw CocoaError(.fileLocking)
            }
            return try result.get()
        } catch {
            AppLog.error(.config, "could not update Codex registrations: \(error.localizedDescription)")
            throw error
        }
    }

    private func displayPath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}
