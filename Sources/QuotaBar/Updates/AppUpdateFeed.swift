import CryptoKit
import Foundation

/// The public build's update settings, written into Info.plist by `script/build_and_run.sh` only when it
/// builds a public update. Source and owner builds carry no key, so they never replace themselves.
struct AppUpdateChannel: Sendable, Equatable {
    static let publicKeyInfoKey = "QuotaBarUpdatePublicKey"
    static let feedURL = URL(string: "https://raw.githubusercontent.com/tverma101/QuotaBar/update-feed/macos/latest.json")!

    let publicKey: P256.Signing.PublicKey
    let currentVersion: AppUpdateVersion

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.publicKey.rawRepresentation == rhs.publicKey.rawRepresentation && lhs.currentVersion == rhs.currentVersion
    }

    /// Nil when this build has no update key. A key that is present but unusable is a packaging fault.
    init?(infoDictionary: [String: Any]?) {
        guard let encoded = infoDictionary?[Self.publicKeyInfoKey] as? String, !encoded.isEmpty else { return nil }
        guard let der = Data(base64Encoded: encoded),
              let key = try? P256.Signing.PublicKey(derRepresentation: der),
              let version = (infoDictionary?["CFBundleShortVersionString"] as? String).flatMap(AppUpdateVersion.init)
        else {
            AppLog.error(.lifecycle, "This build's update key or version is invalid; updates are off")
            return nil
        }
        publicKey = key
        currentVersion = version
    }
}

/// `1.2.3` or `1.2.3-beta.4`. A release outranks its betas.
struct AppUpdateVersion: Comparable, Sendable, CustomStringConvertible {
    let description: String
    private let parts: [Int]

    init?(_ text: String) {
        guard let match = text.wholeMatch(of: /(\d+)\.(\d+)\.(\d+)(?:-beta\.(\d+))?/),
              let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3)
        else { return nil }
        var beta = Int.max
        if let text = match.4 {
            guard let number = Int(text) else { return nil }
            beta = number
        }
        description = text
        parts = [major, minor, patch, beta]
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.parts == rhs.parts }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}

/// `macos/latest.json` on the `update-feed` branch.
struct AppUpdateFeed: Decodable, Sendable, Equatable {
    let version: String
    let url: URL
    let signature: String
    let minimumSystemVersion: String

    enum CodingKeys: String, CodingKey {
        case version, url, signature
        case minimumSystemVersion = "minimum_system_version"
    }

    /// Updates come only from QuotaBar's own repository.
    var comesFromQuotaBar: Bool {
        guard url.scheme == "https", url.user == nil, url.port == nil, !url.pathComponents.contains("..") else { return false }
        return switch url.host() {
        case "raw.githubusercontent.com": url.path().hasPrefix("/tverma101/QuotaBar/")
        case "github.com": url.path().hasPrefix("/tverma101/QuotaBar/releases/download/")
        default: false
        }
    }

    func supports(_ system: OperatingSystemVersion) -> Bool {
        let wanted = minimumSystemVersion.split(separator: ".").map { Int($0) ?? .max }
        let running = [system.majorVersion, system.minorVersion, system.patchVersion]
        return !running.lexicographicallyPrecedes(wanted)
    }
}

enum AppUpdateError: Error, LocalizedError, Equatable {
    case feedUnavailable(Int)
    case untrustedLocation
    case downloadFailed(Int)
    case badSignature
    case badArchive(String)
    case notWritable
    case couldNotReplace(String)

    var errorDescription: String? {
        switch self {
        case .feedUnavailable, .downloadFailed: "Couldn't download the update. QuotaBar will try again later."
        case .untrustedLocation, .badSignature, .badArchive: "The update could not be verified, so it was not installed."
        case .notWritable: "QuotaBar can't replace itself in this folder. Move it to Applications, or run the install command again."
        case .couldNotReplace: "Couldn't install the update. Your current version is unchanged."
        }
    }

    /// The log gets the detail the friendly message leaves out.
    var logDetail: String {
        switch self {
        case .feedUnavailable(let status): "feed returned HTTP \(status)"
        case .untrustedLocation: "feed points outside QuotaBar's repository"
        case .downloadFailed(let status): "archive returned HTTP \(status)"
        case .badSignature: "archive signature did not verify"
        case .badArchive(let detail): "archive rejected: \(detail)"
        case .notWritable: "the app's folder is not writable"
        case .couldNotReplace(let detail): "replacement failed: \(detail)"
        }
    }
}
