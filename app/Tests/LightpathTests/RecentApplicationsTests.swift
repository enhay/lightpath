import Foundation
import XCTest
import LightpathCore
@testable import LightpathKit

@MainActor
final class RecentApplicationsTests: XCTestCase {
    // A global recency sort would let newer visits in other apps displace this app's working files.
    func testCurrentAppProjectsPrecedeMoreRecentGlobalItems() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = root.appendingPathComponent("draft.md")
        let other = root.appendingPathComponent("other.pdf")
        let app = root.appendingPathComponent("Mail.app")
        try Data().write(to: document)
        try Data().write(to: other)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let items = RecentApplications.items(applications: [.init(path: app.path, name: "Mail", activatedAt: 40)],
            paths: [
                .init(path: other.path, isFolder: false, lastVisit: 30, sourceApp: "Finder"),
                .init(path: document.path, isFolder: false, lastVisit: 20, sourceApp: "Editor"),
                .init(path: root.path, isFolder: true, lastVisit: 10, sourceApp: "Editor"),
            ], excluding: nil, sourceApp: "Editor")
        XCTAssertEqual(items.map(\.target), [document.path, root.path, app.path])
    }

    // Recent files must compete with apps and folders for the same three slots after future list refactors.
    func testRecentFilesShareTheLimitAndRecencyOrderWithAppsAndFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Editor.app")
        let folder = root.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (0..<9).map { root.appendingPathComponent("document-\($0).pdf") }
        for file in files { try Data().write(to: file) }
        let history = files.enumerated().map { index, file in
            PathHistoryEntry(path: file.path, isFolder: false, lastVisit: Int64(100 - index * 3), sourceApp: "Finder")
        } + [PathHistoryEntry(path: folder.path, isFolder: true, lastVisit: 98, sourceApp: "Finder")]

        let items = RecentApplications.items(
            applications: [.init(path: app.path, name: "Editor", activatedAt: 99)],
            paths: history, excluding: nil)

        // Times: file 100, app 99, folder 98; older items (97 and below) are truncated.
        XCTAssertEqual(items.map(\.target), [files[0].path, app.path, folder.path])
        XCTAssertEqual(items.map(\.kind), [.file, .application, .folder])
    }
}
