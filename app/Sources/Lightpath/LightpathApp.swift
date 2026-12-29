import AppKit
import Combine
@preconcurrency import ApplicationServices
import LightpathCore

public struct LightpathApplication {
    @MainActor
    public static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let focusTracker = FocusTracker()
    private lazy var eventMonitor = GlobalEventMonitor(focusTracker: focusTracker)
    private let configuration = ConfigurationStore()
    private let onboarding = OnboardingState()
    private let applicationIndex = ApplicationIndex()
    private lazy var searchService = SearchService(configuration: configuration, index: applicationIndex)
    private lazy var itemExecutor = ItemExecutor(
        configuration: configuration,
        onOpenSettings: { [weak self] page in self?.showSettings(page: page) },
        onRebuildIndex: { [weak self] in
            guard let index = self?.folderIndex else {
                throw NSError(domain: "Lightpath", code: 1, userInfo: [NSLocalizedDescriptionKey: L10n.text("文件索引未就绪")])
            }
            try index.rebuild()
        })
    private lazy var windows: AppWindows = {
        let windows = AppWindows(service: searchService, executor: itemExecutor, onboarding: onboarding)
        windows.snippetTarget = { [weak self] in
            guard let self else { return nil }
            return SnippetInsertionTarget(tracker: self.focusTracker)
        }
        windows.executionContextProvider = { [weak self] in
            guard let self else { return ExecutionContext() }
            return await self.executionContext()
        }
        return windows
    }()
    private lazy var folderIndex: FolderIndexController? = {
        guard let engine = searchService.engine else { return nil }
        return FolderIndexController(configuration: configuration, engine: engine)
    }()
    private lazy var dialogs: DialogSearchController? = {
        guard searchService.engine != nil else { return nil }
        let model = LauncherModel(service: searchService, executor: itemExecutor, searchContext: .dialog, onboarding: onboarding)
        model.onFileSearch = { [weak self, weak model] in self?.windows.showFileSearch(using: model) }
        return DialogSearchController(model: model, configuration: configuration, focusTracker: focusTracker)
    }()
    private lazy var finder: FinderSearchController? = {
        guard searchService.engine != nil else { return nil }
        let model = LauncherModel(service: searchService, executor: itemExecutor, searchContext: .fileManager, onboarding: onboarding)
        model.onFileSearch = { [weak self, weak model] in self?.windows.showFileSearch(using: model) }
        return FinderSearchController(model: model, configuration: configuration, executor: itemExecutor,
                                      focusTracker: focusTracker, openSettings: { [weak self] in self?.openSettings() })
    }()
    private let permissionWindow = PermissionWindow()
    private let settingsWindow = SettingsWindow()
    #if SPARKLE_UPDATES
    private var updates: ApplicationUpdates?
    #endif
    private lazy var welcomeWindow: WelcomeWindow = {
        let welcome = WelcomeWindow(onboarding: onboarding, configuration: configuration)
        welcome.onPracticeStateChange = { [weak self] active in
            self?.eventMonitor.bypassFullScreen = active
        }
        welcome.onDismissLauncher = { [weak self] in
            _ = self?.windows.dismissLauncher()
        }
        welcome.onOpenSettings = { [weak self] in
            self?.openSettings()
        }
        return welcome
    }()
    private var statusItem: NSStatusItem?
    private var statusAppearance: (warning: Bool, toolTip: String)?
    private var permissionTimer: Timer?
    private var lastAccessibilityState: Bool?
    private var lastInputMonitoringState: Bool?
    private var configurationObserver: AnyCancellable?
    private var settingsObserver: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureApplicationMenu()
        do {
            try ConfigurationStore.importLegacyData(to: configuration.url.deletingLastPathComponent())
        } catch {
            let alert = NSAlert()
            alert.messageText = L10n.text("未能导入旧版数据")
            alert.informativeText = error.localizedDescription + L10n.text("\n旧数据未改动。解决问题后请重新打开轻径。")
            alert.addButton(withTitle: L10n.text("退出"))
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        configuration.start()
        windows.prepareLauncher()
        folderIndex?.start()
        windows.launcherModel.currentApplication = { [weak self] in
            // The activation callback runs before FocusTracker refreshes its last external window.
            if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() { return front }
            guard let pid = self?.focusTracker.snapshot.pid else { return nil }
            return NSRunningApplication(processIdentifier: pid)
        }
        focusTracker.onApplicationActivated = { [weak self] application in
            self?.windows.launcherModel.recordApplicationActivation(application)
        }
        focusTracker.start()
        dialogs?.start()
        finder?.start()
        windows.onLauncherVisibilityChange = { [weak self] in self?.refreshGuide() }
        eventMonitor.dialogInterceptor = { [weak self] type, event in
            guard let self else { return false }
            return (self.dialogs?.intercept(type, event: event) ?? false) || (self.finder?.intercept(type, event: event) ?? false)
        }
        eventMonitor.onDoubleCommand = { [weak self] in self?.windows.showLauncher() }
        eventMonitor.onEscape = { [weak self] in
            guard let self else { return false }
            return self.windows.handleEscape() || (self.dialogs?.handleEscape() ?? false) || (self.finder?.handleEscape() ?? false)
        }
        ShortcutRecording.onChange = { [weak self] active in
            self?.eventMonitor.isSuspended = active
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        #if SPARKLE_UPDATES
        updates = ApplicationUpdates(statusButton: statusItem?.button)
        #endif
        refreshPermissions()
        let menu = NSMenu()
        menu.delegate = self
        statusItem?.menu = menu
        rebuildMenu(menu)
        configurationObserver = configuration.$issue.sink { [weak self] _ in
            DispatchQueue.main.async { self?.refreshPermissions() }
        }
        settingsObserver = configuration.$value.sink { [weak self] value in
            self?.eventMonitor.configureLauncher(hotkey: value.hotkeys.launcher,
                                                 ignoreFullScreen: value.general.ignoreFullScreen)
            self?.permissionWindow.appearance = (AppTheme(rawValue: value.general.theme) ?? .light).appearance
        }
        // Poll authorization in-process so granting AX can recreate the tap without restarting.
        let timer = Timer(timeInterval: 1, target: self,
                          selector: #selector(refreshPermissions), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
        if !onboarding.hasCompletedOnboarding {
            showOnboarding()
        } else if !AXIsProcessTrusted() || !eventMonitor.snapshot.isRunning {
            permissionWindow.show()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        ShortcutRecording.onChange = nil
        welcomeWindow.stop()
        permissionTimer?.invalidate()
        configurationObserver?.cancel()
        settingsObserver?.cancel()
        dialogs?.stop()
        finder?.stop()
        folderIndex?.stop()
        windows.stop()
        configuration.stop()
        applicationIndex.stop()
        eventMonitor.stop()
    }

    func menuWillOpen(_ menu: NSMenu) { rebuildMenu(menu) }

    private func configureApplicationMenu() {
        // Native text fields in settings need the standard responder-chain editing commands.
        let main = NSMenu()
        let application = NSMenu(title: L10n.text("轻径"))
        let applicationItem = NSMenuItem(title: L10n.text("轻径"), action: nil, keyEquivalent: "")
        applicationItem.submenu = application
        main.addItem(applicationItem)
        add(L10n.openSettings, action: #selector(openSettings), to: application, key: ",")
        application.addItem(.separator())
        add(L10n.exit, action: #selector(quit), to: application, key: "q")
        let edit = NSMenu(title: L10n.text("编辑"))
        let editItem = NSMenuItem(title: L10n.text("编辑"), action: nil, keyEquivalent: "")
        editItem.submenu = edit
        main.addItem(editItem)
        for (title, action, key) in [(L10n.text("撤销"), "undo:", "z"), (L10n.text("重做"), "redo:", "Z"),
                                     (L10n.text("剪切"), "cut:", "x"), (L10n.text("复制"), "copy:", "c"),
                                     (L10n.text("粘贴"), "paste:", "v"), (L10n.text("全选"), "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        let window = NSMenu(title: L10n.text("窗口"))
        let windowItem = NSMenuItem(title: L10n.text("窗口"), action: nil, keyEquivalent: "")
        windowItem.submenu = window
        window.addItem(withTitle: L10n.text("关闭"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(windowItem)
        NSApp.mainMenu = main
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if welcomeWindow.isVisible { welcomeWindow.bringToFront() }
        else if permissionWindow.isVisible { permissionWindow.show() }
        else { openSettings() }
        return true
    }

    @objc private func refreshPermissions() {
        let trusted = AXIsProcessTrusted()
        let inputMonitoring = CGPreflightListenEventAccess()
        permissionWindow.state.accessibility = trusted
        permissionWindow.state.inputMonitoring = inputMonitoring
        if trusted != lastAccessibilityState || inputMonitoring != lastInputMonitoringState {
            let wasInitialized = lastAccessibilityState != nil
            lastAccessibilityState = trusted
            lastInputMonitoringState = inputMonitoring
            focusTracker.refresh()
            eventMonitor.rebuild()
            permissionWindow.state.eventTapRunning = eventMonitor.snapshot.isRunning
            if trusted && eventMonitor.snapshot.isRunning { permissionWindow.closeWhenReady() }
            else if wasInitialized {
                _ = windows.dismissLauncher()
                if onboarding.hasCompletedOnboarding && !welcomeWindow.isVisible { permissionWindow.show() }
            }
        }
        permissionWindow.state.eventTapRunning = eventMonitor.snapshot.isRunning
        refreshGuide()
        let warning = !trusted || !eventMonitor.snapshot.isRunning || configuration.issue != nil
        let toolTip: String
        if let issue = configuration.issue {
            toolTip = L10n.text("配置文件第 %1$@ 行：%2$@", String(describing: issue.line), String(describing: issue.message))
        } else {
            let hotkey = configuration.value.hotkeys.launcher
            let hint = ShortcutBinding.displayName(hotkey)
            toolTip = warning ? L10n.text("轻径：打开菜单查看权限") : L10n.text("轻径 — %1$@", String(describing: hint))
        }
        // This runs every second; redraw the menu bar item only when its state changes.
        guard let button = statusItem?.button, statusAppearance?.warning != warning || statusAppearance?.toolTip != toolTip else { return }
        statusAppearance = (warning, toolTip)
        button.image = warning
            ? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: L10n.text("轻径：打开菜单查看问题"))
            : SearchLogo.menuBarImage
        button.toolTip = toolTip
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        if let issue = configuration.issue {
            let errorItem = NSMenuItem(title: L10n.text("配置文件第 %1$@ 行：%2$@", String(describing: issue.line), String(describing: issue.message)), action: nil, keyEquivalent: "")
            errorItem.isEnabled = false
            menu.addItem(errorItem)
            menu.addItem(.separator())
        }
        add(L10n.openLauncher, action: #selector(showLauncher), to: menu,
            enabled: AXIsProcessTrusted() && eventMonitor.snapshot.isRunning)
        add(L10n.openFileSearch, action: #selector(showFileSearch), to: menu)
        add(L10n.openSettings, action: #selector(openSettings), to: menu)
        let enhanced = NSMenuItem(title: L10n.text("增强索引"), action: #selector(toggleEnhancedIndex), keyEquivalent: "")
        enhanced.target = self
        enhanced.state = configuration.value.fileSearch.enhancedIndexEnabled ? .on : .off
        menu.addItem(enhanced)
        if configuration.value.fileSearch.enhancedIndexEnabled, let folderIndex {
            let state = NSMenuItem(title: folderIndex.message, action: nil, keyEquivalent: "")
            state.isEnabled = false
            menu.addItem(state)
            if folderIndex.needsPermission {
                add(L10n.text("授权完全磁盘访问…"), action: #selector(showIndexPermission), to: menu)
            }
        }
        menu.addItem(.separator())
        add(L10n.permissions, action: #selector(showPermissions), to: menu)
        add(L10n.text("使用指南…"), action: #selector(showWelcome), to: menu)
        #if SPARKLE_UPDATES
        updates?.addItems(to: menu)
        #endif
        let version = NSMenuItem(title: L10n.text("轻径 %1$@", String(describing: coreVersion())), action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)
        menu.addItem(.separator())
        add(L10n.exit, action: #selector(quit), to: menu)
    }

    private func add(_ title: String, action: Selector, to menu: NSMenu, enabled: Bool = true, key: String = "") {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.isEnabled = enabled
        menu.addItem(item)
    }

    @objc private func showLauncher() { windows.showLauncher() }
    @objc private func showFileSearch() { windows.showFileSearch() }
    @objc private func showPermissions() { permissionWindow.show() }
    @objc private func showWelcome() {
        permissionWindow.hide()
        _ = windows.dismissLauncher()
        welcomeWindow.showGuide(launcherModel: windows.launcherModel, permissions: permissionWindow.state)
    }

    private func showOnboarding() {
        permissionWindow.hide()
        _ = windows.dismissLauncher()
        welcomeWindow.showOnboarding(launcherModel: windows.launcherModel, permissions: permissionWindow.state)
    }

    private func refreshGuide() {
        guard welcomeWindow.isVisible else { return }
        welcomeWindow.update(permissions: permissionWindow.state, launcher: windows.launcher)
    }

    @objc private func showIndexPermission() { folderIndex?.showPermission() }
    @objc private func toggleEnhancedIndex() {
        do { try configuration.saveEnhancedIndexEnabled(!configuration.value.fileSearch.enhancedIndexEnabled) }
        catch { windows.launcherModel.reportError(error.localizedDescription) }
    }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func openSettings() {
        showSettings(page: nil)
    }

    private func showSettings(page: SettingsPage?) {
        _ = windows.dismissLauncher()
        settingsWindow.show(configuration: configuration, index: folderIndex, page: page)
    }

    private func executionContext() async -> ExecutionContext {
        guard focusTracker.snapshot.bundleIdentifier == "com.apple.finder" else { return ExecutionContext() }
        let source = """
        tell application "Finder"
            if (count of Finder windows) is 0 then return ""
            set currentPath to POSIX path of (get target of front Finder window as alias)
            set selectedItems to get selection
            set selectedPath to ""
            if (count of selectedItems) > 0 then set selectedPath to POSIX path of (item 1 of selectedItems as alias)
            return (id of front Finder window as text) & (ASCII character 0) & currentPath & (ASCII character 0) & selectedPath
        end tell
        """
        let report = await PlatformProbeSupport.appleScript(source)
        let parts = report.split(separator: "\0", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let windowID = Int(parts[0]), parts[1].hasPrefix("/") else { return ExecutionContext() }
        return ExecutionContext(currentFolder: String(parts[1]), selectedFile: parts[2].isEmpty ? nil : String(parts[2]),
                                navigateFolder: { path in
            _ = try await PlatformProbeSupport.runAppleScript("""
            tell application "Finder"
                set target of Finder window id \(windowID) to POSIX file \(PlatformProbeSupport.quoted(path)) as alias
                activate
            end tell
            """)
        })
    }
}
