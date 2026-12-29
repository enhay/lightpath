import LightpathCore
import XCTest
@testable import LightpathKit

final class FileShelfTests: XCTestCase {
    @MainActor
    func testExistingHotkeyWinsAndShelfStillWorksFromMenuForEquivalentPaths() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigurationStore(directory: directory)
        store.start()
        defer { store.stop(); try? FileManager.default.removeItem(at: directory) }
        let executor = ItemExecutor(configuration: store, onOpenSettings: { _ in }, onRebuildIndex: {})
        let file = directory.appendingPathComponent("notes.txt")
        try Data().write(to: file)
        let items = [SearchItem.pathItem(directory.path + "/./notes.txt", isFolder: false)]
        func shelfAction() throws -> CommandDefinition {
            try XCTUnwrap(executor.availableActions(for: items, contextProvider: nil).first(where: \.editsShelf))
        }
        XCTAssertEqual(try shelfAction().hotkey, "⌘B")
        let command: [String: Any] = ["id": "myCommand", "keyword": "mine", "title": "Mine",
                                      "programPath": "/bin/echo", "hotkey": "cmd+b"]
        let commands = ["commands"]
        try store.saveSetting(at: commands, value: [command], expected: store.settingsObject(at: commands))
        let add = try shelfAction()
        XCTAssertNil(add.hotkey)
        try await executor.executeAction(add, for: items, contextProvider: nil, engine: nil, query: "")
        XCTAssertEqual(executor.shelf.items.map(\.target), [file.standardizedFileURL.path])
        let remove = try shelfAction()
        XCTAssertEqual(remove.id, CommandDefinition.removeFromShelf.id)
        XCTAssertNil(remove.hotkey)
        try await executor.executeAction(remove, for: items, contextProvider: nil, engine: nil, query: "")
        XCTAssertTrue(executor.shelf.items.isEmpty)
        var disabled = command
        disabled["enabled"] = false
        try store.saveSetting(at: commands, value: [disabled], expected: store.settingsObject(at: commands))
        XCTAssertEqual(try shelfAction().hotkey, "⌘B")
        let actions = ["actions"]
        try store.saveSetting(at: actions, value: [command], expected: store.settingsObject(at: actions))
        XCTAssertNil(try shelfAction().hotkey)
    }

    @MainActor
    func testItemsSurviveNewSearchAndWindowAndKeepCollectionOrderWithoutQueryData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigurationStore(directory: directory)
        store.start()
        defer { store.stop(); try? FileManager.default.removeItem(at: directory) }
        let executor = ItemExecutor(configuration: store, onOpenSettings: { _ in }, onRebuildIndex: {})
        let model = LauncherModel(configuration: store, index: nil, executor: executor)
        defer { model.stop() }
        let originals = try ["first", "second"].map { name -> SearchItem in
            let parent = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            let file = parent.appendingPathComponent("contract.pdf")
            try Data(name.utf8).write(to: file)
            var item = SearchItem.pathItem(file.path, isFolder: false)
            item.parameters = "discard this query"
            return item
        }
        try await executor.executeAction(.addToShelf, for: [originals[0]], contextProvider: nil, engine: nil, query: "")
        let first = executor.shelf.revision
        model.setQuery("next")
        model.reset()
        let window = try XCTUnwrap(model.makeFileResultsModel())
        defer { window.stop() }
        let action = try XCTUnwrap(window.availableActions(for: originals).first(where: \.editsShelf))
        XCTAssertEqual(action, .addToShelf)
        try await window.executor.executeAction(action, for: originals, contextProvider: nil, engine: nil, query: "")
        XCTAssertEqual(executor.shelf.items.map(\.target), originals.map(\.target))
        XCTAssertTrue(executor.shelf.items.allSatisfy { $0.parameters == nil })
        XCTAssertEqual(window.availableActions(for: originals).first(where: \.editsShelf), .removeFromShelf)
        XCTAssertThrowsError(try executor.shelf.validate(revision: first))
        try executor.shelf.validate(revision: executor.shelf.revision)
        try await executor.executeAction(.removeFromShelf, for: [originals[1]], contextProvider: nil, engine: nil, query: "")
        XCTAssertEqual(executor.shelf.items.map(\.target), [originals[0].target])
        executor.shelf.clear()
        XCTAssertTrue(executor.shelf.items.isEmpty)
        XCTAssertTrue(originals.allSatisfy { FileManager.default.fileExists(atPath: $0.target) })
    }

    @MainActor
    func testReplacedOrMissingFileCancelsWholeBatchAndCanStillBeRemoved() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigurationStore(directory: directory)
        store.start()
        defer { store.stop(); try? FileManager.default.removeItem(at: directory) }
        let executor = ItemExecutor(configuration: store, onOpenSettings: { _ in }, onRebuildIndex: {})
        let file = directory.appendingPathComponent("a.txt")
        let other = directory.appendingPathComponent("b.txt")
        let items = [file, other].map { SearchItem.pathItem($0.path, isFolder: false) }
        try Data("first".utf8).write(to: file)
        XCTAssertThrowsError(try executor.shelf.add(items))
        XCTAssertTrue(executor.shelf.items.isEmpty)
        try Data("second".utf8).write(to: other)
        try executor.shelf.add(items)
        let revision = executor.shelf.revision
        try FileManager.default.moveItem(at: file, to: directory.appendingPathComponent("moved.txt"))
        XCTAssertThrowsError(try executor.shelf.validate(revision: revision))
        try Data("replacement".utf8).write(to: file)
        XCTAssertThrowsError(try executor.shelf.validate(revision: revision))
        try await executor.executeAction(.removeFromShelf, for: [items[0]], contextProvider: nil, engine: nil, query: "")
        try executor.shelf.validate(revision: executor.shelf.revision)
        XCTAssertEqual(try Data(contentsOf: file), Data("replacement".utf8))
    }
}
