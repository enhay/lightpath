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
    private var cachedListFocused = false
    private var cachedDialogActive = false
    private var navigating = false
    private var running = false
    private var focusGeneration: UInt64 = 0
    private var navigationTask: Task<DialogLocation, Error>?
    private var frameTask: Task<Void, Never>?
    private var frameDirty = false
    private var suppressedIdentity: String?
    private var observedVisits: [String: Set<String>] = [:]
    private var observer: AXObserver?
    private var observedElements: [AXUIElement] = []
    private var menuFolders: [ObjectIdentifier: String] = [:]
    private var menuTracking = false
    private var menuTask: Task<Void, Never>?
    private var windowUpdateScheduled = false
    private var extraInfoHeight: CGFloat = 0
    private let layoutState = DialogBarLayoutState()
    private let previewModel = PreviewModel()
    private var previewPanel: PreviewPanel?

    init(model: LauncherModel, configuration: ConfigurationStore, focusTracker: FocusTracker) {
        self.model = model
        self.configuration = configuration
        self.focusTracker = focusTracker
        super.init()
        model.pathExecutor = { [weak self] item in
            guard let self else { throw ItemExecutionError(message: L10n.text("目标对话框已关闭")) }
            try await self.navigate(item.target, isFolder: item.kind != .file)
        }
        model.onClipboardItem = { [weak self] item in
            guard let self, let adapter = self.adapter else { return }
            if adapter.isSavePanel, item.kind == .file {
                // Passing the file itself to a save panel can replace the proposed name.
                self.model.executeMenuItem(.pathItem((item.target as NSString).deletingLastPathComponent, isFolder: true))
            } else { self.model.executeMenuItem(item) }
        }
        model.contextProvider = { [weak self] in
            ExecutionContext(currentFolder: self?.location?.folder, selectedFile: self?.location?.selectedFiles.first,
                navigateFolder: { [weak self] path in
                    guard let self else { throw ItemExecutionError(message: L10n.text("目标对话框已关闭")) }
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
        menuTask?.cancel()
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
        guard running, !model.executor.isChoosingApplication else { return }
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
                finderWindowID = nil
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
            model.dialogPrefersFolders = location.prefersFolders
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
        if returned { model.finderTarget = nil }
        if returned, !isNew, pendingQuickSwitch {
            pendingQuickSwitch = false
            if configuration.value.general.autoQuickSwitch {
                quickSwitch(automatically: true)
                return
            }
        }
        if returned { refreshFinder() }
        if suppressedIdentity != next.identity { show(focus: false, refreshClipboard: returned) }
    }

    private func refreshFinder() {
        guard finderTask == nil else { needsFinderRefresh = true; return }
        let identity = lastActiveIdentity
        let includeSelection = identity != nil && !model.dialogPrefersFolders
        finderTask = Task { [weak self] in
            let result = await Self.readFinderFolder(windowID: nil, includeSelection: includeSelection)
            guard let self else { return }
            self.finderTask = nil
            guard !Task.isCancelled, self.running else { return }
            let refreshAgain = self.needsFinderRefresh
            self.needsFinderRefresh = false
            if refreshAgain { self.refreshFinder(); return }
            guard self.lastActiveIdentity == identity else { return }
            self.finderWindowID = result?.id
            self.model.finderTarget = result?.target
        }
    }

    nonisolated private static func readFinderFolder(windowID: Int?, includeSelection: Bool) async -> (id: Int, target: FinderJumpTarget)? {
        let window = windowID.map { "Finder window id \($0)" } ?? "front Finder window"
        let script = """
        tell application "Finder"
            if (count of Finder windows) is 0 then return ""
            set w to \(window)
            set p to ""
            try
                set p to POSIX path of (target of w as alias)
            end try
            return (id of w as text) & (ASCII character 0) & p
        end tell
        """
        let result = await PlatformProbeSupport.appleScript(script).split(separator: "\0", omittingEmptySubsequences: false)
        guard result.count == 2, let id = Int(result[0]) else { return nil }
        let path = result[1].hasPrefix("/") ? URL(fileURLWithPath: String(result[1]), isDirectory: true).standardizedFileURL.path : nil
        // Virtual locations such as Recents have no folder. Use the selection's parent for ⌘G and automatic jumps.
        let selection = includeSelection || path == nil ? await selectedFinderItem(inWindow: id, folder: path) : nil
        let parent = selection.map { $0.kind == .file ? ($0.target as NSString).deletingLastPathComponent : $0.target }
        guard let folder = path ?? parent else { return nil }
        let file = includeSelection && selection?.kind == .file ? selection : nil
        return (id, FinderJumpTarget(folder: .pathItem(folder, isFolder: true), selectedFile: file))
    }

    nonisolated private static func selectedFinderItem(inWindow id: Int, folder: String?) async -> SearchItem? {
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first,
              let list = FinderAdapter.frontListWithReadableSelection(pid: finder.processIdentifier) else { return nil }
        let script = """
        tell application "Finder"
            if (id of front Finder window) is not \(id) then return ""
            return POSIX path of ((item 1 of (get selection)) as alias)
        end tell
        """
        let path = await PlatformProbeSupport.appleScript(script)
        guard path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if let folder, url.deletingLastPathComponent().path != folder {
            // Selection is global. A nested item must be selected in an expanded row of this window.
            guard url.pathComponents.starts(with: URL(fileURLWithPath: folder, isDirectory: true).pathComponents),
                  let rows = OpenSavePanelAdapter.value(list, kAXSelectedRowsAttribute) as? [AXUIElement],
                  rows.contains(where: { row in
                      OpenSavePanelAdapter.nodes(row, limit: 24, descendIntoFiles: true).contains { OpenSavePanelAdapter.path($0) == url.path }
                  }) else { return nil }
        }
        return .existingPathItem(url.path)
    }

    func quickSwitch(automatically: Bool = false) {
        guard !navigating, !automaticSwitchPending else { return }
        if !automatically, panel?.isVisible == true, model.finderRecommendation != nil, let target = model.finderTarget {
            model.executeMenuItem(target.folder)
            return
        }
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
            let latest = await Self.readFinderFolder(windowID: windowID, includeSelection: !self.model.dialogPrefersFolders)
            guard self.running, self.adapter?.identity == identity, self.lastActiveIdentity == identity else { return }
            guard let latest else { self.model.reportError(L10n.text("最近的 Finder 窗口没有可用的文件夹")); return }
            self.finderWindowID = latest.id
            let target = latest.target
            self.model.finderTarget = target
            if automatically {
                // Returning from Finder updates the dialog without dismissing its search bar.
                do {
                    try await self.navigate(target.folder.target, isFolder: true)
                    self.model.reset()
                } catch is CancellationError { }
                catch { self.model.reportError(error.localizedDescription) }
            } else {
                self.model.executeMenuItem(target.folder)
            }
        }
    }

    func navigate(_ path: String, isFolder: Bool) async throws {
        guard let adapter, !navigating else { throw ItemExecutionError(message: L10n.text("没有可跳转的打开或保存对话框")) }
        navigating = true
        refreshTask?.cancel()
        refreshTask = nil
        needsRefresh = false
        cachedListFocused = false
        var settled = false
        setBarBusy(true)
        defer {
            setBarBusy(false)
            navigating = false
            navigationTask = nil
            // A completed jump already holds the dialog's new state; only an interrupted one needs a fresh read.
            if !settled { refresh() }
        }
        let operation = Task { try await adapter.navigate(path, isFolder: isFolder) }
        navigationTask = operation
        let fresh = try await withTaskCancellationHandler(operation: { try await operation.value }, onCancel: { operation.cancel() })
        try Task.checkCancellation()
        model.dismissDialogTip()
        location = fresh
        model.fileWindowFolder = fresh.folder
        // Navigation already read the destination and focus from the native panel.
        cachedDialogActive = true
        cachedListFocused = fresh.listFocused
        settled = true
        let folder = isFolder ? path : URL(fileURLWithPath: path).deletingLastPathComponent().path
        do {
            try model.recordPathVisit(folder, isFolder: true, sourceApp: adapter.sourceApp)
            if !isFolder { try model.recordPathVisit(path, isFolder: false, sourceApp: adapter.sourceApp) }
        } catch {
            throw ItemExecutionError(message: L10n.text("已打开，但未能保存使用记录：%1$@", String(describing: error.localizedDescription)))
        }
        var visits = observedVisits[adapter.identity] ?? []
        visits.insert(folder)
        if !isFolder { visits.insert(path) }
        observedVisits[adapter.identity] = visits
    }

    // The bar stays attached but inert while the dialog jumps. It sits outside the dialog, clear of the Go to Folder sheet.
    private func setBarBusy(_ busy: Bool) {
        guard let panel else { return }
        if busy {
            let wasVisible = panel.isVisible
            // A key panel would take the keystrokes meant for the dialog, and only ordering out hands key status back.
            if panel.isKeyWindow { panel.orderOut(nil) }
            panel.alphaValue = 0.45
            panel.ignoresMouseEvents = true
            if wasVisible { panel.orderFrontRegardless() }
        } else {
            panel.alphaValue = 1
            panel.ignoresMouseEvents = false
        }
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
        } catch { model.reportError(L10n.text("无法保存访问历史：%1$@", String(describing: error.localizedDescription))) }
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
        if ShortcutBinding.isFinderJump(event) {
            DispatchQueue.main.async { [weak self] in self?.quickSwitch() }
            return true
        }
        if let binding = ShortcutBinding.parse(configuration.value.hotkeys.menu), binding.matches(event) {
            DispatchQueue.main.async { [weak self] in self?.showMenu() }
            return true
        }
        if panel?.isKeyWindow != true,
           !flags.isEmpty || ShortcutBinding.isFileListKey(event) {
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

    private func show(focus: Bool, refreshClipboard: Bool = false) {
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
            panel.contentView = NSHostingView(rootView: DialogSearchView(model: model, layoutState: layoutState, showMenu: { [weak self] menu in self?.showMenu(menu) }, infoChanged: { [weak self] height in
                guard let self, abs(self.extraInfoHeight - height) > 0.5 else { return }
                self.extraInfoHeight = height
                self.positionPanel()
            }))
            self.panel = panel
        }
        if refreshClipboard || panel?.isVisible != true { model.refreshClipboard() }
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
            guard !Task.isCancelled, let self, self.panel?.isKeyWindow != true, !self.menuTracking,
                  !self.model.executor.isChoosingApplication else { return }
            self.model.setPresented(false)
            self.panel?.orderOut(nil)
            self.previewPanel?.orderOut(nil)
            self.previewModel.clear()
        }
    }

    private func positionPanel() {
        guard let panel, let location else { return }
        let height = DialogSearchView.height(model) + extraInfoHeight
        let fixedHeight = height - model.listHeight
        let placement = Self.barPlacement(dialog: location.frame, size: CGSize(width: 500, height: height),
                                          primaryTop: NSScreen.screens.first?.frame.maxY ?? 0,
                                          visibleFrames: NSScreen.screens.map(\.visibleFrame),
                                          fixedHeight: fixedHeight, rowHeight: model.rowHeight)
        if layoutState.inputAtBottom != placement.inputAtBottom {
            layoutState.inputAtBottom = placement.inputAtBottom
        }
        let listHeight = placement.frame.height - fixedHeight
        if layoutState.listHeight != listHeight { layoutState.listHeight = listHeight }
        if panel.frame != placement.frame { panel.setFrame(placement.frame, display: true) }
    }

    struct BarPlacement: Equatable, Sendable {
        let frame: CGRect
        let inputAtBottom: Bool
    }

    // `dialog` is in accessibility coordinates (origin top left of the primary screen), the result in AppKit's.
    // Reserve the input and any status or path text before counting whole rows below the dialog.
    nonisolated static func barPlacement(dialog: CGRect, size: CGSize, primaryTop: CGFloat, visibleFrames: [CGRect],
                                         fixedHeight: CGFloat = 36, rowHeight: CGFloat = 32) -> BarPlacement {
        let dialogRect = CGRect(x: dialog.minX, y: primaryTop - dialog.maxY, width: dialog.width, height: dialog.height)
        let centeredX = dialog.midX - size.width / 2
        func overlap(_ area: CGRect) -> CGFloat { let r = area.intersection(dialogRect); return r.isNull ? 0 : r.width * r.height }
        guard let area = visibleFrames.max(by: { overlap($0) < overlap($1) }) else {
            return BarPlacement(frame: CGRect(origin: CGPoint(x: centeredX, y: dialogRect.minY - size.height), size: size),
                                inputAtBottom: false)
        }
        let x = max(area.minX, min(centeredX, area.maxX - size.width))
        let spaceBelow = dialogRect.minY - area.minY
        let rowsBelow = floor((spaceBelow - fixedHeight) / rowHeight)
        let upward = spaceBelow < size.height && rowsBelow < 1
        let height = min(size.height, fixedHeight + (upward ? 3 : rowsBelow) * rowHeight)
        let y = dialogRect.minY - (upward ? 36 : height)
        let frame = CGRect(x: x, y: max(area.minY, min(y, area.maxY - height)), width: size.width, height: height)
        return BarPlacement(frame: frame, inputAtBottom: upward)
    }

    // A moved or resized dialog only needs its bar repositioned, so this reads the window frame and nothing else.
    private func followWindow() {
        guard let adapter, !navigating else { return }
        guard frameTask == nil else { frameDirty = true; return }
        let identity = adapter.identity
        frameTask = Task { [weak self] in
            let frame = await Task.detached(priority: .userInitiated) { adapter.currentFrame() }.value
            guard let self else { return }
            self.frameTask = nil
            if let frame, self.adapter?.identity == identity, let location = self.location, location.frame != frame {
                self.location = location.moved(to: frame)
                self.positionPanel()
            }
            if self.frameDirty { self.frameDirty = false; self.followWindow() }
        }
    }

    private func updatePreview() {
        guard model.previewEnabled, model.previewItem != nil || model.searchSession != nil, let panel, panel.isVisible else {
            previewPanel?.orderOut(nil)
            previewModel.clear()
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
        let item = model.previewItem
        previewModel.load(item)
        previewModel.featureDetails = model.searchSession?.presentation.detailsView(for: item)
        let height = max(400, panel.frame.height)
        let screenMinY = panel.screen?.visibleFrame.minY ?? 0
        let y = layoutState.inputAtBottom ? panel.frame.minY : max(screenMinY, panel.frame.maxY - height)
        let frame = NSRect(x: panel.frame.maxX, y: y, width: 300, height: height)
        if previewPanel?.frame != frame { previewPanel?.setFrame(frame, display: true) }
        if previewPanel?.isVisible != true { previewPanel?.orderFrontRegardless() }
    }

    func windowDidBecomeKey(_ notification: Notification) { hideTask?.cancel(); model.inputFocused = true }
    func windowDidResignKey(_ notification: Notification) { model.inputFocused = false; refresh() }

    static func pastedItem(from pasteboard: NSPasteboard) throws -> SearchItem? {
        guard let item = pasteboard.singleItem else { return nil }
        if let path = item.fileOrPath { return path }
        let files = FileManager.default
        guard let data = item.data(forType: .png) ?? item.data(forType: .tiff) ?? item.data(forType: .init("public.jpeg")),
              let bitmap = NSBitmapImageRep(data: data) else { return nil }
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw ItemExecutionError(message: L10n.text("无法保存剪贴板图片"))
        }
        let folder = files.temporaryDirectory.appendingPathComponent("LessFinder-Paste", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The receiving app may still need the file after the open panel closes.
        let cutoff = Date.now.addingTimeInterval(-86400)
        let previous = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])
        for file in previous where file.pathExtension == "png" && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
            if let created = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate, created < cutoff {
                _ = unlink(file.path)
            }
        }
        let url = folder.appendingPathComponent(UUID().uuidString + ".png")
        try png.write(to: url, options: .withoutOverwriting)
        return SearchItem.pathItem(url.path, isFolder: false)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard !model.isComposing else { return false }
        if !event.modifierFlags.contains(.function), ShortcutBinding.finderJump.matches(event) { quickSwitch(); return true }
        if let binding = ShortcutBinding.parse(configuration.value.hotkeys.menu), binding.matches(event) { showMenu(); return true }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command, key == "v", model.query.isEmpty, model.modeTitle == nil,
           adapter?.isSavePanel == true, let item = NSPasteboard.general.singleItem?.fileOrPath {
            model.onClipboardItem?(item)
            return true
        }
        if flags == .command, key == "v", adapter?.isSavePanel == false, model.modeTitle == nil,
           panel?.firstResponder is NSTextView {
            do {
                guard let item = try Self.pastedItem(from: .general) else { return false }
                model.executeMenuItem(item)
            } catch { model.reportError(error.localizedDescription) }
            return true
        }
        if flags == .command, key == "c" || key == "x",
           let editor = panel?.firstResponder as? NSTextView, editor.selectedRange().length > 0 { return false }
        if flags == .command, key == "r", model.handleSearchContinue() { return true }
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
            let geometry = [kAXWindowMovedNotification, kAXWindowResizedNotification].contains(notification as String)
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
                if geometry { owner.followWindow() } else { owner.refresh() }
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
        // A sheet panel moves with its host window and posts nothing itself.
        if let host = adapter.hostWindow {
            for name in [kAXWindowMovedNotification, kAXWindowResizedNotification] {
                AXObserverAddNotification(created, host, name as CFString, context)
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }

    private func removeObserver() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
        observedElements = []
    }

    private func showMenu(_ section: DialogMenu = .all) {
        menuTask?.cancel()
        menuTask = Task { [weak self] in
            guard let self, let adapter = self.adapter else { return }
            let folder = self.location?.folder
            var recent: [String] = []
            var opened: [String]?
            if section == .history || section == .all {
                let history = self.model.pathHistory(sourceApp: nil, limit: 2000).filter { $0.sourceApp != adapter.sourceApp }
                let paths = Task.detached { FinderRecentDirectories.paths(history: history, excluding: folder) }
                do { opened = FinderAdapter.openedPaths(try await FinderAdapter.openedFolders(), excluding: folder) }
                catch { opened = nil }
                recent = await paths.value
            }
            guard !Task.isCancelled, self.adapter?.identity == adapter.identity, self.panel?.isVisible == true,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == adapter.pid else { return }
            self.presentMenu(section, app: adapter.sourceApp, recent: recent, opened: opened)
        }
    }

    private func presentMenu(_ section: DialogMenu, app: String, recent: [String], opened: [String]?) {
        guard let view = panel?.contentView else { return }
        let menu = NSMenu()
        menu.font = .systemFont(ofSize: 13)
        menu.appearance = configuration.themeAppearance
        if section == .all || section == .favorites {
            addFavorites(to: section == .all ? submenu(L10n.text("收藏夹"), in: menu) : menu)
        }
        if section == .all || section == .history {
            let history = section == .all ? submenu(L10n.text("历史"), in: menu) : menu
            addDirectories(recent, to: submenu(L10n.text("最近访问"), in: history))
            let windows = submenu(L10n.text("其他已打开的目录"), in: history)
            if let opened { addDirectories(opened, to: windows) }
            else { windows.addItem(withTitle: L10n.text("无法读取已打开的目录"), action: nil, keyEquivalent: "") }
            addHistory(for: app, to: history)
        }
        if section == .all || section == .commands {
            addCommands(to: section == .all ? submenu(L10n.text("命令"), in: menu) : menu)
        }
        if menu.items.isEmpty { menu.addItem(withTitle: L10n.text("暂无数据"), action: nil, keyEquivalent: "") }
        menuTracking = true
        let menuY: CGFloat = layoutState.inputAtBottom ? view.bounds.height : 36
        let offset: CGFloat = section == .favorites ? 90 : section == .history ? 60 : 30
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.width - offset, y: menuY), in: view)
        menuTracking = false
        menuFolders.removeAll()
        refresh()
    }

    private func addFavorites(to menu: NSMenu) {
        if let folder = location?.folder {
            let favorite = configuration.isFavorite(folder)
            add(favorite ? L10n.text("取消收藏当前目录") : L10n.text("收藏当前目录"), to: menu) { [weak self] in
                guard let self else { return }
                do { try self.configuration.setFavorite(path: folder, enabled: !favorite) }
                catch { self.model.reportError(L10n.text("无法更新收藏：%1$@", error.localizedDescription)) }
            }
            if !configuration.value.favorites.isEmpty { menu.addItem(.separator()) }
        }
        for favorite in configuration.value.favorites {
            addFolder(favorite.resolvedPath, title: favorite.displayTitle, to: menu)
        }
    }

    private func addHistory(for app: String, to menu: NSMenu) {
        let local = model.pathHistory(sourceApp: app)
        if !local.isEmpty { menu.addItem(.separator()); menu.addItem(.sectionHeader(title: app)) }
        for item in local {
            let title = URL(fileURLWithPath: item.path).lastPathComponent
            if item.isFolder { addFolder(item.path, title: title, to: menu) }
            else { addPath(item.path, isFolder: false, title: title, to: menu) }
        }
    }

    private func addDirectories(_ paths: [String], to menu: NSMenu) {
        if paths.isEmpty { menu.addItem(withTitle: L10n.text("暂无数据"), action: nil, keyEquivalent: "") }
        for path in paths {
            addPath(path, isFolder: true, title: URL(fileURLWithPath: path).lastPathComponent, to: menu)
        }
    }

    private func addCommands(to commands: NSMenu) {
        for command in configuration.value.commands where command.enabled {
            add(command.displayTitle, to: commands) { [weak self] in
                let item = SearchItem(kind: .command, id: command.id, title: command.displayTitle, subtitle: "", target: command.builtin ?? command.programPath ?? "",
                    keyword: command.keyword, parameters: nil, highlightPositions: [], hotkey: command.hotkey,
                    historyKey: HistoryKey(kind: .command, id: command.id))
                self?.model.executeMenuItem(item)
            }
        }
    }

    private func submenu(_ title: String, in parent: NSMenu) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.appearance = configuration.themeAppearance
        item.submenu = menu
        parent.addItem(item)
        return menu
    }
    private func addFolder(_ path: String, title: String, to menu: NSMenu) {
        let children = submenu(title, in: menu)
        addPath(path, isFolder: true, title: L10n.text("打开此文件夹"), to: children)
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
        add(title, to: menu) { [weak self] in self?.model.executeMenuItem(SearchItem.pathItem(path, isFolder: isFolder)) }
    }
    private func add(_ title: String, to menu: NSMenu, action: @escaping () -> Void) {
        let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = DialogMenuAction(action)
        menu.addItem(item)
    }
    @objc private func menuAction(_ sender: NSMenuItem) { (sender.representedObject as? DialogMenuAction)?.action() }
}

extension ConfigurationStore {
    // Popup menus are not owned by a themed window, so they follow the configured theme explicitly.
    var themeAppearance: NSAppearance? { (AppTheme(rawValue: value.general.theme) ?? .light).appearance }
}

struct FinderJumpTarget: Sendable {
    let folder: SearchItem
    let selectedFile: SearchItem?
}

@MainActor
private final class DialogMenuAction {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
}
