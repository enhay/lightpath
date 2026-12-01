import Foundation
import XCTest
@testable import LightpathKit

final class ChatFileLocationsTests: XCTestCase {
    // First receipt can create a directory long after installation. A later discovery must
    // add it, and removing an account must stop applying its default without losing user rules.
    func testDirectoryLifecyclePreservesExplicitExclusions() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let received = home.appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/test-account/msg/file", isDirectory: true)
        var settings = FileSearchConfiguration()
        settings.enhancedIndexDirectories = [home.appendingPathComponent("Documents").path]
        settings.priorityRules = [PriorityRuleDefinition(kind: "folder", pattern: received.path, level: "ignore")]

        XCTAssertEqual(ChatFileLocations.directories(home: home), [])
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
        let discovered = ChatFileLocations.directories(home: home)
        XCTAssertEqual(discovered, [received.path])
        let effective = ChatFileLocations.applying(to: settings, directories: discovered)
        XCTAssertEqual(effective.enhancedIndexDirectories, [home.appendingPathComponent("Documents").path, received.path])
        XCTAssertEqual(effective.priorityRules.map(\.level), ["normal", "ignore"])
        XCTAssertEqual(effective.priorityRules.map(\.pattern), [received.path, received.path])
        XCTAssertFalse(effective.enhancedIndexEnabled)
        XCTAssertEqual(settings.enhancedIndexDirectories, [home.appendingPathComponent("Documents").path])

        try FileManager.default.removeItem(at: received)
        let removed = ChatFileLocations.applying(to: settings, directories: ChatFileLocations.directories(home: home))
        XCTAssertEqual(removed.enhancedIndexDirectories, [home.appendingPathComponent("Documents").path])
        XCTAssertEqual(removed.priorityRules.map(\.level), ["ignore"])
        XCTAssertEqual(removed.priorityRules.map(\.pattern), [received.path])
    }
}
