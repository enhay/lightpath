import AppKit
import ApplicationServices
import LightpathCore

struct FinderLocation: Sendable {
    let folder: String?
    let selectedPaths: [String]
    let actionItems: [SearchItem]
    let bounds: CGRect
    let listFocused: Bool
}

final class FinderAdapter: FileWindowAdapter, @unchecked Sendable {
    enum Discovery: Sendable {
        case window(FinderAdapter, FinderLocation)
        case unavailable
        case automationDenied
    }
    let pid: pid_t
    let windowID: Int
    let window: AXUIElement
    let fileList: AXUIElement
    let sourceApp: String
    let isOpenedFolderProvider = true
    let isQuickSwitchTarget = true

    private init(pid: pid_t, windowID: Int, window: AXUIElement, fileList: AXUIElement, sourceApp: String) {
        self.pid = pid; self.windowID = windowID; self.window = window; self.fileList = fileList; self.sourceApp = sourceApp
    }

    static func discover(pid: pid_t, sourceApp: String, reusing previous: FinderAdapter? = nil) async -> Discovery {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        // This runs after every click and key release in Finder. A full window scan costs about 150 ms of
        // Finder's main thread, so the focus chain and the previous list are tried first.
        guard let window = PlatformProbeSupport.element(app, kAXFocusedWindowAttribute),
              OpenSavePanelAdapter.string(window, kAXIdentifierAttribute) == "FinderWindow" else { return .unavailable }
        // Without a known list the first read is rare enough to keep its selection.
        let withSelection = (focusedFileList(app, window: window) ?? previous?.fileList).map(selectionIsReadable) ?? true
        let report: String
        do {
            report = try await readReport(withSelection: withSelection)
        } catch let error as NSError {
            if error.domain == NSOSStatusErrorDomain, error.code == Int(errAEEventNotPermitted) { return .automationDenied }
            return .unavailable
        }
        guard let windowID = report.split(separator: "\0").first.flatMap({ Int($0) }),
              let list = focusedFileList(app, window: window)
                ?? reusableFileList(previous, window: window, windowID: windowID)
                ?? OpenSavePanelAdapter.nodes(window, limit: 180, descendIntoFiles: false).first(where: FocusTracker.isFileListContainer),
              OpenSavePanelAdapter.frontPID() == pid,
              let current = PlatformProbeSupport.element(app, kAXFocusedWindowAttribute), CFEqual(window, current) else { return .unavailable }
        let adapter = FinderAdapter(pid: pid, windowID: windowID, window: window, fileList: list, sourceApp: sourceApp)
        guard let location = adapter.location(from: report) else { return .unavailable }
        return .window(adapter, location)
    }

    private static func focusedFileList(_ app: AXUIElement, window: AXUIElement) -> AXUIElement? {
        var node = PlatformProbeSupport.element(app, kAXFocusedUIElementAttribute)
        var list: AXUIElement?
        for _ in 0..<32 {
            guard let current = node else { return nil }
            if CFEqual(current, window) { return list }
            // Keep the outermost match, as the top-down window scan would.
            if FocusTracker.isFileListContainer(current) { list = current }
            node = PlatformProbeSupport.element(current, kAXParentAttribute)
        }
        return nil
    }

    // Each Finder tab has its own window id, so a matching id means the same tab and view.
    private static func reusableFileList(_ previous: FinderAdapter?, window: AXUIElement, windowID: Int) -> AXUIElement? {
        guard let previous, previous.windowID == windowID, CFEqual(previous.window, window),
              FocusTracker.isFileListContainer(previous.fileList),
              OpenSavePanelAdapter.hasAncestor(previous.fileList, window) else { return nil }
        return previous.fileList
    }

    func isActive() -> Bool {
        guard OpenSavePanelAdapter.frontPID() == pid,
              let focused = PlatformProbeSupport.element(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
              CFEqual(window, focused), (OpenSavePanelAdapter.value(window, "AXSheets") as? [AXUIElement] ?? []).isEmpty else { return false }
        return true
    }

    func readLocation() async -> FinderLocation? {
        guard isActive(), let report = try? await Self.readReport(windowID: windowID, withSelection: Self.selectionIsReadable(fileList)) else { return nil }
        return location(from: report)
    }

    // Finder resolves a selection one item at a time, about 20 ms each, and the script queue is serial:
    // 3000 selected files hold every other Finder and dialog read for a minute.
    private static let selectionReadLimit = 20

    private static func selectionCount(_ list: AXUIElement) -> Int? {
        func count(_ element: AXUIElement, _ attribute: String) -> Int? {
            var n = 0
            return AXUIElementGetAttributeValueCount(element, attribute as CFString, &n) == .success ? n : nil
        }
        switch OpenSavePanelAdapter.string(list, kAXRoleAttribute) {
        case kAXOutlineRole: return count(list, kAXSelectedRowsAttribute)
        // Every column lists its own selection; the widest one is the item selection.
        case kAXBrowserRole: return OpenSavePanelAdapter.columnLists(list).compactMap { count($0, kAXSelectedChildrenAttribute) }.max() ?? 0
        // Icon and gallery views only realize the items on screen, which still exceeds the limit for a large selection.
        default: return count(list, kAXSelectedChildrenAttribute)
        }
    }

    // An unreadable count counts as too large, so the stall can never come back through a failed read.
    private static func selectionIsReadable(_ list: AXUIElement) -> Bool {
        selectionCount(list).map { $0 <= selectionReadLimit } ?? false
    }

    static func frontListWithReadableSelection(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let window = PlatformProbeSupport.element(app, kAXFocusedWindowAttribute),
              let list = focusedFileList(app, window: window)
                ?? OpenSavePanelAdapter.nodes(window, limit: 180, descendIntoFiles: false).first(where: FocusTracker.isFileListContainer)
        else { return nil }
        return selectionIsReadable(list) ? list : nil
    }

    private static func readReport(windowID: Int? = nil, withSelection: Bool = true) async throws -> String {
        let check = windowID.map { "if (id of w) is not \($0) then error \"Finder window changed\"" } ?? ""
        let selection = withSelection ? """
            repeat with selectedItem in (get selection)
                try
                    set report to report & (POSIX path of (selectedItem as alias)) & (ASCII character 0)
                on error
                    set report to report & "unavailable" & (ASCII character 0)
                end try
            end repeat
        """ : ""
        return try await runScript("""
        tell application "Finder"
            set w to front Finder window
            \(check)
            set folderPath to ""
            try
                set folderPath to POSIX path of (target of w as alias)
            end try
            set report to (id of w as text) & (ASCII character 0) & folderPath & (ASCII character 0)
            \(selection)
            return report
        end tell
        """)
    }

    private func location(from report: String) -> FinderLocation? {
        guard isActive(), FocusTracker.isFileListContainer(fileList), let windowFrame = OpenSavePanelAdapter.frame(window),
              var bounds = OpenSavePanelAdapter.frame(fileList) else { return nil }
        var ancestor = PlatformProbeSupport.element(fileList, kAXParentAttribute)
        for _ in 0..<12 {
            guard let node = ancestor, !CFEqual(node, window) else { break }
            if let frame = OpenSavePanelAdapter.frame(node) { bounds = bounds.intersection(frame) }
            ancestor = PlatformProbeSupport.element(node, kAXParentAttribute)
        }
        bounds = bounds.intersection(windowFrame)
        guard !bounds.isEmpty, !bounds.isNull else { return nil }
        let parts = report.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, Int(parts[0]) == windowID else { return nil }
        let folder = parts[1].hasPrefix("/") ? URL(fileURLWithPath: parts[1]).standardizedFileURL.path : nil
        let selected = parts.dropFirst(2).filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let focus = PlatformProbeSupport.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute)
        let listFocused = focus.map { OpenSavePanelAdapter.hasAncestor($0, window) && FocusTracker.hasFileListAncestor($0) } ?? false
        // Resolve types off the event tap. An unreadable item invalidates the whole batch.
        let items = selected.compactMap(SearchItem.existingPathItem)
        let complete = items.count == selected.count && !parts.dropFirst(2).contains("unavailable")
        return FinderLocation(folder: folder, selectedPaths: selected, actionItems: complete ? items : [], bounds: bounds, listFocused: listFocused)
    }

    func containsClick(_ point: CGPoint, blankOnly: Bool) -> Bool {
        guard isActive() else { return false }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let hit, OpenSavePanelAdapter.hasAncestor(hit, window) else { return false }
        if !blankOnly { return true }
        var node: AXUIElement? = hit
        for _ in 0..<32 {
            guard let current = node else { return false }
            if CFEqual(current, fileList) { return true }
            let role = OpenSavePanelAdapter.string(current, kAXRoleAttribute)
            if ![kAXScrollAreaRole, kAXListRole, kAXOutlineRole, kAXBrowserRole].contains(role)
                || OpenSavePanelAdapter.path(current) != nil { return false }
            if CFEqual(current, window) { return false }
            node = PlatformProbeSupport.element(current, kAXParentAttribute)
        }
        return false
    }

    func getCurrentFolder() async throws -> String? {
        await Task.detached { await self.readLocation()?.folder }.value
    }

    func getTabs() async throws -> [FileWindowTab] {
        try await Self.openedFolders()
    }

    static func openedPaths(_ tabs: [FileWindowTab], excluding currentFolder: String?) -> [String] {
        var seen = Set<String>()
        return tabs.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path }
            .filter { $0 != currentFolder && seen.insert($0).inserted }
    }

    static func openedFolders() async throws -> [FileWindowTab] {
        try await Task.detached {
            let report = try await Self.runScript("""
            tell application "Finder"
                set windowList to get Finder windows
                set report to ""
                repeat with windowReference in windowList
                    set currentWindow to contents of windowReference
                    try
                        set targetPath to POSIX path of (target of currentWindow as alias)
                        set report to report & (id of currentWindow as text) & (ASCII character 0) & targetPath & (ASCII character 0)
                    end try
                end repeat
                return report
            end tell
            """)
            let parts = report.split(separator: "\0", omittingEmptySubsequences: false)
            var result: [FileWindowTab] = []
            for offset in stride(from: 0, to: max(0, parts.count - 1), by: 2) {
                guard parts[offset + 1].hasPrefix("/") else { continue }
                let url = URL(fileURLWithPath: String(parts[offset + 1])).standardizedFileURL
                result.append(FileWindowTab(id: String(parts[offset]), title: url.lastPathComponent, path: url.path))
            }
            return result
        }.value
    }

    func getCurrentTab() async throws -> FileWindowTab? {
        guard let folder = try await getCurrentFolder() else { return nil }
        return FileWindowTab(id: String(windowID), title: URL(fileURLWithPath: folder).lastPathComponent, path: folder)
    }

    func openFolder(_ path: String) async throws {
        try await navigate(path, selecting: nil)
    }

    func openFile(_ path: String) async throws {
        try Task.checkCancellation()
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { throw ItemExecutionError(message: L10n.text("文件已不存在")) }
        let active = await Task.detached { self.isActive() }.value
        try Task.checkCancellation()
        guard active else { throw ItemExecutionError(message: L10n.text("Finder 窗口已变化，未打开文件")) }
        guard try await MainActor.run(body: {
            try Task.checkCancellation()
            return NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }) else {
            throw ItemExecutionError(message: L10n.text("系统未能打开文件"))
        }
    }

    func openFolderAndSelectFile(_ path: String) async throws {
        try await navigate(URL(fileURLWithPath: path).deletingLastPathComponent().path, selecting: path)
    }

    private func navigate(_ path: String, selecting file: String?) async throws {
        let operation = Task.detached {
            var directory: ObjCBool = false
            guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else {
                throw ItemExecutionError(message: L10n.text("目标文件夹已不存在"))
            }
            try Task.checkCancellation()
            guard self.isActive() else { throw ItemExecutionError(message: L10n.text("Finder 窗口已变化，未跳转")) }
            let selection = file.map { "set selection to {POSIX file \(PlatformProbeSupport.quoted($0)) as alias}" } ?? ""
            let script = """
            tell application "Finder"
                if (id of front Finder window) is not \(self.windowID) then error "Finder window changed"
                set target of Finder window id \(self.windowID) to POSIX file \(PlatformProbeSupport.quoted(path)) as alias
                \(selection)
                set report to POSIX path of (target of Finder window id \(self.windowID) as alias)
                repeat with selectedItem in (get selection)
                    try
                        set report to report & (ASCII character 0) & (POSIX path of (selectedItem as alias))
                    end try
                end repeat
                return report
            end tell
            """
            try Task.checkCancellation()
            let actual = try await Self.runScript(script).split(separator: "\0").map { URL(fileURLWithPath: String($0)).standardizedFileURL.path }
            guard actual.first == URL(fileURLWithPath: path).resolvingSymlinksInPath().path else {
                throw ItemExecutionError(message: L10n.text("Finder 未返回目标文件夹"))
            }
            if let file, !actual.dropFirst().contains(URL(fileURLWithPath: file).resolvingSymlinksInPath().path) {
                throw ItemExecutionError(message: L10n.text("Finder 未选中目标文件"))
            }
        }
        try await withTaskCancellationHandler(operation: { try await operation.value }, onCancel: { operation.cancel() })
    }

    private static func runScript(_ source: String) async throws -> String {
        try await PlatformProbeSupport.runAppleScript(source)
    }
}
