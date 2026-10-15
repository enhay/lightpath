import AppKit
import ApplicationServices
import Carbon

struct EventMonitorSnapshot {
    var isRunning = false
    var keyDownCount = 0
    var flagsChangedCount = 0
    var mouseDownCount = 0
}

@MainActor
final class GlobalEventMonitor {
    // TODO(owner): 实际使用中有误触或漏触时再调整
    private static let maximumPressDuration: TimeInterval = 0.250
    private static let maximumPressInterval: TimeInterval = 0.300

    private(set) var snapshot = EventMonitorSnapshot()
    var dialogInterceptor: ((CGEventType, CGEvent) -> Bool)?
    var diagnosticObserver: ((CGEventType, CGEvent) -> Void)?
    var diagnosticInterceptor: ((CGEventType, CGEvent) -> Bool)?
    var onDoubleCommand: (() -> Void)?
    var onEscape: (() -> Bool)?
    private let focusTracker: FocusTracker
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var commandDownAt: TimeInterval?
    private var previousPressAt: TimeInterval?
    private var commandIsDown = false
    private var invalidPress = false
    private var launcherBinding: ShortcutBinding?
    private var ignoreFullScreen = true
    private var heldLauncherKey: UInt16?

    init(focusTracker: FocusTracker) { self.focusTracker = focusTracker }

    var isSecureInputEnabled: Bool { IsSecureEventInputEnabled() }

    func configureLauncher(hotkey: String, ignoreFullScreen: Bool) {
        let binding: ShortcutBinding?
        if hotkey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "doublecommand" {
            binding = nil
        } else {
            guard let parsed = ShortcutBinding.parse(hotkey), parsed.isSuitableForLauncher else { return }
            binding = parsed
        }
        guard launcherBinding != binding || self.ignoreFullScreen != ignoreFullScreen else { return }
        launcherBinding = binding
        self.ignoreFullScreen = ignoreFullScreen
        heldLauncherKey = nil
        resetGesture()
    }

    private var canInvokeLauncher: Bool {
        !isSecureInputEnabled && (!ignoreFullScreen || !focusTracker.snapshot.isFullScreen)
    }

    private func invokeLauncher() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canInvokeLauncher else { return }
            self.onDoubleCommand?()
        }
    }

    func rebuild() {
        stop()
        guard AXIsProcessTrusted() else { return }
        // An active tap holds every matching event until the main thread returns, so pointer motion and
        // scrolling stay out of it; button presses are enough to break the double-⌘ gesture.
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown,
                                  .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                  .otherMouseDown, .otherMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            // The event source is installed exclusively on the main run loop.
            let shouldPass = MainActor.assumeIsolated {
                let monitor = Unmanaged<GlobalEventMonitor>.fromOpaque(context).takeUnretainedValue()
                return monitor.handle(type, event)
            }
            return shouldPass ? Unmanaged.passUnretained(event) : nil
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                         options: .defaultTap, eventsOfInterest: mask,
                                         callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
        CGEvent.tapEnable(tap: tap, enable: true)
        snapshot.isRunning = true
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        snapshot.isRunning = false
        heldLauncherKey = nil
        resetGesture()
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            heldLauncherKey = nil
            resetGesture()
            return true
        }
        switch type {
        case .keyDown: snapshot.keyDownCount += 1
        case .flagsChanged: snapshot.flagsChangedCount += 1
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: snapshot.mouseDownCount += 1
        default: break
        }
        diagnosticObserver?(type, event)
        if dialogInterceptor?(type, event) == true { resetGesture(); return false }
        if diagnosticInterceptor?(type, event) == true { resetGesture(); return false }
        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp, heldLauncherKey == keyCode {
            heldLauncherKey = nil
            return false
        }
        if type == .keyDown, heldLauncherKey == keyCode { return false }
        if type == .keyDown, let launcherBinding, launcherBinding.matches(event),
           event.getIntegerValueField(.keyboardEventAutorepeat) == 0, canInvokeLauncher {
            heldLauncherKey = keyCode
            resetGesture()
            invokeLauncher()
            return false
        }
        if type == .keyDown, event.getIntegerValueField(.keyboardEventKeycode) == 53,
           onEscape?() == true { resetGesture(); return false }
        guard launcherBinding == nil else { return true }
        guard type == .flagsChanged else {
            // Any key or mouse button activity between the presses invalidates the gesture.
            invalidPress = true
            previousPressAt = nil
            return true
        }
        let command = event.flags.contains(.maskCommand)
        let modifierKey = event.getIntegerValueField(.keyboardEventKeycode)
        if modifierKey != 54 && modifierKey != 55 {
            invalidPress = true
            previousPressAt = nil
            commandIsDown = command
            return true
        }
        let otherModifier = !event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]).isEmpty
        if otherModifier { invalidPress = true; previousPressAt = nil }
        let now = TimeInterval(event.timestamp) / 1_000_000_000
        if command && !commandIsDown {
            commandDownAt = now
            invalidPress = otherModifier
        } else if !command && commandIsDown, let started = commandDownAt {
            if !invalidPress && now - started <= Self.maximumPressDuration {
                if let previous = previousPressAt, started - previous <= Self.maximumPressInterval {
                    previousPressAt = nil
                    if canInvokeLauncher { invokeLauncher() }
                } else { previousPressAt = started }
            } else { previousPressAt = nil }
            commandDownAt = nil
        }
        commandIsDown = command
        return true
    }

    private func resetGesture() {
        commandDownAt = nil
        previousPressAt = nil
        commandIsDown = false
        invalidPress = false
    }
}
