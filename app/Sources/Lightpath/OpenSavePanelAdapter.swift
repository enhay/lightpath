import AppKit
import ApplicationServices

struct FileWindowTab: Sendable {
    let id: String
    let title: String
    let path: String
}

protocol FileWindowAdapter: Sendable {
    var isOpenedFolderProvider: Bool { get }
    var isQuickSwitchTarget: Bool { get }
    func getCurrentFolder() async throws -> String?
    func getTabs() async throws -> [FileWindowTab]
    func getCurrentTab() async throws -> FileWindowTab?
    func openFolder(_ path: String) async throws
    func openFile(_ path: String) async throws
    func openFolderAndSelectFile(_ path: String) async throws
}

struct DialogLocation: Sendable {
    let frame: CGRect
    let folder: String?
    let selectedFiles: [String]
    let selectedNames: [String]
    let listFocused: Bool
    let prefersFolders: Bool

    func moved(to frame: CGRect) -> DialogLocation {
        DialogLocation(frame: frame, folder: folder, selectedFiles: selectedFiles, selectedNames: selectedNames, listFocused: listFocused, prefersFolders: prefersFolders)
    }
}

// AX references are immutable handles. All reads and writes below run outside the main actor.
final class OpenSavePanelAdapter: FileWindowAdapter, @unchecked Sendable {
    let pid: pid_t
    let sourceApp: String
    let bundleIdentifier: String
    let element: AXUIElement
    let identity: String
    let isSavePanel: Bool
    let isOpenedFolderProvider = false
    let isQuickSwitchTarget = false
    private let fileList: AXUIElement?
    private let locationControl: AXUIElement?

    init(pid: pid_t, sourceApp: String, bundleIdentifier: String, element: AXUIElement) {
        self.pid = pid
        self.sourceApp = sourceApp
        self.bundleIdentifier = bundleIdentifier
        self.element = element
        identity = "\(pid):\(CFHash(element))"
        isSavePanel = Self.string(element, kAXIdentifierAttribute) == "save-panel"
        AXUIElementSetMessagingTimeout(element, 0.2)
        let controls = Self.nodes(element, limit: 180, descendIntoFiles: false)
        fileList = controls.first { FocusTracker.isFileListContainer($0) }
        locationControl = controls.first { Self.string($0, kAXIdentifierAttribute) == "where popup" }
    }

    static func discover(pid: pid_t, sourceApp: String, bundleIdentifier: String,
                         reusing known: [OpenSavePanelAdapter] = []) -> OpenSavePanelAdapter? {
        guard let element = focusedPanel(pid: pid) else { return nil }
        // Building an adapter scans the whole panel, which takes hundreds of milliseconds for a sandboxed app's remote panel.
        if let existing = known.first(where: { CFEqual($0.element, element) }) { return existing.refreshedIfNeeded() }
        return OpenSavePanelAdapter(pid: pid, sourceApp: sourceApp, bundleIdentifier: bundleIdentifier, element: element)
    }

    // Runs after every click and key release in the front app, so it reads only the focus chain and the focused
    // window's direct children: a panel is the window itself (TextEdit) or one of its sheet children (VS Code).
    private static func focusedPanel(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var node = PlatformProbeSupport.element(app, kAXFocusedUIElementAttribute)
        for _ in 0..<32 {
            guard let current = node else { break }
            if isPanel(current) { return current }
            node = PlatformProbeSupport.element(current, kAXParentAttribute)
        }
        guard let window = PlatformProbeSupport.element(app, kAXFocusedWindowAttribute) else { return nil }
        return ([window] + PlatformProbeSupport.children(window)).first(where: isPanel)
    }

    static func isPanel(_ element: AXUIElement) -> Bool {
        ["open-panel", "save-panel"].contains(string(element, kAXIdentifierAttribute))
    }

    var observationElements: [AXUIElement] { [element, fileList, locationControl].compactMap { $0 } }

    func refreshedIfNeeded() -> OpenSavePanelAdapter {
        if let fileList, FocusTracker.isFileListContainer(fileList),
           let locationControl, Self.string(locationControl, kAXIdentifierAttribute) == "where popup" { return self }
        // AppKit replaces these controls on navigation while retaining the same panel element.
        return OpenSavePanelAdapter(pid: pid, sourceApp: sourceApp, bundleIdentifier: bundleIdentifier, element: element)
    }

    // The window a sheet panel hangs from; nil when the panel is a window itself.
    var hostWindow: AXUIElement? {
        guard Self.string(element, kAXRoleAttribute) != kAXWindowRole else { return nil }
        var node = PlatformProbeSupport.element(element, kAXParentAttribute)
        for _ in 0..<6 {
            guard let current = node else { return nil }
            if Self.string(current, kAXRoleAttribute) == kAXWindowRole { return current }
            node = PlatformProbeSupport.element(current, kAXParentAttribute)
        }
        return nil
    }

    // Window geometry alone, for following a moved or resized dialog without rereading its contents.
    func currentFrame() -> CGRect? {
        Self.isPanel(element) ? Self.frame(element) : nil
    }

    func readLocation() -> DialogLocation? {
        guard Self.isPanel(element), Self.value(element, kAXEnabledAttribute) as? Bool != false,
              let frame = Self.frame(element) else { return nil }
        let controls = refreshedIfNeeded()
        let fileList = controls.fileList
        let locationControl = controls.locationControl
        var folder = ([element, locationControl, fileList].compactMap { $0 }).compactMap(Self.path).first
        var prefersFolders = isSavePanel
        var selectedFiles: [String] = []
        var selectedNames: [String] = []
        if let fileList {
            let lists: [AXUIElement]
            if Self.string(fileList, kAXRoleAttribute) == kAXBrowserRole {
                lists = Self.columnLists(fileList).sorted { (Self.frame($0)?.minX ?? 0) < (Self.frame($1)?.minX ?? 0) }
            } else { lists = [fileList] }
            for (index, list) in lists.enumerated() {
                let selections = (Self.value(list, kAXSelectedChildrenAttribute) as? [AXUIElement])
                    ?? (Self.value(list, kAXSelectedRowsAttribute) as? [AXUIElement])
                let selectedPaths = (selections ?? []).flatMap { Self.nodes($0, limit: 24, descendIntoFiles: true) }.compactMap(Self.path)
                if index == lists.count - 1 {
                    // NSOpenPanel can confirm the current directory without a selected child.
                    if !isSavePanel, selections?.isEmpty == true,
                       let button = PlatformProbeSupport.element(element, kAXDefaultButtonAttribute) {
                        prefersFolders = Self.value(button, kAXEnabledAttribute) as? Bool == true
                    }
                    let children = PlatformProbeSupport.children(list)
                    let samplePaths = children.prefix(12).flatMap { Self.nodes($0, limit: 16, descendIntoFiles: true) }.compactMap(Self.path)
                    let parents = Set(samplePaths.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path })
                    // An ordinary file column contains siblings. Mixed-parent virtual results are not a folder.
                    if parents.count == 1 { folder = parents.first }
                    selectedFiles = Array(Set(selectedPaths)).filter { path in
                        var directory: ObjCBool = false
                        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
                    }
                    selectedNames = selectedFiles.map { URL(fileURLWithPath: $0).lastPathComponent }
                } else if index == lists.count - 2, selectedPaths.count == 1 {
                    var directory: ObjCBool = false
                    if let selected = selectedPaths.first, FileManager.default.fileExists(atPath: selected, isDirectory: &directory), directory.boolValue {
                        folder = selected
                    }
                }
            }
        }
        let focus = PlatformProbeSupport.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute)
        let inPanel = focus.map { Self.hasAncestor($0, element) } ?? false
        let listFocused = inPanel && (focus.map { FocusTracker.hasFileListAncestor($0) } ?? false)
        return DialogLocation(frame: frame, folder: folder, selectedFiles: Array(Set(selectedFiles)).sorted(),
                              selectedNames: selectedNames, listFocused: listFocused, prefersFolders: prefersFolders)
    }

    func getCurrentFolder() async throws -> String? {
        await Task.detached { self.readLocation()?.folder }.value
    }

    func getTabs() async throws -> [FileWindowTab] {
        guard let folder = try await getCurrentFolder() else { return [] }
        return [FileWindowTab(id: identity, title: URL(fileURLWithPath: folder).lastPathComponent, path: folder)]
    }
    func getCurrentTab() async throws -> FileWindowTab? { try await getTabs().first }
    func openFolder(_ path: String) async throws { try await navigate(path, isFolder: true) }
    func openFile(_ path: String) async throws { try await navigate(path, isFolder: false) }
    func openFolderAndSelectFile(_ path: String) async throws { try await openFile(path) }

    @discardableResult
    func navigate(_ path: String, isFolder: Bool) async throws -> DialogLocation {
        let operation = Task.detached { try await self.navigateOffMain(path, isFolder: isFolder) }
        return try await withTaskCancellationHandler(operation: { try await operation.value }, onCancel: { operation.cancel() })
    }

    private func navigateOffMain(_ path: String, isFolder: Bool) async throws -> DialogLocation {
        guard path.hasPrefix("/") else { throw ItemExecutionError(message: L10n.text("需要完整文件路径")) }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue == isFolder else {
            throw ItemExecutionError(message: L10n.text("文件或文件夹已不存在：%1$@", String(describing: path)))
        }
        try Task.checkCancellation()
        guard Self.activePanelMatches(self) else { throw ItemExecutionError(message: L10n.text("焦点已离开目标对话框，未发送路径")) }
        let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if isFolder, let location = readLocation(), location.folder == resolvedPath { return location }
        // Go to Folder can omit a symlink from its suggestions. Use the same destination we verify below.
        let chooseSuggestion = if #available(macOS 27.3, *) { bundleIdentifier == "com.google.Chrome" && !isSavePanel } else { false }
        let fieldPath = chooseSuggestion ? resolvedPath : path
        try await expandSavePanelForNavigation()
        try Task.checkCancellation()
        guard Self.activePanelMatches(self) else { throw ItemExecutionError(message: L10n.text("焦点已离开目标对话框，未发送路径")) }
        guard PlatformProbeSupport.postKey(5, flags: [.maskCommand, .maskShift], pid: pid) else {
            throw ItemExecutionError(message: L10n.text("前台应用已变化，未发送路径"))
        }
        var pathField: AXUIElement?
        for attempt in 0...40 {
            guard try await panelAvailableDuringTransition(attempt: attempt) else { continue }
            if let focused = PlatformProbeSupport.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute),
               Self.string(focused, kAXIdentifierAttribute) == "PathTextField",
               Self.hasAncestor(focused, element), Self.hasGoToAncestor(focused) {
                pathField = focused
                break
            }
        }
        guard let field = pathField else { throw ItemExecutionError(message: L10n.text("未找到“前往文件夹”输入框，未写入路径")) }
        try Task.checkCancellation()
        guard Self.frontPID() == pid,
              let focusedForWrite = PlatformProbeSupport.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute),
              CFEqual(field, focusedForWrite), Self.hasAncestor(field, element), Self.hasGoToAncestor(field) else {
            throw ItemExecutionError(message: L10n.text("焦点已变化，未写入路径"))
        }
        try Task.checkCancellation()
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, fieldPath as CFString) == .success else {
            throw ItemExecutionError(message: L10n.text("无法写入目标路径"))
        }
        try Task.checkCancellation()
        guard let sheet = Self.goToSheet(containing: field), Self.hasAncestor(sheet, element),
              isCurrentPath(field, path: fieldPath) else {
            throw ItemExecutionError(message: L10n.text("焦点或路径已变化，未确认跳转"))
        }
        try Task.checkCancellation()
        // Confirm only Go to Folder. The user confirms Open/Save.
        if chooseSuggestion {
            try await chooseGoToSuggestion(fieldPath, field: field, sheet: sheet)
        } else if !PlatformProbeSupport.postKey(36, pid: pid) {
            throw ItemExecutionError(message: L10n.text("前台应用已变化，未确认跳转"))
        }
        var selectionWritten = false
        for attempt in 0...40 {
            guard try await panelAvailableDuringTransition(attempt: attempt) else { continue }
            if let focus = PlatformProbeSupport.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute), Self.hasGoToAncestor(focus) { continue }
            guard let location = readLocation() else { continue }
            if isFolder {
                if location.folder == resolvedPath { return location }
            } else if location.selectedFiles.contains(resolvedPath) {
                return location
            } else if isSavePanel, !selectionWritten,
                      location.folder == URL(fileURLWithPath: resolvedPath).deletingLastPathComponent().path {
                selectionWritten = try selectSaveFile(resolvedPath)
            }
        }
        throw ItemExecutionError(message: L10n.text("已发送跳转，但未能读回目标目录或文件选择，请检查对话框"))
    }

    private func isCurrentPath(_ field: AXUIElement, path: String) -> Bool {
        guard Self.frontPID() == pid,
              let focused = PlatformProbeSupport.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return false }
        return CFEqual(field, focused) && Self.string(field, kAXValueAttribute) == path
    }

    // On macOS 27.3, Return while Chrome's Go to Folder sheet closes can crash the panel service
    // in NSTextInputContext. Chrome then reports a cancelled file picker. The suggestion row has
    // no AXPress action. Double-click only the exact, selected suggestion inside this sheet.
    private func chooseGoToSuggestion(_ path: String, field: AXUIElement, sheet: AXUIElement) async throws {
        let changed = ItemExecutionError(message: L10n.text("焦点或路径已变化，未确认跳转"))
        for attempt in 0...40 {
            guard try await panelAvailableDuringTransition(attempt: attempt) else { continue }
            guard isCurrentPath(field, path: path), Self.hasAncestor(field, sheet), Self.hasAncestor(sheet, element) else { throw changed }
            guard let table = Self.nodes(sheet, limit: 12, descendIntoFiles: false).first(where: { Self.string($0, kAXRoleAttribute) == kAXTableRole }),
                  let rows = Self.value(table, kAXSelectedRowsAttribute) as? [AXUIElement], rows.count == 1,
                  let row = rows.first, let frame = Self.frame(row), let bounds = Self.frame(sheet),
                  let suggestion = Self.nodes(row, limit: 6, descendIntoFiles: true).first(where: { Self.string($0, kAXRoleAttribute) == kAXListRole }),
                  let point = Self.goToSuggestionPoint(path: path, identifier: Self.string(suggestion, kAXIdentifierAttribute),
                                                       row: frame, sheet: bounds) else { continue }
            try await doubleClickSuggestion(at: point) {
                var hit: AXUIElement?
                return Self.hasAncestor(row, sheet) && Self.hasAncestor(suggestion, row)
                    && Self.string(suggestion, kAXIdentifierAttribute) == path
                    && Self.value(row, kAXSelectedAttribute) as? Bool == true
                    && self.isCurrentPath(field, path: path)
                    && AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success
                    && hit.map { Self.hasAncestor($0, row) } == true
            }
            return
        }
        throw ItemExecutionError(message: L10n.text("未找到匹配路径，请在“前往文件夹”中手动选择"))
    }

    // Suggestions update asynchronously. A highlighted row can still be for the previous path.
    static func goToSuggestionPoint(path: String, identifier: String, row: CGRect, sheet: CGRect) -> CGPoint? {
        guard identifier == path, !row.isEmpty else { return nil }
        let point = CGPoint(x: row.midX.rounded(), y: row.midY.rounded())
        return row.contains(point) && sheet.contains(point) ? point : nil
    }

    private func doubleClickSuggestion(at point: CGPoint, stillSelected: () -> Bool) async throws {
        let changed = ItemExecutionError(message: L10n.text("焦点或路径已变化，未确认跳转"))
        guard let cursor = CGEvent(source: nil)?.location else { throw changed }
        // Session events reach the remote panel. Don't move the pointer back if the user has moved it.
        defer {
            if CGEvent(source: nil)?.location == point { CGWarpMouseCursorPosition(cursor) }
        }
        for count in 1...2 {
            try Task.checkCancellation()
            guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left),
                  stillSelected(), Self.frontPID() == pid, !CGEventSource.buttonState(.combinedSessionState, button: .left),
                  count == 1 || CGEvent(source: nil)?.location == point else { throw changed }
            try Task.checkCancellation()
            for event in [down, up] {
                event.flags = []
                event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                event.post(tap: .cgSessionEventTap)
            }
            if count == 1 { try await Task.sleep(for: .milliseconds(35)) }
        }
    }

    private func selectSaveFile(_ path: String) throws -> Bool {
        guard let browser = refreshedIfNeeded().fileList else { return false }
        let list: AXUIElement?
        if Self.string(browser, kAXRoleAttribute) == kAXBrowserRole {
            list = Self.columnLists(browser).max { (Self.frame($0)?.minX ?? 0) < (Self.frame($1)?.minX ?? 0) }
        } else { list = browser }
        guard let list else { return false }
        for child in PlatformProbeSupport.children(list) {
            guard let file = Self.nodes(child, limit: 24, descendIntoFiles: true).first(where: { Self.path($0) == path }) else { continue }
            guard Self.value(file, kAXEnabledAttribute) as? Bool != false else {
                throw ItemExecutionError(message: L10n.text("保存对话框当前不允许选择这个文件"))
            }
            var writable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(list, kAXSelectedChildrenAttribute as CFString, &writable) == .success,
                  writable.boolValue else { throw ItemExecutionError(message: L10n.text("保存对话框不允许选中这个文件")) }
            try Task.checkCancellation()
            guard Self.activePanelMatches(self), Self.hasAncestor(list, element), Self.hasAncestor(child, list),
                  Self.hasAncestor(file, child), Self.path(file) == path,
                  FileManager.default.fileExists(atPath: path) else {
                throw ItemExecutionError(message: L10n.text("目标文件或对话框已变化，未选中文件"))
            }
            try Task.checkCancellation()
            // AppKit can apply this selection yet return attributeUnsupported; only the subsequent URL readback proves success.
            _ = AXUIElementSetAttributeValue(list, kAXSelectedChildrenAttribute as CFString, [child] as CFArray)
            return true
        }
        return false
    }

    private func expandSavePanelForNavigation() async throws {
        guard isSavePanel,
              let disclosure = Self.nodes(element, limit: 180, descendIntoFiles: false).first(where: {
                  Self.string($0, kAXIdentifierAttribute) == "NS_OPEN_SAVE_DISCLOSURE_TRIANGLE"
              }),
              (Self.value(disclosure, kAXValueAttribute) as? NSNumber)?.intValue == 0 else { return }
        // A collapsed save panel exposes only a folder name, so navigation needs its native file browser for readback.
        try Task.checkCancellation()
        guard Self.activePanelMatches(self), Self.hasAncestor(disclosure, element) else {
            throw ItemExecutionError(message: L10n.text("焦点已离开目标保存对话框，未展开"))
        }
        try Task.checkCancellation()
        guard AXUIElementPerformAction(disclosure, kAXPressAction as CFString) == .success else {
            throw ItemExecutionError(message: L10n.text("无法展开保存对话框，未发送路径"))
        }
        for attempt in 0...40 {
            guard try await panelAvailableDuringTransition(attempt: attempt) else { continue }
            let controls = Self.nodes(element, limit: 180, descendIntoFiles: false)
            if controls.contains(where: { FocusTracker.isFileListContainer($0) }) { return }
        }
        throw ItemExecutionError(message: L10n.text("保存对话框尚未显示文件列表，未发送路径"))
    }

    private func panelAvailableDuringTransition(attempt: Int) async throws -> Bool {
        // The panel may already be ready by the time the previous AX call returns.
        if attempt == 0 { try Task.checkCancellation() }
        else { try await Task.sleep(for: .milliseconds(50)) }
        guard Self.frontPID() == pid else { throw ItemExecutionError(message: L10n.text("已停止跳转：前台应用已变化")) }
        var identifier: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &identifier)
        // AppKit transiently returns cannotComplete while its Go to Folder sheet animates.
        if result == .cannotComplete { return false }
        guard result == .success, let name = identifier as? String, ["open-panel", "save-panel"].contains(name) else {
            throw ItemExecutionError(message: L10n.text("已停止跳转：目标对话框已关闭或变化"))
        }
        return true
    }

    static func activePanelMatches(_ panel: OpenSavePanelAdapter) -> Bool {
        guard frontPID() == panel.pid, isPanel(panel.element) else { return false }
        let app = AXUIElementCreateApplication(panel.pid)
        guard let window = PlatformProbeSupport.element(app, kAXFocusedWindowAttribute),
              CFEqual(window, panel.element) || hasAncestor(panel.element, window) else { return false }
        // A new modal sheet must never be bypassed by raising an older panel.
        let sheets = value(panel.element, "AXSheets") as? [AXUIElement] ?? []
        guard sheets.isEmpty else { return false }
        if !CFEqual(window, panel.element) {
            let siblings = value(window, "AXSheets") as? [AXUIElement] ?? []
            guard siblings.allSatisfy({ CFEqual($0, panel.element) }) else { return false }
        }
        guard let focus = PlatformProbeSupport.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return false }
        if hasAncestor(focus, panel.element) { return !hasGoToAncestor(focus) }
        var owner: pid_t = 0
        AXUIElementGetPid(focus, &owner)
        // A nonactivating Lightpath field can own keyboard focus while its host keeps this exact native window active.
        return owner == getpid()
    }
    static func frontPID() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    static func value(_ node: AXUIElement, _ attribute: String) -> CFTypeRef? { PlatformProbeSupport.value(node, attribute) }
    static func string(_ node: AXUIElement, _ attribute: String) -> String { value(node, attribute) as? String ?? "" }
    static func path(_ node: AXUIElement) -> String? {
        for attribute in ["AXURL", kAXDocumentAttribute, "AXPath"] {
            guard let raw = value(node, attribute) else { continue }
            let url = (raw as? URL) ?? (raw as? String).flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : URL(string: $0) }
            if let url, url.isFileURL {
                let resolved = (url as NSURL).filePathURL ?? url
                return resolved.standardizedFileURL.path
            }
        }
        return nil
    }
    static func frame(_ node: AXUIElement) -> CGRect? {
        guard let position = value(node, kAXPositionAttribute), let size = value(node, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point), AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: point, size: dimensions)
    }
    static func hasAncestor(_ child: AXUIElement, _ ancestor: AXUIElement) -> Bool {
        var node: AXUIElement? = child
        for _ in 0..<32 {
            guard let current = node else { return false }
            if CFEqual(current, ancestor) { return true }
            node = PlatformProbeSupport.element(current, kAXParentAttribute)
        }
        return false
    }
    static func hasGoToAncestor(_ child: AXUIElement) -> Bool {
        goToSheet(containing: child) != nil
    }
    private static func goToSheet(containing child: AXUIElement) -> AXUIElement? {
        var node: AXUIElement? = child
        for _ in 0..<8 {
            guard let current = node else { return nil }
            if string(current, kAXIdentifierAttribute) == "GoToWindow" { return current }
            node = PlatformProbeSupport.element(current, kAXParentAttribute)
        }
        return nil
    }
    static func columnLists(_ browser: AXUIElement) -> [AXUIElement] {
        var pending = [browser]
        var lists: [AXUIElement] = []
        var seen = Set<CFHashCode>()
        while let node = pending.popLast(), seen.count < 128 {
            guard seen.insert(CFHash(node)).inserted else { continue }
            if string(node, kAXRoleAttribute) == kAXListRole { lists.append(node); continue }
            pending += PlatformProbeSupport.children(node)
            pending += value(node, kAXContentsAttribute) as? [AXUIElement] ?? []
            pending += value(node, kAXColumnsAttribute) as? [AXUIElement] ?? []
        }
        return lists
    }

    static func nodes(_ root: AXUIElement, limit: Int, descendIntoFiles: Bool) -> [AXUIElement] {
        var result: [AXUIElement] = []
        var queue: [AXUIElement] = [root]
        var seen = Set<CFHashCode>()
        var index = 0
        while index < queue.count, result.count < limit {
            let node = queue[index]
            index += 1
            guard seen.insert(CFHash(node)).inserted else { continue }
            result.append(node)
            if !descendIntoFiles, FocusTracker.isFileListContainer(node) { continue }
            queue += PlatformProbeSupport.children(node)
            queue += value(node, kAXContentsAttribute) as? [AXUIElement] ?? []
            queue += value(node, kAXColumnsAttribute) as? [AXUIElement] ?? []
            queue += value(node, "AXSheets") as? [AXUIElement] ?? []
        }
        return result
    }
}
