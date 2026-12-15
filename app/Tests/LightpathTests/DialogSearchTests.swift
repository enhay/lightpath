import Combine
import LightpathCore
import XCTest
@testable import LightpathKit

final class DialogSearchTests: XCTestCase {
    // Sending an absolute path through the keyword parser loses the filename in the directory filters.
    @MainActor
    func testAbsolutePathFindsUnindexedFileInBothSearchBars() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("clipboard image.jpg")
        try Data().write(to: file)
        let configuration = ConfigurationStore(directory: folder)
        let executor = ItemExecutor(configuration: configuration, onOpenSettings: { _ in }, onRebuildIndex: {})
        for context in [SearchContext.fileManager, .dialog] {
            let model = LauncherModel(configuration: configuration, index: nil, executor: executor, searchContext: context)
            defer { model.stop() }
            model.setQuery(file.path)
            for await searching in model.$isSearching.values where !searching { break }
            XCTAssertEqual(model.selectedItem?.target, file.path)
            XCTAssertEqual(model.selectedItem?.kind, .file)
        }
    }
}
