import AppKit
import ApplicationServices

struct FocusSnapshot {
    var pid: pid_t?
    var bundleIdentifier: String?
    var applicationName: String?
    var windowTitle: String?
    var focusedRole: String?
    var focusedSubrole: String?
    var isFullScreen = false
    var isFileListFocused = false
    var hasFileListAncestor = false
    var windowHash: CFHashCode?
    var isExternalApplicationActive = false
}

@MainActor
final class FocusTracker {
    private(set) var snapshot = FocusSnapshot()
    var onApplicationActivated: ((NSRunningApplication) -> Void)?
    var onChange: (() -> Void)?
    var onWillChange: (() -> Void)?
    var onFinderChange: (() -> Void)?
    var onFinderWillChange: (() -> Void)?
    private(set) var focusedWindow: AXUIElement?
    private(set) var focusedElement: AXUIElement?
    private(set) var lastFinderWindow: AXUIElement?
    private(set) var finderLocationRevision: UInt64 = 0
    private var observer: AXObserver?
    private var observedApplication: AXUIElement?
    private var observedWindow: AXUIElement?
    private var workspaceObserver: NSObjectProtocol?
    private var refreshScheduled = false

    func start() {
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in
                if let application { self?.onApplicationActivated?(application) }
                self?.scheduleRefresh(finderLocationChanged: true)
            }
        }
        refresh()
    }

    // Moving or resizing a window posts a burst of notifications; one refresh per burst is enough.
    func scheduleRefresh(finderLocationChanged: Bool = false) {
        if finderLocationChanged { finderLocationRevision &+= 1 }
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task { @MainActor in
            self.refreshScheduled = false
            self.refresh()
        }
    }

    func refresh() {
        onWillChange?()
        onFinderWillChange?()
        defer { onChange?(); onFinderChange?() }
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        // A normal Lightpath window may activate the app. Keep the last external context.
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            snapshot.isExternalApplicationActive = false
            return
        }
        let changed = snapshot.pid != app.processIdentifier
        snapshot = FocusSnapshot(pid: app.processIdentifier,
                                 bundleIdentifier: app.bundleIdentifier,
                                 applicationName: app.localizedName)
        snapshot.isExternalApplicationActive = true
        guard AXIsProcessTrusted() else {
            focusedWindow = nil
            focusedElement = nil
            removeAXObserver()
            return
        }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.2)
        if changed || observer == nil { installAXObserver(application, pid: app.processIdentifier) }
        focusedWindow = element(application, kAXFocusedWindowAttribute)
        focusedElement = element(application, kAXFocusedUIElementAttribute)
        if let window = focusedWindow {
            observeWindow(window)
            snapshot.windowTitle = value(window, kAXTitleAttribute) as? String
            snapshot.windowHash = CFHash(window)
            snapshot.isFullScreen = value(window, "AXFullScreen") as? Bool ?? false
            if app.bundleIdentifier == "com.apple.finder" { lastFinderWindow = window }
        }
        if let focused = focusedElement {
            snapshot.focusedRole = value(focused, kAXRoleAttribute) as? String
            snapshot.focusedSubrole = value(focused, kAXSubroleAttribute) as? String
            snapshot.hasFileListAncestor = Self.hasFileListAncestor(focused)
            snapshot.isFileListFocused = app.bundleIdentifier == "com.apple.finder" && snapshot.hasFileListAncestor
        }
    }

    private func installAXObserver(_ application: AXUIElement, pid: pid_t) {
        removeAXObserver()
        var newObserver: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, context in
            guard let context else { return }
            let tracker = Unmanaged<FocusTracker>.fromOpaque(context).takeUnretainedValue()
            // Same-named folders can change without AXTitleChanged. Focus changes
            // still invalidate the directory; moving/resizing the window does not.
            let locationChanged = [kAXFocusedWindowChangedNotification,
                kAXFocusedUIElementChangedNotification, kAXTitleChangedNotification].contains(notification as String)
            Task { @MainActor in tracker.scheduleRefresh(finderLocationChanged: locationChanged) }
        }
        guard AXObserverCreate(pid, callback, &newObserver) == .success, let newObserver else { return }
        observer = newObserver
        observedApplication = application
        let context = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification] {
            AXObserverAddNotification(newObserver, application, name as CFString, context)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)
    }

    private func removeAXObserver() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        observedApplication = nil
        observedWindow = nil
    }

    private func observeWindow(_ window: AXUIElement) {
        guard let observer else { return }
        if let observedWindow, CFEqual(window, observedWindow) { return }
        let names = [kAXWindowResizedNotification, kAXWindowMovedNotification, kAXTitleChangedNotification]
        if let observedWindow {
            for name in names { AXObserverRemoveNotification(observer, observedWindow, name as CFString) }
        }
        observedWindow = window
        let context = Unmanaged.passUnretained(self).toOpaque()
        for name in names { AXObserverAddNotification(observer, window, name as CFString, context) }
    }

    nonisolated static func hasFileListAncestor(_ focused: AXUIElement) -> Bool {
        var current: AXUIElement? = focused
        var foundList = false
        // AX can contain nested rows/cells. Walk to the window, rejecting editor ancestry first.
        for _ in 0..<32 {
            guard let node = current, let role = axValue(node, kAXRoleAttribute) as? String else { break }
            if [kAXTextAreaRole, kAXComboBoxRole].contains(role) { return false }
            if role == kAXTextFieldRole {
                var editable = DarwinBoolean(false)
                let checked = AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &editable)
                // AppKit represents file labels as text fields too; a writable field is an editor.
                guard checked == .success, !editable.boolValue,
                      axValue(node, "AXURL") != nil else { return false }
            }
            if isFileListContainer(node) { foundList = true }
            if role == kAXWindowRole { break }
            guard let parent = axValue(node, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            current = (parent as! AXUIElement)
        }
        return foundList
    }

    nonisolated static func isFileListContainer(_ node: AXUIElement) -> Bool {
        let role = axValue(node, kAXRoleAttribute) as? String
        let identifier = axValue(node, kAXIdentifierAttribute) as? String
        // Observed in Finder list/icon/gallery views and AppKit's column browser.
        // AXOutline alone also describes the sidebar, so its role is not enough.
        switch (role, identifier) {
        case (kAXOutlineRole, "ListView"), (kAXListRole, "IconView"), (kAXBrowserRole, "ColumnView"),
             (kAXListRole, "GalleryView"):
            return true
        default:
            return false
        }
    }

    nonisolated private static func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }

    private func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }

    private func element(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let result = value(parent, attribute), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }
}
