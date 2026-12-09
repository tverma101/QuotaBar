// swift-tools-version: 6.2
import Foundation
import PackageDescription

let environment = ProcessInfo.processInfo.environment
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let localFreebuff = environment["QUOTABAR_LOCAL_FREEBUFF"] == "1"
let localOverrides = "LocalOverrides"
let localFreebuffSource = "Sources/QuotaBar/\(localOverrides)/FreebuffLocalSessionTransport.swift"

func manifestError(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

if localFreebuff {
    guard environment["RELEASE"] != "1" else {
        manifestError("QUOTABAR_LOCAL_FREEBUFF=1 cannot be combined with RELEASE=1")
    }
    guard FileManager.default.fileExists(atPath: packageRoot.appendingPathComponent(localFreebuffSource).path) else {
        manifestError("Missing local Freebuff source at \(localFreebuffSource)")
    }
}

let excludedLocalOverrides = localFreebuff ? [] : [localOverrides]
let quotaBarSwiftSettings: [SwiftSetting] = [.swiftLanguageMode(.v6)]
    + (localFreebuff ? [.define("QUOTABAR_LOCAL_FREEBUFF")] : [])

// Absolute path to the Rust static library directory, so the CQuotabarCore clang target can
// link the archive produced by script/build_rust_core.sh regardless of the checkout location.
let privateGoogleEngine = environment["QUOTABAR_GOOGLE_PRIVATE_ACCESS"] == "1"
    && environment["RELEASE"] != "1"
let rustTargetDirectory = privateGoogleEngine ? "target/private-google" : "target"
let rustCoreReleaseLibrary = packageRoot
    .appendingPathComponent("Rust/quotabar-core/\(rustTargetDirectory)/release")
    .path

let package = Package(
    name: "QuotaBar",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        // The CLI keeps a `-cli` suffix: a bare `quotabar` would collide with the `QuotaBar`
        // library target's build output on case-insensitive filesystems (APFS default).
        .executable(name: "QuotaBar", targets: ["QuotaBarApp"]),
        .executable(name: "quotabar-cli", targets: ["QuotaBarCLI"])
    ],
    dependencies: [
        // The de-facto standard recorder + global hotkey for Mac apps (System Settings-style field).
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", from: "3.0.1"),
        // Anonymous usage analytics transport. Crash autocapture stays disabled.
        .package(url: "https://github.com/PostHog/posthog-ios.git", from: "4.0.11")
    ],
    targets: [
        .target(
            name: "CQuotabarCore",
            path: "Sources/CQuotabarCore",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("quotabar_core"),
                // System libraries the Rust engine needs (`cargo rustc -- --print native-static-libs`):
                // TLS and certificate trust, the system proxy settings, and iconv.
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreFoundation"),
                .linkedLibrary("iconv"),
                // The Rust static library is produced by script/build_rust_core.sh (run
                // automatically by build_and_run.sh, ci.yml and script/test_suites.sh).
                .unsafeFlags(["-L", rustCoreReleaseLibrary])
            ]
        ),
        .target(
            name: "QuotaBar",
            dependencies: [
                "CQuotabarCore",
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
                .product(name: "PostHog", package: "posthog-ios")
            ],
            path: "Sources/QuotaBar",
            exclude: excludedLocalOverrides,
            resources: [
                .copy("Resources/ProviderIcons"),
                .copy("Resources/pricing_supplement.json"),
                .copy("Resources/pricing_litellm_snapshot.json"),
                .copy("Resources/pricing_models_dev_snapshot.json")
            ],
            swiftSettings: quotaBarSwiftSettings
        ),
        .executableTarget(
            name: "QuotaBarApp",
            dependencies: ["QuotaBar"],
            path: "Sources/QuotaBarApp",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "QuotaBarCLI",
            dependencies: ["QuotaBar"],
            path: "Sources/QuotaBarCLI",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "QuotaBarTests",
            dependencies: ["QuotaBar"],
            path: "Tests/QuotaBarTests",
            exclude: excludedLocalOverrides,
            swiftSettings: quotaBarSwiftSettings
        ),
        .testTarget(
            name: "QuotaBarCLITests",
            dependencies: ["QuotaBarCLI"],
            path: "Tests/QuotaBarCLITests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
