import Foundation

struct ApplicationCatalog: Decodable, Sendable {
    struct Profile: Decodable, Sendable {
        let purposes: [String]
        let localizations: [String: Localization]
    }

    struct Localization: Decodable, Sendable {
        let description: String
        let aliases: [String]
        let capabilities: [String]
    }

    let purposes: [String: [String: [String]]]
    let applications: [String: Profile]

    static let bundled: ApplicationCatalog = {
        do {
            guard let url = Bundle.module.url(forResource: "ApplicationCatalog", withExtension: "json") else {
                throw CocoaError(.fileNoSuchFile)
            }
            return try JSONDecoder().decode(ApplicationCatalog.self, from: Data(contentsOf: url))
        } catch {
            // A damaged resource must not disable name-based application search.
            NSLog("LessFinder: Unable to load application catalog: %@", error.localizedDescription)
            return ApplicationCatalog(purposes: [:], applications: [:])
        }
    }()

    func searchTerms(for bundleID: String?) -> [String] {
        guard let bundleID, let profile = applications[bundleID] else { return [] }
        // Each description stays separate and uses Rust's contiguous keyword matcher,
        // never the name matcher's character-skipping rules.
        let localizedTerms = profile.localizations.values.flatMap { $0.aliases + $0.capabilities + [$0.description] }
        let purposeTerms = profile.purposes.flatMap { purposes[$0]?.values.flatMap { $0 } ?? [] }
        // Search across languages; keep the localized source intact for presentation.
        return Array(Set(localizedTerms + purposeTerms)).sorted()
    }
}
