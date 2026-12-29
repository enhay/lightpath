import AppKit
import LightpathCore
import XCTest
@testable import LightpathKit

final class FileActionTests: XCTestCase {
    func testEveryItemMustMatchAndOnlyExplicitActionsSupportMultiplePaths() {
        let jpg = SearchItem.pathItem("/tmp/A.JPG", isFolder: false)
        let png = SearchItem.pathItem("/tmp/photo.png", isFolder: false)
        let text = SearchItem.pathItem("/tmp/photo.txt", isFolder: false)
        let folder = SearchItem.pathItem("/tmp/folder.png", isFolder: true)
        var action = CommandDefinition(programPath: "/tmp/App.app", actionExtensions: ".jpg； PNG")
        XCTAssertTrue(action.accepts([jpg]))
        XCTAssertFalse(action.accepts([jpg, png]))
        action.openWith = true
        XCTAssertNil(action.actionValidationError)
        XCTAssertTrue(action.accepts([jpg, png]))
        XCTAssertFalse(action.accepts([jpg, text]))
        XCTAssertFalse(action.accepts([folder]))
        action.actionTarget = .folder
        XCTAssertNotNil(action.actionValidationError)
        action.actionExtensions = ""
        XCTAssertTrue(action.accepts([folder]))
        XCTAssertFalse(action.accepts([folder, jpg]))
        action.actionTarget = .file
        XCTAssertFalse(action.accepts([folder]))
        XCTAssertTrue(CommandDefinition.chooseApplication.accepts([jpg, folder]))
        XCTAssertFalse(CommandDefinition.chooseApplication.accepts([]))
    }

    func testTemplateExpansionIsLiteralAndSinglePass() throws {
        let url = URL(fileURLWithPath: "/tmp/2026/{query} ‘Holiday’.final.JPG", isDirectory: false)
        let other = URL(fileURLWithPath: "/tmp/a\nb.pdf", isDirectory: false)
        let expansion = CommandExpansion(parameters: "{action_ext}", context: ExecutionContext(), files: [url])
        XCTAssertEqual(try expansion.arguments(["{action_dir}", "{action_name}", "{action_stem}", "{action_ext}", "--src={action_path}", "{query}"]),
                       ["/tmp/2026", "{query} ‘Holiday’.final.JPG", "{query} ‘Holiday’.final", "JPG", "--src=" + url.path, "{action_ext}"])
        let multi = CommandExpansion(parameters: "", context: ExecutionContext(), files: [url, other])
        XCTAssertEqual(try multi.arguments(["--", "{action_paths}", "end"]), ["--", url.path, other.path, "end"])
        XCTAssertThrowsError(try multi.arguments(["{action_path}"]))
    }

    @MainActor
    func testOldConfigStaysSingleAndInvalidNewActionsAreRejectedBeforeWriting() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigurationStore(directory: directory)
        store.start()
        defer { store.stop(); try? FileManager.default.removeItem(at: directory) }
        let old: [String: Any] = ["id": "old", "title": "Original", "programPath": "/bin/echo", "arguments": ["{action_path}"]]
        try store.saveSetting(at: ["actions"], value: [old], expected: store.settingsObject(at: ["actions"]))
        let action = try XCTUnwrap(store.value.actions.first)
        XCTAssertEqual(action.actionTarget, .any)
        XCTAssertFalse(action.openWith)
        let original = try Data(contentsOf: store.url)
        let expected = try store.settingsObject(at: ["actions"])
        let bad: [[String: Any]] = [
            ["arguments": ["--input={action_paths}"]], ["arguments": ["{action_paths}", "{action_name}"]],
            ["arguments": ["{action_paths}", "{action_paths}"]], ["workingDirectory": "{action_paths}"],
            ["actionTarget": "unknown"], ["actionExtensions": "*.png"], ["openWith": true]
        ]
        for change in bad {
            XCTAssertThrowsError(try store.saveSetting(at: ["actions"], value: [old.merging(change) { _, new in new }], expected: expected))
            XCTAssertEqual(try Data(contentsOf: store.url), original)
        }
    }

    @MainActor
    func testExecutingMultipleArgumentsPassesActualFilesAndRejectsStaleConfiguration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigurationStore(directory: directory)
        store.start()
        defer { store.stop(); try? FileManager.default.removeItem(at: directory) }
        let executor = ItemExecutor(configuration: store, onOpenSettings: { _ in }, onRebuildIndex: {})
        let output = directory.appendingPathComponent("copies")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let names = ["$'quoted' {query} 甲.txt", "-file\n2.TXT"]
        let items = try names.map { name in
            let url = directory.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            return SearchItem.pathItem(url.path, isFolder: false)
        }
        var config: [String: Any] = ["id": "copyTest", "title": "Test", "programPath": "/bin/cp",
                                    "arguments": ["{action_paths}", output.path], "actionExtensions": "txt"]
        try store.saveSetting(at: ["actions"], value: [config], expected: store.settingsObject(at: ["actions"]))
        let action = try XCTUnwrap(executor.availableActions(for: items, contextProvider: nil).first { $0.id == "copyTest" })
        try await executor.executeAction(action, for: items, contextProvider: nil, engine: nil, query: "unused")
        for _ in 0..<100 {
            if names.allSatisfy({ (try? Data(contentsOf: output.appendingPathComponent($0))) == Data($0.utf8) }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for name in names { XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(name)), Data(name.utf8)) }
        config["arguments"] = ["-p", "{action_paths}", output.path]
        try store.saveSetting(at: ["actions"], value: [config], expected: store.settingsObject(at: ["actions"]))
        do {
            try await executor.executeAction(action, for: items, contextProvider: nil, engine: nil, query: "")
            XCTFail("The original menu item must not launch a changed command")
        } catch is ItemExecutionError {}
    }
}
