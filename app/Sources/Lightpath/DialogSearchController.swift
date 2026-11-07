import AppKit
import SwiftUI
import ApplicationServices
import Combine
import Carbon
import LightpathCore

@MainActor
final class DialogSearchController: NSObject, NSWindowDelegate, NSMenuDelegate {
    let model: LauncherModel
    private(set) var panel: LauncherPanel?
    private(set) var adapter: OpenSavePanelAdapter?
    private(set) var location: DialogLocation?
    private let configuration: ConfigurationStore
    private let focusTracker: FocusTracker
    private var subscriptions = Set<AnyCancellable>()
    private var refreshTask: Task<Void, Never>?
    private var needsRefresh = false
    private var hideTask: Task<Void, Never>?
    private var finderTask: Task<Void, Never>?
    private var needsFinderRefresh = false
    private var knownPanels: [String: OpenSavePanelAdapter] = [:]
    private var pendingQuickSwitch = false
    private var automaticSwitchPending = false
    private var lastActiveIdentity: String?
    private var lastFrontPID: pid_t?
    private var lastFinderWindowHash: CFHashCode?
    private var lastFinderLocationRevision: UInt64?
    private var finderWindowID: Int?
    private(set) var finderFolder: String?
    private var cachedListFocused = false
    private var cachedDialogActive = false
    private var navigating = false
    private var running = false
    private var focusGeneration: UInt64 = 0
    private var navigationTask: Task<Void, Error>?
    private var suppressedIdentity: String?
    private var observedVisits: [String: Set<String>] = [:]
    private var observer: AXObserver?
    private var observedElements: [AXUIElement] = []
    private var menuFolders: [ObjectIdentifier: String] = [:]
    private var menuTracking = false
    private var windowUpdateScheduled = false
    private var extraInfoHeight: CGFloat = 0
    private let previewModel = PreviewModel()
    private var previewPanel: PreviewPanel?

    init(model: LauncherModel, configuration: ConfigurationStore, focusTracker: FocusTracker) {
        self.model = model
        self.configuration = configuration
        self.focusTracker = focusTracker
        super.init()
        model.defaultItems = { [weak self] in
            guard let path = self?.finderFolder else { return [] }
            return [Self.pathItem(path, isFolder: true, title: URL(fileURLWithPath: path).lastPathComponent + " (Finder)", hotkey: "⌘G")]
        }
        model.pathExecutor = { [weak self] item in
            guard let self else { throw ItemExecutionError(message: "目标对话框已关闭") }
            try await self.navigate(item.target, isFolder: item.kind != .file)
        }
        model.contextProvider = { [weak self] in
            ExecutionContext(currentFolder: self?.location?.folder, selectedFile: self?.location?.selectedFiles.first,
                navigateFolder: { [weak self] path in
                    guard let self else { throw ItemExecutionError(message: "目标对话框已关闭") }
                    try await self.navigate(path, isFolder: true)
                })
        }
        model.onDismiss = { [weak self] in self?.dismiss() }
        model.onPresentError = { [weak self] in
            guard let self, self.suppressedIdentity != self.adapter?.identity else { return }
            self.show(focus: false)
        }
        model.objectWillChange.sink { [weak self] in
            guard let self, !self.windowUpdateScheduled else { return }
            self.windowUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.windowUpdateScheduled = false
                self.positionPanel()
                self.updatePreview()
            }
        }.store(in: &subscriptions)
        configuration.$value.sink { [weak self] value in
            self?.panel?.appearance = (AppTheme(rawValue: value.general.theme) ?? .light).appearance
            DispatchQueue.main.async { self?.refresh() }
        }.store(in: &subscriptions)
    }

    func start() {
        running = true
        focusTracker.onWillChange = { [weak self] in self?.invalidateCachedFocus() }
        focusTracker.onChange = { [weak self] in self?.refresh() }
        refresh()
    }

    func stop() {
        running = false
        navigationTask?.cancel()
        focusTracker.onWillChange = nil
        focusTracker.onChange = nil
        refreshTask?.cancel()
        hideTask?.cancel()
        finderTask?.cancel()
        removeObserver()
        panel?.orderOut(nil)
        previewModel.clear()
        previewPanel?.orderOut(nil)
        model.stop()
    }

    private func invalidateCachedFocus() {
        cachedListFocused = false
        cachedDialogActive = false
        focusGeneration += 1
    }

    func refresh() {
        guard running else { return }
        if navigating {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != adapter?.pid { navigationTask?.cancel() }
            return
        }
        guard AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication else {
            cachedDialogActive = false
            cachedListFocused = false
            scheduleHide()
            return
        }
        let pid = front.processIdentifier
        let bundle = front.bundleIdentifier ?? ""
        if bundle == "com.apple.finder" {
            cachedDialogActive = false
            cachedListFocused = false
            let finderChanged = lastFrontPID != pid || lastFinderWindowHash != focusTracker.snapshot.windowHash
            if finderChanged { pendingQuickSwitch = true }
            lastFinderWindowHash = focusTracker.snapshot.windowHash
            lastFrontPID = pid
            suppressedIdentity = nil
            lastActiveIdentity = nil
            if finderChanged || lastFinderLocationRevision != focusTracker.finderLocationRevision {
                lastFinderLocationRevision = focusTracker.finderLocationRevision
                refreshFinder()
            }
            scheduleHide()
            return
        }
        lastFrontPID = pid
        if panel?.isKeyWindow == true || menuTracking {
            hideTask?.cancel()
            return
        }
        if NSApp.keyWindow != nil && NSApp.keyWindow !== panel {
            cachedDialogActive = false
            cachedListFocused = false
            scheduleHide()
            return
        }
        let integration = configuration.value.applications[bundle] ?? AppIntegrationConfiguration()
        guard integration.enabled, pid != getpid() else {
            cachedDialogActive = false
            cachedListFocused = false
            scheduleHide()
            return
        }
        if refreshTask != nil { needsRefresh = true; return }
        let current = adapter
        let generation = focusGeneration
        let known = knownPanels.values.filter { $0.pid == pid }
        let name = front.localizedName ?? bundle
        refreshTask = Task { [weak self] in
            let closed = await Task.detached { known.filter { !OpenSavePanelAdapter.isPanel($0.element) }.map(\.identity) }.value
            let result = await Task.detached(priority: .userInitiated) { () -> (OpenSavePanelAdapter, DialogLocation)? in
                let panel: OpenSavePanelAdapter?
                if let current, current.pid == pid, OpenSavePanelAdapter.activePanelMatches(current) { panel = current.refreshedIfNeeded() }
                else { panel = OpenSavePanelAdapter.discover(pid: pid, sourceApp: name, bundleIdentifier: bundle, reusing: known) }
                guard let panel, let location = panel.readLocation() else { return nil }
                return (panel, location)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.refreshTask = nil
            for identity in closed { self.knownPanels.removeValue(forKey: identity); self.observedVisits.removeValue(forKey: identity) }
            if self.focusGeneration == generation, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, self.panel?.isKeyWindow != true {
                if let (panel, location) = result { self.accept(panel, location: location) }
                else {
                    self.cachedDialogActive = false
                    self.cachedListFocused = false
                    self.lastActiveIdentity = nil
                    self.adapter = nil
                    self.location = nil
                    self.removeObserver()
                    self.scheduleHide()
                }
            }
            if self.needsRefresh { self.needsRefresh = false; self.refresh() }
        }
    }

    private func accept(_ next: OpenSavePanelAdapter, location: DialogLocation) {
        let isNew = knownPanels[next.identity] == nil
        let returned = lastActiveIdentity != next.identity
        if isNew {
            knownPanels[next.identity] = next
            pendingQuickSwitch = false
        }
        if adapter?.identity != next.identity {
            suppressedIdentity = nil
            model.reset()
        }
        if adapter !== next {
            adapter = next
            knownPanels[next.identity] = next
            installObserver(next)
        }
        self.location = location
        if model.fileWindowFolder != location.folder { model.fileWindowFolder = location.folder }
        cachedDialogActive = true
        cachedListFocused = location.listFocused
        lastActiveIdentity = next.identity
        hideTask?.cancel()
        recordObservedVisits(next, location: location)
        if returned, !isNew, pendingQuickSwitch {
            pendingQuickSwitch = false
            if configuration.value.general.autoQuickSwitch {
                quickSwitch(automatically: true)
                return
            }
        }
        if suppressedIdentity != next.identity { show(focus: false) }
    }

    private func refreshFinder() {
        guard finderTask == nil else { needsFinderRefresh = true; return }
        finderTask = Task { [weak self] in
            let result = await Self.readFinderFolder(windowID: nil)
            guard let self else { return }
            self.finderTask = nil
            guard !Task.isCancelled, self.running else { return }
            let refreshAgain = self.needsFinderRefresh
            self.needsFinderRefresh = false
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" else { return }
            self.finderWindowID = result?.id
            self.finderFolder = result?.path
            self.model.refreshResults()
            if refreshAgain { self.refreshFinder() }
        }
    }

    nonisolated private static func readFinderFolder(windowID: Int?) async -> (id: Int, path: String)? {
        let target = windowID.map { "Finder window id \($0)" } ?? "front Finder window"
        let script = """
        tell application "Finder"
            if (count of Finder windows) is 0 then return ""
            set w to \(target)
            return (id of w as text) & (ASCII character 0) & (POSIX path of (target of w as alias))
        end tell
        """
        let result = await PlatformProbeSupport.appleScript(script).split(separator: "\0", maxSplits: 1)
        guard result.count == 2, let id = Int(result[0]), result[1].hasPrefix("/") else { return nil }
        return (id, URL(fileURLWithPath: String(result[1])).standardizedFileURL.path)
    }

    func quickSwitch(automatically: Bool = false) {
        guard !navigating, !automaticSwitchPending else { return }
        automaticSwitchPending = automatically
        suppressedIdentity = nil
        let identity = adapter?.identity
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.automaticSwitchPending = false
                self.refresh()
            }
            let windowID = self.finderWindowID
            let latest = await Self.readFinderFolder(windowID: windowID)
            guard self.adapter?.identity == identity else { return }
            guard let latest else { self.model.reportError("最近的 Finder 窗口没有可用的文件夹"); return }
            self.finderWindowID = latest.id
            self.finderFolder = latest.path
            if automatically {
                // Returning from Finder updates the dialog without dismissing its search bar.
                do { try await self.navigate(latest.path, isFolder: true) }
                catch is CancellationError { }
                catch { self.model.reportError(error.localizedDescription) }
            } else {
                self.model.executeMenuItem(Self.pathItem(latest.path, isFolder: true))
            }
        }
    }

    func navigate(_ path: String, isFolder: Bool) async throws {
        guard let adapter, !navigating else { throw ItemExecutionError(message: "没有可跳转的打开或保存对话框") }
        navigating = true
        refreshTask?.cancel()
        refreshTask = nil
        needsRefresh = false
        cachedListFocused = false
        defer { navigating = false; navigationTask = nil; refresh() }
        panel?.orderOut(nil)
        let operation = Task { try await adapter.navigate(path, isFolder: isFolder) }
        navigationTask = operation
        try await withTaskCancellationHandler(operation: { try await operation.value }, onCancel: { operation.cancel() })
        try Task.checkCancellation()
        let folder = isFolder ? path : URL(fileURLWithPath: path).deletingLastPathComponent().path
        try model.recordPathVisit(folder, isFolder: true, sourceApp: adapter.sourceApp)
        if !isFolder { try model.recordPathVisit(path, isFolder: false, sourceApp: adapter.sourceApp) }
        var visits = observedVisits[adapter.identity] ?? []
        visits.insert(folder)
        if !isFolder { visits.insert(path) }
        observedVisits[adapter.identity] = visits
        let fresh = await Task.detached { adapter.readLocation() }.value
        if let fresh { location = fresh }
    }

    private func recordObservedVisits(_ adapter: OpenSavePanelAdapter, location: DialogLocation) {
        let previous = observedVisits[adapter.identity] ?? []
        var current = Set(location.selectedFiles)
        if let folder = location.folder { current.insert(folder) }
        do {
            for path in current.subtracting(previous) {
                try model.recordPathVisit(path, isFolder: path == location.folder, sourceApp: adapter.sourceApp)
            }
            observedVisits[adapter.identity] = current
        } catch { model.reportError("无法保存访问历史：\(error.localizedDescription)") }
    }

    // Called by the one session event tap. Only cached state and event scalars are inspected here.
    func intercept(_ type: CGEventType, event: CGEvent) -> Bool {
        guard NSApp.keyWindow == nil || NSApp.keyWindow === panel else { return false }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type) {
            invalidateCachedFocus()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.refresh() }
            return false
        }
        if type == .leftMouseUp || (type == .keyUp && panel?.isKeyWindow != true) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.refresh() }
        }
        guard type == .keyDown, !IsSecureEventInputEnabled(), !navigating,
              (panel?.firstResponder as? NSTextView)?.hasMarkedText() != true,
              cachedDialogActive, let adapter,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == adapter.pid else { return false }
        let flags = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn])
        if let binding = ShortcutBinding.parse(configuration.value.hotkeys.menu), binding.matches(event) {
            DispatchQueue.main.async { [weak self] in self?.showMenu() }
            return true
        }
        if flags == .maskCommand, event.getIntegerValueField(.keyboardEventKeycode) == 5 {
            DispatchQueue.main.async { [weak self] in self?.quickSwitch() }
            return true
        }
        if panel?.isKeyWindow != true,
           !flags.isEmpty || [36, 48, 53, 76, 123, 124, 125, 126].contains(event.getIntegerValueField(.keyboardEventKeycode)) {
            invalidateCachedFocus()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.refresh() }
            return false
        }
        guard panel?.isKeyWindow != true, cachedListFocused, flags.isEmpty,
              (configuration.value.applications[adapter.bundleIdentifier] ?? AppIntegrationConfiguration()).typeToSearch else { return false }
        guard let key = NSEvent(cgEvent: event), key.specialKey == nil, let characters = key.characters,
              !characters.isEmpty, characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return false }
        cachedListFocused = false
        DispatchQueue.main.async { [weak self] in
            guard let self, NSWorkspace.shared.frontmostApplication?.processIdentifier == adapter.pid else { return }
            self.suppressedIdentity = nil
            self.show(focus: true)
            // Deliver the original physical key through NSTextInputContext so IME composition stays native.
            (self.panel?.firstResponder as? NSTextView)?.keyDown(with: key)
        }
        return true
    }

    private func show(focus: Bool) {
        guard running, let adapter, NSWorkspace.shared.frontmostApplication?.processIdentifier == adapter.pid,
              !navigating, !automaticSwitchPending, !model.isExecuting else { return }
        if panel == nil {
            let panel = LauncherPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 36),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .floating
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.isOpaque = true
            panel.backgroundColor = ThemeToken.solidBackground.nsColor
            panel.hasShadow = false
            panel.appearance = (AppTheme(rawValue: configuration.value.general.theme) ?? .light).appearance
            panel.delegate = self
            panel.onCancel = { [weak self] in _ = self?.model.escape() }
            panel.onKeyEquivalent = { [weak self] in self?.handleKey($0) ?? false }
            panel.contentView = NSHostingView(rootView: DialogSearchView(model: model, showMenu: { [weak self] in self?.showMenu() }, infoChanged: { [weak self] height in
                guard let self, abs(self.extraInfoHeight - height) > 0.5 else { return }
                self.extraInfoHeight = height
                self.positionPanel()
            }))
            self.panel = panel
        }
        positionPanel()
        if panel?.isVisible != true { model.setPresented(true); panel?.orderFrontRegardless() }
        if focus { panel?.makeKey(); model.focusInput?() }
    }

    func handleEscape() -> Bool {
        guard panel?.isVisible == true, panel?.isKeyWindow != true, !model.isComposing else { return false }
        return model.escape()
    }

    func dismiss() {
        navigationTask?.cancel()
        suppressedIdentity = adapter?.identity
        model.setPresented(false)
        panel?.orderOut(nil)
        previewPanel?.orderOut(nil)
        previewModel.clear()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, self.panel?.isKeyWindow != true, !self.menuTracking else { return }
            self.model.setPresented(false)
            self.panel?.orderOut(nil)
            self.previewPanel?.orderOut(nil)
            self.previewModel.clear()
        }
    }

    private func positionPanel() {
        guard let panel, let location else { return }
        let height = DialogSearchView.height(model) + extraInfoHeight
        let screenTop = NSScreen.screens.first?.frame.maxY ?? 0
        let frame = NSRect(x: location.frame.midX - 250, y: screenTop - location.frame.maxY - height,
                           width: 500, height: height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private func updatePreview() {
        guard model.previewEnabled, let item = model.previewItem, let panel, panel.isVisible else {
            previewPanel?.orderOut(nil)
            if previewModel.item != nil { previewModel.clear() }
            return
        }
        if previewPanel == nil {
            let preview = PreviewPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            preview.isOpaque = false
            preview.backgroundColor = ThemeToken.clear.nsColor
            preview.appearance = AppTheme.dark.appearance
            preview.level = .floating
            preview.hidesOnDeactivate = false
            preview.contentView = NSHostingView(rootView: PreviewContent(model: previewModel))
            panel.addChildWindow(preview, ordered: .above)
            previewPanel = preview
        }
        previewModel.load(item)
        let height = max(400, panel.frame.height)
        let frame = NSRect(x: panel.frame.maxX, y: panel.frame.maxY - height, width: 300, height: height)
        if previewPanel?.frame != frame { previewPanel?.setFrame(frame, display: true) }
        if previewPanel?.isVisible != true { previewPanel?.orderFrontRegardless() }
    }

    func windowDidBecomeKey(_ notification: Notification) { hideTask?.cancel(); model.inputFocused = true }
    func windowDidResignKey(_ notification: Notification) { model.inputFocused = false; refresh() }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard !model.isComposing else { return false }
        if let binding = ShortcutBinding.parse(configuration.value.hotkeys.menu), binding.matches(event) { showMenu(); return true }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command, key == "g" { quickSwitch(); return true }
        if flags == .command, key == "c" || key == "x",
           let editor = panel?.firstResponder as? NSTextView, editor.selectedRange().length > 0 { return false }
        if flags == .command, key == "o" { return model.enterActionMode() }
        if flags == .option, key == "p" { model.previewEnabled.toggle(); return true }
        if model.executeActionHotkey(event) || model.executeLocalHotkey(event) { return true }
        if flags == .command, let key, let number = Int(key), (1...9).contains(number) { model.executeVisible(number); return true }
        if flags == .control, key == "n" || key == "p" { model.moveSelection(key == "n" ? 1 : -1); return true }
        return false
    }

    private func installObserver(_ adapter: OpenSavePanelAdapter) {
        removeObserver()
        var created: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, context in
            guard let context else { return }
            let owner = Unmanaged<DialogSearchController>.fromOpaque(context).takeUnretainedValue()
            let destroyed = notification as String == kAXUIElementDestroyedNotification
            let hash = CFHash(element)
            Task { @MainActor in
                if destroyed {
                    owner.knownPanels = owner.knownPanels.filter { CFHash($0.value.element) != hash }
                    if let adapter = owner.adapter, CFHash(adapter.element) == hash {
                        owner.dismiss()
                        owner.adapter = nil
                        owner.location = nil
                        owner.cachedDialogActive = false
                        owner.cachedListFocused = false
                    }
                }
                owner.refresh()
            }
        }
        guard AXObserverCreate(adapter.pid, callback, &created) == .success, let created else { return }
        observer = created
        observedElements = adapter.observationElements
        let context = Unmanaged.passUnretained(self).toOpaque()
        for element in observedElements {
            for name in [kAXSelectedChildrenChangedNotification, kAXValueChangedNotification,
                         kAXUIElementDestroyedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification] {
                AXObserverAddNotification(created, element, name as CFString, context)
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }

    private func removeObserver() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
        observedElements = []
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.font = .systemFont(ofSize: 13)
        let favorites = submenu("收藏夹", in: menu)
        for favorite in configuration.value.favorites {
            addFolder((favorite.path as NSString).expandingTildeInPath, title: favorite.title, to: favorites)
        }
        let history = submenu("历史", in: menu)
        for item in model.pathHistory(sourceApp: adapter?.sourceApp) {
            if item.isFolder { addFolder(item.path, title: URL(fileURLWithPath: item.path).lastPathComponent, to: history) }
            else { addPath(item.path, isFolder: false, title: URL(fileURLWithPath: item.path).lastPathComponent, to: history) }
        }
        let commands = submenu("命令", in: menu)
        for command in configuration.value.commands where command.enabled {
            add(command.title, to: commands) { [weak self] in
                let item = SearchItem(kind: .command, id: command.id, title: command.title, subtitle: "", target: command.builtin ?? command.programPath ?? "",
                    keyword: command.keyword, parameters: nil, highlightPositions: [], hotkey: command.hotkey,
                    historyKey: HistoryKey(kind: .command, id: command.id))
                self?.model.executeMenuItem(item)
            }
        }
        guard let view = panel?.contentView else { return }
        menuTracking = true
        menu.popUp(positioning: nil, at: NSPoint(x: 470, y: view.bounds.height - 36), in: view)
        menuTracking = false
        menuFolders.removeAll()
        refresh()
    }

    private func submenu(_ title: String, in parent: NSMenu) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        item.submenu = menu
        parent.addItem(item)
        return menu
    }
    private func addFolder(_ path: String, title: String, to menu: NSMenu) {
        let children = submenu(title, in: menu)
        addPath(path, isFolder: true, title: "打开此文件夹", to: children)
        children.delegate = self
        menuFolders[ObjectIdentifier(children)] = path
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let path = menuFolders.removeValue(forKey: ObjectIdentifier(menu)) else { return }
        Task { [weak self, weak menu] in
            let entries = await Task.detached { () -> [(String, Bool)] in
                guard let urls = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path),
                    includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
                return urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    .map { ($0.path, (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true) }
            }.value
            guard let self, let menu else { return }
            if !entries.isEmpty { menu.addItem(.separator()) }
            for (path, folder) in entries {
                let title = URL(fileURLWithPath: path).lastPathComponent
                if folder { self.addFolder(path, title: title, to: menu) }
                else { self.addPath(path, isFolder: false, title: title, to: menu) }
            }
        }
    }
    private func addPath(_ path: String, isFolder: Bool, title: String, to menu: NSMenu) {
        add(title, to: menu) { [weak self] in self?.model.executeMenuItem(Self.pathItem(path, isFolder: isFolder)) }
    }
    private func add(_ title: String, to menu: NSMenu, action: @escaping () -> Void) {
        let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = DialogMenuAction(action)
        menu.addItem(item)
    }
    @objc private func menuAction(_ sender: NSMenuItem) { (sender.representedObject as? DialogMenuAction)?.action() }

    static func pathItem(_ path: String, isFolder: Bool, title: String? = nil, hotkey: String? = nil) -> SearchItem {
        let kind: SearchItemKind = isFolder ? .folder : .file
        return SearchItem(kind: kind, id: path, title: title ?? URL(fileURLWithPath: path).lastPathComponent,
            subtitle: path, target: path, keyword: nil, parameters: nil, highlightPositions: [], hotkey: hotkey,
            historyKey: HistoryKey(kind: kind, id: path))
    }
}

@MainActor
private final class DialogMenuAction {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
}
