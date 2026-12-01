import AppKit
import Carbon
import XCTest
@testable import LightpathKit

final class ShortcutBindingTests: XCTestCase {
    @MainActor
    func testRecordingFolderMenuCannotReplaceFinderJump() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigurationStore(directory: directory)
        store.start()
        defer {
            store.stop()
            try? FileManager.default.removeItem(at: directory)
        }
        let menu = ["hotkeys", "menu"]
        try store.saveSetting(at: menu, value: "ctrl+m", expected: store.settingsObject(at: menu))
        XCTAssertThrowsError(try store.saveSetting(at: menu, value: "command+g", expected: "ctrl+m"))
        XCTAssertEqual(try store.settingsObject(at: menu) as? String, "ctrl+m")
    }

    // Recorded key events must serialize into canonical strings that parse back to the exact binding.
    func testConfigStringRoundTripsThroughParseAndDisplayName() throws {
        let cases: [(UInt16, NSEvent.ModifierFlags, String, String, Bool)] = [
            (UInt16(kVK_Space), [.control, .option], "ctrl+option+space", "⌃⌥ Space", true),
            (UInt16(kVK_ANSI_C), [.command, .shift], "shift+cmd+c", "⇧⌘C", true),
            (UInt16(kVK_Return), [.command], "cmd+return", "⌘↩", true),
            (UInt16(kVK_F12), [], "f12", "F12", true),
            (UInt16(kVK_ANSI_A), [], "a", "A", false),
            (UInt16(kVK_ANSI_Minus), [.command], "cmd+-", "⌘-", true),
        ]
        for (keyCode, modifiers, expectedConfig, expectedDisplay, expectedLauncher) in cases {
            let config = try XCTUnwrap(ShortcutBinding.configString(keyCode: keyCode, modifierFlags: modifiers))
            XCTAssertEqual(config, expectedConfig)
            let parsed = try XCTUnwrap(ShortcutBinding.parse(config))
            XCTAssertEqual(parsed.keyCode, keyCode)
            XCTAssertEqual(parsed.isSuitableForLauncher, expectedLauncher)
            XCTAssertEqual(ShortcutBinding.displayName(config), expectedDisplay)
        }
        XCTAssertNil(ShortcutBinding.configString(keyCode: 255, modifierFlags: [.command]))
    }
}
