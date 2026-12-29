import AppKit
import ApplicationServices
import LightpathCore
import SwiftUI
import XCTest
@testable import LightpathKit

@MainActor
private final class RecordingFeature: SearchFeature {
    var queries: [String] = []
    let settings = FeatureSettings(title: "Test", icon: "text.quote")
    var configurationDefaults: [String: Any] { [:] }
    func validateConfiguration(_ root: [String: Any], text: String) throws {}
    func activate(query: String, configuration: ConfigurationStore, engine: SearchEngine)
        throws -> (session: any FeatureSearchSession, query: String)? {
        queries.append(query)
        return nil
    }
    func emptyResultsSuggestion(query: String, configuration: ConfigurationStore) -> SearchFeatureSuggestion? {
        queries.append(query)
        return nil
    }
    func contentSettings(configuration: ConfigurationStore) -> (enabled: Bool, contentMatching: Bool) { (false, false) }
    func settingsView(configuration: ConfigurationStore, openIndex: @escaping () -> Void) -> AnyView { AnyView(EmptyView()) }
    func welcomeView(openSettings: @escaping () -> Void) -> AnyView { AnyView(EmptyView()) }
}

@MainActor
final class SnippetTests: XCTestCase {
    func testMultilineTemplateUsesOriginalClipboardOnceAndNeverExpandsAnswers() throws {
        let template = SnippetTemplate(" {input:姓名}\n{date:yyyyMMdd} {time} {input:姓名} {input:城市}\n{clipboard} {clipboard} {other} ")
        XCTAssertEqual(template.fields, ["姓名", "城市"])
        var reads = 0
        let output = try template.render(answers: ["姓名": "{date}", "城市": "成都"], date: Date(timeIntervalSince1970: 0),
                                         timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))) {
            reads += 1
            return "{input:城市}"
        }
        XCTAssertEqual(output, " {date}\n19700101 00:00 {date} 成都\n{input:城市} {input:城市} {other} ")
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(try SnippetTemplate("plain").render(answers: [:]) { XCTFail("Unrequested clipboard access"); return nil }, "plain")
        XCTAssertThrowsError(try template.render(answers: [:]) { nil })
        XCTAssertThrowsError(try SnippetTemplate("{clipboard}").render(answers: [:]) { nil })
    }

    func testOnlyLauncherMatchesKeywordsWithoutShowingBodiesOrDispatchingToSearch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigurationStore(directory: directory)
        store.start()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); store.stop(); try? FileManager.default.removeItem(at: directory) }
        let snippets: [[String: Any]] = [
            ["id": "a", "title": "Shipping", "keyword": "address", "text": "OTHER"],
            ["id": "b", "title": "收件地址", "keyword": "addr", "text": "PRIVATE\n{input:姓名} {input:姓名} {clipboard}"],
            ["id": "c", "title": "Disabled", "keyword": "off", "text": "OFF", "enabled": false]
        ]
        try store.saveSetting(at: ["snippets"], value: snippets, expected: store.settingsObject(at: ["snippets"]))
        var page: SettingsPage?
        let executor = ItemExecutor(configuration: store, onOpenSettings: { page = $0 }, onRebuildIndex: {})
        let feature = RecordingFeature()
        let model = LauncherModel(configuration: store, index: nil, executor: executor, searchFeature: feature)
        defer { model.stop() }
        model.snippetPasteboard = board
        board.setString("{time}", forType: .string)
        let initialChange = board.changeCount
        var dismissals = 0
        model.onDismiss = { dismissals += 1 }
        model.insertSnippet = { _ in XCTFail("Return is copy-only"); return true }
        model.setQuery(";")
        XCTAssertEqual(model.items.map(\.id), ["snippet.a", "snippet.b", "snippet-settings"])
        model.executeRow(2)
        XCTAssertEqual(page, .snippets)
        model.setQuery(";private")
        XCTAssertTrue(model.showsNoResults)
        XCTAssertNil(model.emptyResultsSuggestion)
        model.setQuery("；地址")
        XCTAssertEqual(model.items.map(\.id), ["snippet.b"])
        model.setQuery(";ADDR")
        XCTAssertEqual(model.items.map(\.id), ["snippet.b", "snippet.a"])
        XCTAssertFalse(model.items.contains { $0.subtitle.contains("PRIVATE") })
        model.executeSelected()
        XCTAssertEqual(model.snippetDraft?.nextField, "姓名")
        model.setQuery("ai secret", composing: true)
        model.executeSelected()
        XCTAssertEqual(board.changeCount, initialChange)
        model.finishCompositionIfNeeded("ai secret")
        let transferred = try XCTUnwrap(model.makeFileResultsModel())
        XCTAssertEqual(transferred.query, "")
        transferred.stop()
        model.executeSelected()
        XCTAssertEqual(board.string(forType: .string), "PRIVATE\nai secret ai secret {time}")
        XCTAssertEqual(dismissals, 1)
        XCTAssertTrue(feature.queries.allSatisfy(\.isEmpty))
        for context in [SearchContext.fileManager, .dialog] {
            let attached = LauncherModel(configuration: store, index: nil, executor: executor, searchContext: context)
            attached.setQuery(";addr")
            XCTAssertFalse(attached.isSnippetMode)
            attached.stop()
        }
    }

    func testInsertionRequiresExplicitChoiceAndFallsBackToCopyOnFocusChange() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigurationStore(directory: directory)
        store.start()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); store.stop(); try? FileManager.default.removeItem(at: directory) }
        var snippet = ["id": "a", "title": "Reply", "keyword": "hi", "text": "Hi, {input:Name}"]
        try store.saveSetting(at: ["snippets"], value: [snippet], expected: store.settingsObject(at: ["snippets"]))
        let executor = ItemExecutor(configuration: store, onOpenSettings: { _ in }, onRebuildIndex: {})
        let model = LauncherModel(configuration: store, index: nil, executor: executor)
        defer { model.stop() }
        model.snippetPasteboard = board
        var inserted: [String] = []
        var dismissals = 0
        model.onDismiss = { dismissals += 1 }
        model.insertSnippet = { inserted.append($0); return false }
        model.setQuery(";hi")
        model.insertSelectedSnippet()
        model.setQuery("one")
        model.executeSelected()
        XCTAssertEqual(inserted, ["Hi, one"])
        XCTAssertEqual(board.string(forType: .string), "Hi, one")
        XCTAssertNotNil(model.statusMessage)
        XCTAssertEqual(dismissals, 0)
        model.insertSnippet = { inserted.append($0); return true }
        model.setQuery(";hi")
        model.executeSelected()
        model.setQuery("two")
        model.insertSelectedSnippet()
        XCTAssertEqual(inserted.last, "Hi, two")
        XCTAssertEqual(dismissals, 1)
        model.setQuery(";hi")
        model.executeSelected()
        model.setQuery("discard")
        XCTAssertTrue(model.escape())
        XCTAssertEqual(model.query, ";hi")
        model.executeSelected()
        model.setQuery("do not copy")
        snippet["text"] = "changed"
        try store.saveSetting(at: ["snippets"], value: [snippet], expected: store.settingsObject(at: ["snippets"]))
        XCTAssertNil(model.snippetDraft)
        XCTAssertEqual(model.query, ";hi")
        XCTAssertEqual(board.string(forType: .string), "Hi, two")
        snippet["keyword"] = "HI"
        var duplicate = snippet
        duplicate["id"] = "b"
        duplicate["keyword"] = "hi"
        XCTAssertThrowsError(try store.saveSetting(at: ["snippets"], value: [snippet, duplicate], expected: store.settingsObject(at: ["snippets"])))
    }

    func testSensitiveOrNonTextControlsAreNeverInsertionTargets() {
        XCTAssertTrue(SnippetInsertionTarget.allows(role: kAXTextAreaRole, subrole: nil, secureInput: false))
        XCTAssertFalse(SnippetInsertionTarget.allows(role: kAXTextFieldRole, subrole: kAXSecureTextFieldSubrole, secureInput: false))
        XCTAssertFalse(SnippetInsertionTarget.allows(role: kAXTextAreaRole, subrole: nil, secureInput: true))
        XCTAssertFalse(SnippetInsertionTarget.allows(role: kAXButtonRole, subrole: nil, secureInput: false))
    }
}
