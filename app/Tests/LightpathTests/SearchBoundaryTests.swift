import Foundation
import LightpathCore
import XCTest
@testable import LightpathKit

@MainActor
final class SearchBoundaryTests: XCTestCase {
    // A configuration refresh must not restart suggestions with the previous provider.
    func testDisablingSuggestionsCancelsCurrentQuery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(directory: directory)
        let url = "https://example.com/?q={query}"
        var config = AppConfiguration()
        config.webSearch = [WebSearchDefinition(id: "web", title: "Search", keyword: "w", url: url, suggestionProvider: "bing")]
        try JSONEncoder().encode(config).write(to: store.url)
        store.reload()
        let executor = ItemExecutor(configuration: store, onOpenSettings: { _ in }, onRebuildIndex: {})
        let model = LauncherModel(configuration: store, index: nil, executor: executor)
        defer { model.stop() }
        model.setPresented(true)
        model.executeMenuItem(SearchItem(kind: .webSearch, id: "web", title: "Search", subtitle: url, target: url,
                                         keyword: "w", parameters: nil, highlightPositions: [], hotkey: nil,
                                         historyKey: HistoryKey(kind: .webSearch, id: "web")))
        model.setQuery("draft")
        XCTAssertTrue(model.isSearching)
        config.webSearch[0].suggestionProvider = nil
        try JSONEncoder().encode(config).write(to: store.url)
        store.reload()
        XCTAssertFalse(model.isSearching)
        XCTAssertEqual(model.selectedItem?.parameters, "draft")
    }

    // A standalone result supplies an action target, but no Finder window or Finder selection.
    func testFileResultsOfferOnlyActionsWithAvailableInputs() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(directory: directory)
        var config = AppConfiguration()
        config.actions = [
            CommandDefinition(id: "target", title: "Target", programPath: "/bin/echo", arguments: ["{action_path}"]),
            CommandDefinition(id: "finder", title: "Finder", programPath: "/bin/echo", arguments: ["{selected_file}"]),
            CommandDefinition(id: "folder", title: "Folder", programPath: "/bin/pwd", workingDirectory: "{current_folder}")
        ]
        try JSONEncoder().encode(config).write(to: store.url)
        store.reload()
        let executor = ItemExecutor(configuration: store, onOpenSettings: { _ in }, onRebuildIndex: {})
        let engine = try SearchEngine(historyDir: directory.path)
        let files = LauncherFileResultsModel(engine: engine, executor: executor, configuration: store, query: "")
        defer { files.stop() }
        let item = SearchItem(kind: .file, id: store.url.path, title: "config.json", subtitle: "", target: store.url.path,
                              keyword: nil, parameters: nil, highlightPositions: [], hotkey: nil,
                              historyKey: HistoryKey(kind: .file, id: store.url.path))
        XCTAssertEqual(files.availableActions(for: [item]).map(\.id), ["target", "system.chooseApplication", "system.addToShelf"])
    }
}
