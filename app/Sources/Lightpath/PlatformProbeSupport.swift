import AppKit
import ApplicationServices
import Synchronization

/// Shared AX, keyboard and AppleScript operations for Finder and file dialogs.
enum PlatformProbeSupport {
    static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
    }

    static func element(_ source: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = value(source, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func children(_ element: AXUIElement) -> [AXUIElement] {
        value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    // Apple events wait synchronously. Running them in Task.detached can exhaust the
    // cooperative executor and prevent unrelated file-dialog discovery from running.
    private static let scriptQueue = DispatchQueue(label: "dev.zhaohua.lightpath.apple-script", qos: .userInitiated)

    static func runAppleScript(_ source: String) async throws -> String {
        let cancelled = Mutex(false)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: String = try await withCheckedThrowingContinuation { continuation in
                scriptQueue.async {
                    guard !cancelled.withLock({ $0 }) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    autoreleasepool {
                        guard let script = NSAppleScript(source: source) else {
                            continuation.resume(throwing: ItemExecutionError(message: L10n.text("无法创建 AppleScript 命令")))
                            return
                        }
                        var error: NSDictionary?
                        let result = script.executeAndReturnError(&error)
                        if let error {
                            let message = error[NSAppleScript.errorMessage] as? String ?? L10n.text("AppleScript 命令执行失败")
                            if let code = error[NSAppleScript.errorNumber] as? Int {
                                continuation.resume(throwing: NSError(domain: NSOSStatusErrorDomain, code: code,
                                                                      userInfo: [NSLocalizedDescriptionKey: message]))
                            } else {
                                continuation.resume(throwing: ItemExecutionError(message: message))
                            }
                        } else { continuation.resume(returning: result.stringValue ?? "") }
                    }
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    static func appleScript(_ source: String) async -> String {
        do { return try await runAppleScript(source) }
        catch { return L10n.text("[失败] AppleScript: %1$@", String(describing: error.localizedDescription)) }
    }

    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func postKey(_ code: CGKeyCode, flags: CGEventFlags = [], pid: pid_t) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { return false }
        down.flags = flags
        up.flags = flags
        // Open/save panels render in another process even when AX exposes the host PID.
        // Posting to the session lets WindowServer route the event to that panel.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }
}
