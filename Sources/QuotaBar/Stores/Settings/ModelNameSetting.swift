import Foundation
import OSLog

/// Private, local presentation preferences. Neither the provider's model key nor
/// the raw usage is rewritten. Requested and served models are different keys.
enum ModelNameSetting {
    static let key = "quotabar.localModelNames"
    static let maxLength = 80

    struct Entry: Codable, Equatable {
        let source: String
        let model: String
        let name: String
    }

    static func entries(_ data: Data) throws -> [Entry] {
        data.isEmpty ? [] : try JSONDecoder().decode([Entry].self, from: data)
    }

    static func read(_ data: Data, source: String) -> [String: String] {
        do {
            return try entries(data).reduce(into: [:]) { result, entry in
                if entry.source == source { result[entry.model] = entry.name }
            }
        } catch {
            Logger(subsystem: "QuotaBar", category: "Settings").error("Could not read local model names. Keeping the saved data.")
            return [:]
        }
    }

    static func valid(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= maxLength && trimmed.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func updating(_ data: Data, source: String, model: String, name: String?) throws -> Data {
        var entries = try entries(data)
        entries.removeAll { $0.source == source && $0.model == model }
        if let name {
            guard valid(name), !source.isEmpty, !model.isEmpty else { throw CocoaError(.validationMissingMandatoryProperty) }
            entries.append(Entry(source: source, model: model, name: name.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return try JSONEncoder().encode(entries)
    }
}

extension GenerationSpeedReport.Section.ID {
    var modelNameSource: String {
        switch self {
        case .standard(let source): source.dashboardProviderID ?? source.scanKey
        case .provider(let id): id
        case .custom(let id): "custom/" + id
        }
    }
}
