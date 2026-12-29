import AppKit
import ApplicationServices
import Carbon

/// Remember the existing editable control, never its contents. The launcher is
/// nonactivating, so the external app can still own its focused control.
@MainActor
struct SnippetInsertionTarget {
    private let pid: pid_t
    private let window: AXUIElement
    private let element: AXUIElement

    init?(tracker: FocusTracker) {
        let snapshot = tracker.snapshot
        guard let pid = snapshot.pid, snapshot.isExternalApplicationActive,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let window = tracker.focusedWindow, let element = tracker.focusedElement,
              Self.allows(role: snapshot.focusedRole, subrole: snapshot.focusedSubrole,
                          secureInput: IsSecureEventInputEnabled()) else { return nil }
        self.pid = pid
        self.window = window
        self.element = element
    }

    static func allows(role: String?, subrole: String?, secureInput: Bool) -> Bool {
        !secureInput && subrole != kAXSecureTextFieldSubrole && (role == kAXTextFieldRole || role == kAXTextAreaRole)
    }

    func insert(_ text: String) -> Bool {
        guard AXIsProcessTrusted(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var writable = DarwinBoolean(false)
        guard let focusedWindow = PlatformProbeSupport.element(app, kAXFocusedWindowAttribute), CFEqual(window, focusedWindow),
              let focus = PlatformProbeSupport.element(app, kAXFocusedUIElementAttribute), CFEqual(element, focus),
              Self.allows(role: PlatformProbeSupport.value(focus, kAXRoleAttribute) as? String,
                          subrole: PlatformProbeSupport.value(focus, kAXSubroleAttribute) as? String,
                          secureInput: IsSecureEventInputEnabled()),
              PlatformProbeSupport.value(focus, "AXProtectedContent") as? Bool != true,
              AXUIElementIsAttributeSettable(focus, kAXSelectedTextAttribute as CFString, &writable) == .success,
              writable.boolValue, !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        // Write only to the verified element. No session-wide keystroke can land in another app.
        return AXUIElementSetAttributeValue(focus, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }
}
