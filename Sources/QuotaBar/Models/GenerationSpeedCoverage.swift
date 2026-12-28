import Foundation

extension GenerationSpeedReport {
    struct Section: Identifiable {
        enum ID: Hashable {
            case standard(GenerationSpeedSource)
            case provider(String)
            case custom(String)
        }

        let id: ID
        let title: String
        let reading: GenerationSpeedReading?
        var linkedProvider: Provider? = nil

        var dashboardProviderID: String? {
            linkedProvider.map { ProviderAccountID.family(of: $0.id) }
        }
    }

    /// The provider family is the join key for native timing and CLI receipts on both the app and CLI.
    struct Coverage {
        let provider: Provider
        let id: String
        let source: GenerationSpeedSource?
        let native: GenerationSpeedReading?
        let receipts: CustomProvider?

        init(provider: Provider, report: GenerationSpeedReport) {
            let family = ProviderAccountID.family(of: provider.id)
            self.provider = provider
            id = family
            source = GenerationSpeedSource(dashboardProviderID: family)
            native = source.map { report[$0] }
            receipts = report.customProviders.first { $0.provider.id == family }
        }

        var sections: [Section] {
            let title = source?.rawValue ?? provider.displayName
            let hasNativeResult = native.map { $0.hasAnySamples || $0.issue == .unavailable } ?? false
            var sections: [Section] = []
            if let receipts, !hasNativeResult || receipts.reading.hasAnySamples {
                // These records may describe the same replies as the native reader. Keep each
                // measurement independent when both exist so neither inflates the other's totals.
                sections.append(Section(
                    id: .custom(id), title: hasNativeResult ? "\(title) Receipts" : title,
                    reading: receipts.reading, linkedProvider: provider
                ))
            }
            if hasNativeResult || sections.isEmpty {
                var reading = native ?? GenerationSpeedReading()
                if native == nil { reading.issue = .unsupported }
                sections.insert(Section(
                    id: source.map(Section.ID.standard) ?? .provider(id),
                    title: title, reading: reading, linkedProvider: provider
                ), at: 0)
            }
            return sections
        }
    }

    static func sections(for report: Self?) -> [Section] {
        let standard = GenerationSpeedSource.allCases.map {
            Section(id: .standard($0), title: $0.rawValue, reading: report?[$0])
        }
        return standard + (report?.customProviders.map(standaloneSection) ?? [])
    }

    /// Pi is a standalone local tool. It has no dashboard provider ID to enable.
    static func enabledSourceKeys(for enabledProviderIDs: Set<String>, includePi: Bool) -> [String] {
        let enabledFamilies = Set(enabledProviderIDs.map(ProviderAccountID.family(of:)))
        return GenerationSpeedSource.allCases.compactMap { source in
            if let id = source.dashboardProviderID {
                return enabledFamilies.contains(id) ? source.scanKey : nil
            }
            return includePi ? source.scanKey : nil
        }
    }

    /// Provider cards follow the dashboard order, grouped by family. Standalone sources follow
    /// the cards. Receipts for a disabled dashboard provider stay off the screen.
    static func visibleSections(
        for report: Self?,
        providers: [Provider],
        enabledProviderIDs: Set<String>
    ) -> [Section] {
        guard let report else { return [] }
        let registered = Set(providers.map { ProviderAccountID.family(of: $0.id) })
        var seen: Set<String> = []
        var sections = providers.flatMap { provider -> [Section] in
            guard enabledProviderIDs.contains(provider.id),
                  seen.insert(ProviderAccountID.family(of: provider.id)).inserted else { return [] }
            return Coverage(provider: provider, report: report).sections
        }
        if report.pi.hasAnySamples || report.pi.issue != nil {
            sections.append(Section(id: .standard(.pi), title: "Pi", reading: report.pi))
        }
        sections += report.customProviders
            .filter { !registered.contains($0.provider.id) }
            .map(standaloneSection)
        return sections
    }

    private static func standaloneSection(_ provider: CustomProvider) -> Section {
        Section(id: .custom(provider.provider.id), title: provider.provider.name, reading: provider.reading)
    }
}
