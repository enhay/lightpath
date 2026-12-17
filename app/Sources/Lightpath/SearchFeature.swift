import Combine
import SwiftUI
import LightpathCore

// Optional search implementations own their behavior and presentation. The host
// retains the same session when moving between launcher and file search windows.
@MainActor
public protocol FeatureSearchSession: AnyObject {
    var configurationIsCurrent: Bool { get }
    var changes: AnyPublisher<Void, Never> { get }
    var draft: String { get }
    var rows: [FileSearchRow] { get }
    var selectedIDs: Set<String> { get }
    var selectedID: String? { get }
    var previewEnabled: Bool { get set }
    var isSearching: Bool { get }
    var shouldSubmit: Bool { get }
    var canContinue: Bool { get }
    var isSubmodeActive: Bool { get }
    var statusHeight: CGFloat { get }
    var statusActionEditsQuery: Bool { get }
    var title: String { get }
    var placeholder: String { get }
    var exitLabel: String { get }
    var emptyMessage: String { get }
    var sections: [SearchResultSection] { get }
    func edit(_ value: String)
    func submit() throws
    func continueSearching()
    func exitSubmode()
    func cancel()
    func select(ids: Set<String>, primary: String?)
    func decoration(for item: SearchItem) -> SearchResultDecoration?
    func statusView(error: String?, action: @escaping () -> Void, onFocusInput: @escaping () -> Void) -> AnyView
    func detailsView(for item: SearchItem?) -> AnyView?
    func scrollAnchor(ids: [String], selectedID: String?, rowHeight: CGFloat) -> AnyView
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
