import AppKit
import ApplicationServices
import Carbon
import Combine
import SwiftUI
import LightpathCore

@MainActor
final class FinderSearchController: NSObject, NSWindowDelegate {
    let model: LauncherModel
    private(set) var adapter: FinderAdapter?
    private(set) var location: FinderLocation?
    private(set) var automationDenied = false
    private(set) var panel: LauncherPanel?
    private let configuration: ConfigurationStore
    private let executor: ItemExecutor
    private let focusTracker: FocusTracker
    private let openSettings: () -> Void
    private var subscriptions = Set<AnyCancellable>()
    private var refreshTask: Task<Void, Never>?
    private var navigationTask: Task<Void, Error>?
    private var needsRefresh = false
    private var generation: UInt64 = 0
    private var cachedListFocused = false
    private var running = false
    private var menuTracking = false
    private var executionTarget: FinderAdapter?
    private var updateScheduled = false
    private var infoHeight: CGFloat = 0
    private var visits = Set<String>()
    private var visitedFolder: String?
    private var lastClick: (time: TimeInterval, point: CGPoint, window: Int)?
    private let previewModel = PreviewModel()
    private var previewPanel: PreviewPanel?

    init(model: LauncherModel, configuration: ConfigurationStore, executor: ItemExecutor,
         focusTracker: FocusTracker, openSettings: @escaping () -> Void) {
        self.model = model; self.configuration = configuration; self.executor = executor
        self.focusTracker = focusTracker; self.openSettings = openSettings
        super.init()
        model.pathExecutor = { [weak self] item in
            guard let self else { throw ItemExecutionError(message: L10n.text("文件窗口已关闭")) }
            if let adapter = self.executionTarget {
                try await self.navigate(item.target, isFolder: item.kind != .file, in: adapter)
            } else { try await self.executor.execute(item: item) }
        }
        model.onClipboardItem = { [weak self] item in
            guard let self, let adapter = self.executionTarget else { return }
            self.model.executeMenuItem(item) { [weak self] target in
                guard let self else { throw ItemExecutionError(message: L10n.text("文件窗口已关闭")) }
                try await self.navigate(target.target, isFolder: target.kind == .folder, in: adapter, selectFile: true)
            }
        }
        model.contextProvider = { [weak self] in await self?.executionContext() ?? ExecutionContext() }
        model.onDismiss = { [weak self] in self?.dismiss() }
        model.onPresentError = { [weak self] in self?.show() }
        model.objectWillChange.sink { [weak self] in
            guard let self, !self.updateScheduled else { return }
            self.updateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updateScheduled = false
                self.positionPanel(); self.updatePreview()
            }
        }.store(in: &subscriptions)
        configuration.$value.sink { [weak self] value in
            self?.panel?.appearance = (AppTheme(rawValue: value.general.theme) ?? .light).appearance
            DispatchQueue.main.async { self?.refresh() }
        }.store(in: &subscriptions)
    }

    func start() {
        running = true
        focusTracker.onFinderWillChange = { [weak self] in self?.invalidateFocus() }
        focusTracker.onFinderChange = { [weak self] in self?.refresh() }
        refresh()
    }

    func stop() {
        running = false
        focusTracker.onFinderWillChange = nil; focusTracker.onFinderChange = nil
        refreshTask?.cancel(); refreshTask = nil
        dismiss(); model.stop()
    }

    private var integration: AppIntegrationConfiguration { configuration.value.applications["com.apple.finder"] ?? AppIntegrationConfiguration() }
    private func invalidateFocus() { cachedListFocused = false; generation += 1 }

    func refresh() {
        guard running else { return }
        guard AXIsProcessTrusted(), integration.enabled,
              let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == "com.apple.finder" else {
            invalidateFocus(); adapter = nil; location = nil; lastClick = nil
            if !menuTracking { dismiss() }
            return
        }
        if panel?.isKeyWindow == true || menuTracking { return }
        if refreshTask != nil { needsRefresh = true; return }
        let currentGeneration = generation
        let pid = front.processIdentifier
        let name = front.localizedName ?? "Finder"
        let previous = adapter
        refreshTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                await FinderAdapter.discover(pid: pid, sourceApp: name, reusing: previous)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.refreshTask = nil
            if self.generation == currentGeneration, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
               self.panel?.isKeyWindow != true {
                if case .automationDenied = result { self.automationDenied = true }
                else { self.automationDenied = false }
                if case let .window(adapter, location) = result {
                    if self.adapter?.windowID != adapter.windowID { self.visits = []; self.visitedFolder = nil; self.lastClick = nil }
                    self.adapter = adapter; self.location = location
                    self.cachedListFocused = location.listFocused
                    if self.model.fileWindowFolder != location.folder { self.model.fileWindowFolder = location.folder }
                    self.recordVisits(adapter, location: location)
                } else { self.adapter = nil; self.location = nil; self.cachedListFocused = false }
            }
            if self.needsRefresh { self.needsRefresh = false; self.refresh() }
        }
    }

    private func recordVisits(_ adapter: FinderAdapter, location: FinderLocation) {
        var current = Set(location.selectedPaths)
        if let folder = location.folder { current.insert(folder) }
        var newPaths = current.subtracting(visits)
        if let folder = location.folder, folder != visitedFolder { newPaths.insert(folder) }
        visitedFolder = location.folder
        visits = current
        guard !newPaths.isEmpty else { return }
        let pathsToCheck = newPaths
        Task {
            let paths = await Task.detached { pathsToCheck.compactMap { path -> (String, Bool)? in
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &directory) else { return nil }
                // Selecting a folder is not a visit; only entering it belongs in recent directories.
                guard !directory.boolValue || path == location.folder else { return nil }
                return (path, directory.boolValue)
            } }.value
            do { for (path, directory) in paths { try model.recordPathVisit(path, isFolder: directory, sourceApp: adapter.sourceApp) } }
            catch { model.reportError(L10n.text("无法保存访问历史：%1$@", String(describing: error.localizedDescription))) }
        }
    }

    func executionContext() async -> ExecutionContext {
        guard let adapter = executionTarget ?? adapter else { return ExecutionContext() }
        let fresh = await Task.detached { await adapter.readLocation() }.value
        return ExecutionContext(currentFolder: fresh?.folder, selectedFile: fresh?.selectedPaths.first,
                                navigateFolder: { [weak self] path in
            guard let self else { throw ItemExecutionError(message: L10n.text("文件窗口已关闭")) }
            try await self.navigate(path, isFolder: true, in: adapter)
        })
    }

    private func navigate(_ path: String, isFolder: Bool, in adapter: FinderAdapter, selectFile: Bool = false) async throws {
        guard running, navigationTask == nil else { throw ItemExecutionError(message: L10n.text("文件窗口正在跳转")) }
        let operation = Task {
            try Task.checkCancellation()
            if isFolder { try await adapter.openFolder(path) }
            else if selectFile { try await adapter.openFolderAndSelectFile(path) }
            else { try await adapter.openFile(path) }
        }
        navigationTask = operation
        defer { navigationTask = nil; refresh() }
        try await withTaskCancellationHandler(operation: { try await operation.value }, onCancel: { operation.cancel() })
    }

    // The shared tap only consults cached focus and copies event scalars. Hit testing is deferred.
    func intercept(_ type: CGEventType, event: CGEvent) -> Bool {
        guard running, !IsSecureEventInputEnabled() else { return false }
        guard NSApp.keyWindow == nil || NSApp.keyWindow === panel else { return false }
        if type == .keyDown, !model.isComposing, let binding = ShortcutBinding.parse(configuration.value.hotkeys.menu), binding.matches(event) {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder", !integration.enabled { return false }
            DispatchQueue.main.async { [weak self] in self?.showMenu() }
            return true
        }
        guard integration.enabled, let adapter, NSWorkspace.shared.frontmostApplication?.processIdentifier == adapter.pid else { return false }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type) {
            let point = event.location
            let middle = type == .otherMouseDown && event.getIntegerValueField(.mouseEventButtonNumber) == 2 && integration.middleClick
            let now = ProcessInfo.processInfo.systemUptime
            let previous = lastClick
            let double = type == .leftMouseDown && integration.doubleClickBlank && previous?.window == adapter.windowID
                && now - (previous?.time ?? 0) <= NSEvent.doubleClickInterval
                && abs(point.x - (previous?.point.x ?? 0)) < 4 && abs(point.y - (previous?.point.y ?? 0)) < 4
            lastClick = type == .leftMouseDown && !double ? (now, point, adapter.windowID) : nil
            invalidateFocus()
            if middle || double {
                Task { [weak self] in
                    let accepted = await Task.detached { adapter.containsClick(point, blankOnly: !middle) }.value
                    guard let self, accepted, self.adapter?.windowID == adapter.windowID,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == adapter.pid else { return }
                    self.showMenu(at: point)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.refresh() }
            return false
        }
        if type == .leftMouseUp || (type == .keyUp && panel?.isKeyWindow != true) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.refresh() }
        }
        guard type == .keyDown, panel?.isKeyWindow != true, cachedListFocused, !model.isComposing else { return false }
        if let action = configuration.value.actions.first(where: { action in
            action.enabled && (["FileManager", "Global"].contains(action.hotkeyScope)
                || (action.hotkeyScope == "Local" && ["copyPath", "editInVSCode"].contains(action.builtin ?? "")))
                && action.hotkey.flatMap(ShortcutBinding.parse)?.matches(event) == true
        }), location?.selectedPaths.isEmpty == false {
            DispatchQueue.main.async { [weak self] in self?.executeAction(action, in: adapter) }
            return true
        }
        if let command = configuration.value.commands.first(where: {
            $0.enabled && ["FileManager", "Global"].contains($0.hotkeyScope)
                && $0.hotkey.flatMap(ShortcutBinding.parse)?.matches(event) == true
        }) {
            DispatchQueue.main.async { [weak self] in self?.executeCommand(command) }
            return true
        }
        let flags = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn])
        guard flags.isEmpty, ![36, 48, 53, 76, 123, 124, 125, 126].contains(event.getIntegerValueField(.keyboardEventKeycode)) else {
            invalidateFocus()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.refresh() }
            return false
        }
        guard integration.typeToSearch, let key = NSEvent(cgEvent: event), key.specialKey == nil,
              let characters = key.characters, !characters.isEmpty,
              characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return false }
        cachedListFocused = false
        DispatchQueue.main.async { [weak self] in
            guard let self, self.adapter?.windowID == adapter.windowID,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == adapter.pid else { return }
            self.model.reset(); self.show()
            (self.panel?.firstResponder as? NSTextView)?.keyDown(with: key)
        }
        return true
    }

    private func executeAction(_ action: CommandDefinition, in adapter: FinderAdapter) {
        Task { [weak self] in
            let fresh = await Task.detached { await adapter.readLocation() }.value
            guard let self, let path = fresh?.selectedPaths.first, self.adapter?.windowID == adapter.windowID else { return }
            let directory = await Task.detached { (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.value
            self.executionTarget = adapter
            self.model.reset()
            self.model.executeFileWindowAction(action, target: SearchItem.pathItem(path, isFolder: directory))
        }
    }

    private func executeCommand(_ command: CommandDefinition) {
        executionTarget = adapter
        if command.needsQuery {
            model.reset(); model.setQuery(command.keyword + " "); show()
        } else {
            model.executeMenuItem(SearchItem(kind: .command, id: command.id, title: command.displayTitle, subtitle: "",
                target: command.builtin ?? command.programPath ?? "", keyword: command.keyword, parameters: nil,
                highlightPositions: [], hotkey: command.hotkey, historyKey: HistoryKey(kind: .command, id: command.id)))
        }
    }

    func show() {
        guard running, integration.enabled, let adapter, location != nil,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == adapter.pid else { return }
        executionTarget = adapter
        if panel == nil {
            let panel = LauncherPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .floating; panel.isFloatingPanel = true; panel.hidesOnDeactivate = false
            panel.isOpaque = true; panel.hasShadow = false; panel.backgroundColor = ThemeToken.solidBackground.nsColor
            panel.appearance = (AppTheme(rawValue: configuration.value.general.theme) ?? .light).appearance
            panel.delegate = self
            panel.onCancel = { [weak self] in _ = self?.model.escape() }
            panel.onKeyEquivalent = { [weak self] in self?.handleKey($0) ?? false }
            panel.contentView = NSHostingView(rootView: DialogSearchView(model: model, showMenu: { [weak self] in self?.showMenu() }, infoChanged: { [weak self] height in
                guard let self, abs(self.infoHeight - height) > 0.5 else { return }
                self.infoHeight = height; self.positionPanel()
            }))
            self.panel = panel
        }
        if panel?.isVisible != true { model.refreshClipboard() }
        positionPanel()
        model.setPresented(true)
        if panel?.isVisible != true { panel?.orderFrontRegardless() }
        panel?.makeKey(); model.focusInput?()
    }

    func dismiss() {
        navigationTask?.cancel()
        model.setPresented(false); panel?.orderOut(nil); previewPanel?.orderOut(nil)
        previewModel.clear()
    }
    func handleEscape() -> Bool {
        guard panel?.isVisible == true, panel?.isKeyWindow != true, !model.isComposing else { return false }
        return model.escape()
    }
    func windowDidBecomeKey(_ notification: Notification) { model.inputFocused = true }
    func windowDidResignKey(_ notification: Notification) {
        model.inputFocused = false
        if !menuTracking { dismiss() }
        refresh()
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard !model.isComposing else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command, key == "v", model.query.isEmpty, model.modeTitle == nil,
           let item = NSPasteboard.general.singleItem?.fileOrPath {
            model.onClipboardItem?(item)
            return true
        }
        if flags == .command, key == "c" || key == "x", let editor = panel?.firstResponder as? NSTextView, editor.selectedRange().length > 0 { return false }
        if flags == .command, key == "r", model.handleSearchContinue() { return true }
        if flags == .command, key == "o" { return model.enterActionMode() }
        if flags == .option, key == "p" { model.previewEnabled.toggle(); return true }
        if model.executeActionHotkey(event) || model.executeLocalHotkey(event) { return true }
        if flags == .command, let key, let number = Int(key), (1...9).contains(number) { model.executeVisible(number); return true }
        if flags == .control, key == "n" || key == "p" { model.moveSelection(key == "n" ? 1 : -1); return true }
        return false
    }

    private func positionPanel() {
        guard let panel, let location else { return }
        let width: CGFloat = model.previewEnabled ? 430 : 440
        let height = DialogSearchView.height(model) + infoHeight
        let screenTop = NSScreen.screens.first?.frame.maxY ?? 0
        let frame = NSRect(x: location.bounds.maxX - width, y: screenTop - location.bounds.maxY, width: width, height: height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private func updatePreview() {
        guard model.previewEnabled, model.previewItem != nil || model.searchSession != nil, let panel, panel.isVisible else {
            previewPanel?.orderOut(nil); previewModel.clear(); return
        }
        if previewPanel == nil {
            let preview = PreviewPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            preview.isOpaque = false; preview.backgroundColor = ThemeToken.clear.nsColor
            preview.appearance = AppTheme.dark.appearance; preview.level = .floating; preview.hidesOnDeactivate = false
            preview.contentView = NSHostingView(rootView: PreviewContent(model: previewModel))
            panel.addChildWindow(preview, ordered: .above); previewPanel = preview
        }
        let item = model.previewItem
        previewModel.load(item)
        previewModel.featureDetails = model.searchSession?.presentation.detailsView(for: item)
        let frame = NSRect(x: panel.frame.minX - 300, y: panel.frame.minY, width: 300, height: max(400, panel.frame.height))
        if previewPanel?.frame != frame { previewPanel?.setFrame(frame, display: true) }
        if previewPanel?.isVisible != true { previewPanel?.orderFrontRegardless() }
    }

    func showMenu(at point: CGPoint? = nil) {
        guard running, !menuTracking else { return }
        let target = adapter
        menuTracking = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.menuTracking = false; self.refresh() }
            let currentFolder: String?
            if let target {
                guard let fresh = await Task.detached(operation: { await target.readLocation() }).value else { return }
                currentFolder = fresh.folder
            } else { currentFolder = nil }
            var tabs: [FileWindowTab] = []
            var tabsIssue: String?
            do { tabs = try await FinderAdapter.openedFolders() }
            catch { tabsIssue = error.localizedDescription }
            let history = self.model.pathHistory(sourceApp: nil, limit: 2000)
            let recent = await Task.detached {
                FinderRecentDirectories.paths(history: history, excluding: currentFolder)
            }.value
            if let target {
                guard await Task.detached(operation: { target.isActive() }).value else { return }
            }
            self.executionTarget = target
            let menu = NSMenu(); menu.font = .systemFont(ofSize: 13); menu.autoenablesItems = false
            menu.appearance = self.configuration.themeAppearance
            if let currentFolder {
                let parent = URL(fileURLWithPath: currentFolder).deletingLastPathComponent().path
                if parent != currentFolder {
                    self.addPath(parent, isFolder: true, title: L10n.text("返回上级：%1$@", String(describing: self.folderName(parent))), to: menu)
                    menu.addItem(.separator())
                }
            }
            if !recent.isEmpty {
                let heading = NSMenuItem(title: L10n.text("最近访问"), action: nil, keyEquivalent: "")
                heading.isEnabled = false; menu.addItem(heading)
                for path in recent.prefix(3) { self.addFolder(path, among: recent, to: menu) }
                if recent.count > 3 {
                    let more = self.submenu(L10n.text("更多最近目录"), in: menu)
                    for path in recent.dropFirst(3) { self.addFolder(path, among: recent, to: more) }
                }
            }
            var seen = Set<String>()
            let openedPaths = tabs.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path }
                .filter { $0 != currentFolder && seen.insert($0).inserted }
            if !openedPaths.isEmpty || tabsIssue != nil {
                let opened = self.submenu(L10n.text("其他已打开的目录"), in: menu)
                for path in openedPaths { self.addFolder(path, among: openedPaths, to: opened) }
                if let tabsIssue {
                    let issue = NSMenuItem(title: L10n.text("无法读取已打开的目录"), action: nil, keyEquivalent: "")
                    issue.toolTip = tabsIssue; issue.isEnabled = false; opened.addItem(issue)
                }
            }
            if !self.configuration.value.favorites.isEmpty {
                let favorites = self.submenu(L10n.text("收藏目录"), in: menu)
                for favorite in self.configuration.value.favorites {
                    self.addPath((favorite.path as NSString).expandingTildeInPath, isFolder: true, title: favorite.displayTitle, to: favorites)
                }
            }
            if let currentFolder {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                if let terminal = self.configuration.value.commands.first(where: { $0.enabled && $0.builtin == "term" }) {
                    self.add(L10n.text("在此处打开终端"), to: menu) { [weak self] in self?.executeCommand(terminal) }
                }
                self.add(L10n.text("复制当前目录路径"), to: menu) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(currentFolder, forType: .string)
                }
                let isFavorite = self.configuration.value.favorites.contains {
                    URL(fileURLWithPath: ($0.path as NSString).expandingTildeInPath).standardizedFileURL.path == currentFolder
                }
                if !isFavorite {
                    self.add(L10n.text("收藏当前目录"), to: menu) { [weak self] in
                        guard let self else { return }
                        do { try self.configuration.addFavorite(path: currentFolder) }
                        catch { self.model.reportError(L10n.text("无法收藏目录：%1$@", String(describing: error.localizedDescription))) }
                    }
                }
            }
            // Keep configured commands available, without repeating the direct navigation actions.
            let commands = self.configuration.value.commands.filter {
                $0.enabled && !(currentFolder != nil && ["..", "term"].contains($0.builtin ?? ""))
            }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            if !commands.isEmpty {
                let submenu = self.submenu(L10n.text("命令"), in: menu)
                for command in commands {
                    self.add(command.displayTitle, to: submenu) { [weak self] in self?.executeCommand(command) }
                }
            }
            self.add(L10n.text("设置…"), to: menu, action: self.openSettings)
            let screenTop = NSScreen.screens.first?.frame.maxY ?? 0
            let position = point.map { NSPoint(x: $0.x, y: screenTop - $0.y) } ?? NSEvent.mouseLocation
            menu.popUp(positioning: nil, at: position, in: nil)
        }
    }

    private func submenu(_ title: String, in parent: NSMenu) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title); menu.autoenablesItems = false
        menu.appearance = configuration.themeAppearance
        item.submenu = menu; parent.addItem(item); return menu
    }
    private func folderName(_ path: String) -> String {
        path == "/" ? "/" : URL(fileURLWithPath: path).lastPathComponent
    }
    private func addFolder(_ path: String, among paths: [String], to menu: NSMenu) {
        let name = folderName(path)
        let duplicate = paths.contains { $0 != path && folderName($0) == name }
        let parent = (URL(fileURLWithPath: path).deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        addPath(path, isFolder: true, title: duplicate ? "\(name) — \(parent)" : name, to: menu)
    }
    private func addPath(_ path: String, isFolder: Bool, title: String, to menu: NSMenu) {
        add(title, to: menu) { [weak self] in self?.model.executeMenuItem(SearchItem.pathItem(path, isFolder: isFolder)) }
    }
    private func add(_ title: String, to menu: NSMenu, action: @escaping () -> Void) {
        let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
        item.target = self; item.representedObject = FinderMenuAction(action); menu.addItem(item)
    }
    @objc private func menuAction(_ sender: NSMenuItem) { (sender.representedObject as? FinderMenuAction)?.action() }
}

@MainActor private final class FinderMenuAction {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
}

// Input is newest-first from the shared history; filter before limiting so files do not consume slots.
enum FinderRecentDirectories {
    static func paths(history: [PathHistoryEntry], excluding currentFolder: String?) -> [String] {
        var seen = Set<String>()
        var paths: [String] = []
        for entry in history where entry.isFolder {
            let path = URL(fileURLWithPath: entry.path).standardizedFileURL.path
            guard path != currentFolder, seen.insert(path).inserted else { continue }
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else { continue }
            paths.append(path)
            if paths.count == 10 { break }
        }
        return paths
    }
}
