import Combine
import SwiftUI
import LightpathCore

// A single read keeps section offsets, labels and selection aligned with the ranked rows.
public struct FeatureSearchState {
    public let draft: String
    public let rows: [FileSearchRow]
    public let sections: [SearchResultSection]
    public let decorations: [String: SearchResultDecoration]
    public let selectedIDs: Set<String>
    public let selectedID: String?
    public let previewEnabled: Bool
    public let isSearching: Bool
    public let isSubmodeActive: Bool

    public init(draft: String, rows: [FileSearchRow], sections: [SearchResultSection],
                decorations: [String: SearchResultDecoration], selectedIDs: Set<String>, selectedID: String?,
                previewEnabled: Bool, isSearching: Bool, isSubmodeActive: Bool) {
        self.draft = draft; self.rows = rows; self.sections = sections; self.decorations = decorations
        self.selectedIDs = selectedIDs; self.selectedID = selectedID; self.previewEnabled = previewEnabled
        self.isSearching = isSearching; self.isSubmodeActive = isSubmodeActive
    }
}

public enum FeatureSearchAction { case submit, continueSearching, exitSubmode }
public enum FeatureSearchEffect { case openSelection, ignored, handled, focusInput }

// The host transfers the same session between windows. Changes arrive after the state has settled.
@MainActor
public protocol FeatureSearchSession: AnyObject {
    var configurationIsCurrent: Bool { get }
    var changes: AnyPublisher<Void, Never> { get }
    var state: FeatureSearchState { get }
    var presentation: any FeatureSearchPresentation { get }
    func edit(_ value: String)
    func perform(_ action: FeatureSearchAction) throws -> FeatureSearchEffect
    func select(ids: Set<String>, primary: String?)
    func setPreviewEnabled(_ enabled: Bool)
    func cancel()
}

extension FeatureSearchSession {
    // Reflect the new draft before returning focus to the input field.
    func handle(_ action: FeatureSearchAction, focusInput: (() -> Void)?, refresh: () -> Void) throws -> Bool {
        switch try perform(action) {
        case .openSelection: return false
        case .ignored: return true
        case .handled: refresh()
        case .focusInput: refresh(); focusInput?()
        }
        return true
    }
}

@MainActor
public protocol FeatureSearchPresentation {
    var statusHeight: CGFloat { get }
    var title: String { get }
    var placeholder: String { get }
    var exitLabel: String { get }
    var emptyMessage: String { get }
    func statusView(error: String?, perform: @escaping (FeatureSearchAction) -> Void) -> AnyView
    func detailsView(for item: SearchItem?) -> AnyView?
}

public struct SearchResultSection: Equatable {
    public let startIndex: Int
    public let title: String
    public init(startIndex: Int, title: String) { self.startIndex = startIndex; self.title = title }
}

public struct SearchFeatureSuggestion: Equatable {
    public let title: String
    public let activationQuery: String
    public init(title: String, activationQuery: String) { self.title = title; self.activationQuery = activationQuery }
}

public struct SearchResultDecoration: Equatable {
    public let labels: [String]
    public init(labels: [String]) { self.labels = labels }
}

public struct FeatureSettings {
    public let title: String
    public let icon: String
    public let badge: String?
    public init(title: String, icon: String, badge: String? = nil) {
        self.title = title; self.icon = icon; self.badge = badge
    }
}

@MainActor
public protocol SearchFeature: AnyObject {
    var settings: FeatureSettings { get }
    var configurationDefaults: [String: Any] { get }
    func validateConfiguration(_ root: [String: Any], text: String) throws
    func activate(query: String, configuration: ConfigurationStore, engine: SearchEngine)
        throws -> (session: any FeatureSearchSession, query: String)?
    func emptyResultsSuggestion(query: String, configuration: ConfigurationStore) -> SearchFeatureSuggestion?
    func contentSettings(configuration: ConfigurationStore) -> (enabled: Bool, contentMatching: Bool)
    func settingsView(configuration: ConfigurationStore, openIndex: @escaping () -> Void) -> AnyView
    func welcomeView(openSettings: @escaping () -> Void) -> AnyView
}

@MainActor
public enum SearchFeatures {
    public static var current: (any SearchFeature)?
}
