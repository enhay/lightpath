import AppKit
import SwiftUI

struct LauncherInput: NSViewRepresentable {
    @ObservedObject var model: LauncherModel
    var compact = false

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: compact ? 16 : 20)
        field.textColor = ThemeToken.foregroundPrimary.nsColor
        field.delegate = context.coordinator
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.setAccessibilityLabel(L10n.launcherCue)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        model.focusInput = { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
            if let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText() {
                editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            }
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let editor = field.currentEditor() as? NSTextView
        if editor?.hasMarkedText() != true && field.stringValue != model.query {
            field.stringValue = model.query
            editor?.setSelectedRange(NSRange(location: model.query.utf16.count, length: 0))
        }
        if field.placeholderAttributedString?.string != model.placeholder {
            field.placeholderAttributedString = NSAttributedString(string: model.placeholder,
                attributes: [.font: NSFont.systemFont(ofSize: compact ? 16 : 18), .foregroundColor: ThemeToken.foregroundCue.nsColor])
        }
        if field.isEnabled == model.isExecuting { field.isEnabled = !model.isExecuting }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        let model: LauncherModel
        init(model: LauncherModel) { self.model = model }

        func controlTextDidBeginEditing(_ notification: Notification) { model.inputFocused = true }
        func controlTextDidEndEditing(_ notification: Notification) { model.inputFocused = false }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let editor = field.currentEditor() as? NSTextView
            model.setQuery(field.stringValue, composing: editor?.hasMarkedText() == true)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            // NSTextInputContext owns candidate navigation, confirmation and cancellation while composing.
            guard !textView.hasMarkedText() else { return false }
            model.finishCompositionIfNeeded(textView.string)
            switch NSStringFromSelector(selector) {
            case "insertNewline:": model.executeSelected()
            case "cancelOperation:": return model.escape()
            case "moveUp:": model.moveSelection(-1)
            case "moveDown:": model.moveSelection(1)
            case "moveRight:":
                guard textView.selectedRange().length == 0,
                      textView.selectedRange().location == textView.string.utf16.count else { return false }
                return model.enterActionMode()
            case "pageUp:", "scrollPageUp:": model.movePage(-1)
            case "pageDown:", "scrollPageDown:": model.movePage(1)
            case "insertTab:":
                if model.isFeatureMode, model.actionTarget == nil { return false }
                model.completeKeyword()
            case "deleteBackward:": return model.backspaceFromEmpty()
            default: return false
            }
            return true
        }
    }
}

struct LauncherDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}

    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            guard let panel = window as? LauncherPanel else { return }
            let original = panel.frame.origin
            panel.performDrag(with: event)
            panel.finishUserDrag(from: original)
        }
    }
}

struct LauncherRightClick: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> RightClickView { RightClickView() }
    func updateNSView(_ view: RightClickView, context: Context) { view.action = action }
    final class RightClickView: NSView {
        var action: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard NSApp.currentEvent?.type == .rightMouseDown else { return nil }
            return super.hitTest(point)
        }
        override func rightMouseDown(with event: NSEvent) { action?() }
    }
}
