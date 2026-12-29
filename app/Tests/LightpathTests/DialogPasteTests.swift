import AppKit
import XCTest
@testable import LightpathKit

final class DialogPasteTests: XCTestCase {
    func testGoToSuggestionRequiresTheWholeClipboardPathInsideTheSheet() {
        let target = "/tmp/receipts/报表 01.pdf"
        let sheet = CGRect(x: -800, y: 120, width: 460, height: 300)
        let row = CGRect(x: -790, y: 180, width: 440, height: 24)
        func point(_ identifier: String, in frame: CGRect) -> CGPoint? {
            OpenSavePanelAdapter.goToSuggestionPoint(path: target, identifier: identifier, row: frame, sheet: sheet)
        }
        XCTAssertEqual(point(target, in: row), CGPoint(x: -570, y: 192))
        XCTAssertNil(point("/tmp/old/报表 01.pdf", in: row))
        XCTAssertNil(point(target + ".bak", in: row))
        XCTAssertNil(point(target, in: row.offsetBy(dx: 0, dy: 300)))
        XCTAssertNil(point(target, in: .zero))
    }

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
