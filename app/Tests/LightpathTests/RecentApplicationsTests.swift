import Foundation
import XCTest
import LightpathCore
@testable import LightpathKit

@MainActor
final class RecentApplicationsTests: XCTestCase {
    // Recent files must compete with apps and folders for the same eight slots after future list refactors.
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

        // Times: file 100, app 99, folder 98, then files 97, 94, 91, 88, 85.
        XCTAssertEqual(items.map(\.target), [files[0].path, app.path, folder.path] + files[1...5].map(\.path))
        XCTAssertEqual(items.map(\.kind), [.file, .application, .folder] + Array(repeating: .file, count: 5))
    }
}
