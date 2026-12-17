import Foundation

// AppKit and SwiftUI both receive resolved strings from the same resource bundle.
enum L10n {
    static let supportedLanguages = ["en", "zh-Hans", "zh-Hant"]

    static func language(for preferences: [String]) -> String {
        Bundle.preferredLocalizations(from: supportedLanguages, forPreferences: preferences).first ?? "en"
    }

    static let language = language(for: Locale.preferredLanguages)
    private static let bundle = Bundle(path: Bundle.module.path(forResource: language, ofType: "lproj")!)!

    static func text(_ key: String, _ arguments: String...) -> String {
        let format = bundle.localizedString(forKey: key, value: nil, table: nil)
        guard !arguments.isEmpty else { return format }
        return String(format: format, locale: Locale(identifier: language), arguments: arguments)
    }
}
