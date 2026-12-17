import CoreGraphics
import XCTest
@testable import LightpathKit

final class DialogBarPlacementTests: XCTestCase {
    // Keep the input anchored and scroll the results before covering the file browser.
    func testBarStaysAtDialogBottomWhenResultsExceedSpaceBelow() {
        let visible = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        // AX dialog top=220, bottom=820 -> AppKit dialogRect minY=80, maxY=680 (80pt below dialog).
        let dialog = CGRect(x: 220, y: 220, width: 800, height: 600)

        let idle = DialogSearchController.barPlacement(
            dialog: dialog, size: CGSize(width: 500, height: 36), primaryTop: 900, visibleFrames: visible)
        XCTAssertEqual(idle, DialogSearchController.BarPlacement(
            frame: CGRect(x: 370, y: 44, width: 500, height: 36), inputAtBottom: false))

        let expanded = DialogSearchController.barPlacement(
            dialog: dialog, size: CGSize(width: 500, height: 294), primaryTop: 900, visibleFrames: visible)
        XCTAssertEqual(expanded, DialogSearchController.BarPlacement(
            frame: CGRect(x: 370, y: 12, width: 500, height: 68), inputAtBottom: false))

        // Flush with the Dock (visible minY = 70, dialog minY = 70): bar clamps to visible bottom and never flips above.
        let dockedVisible = [CGRect(x: 0, y: 70, width: 1440, height: 830)]
        let dockedDialog = CGRect(x: 220, y: 230, width: 800, height: 600)
        let docked = DialogSearchController.barPlacement(
            dialog: dockedDialog, size: CGSize(width: 500, height: 36), primaryTop: 900, visibleFrames: dockedVisible)
        XCTAssertEqual(docked, DialogSearchController.BarPlacement(
            frame: CGRect(x: 370, y: 70, width: 500, height: 36), inputAtBottom: true))

        let upward = DialogSearchController.barPlacement(
            dialog: dockedDialog, size: CGSize(width: 500, height: 294), primaryTop: 900, visibleFrames: dockedVisible)
        XCTAssertEqual(upward, DialogSearchController.BarPlacement(
            frame: CGRect(x: 370, y: 70, width: 500, height: 132), inputAtBottom: true))
    }

    // The one-time dialog tip is part of fixedHeight so both downward and upward layouts keep whole rows and never cover the Dock.
    @MainActor
    func testBarPlacementReservesOneTimeTipHeightDownwardAndUpward() {
        let visible = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        let fixedHeight = 36 + LauncherModel.tipRowHeight // 66pt
        // AX dialog bottom=760 -> AppKit minY=140 (140pt below dialog -> floor((140-66)/32) = 2 rows).
        let dialog = CGRect(x: 220, y: 160, width: 800, height: 600)
        let downward = DialogSearchController.barPlacement(
            dialog: dialog, size: CGSize(width: 500, height: fixedHeight + 8 * 32),
            primaryTop: 900, visibleFrames: visible, fixedHeight: fixedHeight, rowHeight: 32)
        XCTAssertEqual(downward, DialogSearchController.BarPlacement(
            frame: CGRect(x: 370, y: 10, width: 500, height: 130), inputAtBottom: false))

        let dockedVisible = [CGRect(x: 0, y: 70, width: 1440, height: 830)]
        let dockedDialog = CGRect(x: 220, y: 230, width: 800, height: 600)
        let upward = DialogSearchController.barPlacement(
            dialog: dockedDialog, size: CGSize(width: 500, height: fixedHeight + 8 * 32),
            primaryTop: 900, visibleFrames: dockedVisible, fixedHeight: fixedHeight, rowHeight: 32)
        XCTAssertEqual(upward, DialogSearchController.BarPlacement(
            frame: CGRect(x: 370, y: 70, width: 500, height: 162), inputAtBottom: true))
    }
}
