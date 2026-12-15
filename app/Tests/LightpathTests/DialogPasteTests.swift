import AppKit
import XCTest
@testable import LightpathKit

final class DialogPasteTests: XCTestCase {
    // Chat apps offer both the original file and a bitmap. Encoding the bitmap first loses the original.
    @MainActor
    func testFileURLTakesPriorityOverBitmap() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        let original = URL(fileURLWithPath: #filePath)
        item.setString(original.absoluteString, forType: .fileURL)
        item.setData(try XCTUnwrap(NSImage(size: NSSize(width: 2, height: 2), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }.tiffRepresentation), forType: .tiff)
        board.writeObjects([item])
        XCTAssertEqual(try DialogSearchController.pastedItem(from: board)?.target, original.path)
    }
}
