import AppKit
import Combine
@preconcurrency import ApplicationServices
import ListaryCore

@main
struct ListaryApplication {
    @MainActor
    static func main() {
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
    private let applicationIndex = ApplicationIndex()
    private lazy var itemExecutor = ItemExecutor(
        configuration: configuration,
        onOpenConfiguration: { [weak self] in self?.openConfiguration() },
        onRebuildIndex: { [weak self] in
            guard let index = self?.folderIndex else {
                throw NSError(domain: "Listary", code: 1, userInfo: [NSLocalizedDescriptionKey: "文件索引未就绪"])
            }
            try index.rebuild()
        })
    private lazy var windows: AppWindows = {
        let windows = AppWindows(configuration: configuration, index: applicationIndex, executor: itemExecutor)
        windows.executionContextProvider = { [weak self] in
            guard let self else { return ExecutionContext() }
            return await self.executionContext()
        }
        return windows
    }()
    private lazy var folderIndex: FolderIndexController? = {
        guard let engine = windows.launcherModel.sharedSearchEngine else { return nil }
        return FolderIndexController(configuration: configuration, engine: engine)
    }()
    private lazy var dialogs: DialogSearchController? = {
        guard let model = windows.launcherModel.makeDialogModel() else { return nil }
        model.onFileSearch = { [weak self, weak model] in self?.windows.showFileSearch(using: model) }
        return DialogSearchController(model: model, configuration: configuration, focusTracker: focusTracker)
    }()
    private lazy var finder: FinderSearchController? = {
        guard let model = windows.launcherModel.makeFinderModel() else { return nil }
        model.onFileSearch = { [weak self, weak model] in self?.windows.showFileSearch(using: model) }
        return FinderSearchController(model: model, configuration: configuration, executor: itemExecutor,
                                      focusTracker: focusTracker, openConfiguration: { [weak self] in self?.openConfiguration() })
    }()
    private let permissionWindow = PermissionWindow()
    private lazy var diagnostics = PlatformDiagnostics(eventMonitor: eventMonitor,
                                                       focusTracker: focusTracker,
                                                       showLauncher: { [weak self] in self?.windows.showLauncher() })
    private var statusItem: NSStatusItem?
    private var statusAppearance: (warning: Bool, toolTip: String)?
    private var permissionTimer: Timer?
    private var lastAccessibilityState: Bool?
    private var lastInputMonitoringState: Bool?
    private var configurationObserver: AnyCancellable?
    private var settingsObserver: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        configuration.start()
        windows.prepareLauncher()
        folderIndex?.start()
        focusTracker.start()
        dialogs?.start()
        finder?.start()
        eventMonitor.dialogInterceptor = { [weak self] type, event in
            guard let self else { return false }
            return (self.dialogs?.intercept(type, event: event) ?? false) || (self.finder?.intercept(type, event: event) ?? false)
        }
        eventMonitor.onDoubleCommand = { [weak self] in self?.windows.showLauncher() }
        eventMonitor.onEscape = { [weak self] in
            guard let self else { return false }
            return self.windows.handleEscape() || (self.dialogs?.handleEscape() ?? false) || (self.finder?.handleEscape() ?? false)
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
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
        }
        // Poll authorization in-process so granting AX can recreate the tap without restarting.
        let timer = Timer(timeInterval: 1, target: self,
                          selector: #selector(refreshPermissions), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
        if !UserDefaults.standard.bool(forKey: "didRequestAccessibility") {
            UserDefaults.standard.set(true, forKey: "didRequestAccessibility")
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        }
        if !AXIsProcessTrusted() || !eventMonitor.snapshot.isRunning { permissionWindow.show() }
    }

    func applicationWillTerminate(_ notification: Notification) {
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
                permissionWindow.show()
            }
        }
        permissionWindow.state.eventTapRunning = eventMonitor.snapshot.isRunning
        let warning = !trusted || !eventMonitor.snapshot.isRunning || configuration.issue != nil
        let toolTip: String
        if let issue = configuration.issue {
            toolTip = "配置文件第 \(issue.line) 行：\(issue.message)"
        } else {
            let hotkey = configuration.value.hotkeys.launcher
            let hint = hotkey.lowercased() == "doublecommand" ? "双击 ⌘" : hotkey
            toolTip = warning ? "Listary：打开菜单查看权限和平台验证" : "Listary — \(hint)"
        }
        // This runs every second; redraw the menu bar item only when its state changes.
        guard let button = statusItem?.button, statusAppearance?.warning != warning || statusAppearance?.toolTip != toolTip else { return }
        statusAppearance = (warning, toolTip)
        button.image = NSImage(systemSymbolName: warning ? "exclamationmark.triangle" : "magnifyingglass",
                               accessibilityDescription: warning ? "Listary：打开菜单查看问题" : "Listary")
        button.toolTip = toolTip
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        if let issue = configuration.issue {
            let errorItem = NSMenuItem(title: "配置文件第 \(issue.line) 行：\(issue.message)", action: nil, keyEquivalent: "")
            errorItem.isEnabled = false
            menu.addItem(errorItem)
            menu.addItem(.separator())
        }
        add(L10n.openLauncher, action: #selector(showLauncher), to: menu,
            enabled: AXIsProcessTrusted() && eventMonitor.snapshot.isRunning)
        add(L10n.openFileSearch, action: #selector(showFileSearch), to: menu)
        add(L10n.openConfiguration, action: #selector(openConfiguration), to: menu)
        let enhanced = NSMenuItem(title: "增强索引", action: #selector(toggleEnhancedIndex), keyEquivalent: "")
        enhanced.target = self
        enhanced.state = configuration.value.fileSearch.enhancedIndexEnabled ? .on : .off
        menu.addItem(enhanced)
        if configuration.value.fileSearch.enhancedIndexEnabled, let folderIndex {
            let state = NSMenuItem(title: folderIndex.message, action: nil, keyEquivalent: "")
            state.isEnabled = false
            menu.addItem(state)
            if folderIndex.needsPermission {
                add("授权完全磁盘访问…", action: #selector(showIndexPermission), to: menu)
            }
        }
        menu.addItem(.separator())
        add(L10n.permissions, action: #selector(showPermissions), to: menu)
        let diagnosticItem = NSMenuItem(title: L10n.platformDiagnostics, action: nil, keyEquivalent: "")
        diagnosticItem.submenu = diagnostics.makeMenu()
        menu.addItem(diagnosticItem)
        let version = NSMenuItem(title: "Listary \(coreVersion())", action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)
        menu.addItem(.separator())
        add(L10n.exit, action: #selector(quit), to: menu)
    }

    private func add(_ title: String, action: Selector, to menu: NSMenu, enabled: Bool = true) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        menu.addItem(item)
    }

    @objc private func showLauncher() { windows.showLauncher() }
    @objc private func showFileSearch() { windows.showFileSearch() }
    @objc private func showPermissions() { permissionWindow.show() }
    @objc private func showIndexPermission() { folderIndex?.showPermission() }
    @objc private func toggleEnhancedIndex() {
        do { try configuration.saveEnhancedIndexEnabled(!configuration.value.fileSearch.enhancedIndexEnabled) }
        catch { windows.launcherModel.reportError(error.localizedDescription) }
    }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func openConfiguration() {
        configuration.reload()
        NSWorkspace.shared.open(configuration.url)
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
            return currentPath & (ASCII character 0) & selectedPath
        end tell
        """
        let report = await Task.detached { PlatformProbeSupport.appleScript(source) }.value
        let parts = report.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].hasPrefix("/") else { return ExecutionContext() }
        return ExecutionContext(currentFolder: String(parts[0]), selectedFile: parts[1].isEmpty ? nil : String(parts[1]))
    }
}
