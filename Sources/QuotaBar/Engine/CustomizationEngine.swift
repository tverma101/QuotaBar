import Foundation

/// Thin synchronous Swift bridge to `quotabar_engine::customization` over `CQuotabarCore`.
/// All calls are pure, deterministic, and shared with Windows (`quotabar-core` / Tauri).
enum CustomizationEngine {
    // MARK: - Catalog

    struct CatalogReply: Decodable, Sendable {
        let catalog: Catalog
        let catalogChecksum: String
    }

    struct Catalog: Decodable, Sendable {
        let schemaVersion: Int
        let maxPinsPerProvider: Int
        let defaults: Defaults
        let retired: Retired
    }

    struct Defaults: Decodable, Sendable {
        let enabledProviderIDs: [String]
        let providerOrderHead: [String]
        let metricIDs: [String]
        let migrationBaselineMetricIDs: [String]
        let pinnedMetricIDs: [String]
        let migrationBaselinePinnedMetricIDs: [String]
        let expandedMetricIDs: [String]
    }

    struct Retired: Decodable, Sendable {
        let metricIDs: [String]
        let providerIDs: [String]
        let providerAliases: [String: String]
    }

    private static let cachedCatalog: Catalog? = {
        do {
            return try RustEngine.callSync(
                method: "customizationCatalog",
                params: EmptyParams(),
                as: CatalogReply.self
            ).catalog
        } catch {
            AppLog.error(.config, "failed to load Rust customization catalog: \(error.localizedDescription)")
            return nil
        }
    }()

    static var catalog: Catalog? { cachedCatalog }

    static var retiredDescriptorIDs: Set<String> {
        if let ids = cachedCatalog?.retired.metricIDs {
            return Set(ids)
        }
        return ["zai.zcodeTokens", "antigravity.geminiFlash"]
    }

    // MARK: - Ordering & Merge

    static func mergePreservedIDs(ordered: [String], previous: [String]) -> [String] {
        struct Params: Encodable {
            let ordered: [String]
            let previous: [String]
        }
        do {
            return try RustEngine.callSync(
                method: "customizationMergePreservedIDs",
                params: Params(ordered: ordered, previous: previous),
                as: [String].self
            )
        } catch {
            AppLog.warn(.config, "customizationMergePreservedIDs bridge fallback: \(error.localizedDescription)")
            return fallbackMergePreservedIDs(ordered: ordered, previous: previous)
        }
    }

    static func reorderSubset(fullOrder: [String], reorderedSubset: [String]) -> [String] {
        struct Params: Encodable {
            let fullOrder: [String]
            let reorderedSubset: [String]
        }
        do {
            return try RustEngine.callSync(
                method: "customizationReorderSubset",
                params: Params(fullOrder: fullOrder, reorderedSubset: reorderedSubset),
                as: [String].self
            )
        } catch {
            AppLog.warn(.config, "customizationReorderSubset bridge fallback: \(error.localizedDescription)")
            return fallbackReorderSubset(fullOrder: fullOrder, reorderedSubset: reorderedSubset)
        }
    }

    // MARK: - Identity Migration

    enum TransitionKind: String, Codable, Sendable {
        case move
        case copyFamilyToAccount
    }

    struct IdentityTransition: Codable, Sendable, Equatable {
        let from: String
        let to: String
        let kind: TransitionKind
    }

    struct SeededMarkersDTO: Codable, Sendable, Equatable {
        var defaults: [String] = []
        var accountPins: [String] = []
        var accountLayouts: [String] = []
        var defaultPins: [String] = []
        var expandOnEnable: [String] = []
    }

    struct StateDTO: Codable, Sendable, Equatable {
        var visibleMetricIds: [String] = []
        var providerOrder: [String] = []
        var metricOrderByProvider: [String: [String]] = [:]
        var pinnedMetricIds: [String] = []
        var onDemandMetricIds: [String] = []
        var onDemandOverrides: [String: Bool] = [:]
        var expandOnEnableIds: [String] = []
        var expandedProviderIds: [String] = []
        var explicitlyEnabledMetricIds: [String] = []
        var hiddenMenuBarProviderIds: [String] = []
        var suppressCodexMenuBar: Bool = false
        var disabledProviderIds: [String] = []
        var trayFocusProviderId: String? = nil
        var costFocusedProviderIds: [String] = []
        var excludedRetainedHistoryIds: [String] = []
        var snoozeExcludedProviderIds: [String] = []
        var seededMarkers: SeededMarkersDTO = SeededMarkersDTO()
    }

    struct IdentityMigrationRequest: Encodable, Sendable {
        let state: StateDTO
        let transitions: [IdentityTransition]
        let metricSeparator: String
        let maxPinsPerProvider: Int
    }

    struct IdentityMigrationResult: Decodable, Sendable {
        let state: StateDTO
        let changed: Bool
        let migratedIds: [String]
    }

    static func migrateIdentities(
        state: StateDTO,
        transitions: [IdentityTransition],
        maxPinsPerProvider: Int = 2
    ) throws -> IdentityMigrationResult {
        try RustEngine.callSync(
            method: "customizationMigrateIdentities",
            params: IdentityMigrationRequest(
                state: state,
                transitions: transitions,
                metricSeparator: "dot",
                maxPinsPerProvider: maxPinsPerProvider
            ),
            as: IdentityMigrationResult.self
        )
    }

    // MARK: - Durable Checksummed Envelope

    struct Envelope<Payload: Codable & Sendable>: Codable, Sendable {
        let schemaVersion: Int
        let kind: String
        let appVersion: String
        let updatedAt: String
        let payload: Payload
        let checksumSha256: String
    }

    struct EnvelopeError: Decodable, Sendable {
        let code: String
        let message: String
    }

    struct EnvelopeDecodeResult<Payload: Decodable & Sendable>: Decodable, Sendable {
        let valid: Bool
        let schemaVersion: Int?
        let payload: Payload?
        let error: EnvelopeError?
    }

    private struct EnvelopeEncodeRequest<Payload: Encodable>: Encodable {
        let payload: Payload
        let appVersion: String
        let updatedAt: String
        let metadata: [String: String]
    }

    private struct EnvelopeDecodeRequest: Encodable {
        let raw: String
    }

    static func encodeEnvelope<Payload: Codable & Sendable>(
        payload: Payload,
        appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0",
        updatedAt: Date = Date()
    ) throws -> Data {
        let formatter = ISO8601DateFormatter()
        let envelope = try RustEngine.callSync(
            method: "customizationEnvelopeEncode",
            params: EnvelopeEncodeRequest(
                payload: payload,
                appVersion: appVersion,
                updatedAt: formatter.string(from: updatedAt),
                metadata: ["platform": "macos"]
            ),
            as: Envelope<Payload>.self
        )
        return try JSONEncoder().encode(envelope)
    }

    static func decodeEnvelope<Payload: Decodable & Sendable>(
        _ data: Data,
        as _: Payload.Type
    ) throws -> EnvelopeDecodeResult<Payload> {
        guard let text = String(data: data, encoding: .utf8) else {
            return EnvelopeDecodeResult(
                valid: false,
                schemaVersion: nil,
                payload: nil,
                error: EnvelopeError(code: "malformed", message: "Envelope bytes are not valid UTF-8.")
            )
        }
        return try RustEngine.callSync(
            method: "customizationEnvelopeDecode",
            params: EnvelopeDecodeRequest(raw: text),
            as: EnvelopeDecodeResult<Payload>.self
        )
    }

    // MARK: - Raw JSON-RPC for Golden Fixture Verification

    /// Execute any `customization*` RPC method directly over `CQuotabarCore` and return the raw
    /// `ok` JSON bytes or throw the engine error string.
    static func callRaw(method: String, paramsJSON: Data) throws -> Data {
        guard let methodJSON = try? JSONEncoder().encode(method),
              let methodText = String(data: methodJSON, encoding: .utf8),
              let paramsText = String(data: paramsJSON, encoding: .utf8)
        else {
            throw RustEngine.EngineError.failed("failed to assemble raw RPC request")
        }
        let envelope = Data("{\"method\":\(methodText),\"params\":\(paramsText)}".utf8)
        let reply = try RustEngine.callSyncRaw(envelope).get()
        guard let obj = try JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let ok = obj["ok"]
        else {
            throw RustEngine.EngineError.failed("missing 'ok' field in engine reply")
        }
        return try JSONSerialization.data(withJSONObject: ok, options: [.sortedKeys, .fragmentsAllowed])
    }

    // MARK: - Local Fallbacks (only reached if FFI unexpectedly fails)

    private struct EmptyParams: Encodable {}

    private static func fallbackMergePreservedIDs(ordered: [String], previous: [String]) -> [String] {
        let orderedSet = Set(ordered)
        var result: [String] = []
        var emitted = Set<String>()
        var idx = ordered.startIndex
        for id in previous {
            if orderedSet.contains(id) {
                guard !emitted.contains(id) else { continue }
                while idx < ordered.endIndex {
                    let next = ordered[idx]
                    idx = ordered.index(after: idx)
                    if emitted.insert(next).inserted { result.append(next) }
                    if next == id { break }
                }
            } else if emitted.insert(id).inserted {
                result.append(id)
            }
        }
        while idx < ordered.endIndex {
            let next = ordered[idx]
            idx = ordered.index(after: idx)
            if emitted.insert(next).inserted { result.append(next) }
        }
        return result
    }

    private static func fallbackReorderSubset(fullOrder: [String], reorderedSubset: [String]) -> [String] {
        var deduped: [String] = []
        var subsetSet = Set<String>()
        for id in reorderedSubset where subsetSet.insert(id).inserted {
            deduped.append(id)
        }
        var result: [String] = []
        var emitted = Set<String>()
        var idx = 0
        for id in fullOrder {
            if subsetSet.contains(id) {
                if idx < deduped.count {
                    let next = deduped[idx]
                    idx += 1
                    if emitted.insert(next).inserted { result.append(next) }
                }
            } else if emitted.insert(id).inserted {
                result.append(id)
            }
        }
        while idx < deduped.count {
            let next = deduped[idx]
            idx += 1
            if emitted.insert(next).inserted { result.append(next) }
        }
        return result
    }
}
