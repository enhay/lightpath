import AppKit
import Carbon

/// Configuration uses Mac modifier names. Windows defaults are translated when authored.
struct ShortcutBinding: Equatable, Sendable {
    let keyCode: UInt16
    private let modifierBits: UInt64
    // Keep navigation and Quick Look in the native file list before type-to-search begins.
    static func isFileListKey(_ event: CGEvent) -> Bool {
        switch Int(event.getIntegerValueField(.keyboardEventKeycode)) {
        case kVK_Return, kVK_Tab, kVK_Space, kVK_Escape, kVK_ANSI_KeypadEnter,
             kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow, kVK_UpArrow: return true
        default: return false
        }
    }

    static let finderJump = ShortcutBinding(keyCode: UInt16(kVK_ANSI_G), modifierBits: CGEventFlags.maskCommand.rawValue)

    static func isFinderJump(_ event: CGEvent) -> Bool {
        !event.flags.contains(.maskSecondaryFn) && finderJump.matches(event)
    }

    var isSuitableForLauncher: Bool { modifierBits != 0 || Self.functionKeys.contains(keyCode) }

    static func parse(_ text: String) -> ShortcutBinding? {
        var source = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for (symbol, token) in [("⌘", "command "), ("⌃", "control "), ("⌥", "option "), ("⇧", "shift ")] {
            source = source.replacingOccurrences(of: symbol, with: token)
        }
        let parts = source.split(separator: "+", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        let tokens = parts.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        guard let key = tokens.last, let keyCode = keys[key] else { return nil }
        var modifiers: CGEventFlags = []
        for token in tokens.dropLast() {
            let flag: CGEventFlags
            switch token {
            case "cmd", "command": flag = .maskCommand
            case "ctrl", "control": flag = .maskControl
            case "option", "alt": flag = .maskAlternate
            case "shift": flag = .maskShift
            default: return nil
            }
            guard !modifiers.contains(flag) else { return nil }
            modifiers.insert(flag)
        }
        return ShortcutBinding(keyCode: keyCode, modifierBits: modifiers.rawValue)
    }

    static func isValidLauncher(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "doublecommand"
            || parse(text)?.isSuitableForLauncher == true
    }

    /// Convert a captured macOS key event into the canonical config representation accepted by `parse(_:)`.
    static func configString(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> String? {
        guard let key = canonicalKeyNames[keyCode] else { return nil }
        let flags = modifierFlags.intersection([.control, .option, .shift, .command])
        var parts: [String] = []
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.option) { parts.append("option") }
        if flags.contains(.shift) { parts.append("shift") }
        if flags.contains(.command) { parts.append("cmd") }
        parts.append(key)
        return parts.joined(separator: "+")
    }

    /// Display the parsed binding, so aliases and modifier order have one presentation.
    static func displayName(_ text: String) -> String {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "doublecommand" {
            return L10n.text("双击 ⌘")
        }
        guard let binding = parse(text) else { return text }
        let flags = CGEventFlags(rawValue: binding.modifierBits)
        let modifiers = [(CGEventFlags.maskControl, "⌃"), (.maskAlternate, "⌥"),
                         (.maskShift, "⇧"), (.maskCommand, "⌘")]
            .filter { flags.contains($0.0) }.map(\.1).joined()
        let specialKeys: [UInt16: String] = [
            49: "Space", 36: "↩", 76: "⌅", 48: "⇥", 53: "⎋", 51: "⌫", 117: "⌦",
            123: "←", 124: "→", 125: "↓", 126: "↑", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟"
        ]
        let key = specialKeys[binding.keyCode] ?? canonicalKeyNames[binding.keyCode]?.uppercased() ?? ""
        return modifiers + (key == "Space" && !modifiers.isEmpty ? " " : "") + key
    }

    func matches(_ event: CGEvent) -> Bool {
        UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)) == keyCode
            && event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).rawValue == modifierBits
    }

    func matches(_ event: NSEvent) -> Bool {
        event.keyCode == keyCode
            && UInt64(event.modifierFlags.intersection([.command, .control, .option, .shift]).rawValue) == modifierBits
    }

    private static let functionKeys = Set<UInt16>([122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90])

    private static let canonicalKeyNames: [UInt16: String] = {
        var result: [UInt16: String] = [
            0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v",
            11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t",
            18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
            27: "-", 28: "8", 29: "0", 30: "]", 31: "o", 32: "u", 33: "[", 34: "i", 35: "p",
            37: "l", 38: "j", 39: "'", 40: "k", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "n", 46: "m", 47: ".", 50: "`",
            UInt16(kVK_Space): "space",
            UInt16(kVK_Return): "return",
            UInt16(kVK_ANSI_KeypadEnter): "keypadenter",
            UInt16(kVK_Tab): "tab",
            UInt16(kVK_Escape): "escape",
            UInt16(kVK_Delete): "backspace",
            UInt16(kVK_ForwardDelete): "forwarddelete",
            UInt16(kVK_LeftArrow): "left",
            UInt16(kVK_RightArrow): "right",
            UInt16(kVK_UpArrow): "up",
            UInt16(kVK_DownArrow): "down",
            UInt16(kVK_Home): "home",
            UInt16(kVK_End): "end",
            UInt16(kVK_PageUp): "pageup",
            UInt16(kVK_PageDown): "pagedown"
        ]
        let codes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        for (index, code) in codes.enumerated() { result[code] = "f\(index + 1)" }
        return result
    }()

    private static let keys: [String: UInt16] = {
        var result: [String: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
            "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
            "space": UInt16(kVK_Space), "spacebar": UInt16(kVK_Space),
            "return": UInt16(kVK_Return), "enter": UInt16(kVK_Return), "↩": UInt16(kVK_Return), "⏎": UInt16(kVK_Return),
            "keypadenter": UInt16(kVK_ANSI_KeypadEnter), "⌅": UInt16(kVK_ANSI_KeypadEnter),
            "tab": UInt16(kVK_Tab), "⇥": UInt16(kVK_Tab), "escape": UInt16(kVK_Escape), "esc": UInt16(kVK_Escape), "⎋": UInt16(kVK_Escape),
            "backspace": UInt16(kVK_Delete), "delete": UInt16(kVK_Delete), "⌫": UInt16(kVK_Delete),
            "forwarddelete": UInt16(kVK_ForwardDelete), "⌦": UInt16(kVK_ForwardDelete),
            "left": UInt16(kVK_LeftArrow), "←": UInt16(kVK_LeftArrow), "right": UInt16(kVK_RightArrow), "→": UInt16(kVK_RightArrow),
            "up": UInt16(kVK_UpArrow), "↑": UInt16(kVK_UpArrow), "down": UInt16(kVK_DownArrow), "↓": UInt16(kVK_DownArrow),
            "home": UInt16(kVK_Home), "end": UInt16(kVK_End), "pageup": UInt16(kVK_PageUp), "pagedown": UInt16(kVK_PageDown),
            "minus": UInt16(kVK_ANSI_Minus), "equal": UInt16(kVK_ANSI_Equal), "comma": UInt16(kVK_ANSI_Comma),
            "period": UInt16(kVK_ANSI_Period), "slash": UInt16(kVK_ANSI_Slash), "backslash": UInt16(kVK_ANSI_Backslash),
            "semicolon": UInt16(kVK_ANSI_Semicolon), "quote": UInt16(kVK_ANSI_Quote), "backquote": UInt16(kVK_ANSI_Grave)
        ]
        let codes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        for (index, code) in codes.enumerated() { result["f\(index + 1)"] = code }
        return result
    }()
}

/// Suspends global shortcut interception while any shortcut recorder in Settings is capturing input.
@MainActor
enum ShortcutRecording {
    private static var active: (token: UUID, interrupt: () -> Void)?
    static var onChange: ((Bool) -> Void)?
    static var isActive: Bool { active != nil }

    static func begin(_ token: UUID, onInterrupt: @escaping () -> Void) {
        let wasActive = active != nil
        if let current = active, current.token != token {
            active = nil
            current.interrupt()
        }
        active = (token, onInterrupt)
        if !wasActive { onChange?(true) }
    }

    static func end(_ token: UUID) {
        guard active?.token == token else { return }
        active = nil
        onChange?(false)
    }
}
