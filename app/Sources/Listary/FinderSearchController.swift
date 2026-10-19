import AppKit
import ApplicationServices
import Carbon
import Combine
import SwiftUI
import ListaryCore

@MainActor
final class FinderSearchController: NSObject, NSWindowDelegate, NSMenuDelegate {
    let model: LauncherModel
    private(set) var adapter: FinderAdapter?
    private(set) var location: FinderLocation?
    private(set) var panel: LauncherPanel?
    private let configuration: ConfigurationStore
    private let executor: ItemExecutor
    private let focusTracker: FocusTracker
    private let openConfiguration: () -> Void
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
    private var menuFolders: [ObjectIdentifier: String] = [:]
    private var lastClick: (time: TimeInterval, point: CGPoint, window: Int)?
    private let previewModel = PreviewModel()
    private var previewPanel: PreviewPanel?

    init(model: LauncherModel, configuration: ConfigurationStore, executor: ItemExecutor,
         focusTracker: FocusTracker, openConfiguration: @escaping () -> Void) {
        self.model = model; self.configuration = configuration; self.executor = executor
        self.focusTracker = focusTracker; self.openConfiguration = openConfiguration
        super.init()
        model.pathExecutor = { [weak self] item in
            guard let self else { throw ItemExecutionError(message: "文件窗口已关闭") }
            if let adapter = self.executionTarget {
                try await self.navigate(item.target, isFolder: item.kind != .file, in: adapter)
            } else { try await self.executor.execute(item: item, context: ExecutionContext()) }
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
            let result = await Task.detached(priority: .userInitiated) { () async -> (FinderAdapter, FinderLocation)? in
                guard let adapter = await FinderAdapter.discover(pid: pid, sourceApp: name, reusing: previous),
                      let location = await adapter.readLocation() else { return nil }
                return (adapter, location)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.refreshTask = nil
            if self.generation == currentGeneration, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
               self.panel?.isKeyWindow != true {
                if let (adapter, location) = result {
                    if self.adapter?.windowID != adapter.windowID { self.visits = []; self.lastClick = nil }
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
        let newPaths = current.subtracting(visits)
        visits = current
        guard !newPaths.isEmpty else { return }
        Task {
            let paths = await Task.detached { newPaths.compactMap { path -> (String, Bool)? in
                var directory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &directory) ? (path, directory.boolValue) : nil
            } }.value
            do { for (path, directory) in paths { try model.recordPathVisit(path, isFolder: directory, sourceApp: adapter.sourceApp) } }
            catch { model.reportError("无法保存访问历史：\(error.localizedDescription)") }
        }
    }

    func executionContext() async -> ExecutionContext {
        guard let adapter = executionTarget ?? adapter else { return ExecutionContext() }
        let fresh = await Task.detached { await adapter.readLocation() }.value
        return ExecutionContext(currentFolder: fresh?.folder, selectedFile: fresh?.selectedPaths.first,
                                navigateFolder: { [weak self] path in
            guard let self else { throw ItemExecutionError(message: "文件窗口已关闭") }
            try await self.navigate(path, isFolder: true, in: adapter)
        })
    }

    private func navigate(_ path: String, isFolder: Bool, in adapter: FinderAdapter) async throws {
        guard running, navigationTask == nil else { throw ItemExecutionError(message: "文件窗口正在跳转") }
        let operation = Task {
            try Task.checkCancellation()
            if isFolder { try await adapter.openFolder(path) }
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
            self.model.executeFileWindowAction(action, target: DialogSearchController.pathItem(path, isFolder: directory))
        }
    }

    private func executeCommand(_ command: CommandDefinition) {
        executionTarget = adapter
        if ["mkdir", "touch"].contains(command.builtin ?? "")
            || ([command.programPath ?? "", command.workingDirectory ?? ""] + command.arguments).contains(where: { $0.contains("{query}") }) {
            model.reset(); model.setQuery(command.keyword + " "); show()
        } else {
            model.executeMenuItem(SearchItem(kind: .command, id: command.id, title: command.title, subtitle: "",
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
        positionPanel()
        model.setPresented(true)
        if panel?.isVisible != true { panel?.orderFrontRegardless() }
        panel?.makeKey(); model.focusInput?()
    }

    func dismiss() {
        navigationTask?.cancel()
        model.setPresented(false); panel?.orderOut(nil); previewPanel?.orderOut(nil)
        if previewModel.item != nil { previewModel.clear() }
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
        if flags == .command, key == "c" || key == "x", let editor = panel?.firstResponder as? NSTextView, editor.selectedRange().length > 0 { return false }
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
        guard model.previewEnabled, let item = model.previewItem, let panel, panel.isVisible else {
            previewPanel?.orderOut(nil); if previewModel.item != nil { previewModel.clear() }; return
        }
        if previewPanel == nil {
            let preview = PreviewPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            preview.isOpaque = false; preview.backgroundColor = ThemeToken.clear.nsColor
            preview.appearance = AppTheme.dark.appearance; preview.level = .floating; preview.hidesOnDeactivate = false
            preview.contentView = NSHostingView(rootView: PreviewContent(model: previewModel))
            panel.addChildWindow(preview, ordered: .above); previewPanel = preview
        }
        previewModel.load(item)
        let frame = NSRect(x: panel.frame.minX - 300, y: panel.frame.minY, width: 300, height: max(400, panel.frame.height))
        if previewPanel?.frame != frame { previewPanel?.setFrame(frame, display: true) }
        if previewPanel?.isVisible != true { previewPanel?.orderFrontRegardless() }
    }

    func showMenu(at point: CGPoint? = nil) {
        guard running, !menuTracking else { return }
        let target = adapter
        menuTracking = true
        Task { [weak self] in
            var tabs: [FileWindowTab] = []
            var tabsIssue: String?
            do { tabs = try await FinderAdapter.openedFolders() }
            catch { tabsIssue = error.localizedDescription }
            guard let self else { return }
            defer { self.menuTracking = false; self.menuFolders.removeAll(); self.refresh() }
            if let target {
                guard await Task.detached(operation: { target.isActive() }).value else { return }
            }
            self.executionTarget = target
            let menu = NSMenu(); menu.font = .systemFont(ofSize: 13); menu.autoenablesItems = false
            for favorite in self.configuration.value.favorites {
                self.addFolder((favorite.path as NSString).expandingTildeInPath, title: favorite.title, to: menu)
            }
            menu.addItem(.separator())
            let history = self.submenu("历史", in: menu)
            for visit in self.model.pathHistory(sourceApp: nil) {
                if visit.isFolder { self.addFolder(visit.path, title: URL(fileURLWithPath: visit.path).lastPathComponent, to: history) }
                else { self.addPath(visit.path, isFolder: false, title: URL(fileURLWithPath: visit.path).lastPathComponent, to: history) }
            }
            let opened = self.submenu("当前打开的文件夹", in: menu)
            for tab in tabs { self.addFolder(tab.path, title: tab.title, to: opened) }
            if let tabsIssue {
                let issue = NSMenuItem(title: tabsIssue, action: nil, keyEquivalent: "")
                issue.isEnabled = false; opened.addItem(issue)
            }
            menu.addItem(.separator())
            if let terminal = self.configuration.value.commands.first(where: { $0.enabled && $0.builtin == "term" }) {
                self.add("打开终端", to: menu) { [weak self] in self?.executeCommand(terminal) }
            }
            let commands = self.submenu("命令", in: menu)
            for command in self.configuration.value.commands where command.enabled {
                self.add(command.title, to: commands) { [weak self] in self?.executeCommand(command) }
            }
            menu.addItem(.separator()); self.add("选项", to: menu, action: self.openConfiguration)
            let screenTop = NSScreen.screens.first?.frame.maxY ?? 0
            let position = point.map { NSPoint(x: $0.x, y: screenTop - $0.y) } ?? NSEvent.mouseLocation
            menu.popUp(positioning: nil, at: position, in: nil)
        }
    }

    private func submenu(_ title: String, in parent: NSMenu) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title); item.submenu = menu; parent.addItem(item); return menu
    }
    private func addFolder(_ path: String, title: String, to menu: NSMenu) {
        let children = submenu(title, in: menu)
        addPath(path, isFolder: true, title: "打开此文件夹", to: children)
        children.delegate = self; menuFolders[ObjectIdentifier(children)] = path
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let path = menuFolders.removeValue(forKey: ObjectIdentifier(menu)) else { return }
        Task { [weak self, weak menu] in
            let entries = await Task.detached { () -> [(String, Bool)] in
                guard let urls = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
                return urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    .map { ($0.path, (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true) }
            }.value
            guard let self, let menu else { return }
            if !entries.isEmpty { menu.addItem(.separator()) }
            for (path, folder) in entries {
                if folder { self.addFolder(path, title: URL(fileURLWithPath: path).lastPathComponent, to: menu) }
                else { self.addPath(path, isFolder: false, title: URL(fileURLWithPath: path).lastPathComponent, to: menu) }
            }
        }
    }
    private func addPath(_ path: String, isFolder: Bool, title: String, to menu: NSMenu) {
        add(title, to: menu) { [weak self] in self?.model.executeMenuItem(DialogSearchController.pathItem(path, isFolder: isFolder)) }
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
