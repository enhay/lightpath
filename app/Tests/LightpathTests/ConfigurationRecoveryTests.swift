import Foundation
import XCTest
@testable import LightpathKit

final class ConfigurationRecoveryTests: XCTestCase {
    // An interrupted external save must not discard the last valid edit or the damaged bytes.
    @MainActor
    func testRestartRestoresLastValidConfigurationAndPreservesInterruptedEdit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigurationStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        store.start()
        store.stop()
        let valid = Data(#"{"general":{"theme":"dark"},"custom":{"keep":true}}"#.utf8)
        try valid.write(to: store.url, options: .atomic)
        store.reload()
        let interrupted = Data(#"{"general":{"theme":"#.utf8)
        try interrupted.write(to: store.url, options: .atomic)

        let restarted = ConfigurationStore(directory: directory)
        restarted.start()
        defer { restarted.stop() }
        XCTAssertEqual(restarted.value.general.theme, "dark")
        XCTAssertEqual(try Data(contentsOf: restarted.url), valid)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let preserved = try files.filter { $0 != restarted.url }.map { try Data(contentsOf: $0) }
        XCTAssertTrue(preserved.contains(interrupted))
    }
}
