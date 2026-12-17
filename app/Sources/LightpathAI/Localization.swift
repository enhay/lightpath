import Foundation

enum AIStatusKey: String {
    case followUpTitle, followUpPlaceholder, placeholder, exit, empty
    case metadataDisclosure, contentDisclosure
    case idle, edited, addClue, submitClue, cluesChanged
    case understanding, revised, more, newClues, searching, searchingMore, evaluating, evaluatingMore, waiting, waitingWithResults, waitingForMore
    case noMatches, highMatches, similarMatches, added, updated, noMore, unsupported, failed, failedWithResults
    case retry, findMore, applyClues, submitSubmode
    case context, clues, original, removeClue
    case unsafeDirectory, metadataTooLong
}

// AppKit and SwiftUI both receive resolved strings from the same resource bundle.
enum L10n {
    static let supportedLanguages = ["en", "zh-Hans", "zh-Hant"]

    static func language(for preferences: [String]) -> String {
        Bundle.preferredLocalizations(from: supportedLanguages, forPreferences: preferences).first ?? "en"
    }

    static let language = language(for: Locale.preferredLanguages)
    private static let bundle = Bundle(path: Bundle.module.path(forResource: language, ofType: "lproj")!)!

    static func text(_ key: String, _ arguments: String...) -> String {
        localized(key, table: nil, arguments: arguments)
    }

    static func status(_ key: AIStatusKey, _ arguments: String...) -> String {
        localized(key.rawValue, table: "AISearchStatus", arguments: arguments)
    }

    private static func localized(_ key: String, table: String?, arguments: [String]) -> String {
        let format = bundle.localizedString(forKey: key, value: nil, table: table)
        guard !arguments.isEmpty else { return format }
        return String(format: format, locale: Locale(identifier: language), arguments: arguments)
    }
}
