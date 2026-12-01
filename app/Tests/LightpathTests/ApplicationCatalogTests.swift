import Foundation
import XCTest
import LightpathCore
@testable import LightpathKit

final class ApplicationCatalogTests: XCTestCase {
    // Dropping descriptions during catalog projection must not lose purpose queries.
    func testDescriptionReachesOrdinarySearchWithoutFuzzyNameMatching() throws {
        let catalog = try JSONDecoder().decode(ApplicationCatalog.self, from: Data("""
        {"purposes":{},"applications":{"example.editor":{"purposes":[],"localizations":{
          "zh-Hans":{"description":"编辑文本和源代码。","aliases":[],"capabilities":[]},
          "zh-Hant":{"description":"編輯文字和原始碼。","aliases":[],"capabilities":[]},
          "en":{"description":"Edit text and source code.","aliases":[],"capabilities":[]}
        }}}}
        """.utf8))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SearchEngine(historyDir: root.path)
        engine.replaceApps(items: [AppEntry(path: "/Applications/Editor.app", displayName: "Editor",
            alternateName: "Editor", searchTerms: catalog.searchTerms(for: "example.editor"))])
        let session = engine.openSession()
        defer { engine.releaseSession(session: session) }
        for (index, query) in ["源代码", "原始碼", "source code", "edttext"].enumerated() {
            let queryID = UInt64(index + 1)
            engine.search(session: session, queryId: queryID, query: query, context: .launcher)
            let results = engine.getSearchResults(session: session, queryId: queryID, offset: 0, limit: 50)
            XCTAssertEqual(results.items.map(\.target), index == 3 ? [] : ["/Applications/Editor.app"])
            XCTAssertTrue(results.items.allSatisfy { $0.highlightPositions.isEmpty })
        }
    }
}
