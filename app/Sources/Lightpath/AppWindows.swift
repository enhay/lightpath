import AppKit
import SwiftUI
import Combine
@preconcurrency import ApplicationServices

final class LauncherPanel: NSPanel {
    var onCancel: (() -> Void)?
    var onKeyEquivalent: ((NSEvent) -> Bool)?
    var onUserMove: ((NSPoint) -> Void)?
    private var dragOrigin: NSPoint?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if (firstResponder as? NSTextView)?.hasMarkedText() == true { return super.performKeyEquivalent(with: event) }
        if onKeyEquivalent?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { dragOrigin = frame.origin }
        super.sendEvent(event)
        if event.type == .leftMouseUp, let original = dragOrigin {
            finishUserDrag(from: original)
            dragOrigin = nil
        }
    }
    func finishUserDrag(from original: NSPoint) {
        if hypot(frame.minX - original.x, frame.minY - original.y) > 10 {
            onUserMove?(NSPoint(x: frame.minX, y: frame.maxY))
        }
    }
}

@MainActor
final class AppWindows: NSObject, NSWindowDelegate {
    private(set) var launcher: LauncherPanel?
    var onLauncherVisibilityChange: (() -> Void)?
    let launcherModel: LauncherModel
    var executionContextProvider: () async -> ExecutionContext = { ExecutionContext() }
    var snippetTarget: (() -> SnippetInsertionTarget?)?
    private let configuration: ConfigurationStore
    private(set) var fileSearchWindows: [UUID: FileSearchWindowController] = [:]
    private var previewPanel: PreviewPanel?
    private let previewModel = PreviewModel()
    private var subscriptions = Set<AnyCancellable>()
    private var windowUpdateScheduled = false
    var theme: AppTheme = .light {
        didSet {
            launcher?.appearance = theme.appearance
            for controller in fileSearchWindows.values { controller.window?.appearance = theme.appearance }
        }
    }

    init(service: SearchService, executor: ItemExecutor, onboarding: OnboardingState) {
        self.configuration = service.configuration
        launcherModel = LauncherModel(service: service, executor: executor, onboarding: onboarding)
        super.init()
        launcherModel.onDismiss = { [weak self] in _ = self?.dismissLauncher() }
        launcherModel.onFileSearch = { [weak self] in self?.showFileSearch() }
        launcherModel.onPresentError = { [weak self] in self?.presentLauncher() }
        launcherModel.contextProvider = { [weak self] in await self?.executionContextProvider() ?? ExecutionContext() }
        configuration.$value.sink { [weak self] value in
            self?.theme = AppTheme(rawValue: value.general.theme) ?? .light
        }.store(in: &subscriptions)
        launcherModel.objectWillChange.sink { [weak self] in
            guard let self, !self.windowUpdateScheduled else { return }
            self.windowUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.windowUpdateScheduled = false
                self.resizeLauncher()
                self.updatePreview()
            }
        }.store(in: &subscriptions)
    }

    func stop() {
        launcherModel.stop()
        for controller in fileSearchWindows.values { controller.stop() }
        previewModel.clear()
        previewPanel?.orderOut(nil)
    }

    func showLauncher() {
        if launcher?.isVisible == true {
            if configuration.value.general.repeatAction == "hide" { _ = dismissLauncher() }
            else { showFileSearch() }
            return
        }
        presentLauncher()
    }

    /// Builds the launcher window and its SwiftUI tree at startup so the first hotkey press only orders it front.
    func prepareLauncher() {
        if launcher == nil {
            let panel = LauncherPanel(contentRect: NSRect(x: 0, y: 0, width: 582, height: launcherModel.contentHeight + 12),
                                      styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: false)
            panel.level = .floating
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.isOpaque = false
            panel.backgroundColor = ThemeToken.clear.nsColor
            panel.hasShadow = true
            panel.collectionBehavior = [.moveToActiveSpace]
            panel.isMovableByWindowBackground = true
            panel.appearance = theme.appearance
            panel.delegate = self
            panel.onCancel = { [weak self] in _ = self?.launcherModel.escape() }
            panel.onKeyEquivalent = { [weak self] event in self?.handleKeyEquivalent(event) ?? false }
            panel.onUserMove = { [weak self] point in
                guard let self else { return }
                do { try self.configuration.saveLauncherPosition(LauncherPosition(x: point.x, y: point.y)) }
                catch { self.launcherModel.reportError(L10n.text("无法保存启动器位置：%1$@", String(describing: error.localizedDescription))) }
            }
            panel.contentView = NSHostingView(rootView: LauncherView(model: launcherModel,
                showFileSearch: { [weak self] in self?.showFileSearch() }))
            panel.contentView?.layoutSubtreeIfNeeded()
            // Render once while fully transparent so the window surface and first frame already exist.
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            panel.displayIfNeeded()
            CATransaction.flush()
            panel.orderOut(nil)
            panel.alphaValue = 1
            launcher = panel
        }
    }

    private func presentLauncher() {
        prepareLauncher()
        guard let panel = launcher else { return }
        if configuration.value.snippets.contains(where: \.enabled), let target = snippetTarget?() {
            launcherModel.insertSnippet = { target.insert($0) }
        } else { launcherModel.insertSnippet = nil }
        launcherModel.setPresented(true)
        resizeLauncher()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let position = configuration.value.general.launcherPosition {
            // Store the top-left point in macOS screen coordinates so result height never moves the input row.
            let remembered = NSPoint(x: position.x, y: position.y)
            if let area = NSScreen.screens.first(where: { $0.visibleFrame.contains(remembered) })?.visibleFrame {
                let x = min(max(position.x, area.minX), area.maxX - panel.frame.width)
                let top = min(max(position.y, area.minY + panel.frame.height), area.maxY)
                panel.setFrameOrigin(NSPoint(x: x, y: top - panel.frame.height))
            } else if let area = screen?.visibleFrame {
                // A remembered display may have been disconnected between uses.
                panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2,
                                             y: area.maxY - area.height / 4 - panel.frame.height))
            }
        } else if let area = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2,
                                         y: area.maxY - area.height / 4 - panel.frame.height))
        }
        panel.orderFrontRegardless()
        panel.makeKey()
        onLauncherVisibilityChange?()
        updatePreview()
        DispatchQueue.main.async { [weak self] in self?.launcherModel.focusInput?() }
    }

    func dismissLauncher() -> Bool {
        guard launcher?.isVisible == true else { return false }
        // Every close returns to an empty root search, as the original launcher does.
        launcherModel.reset()
        launcherModel.insertSnippet = nil
        launcherModel.setPresented(false)
        previewPanel?.orderOut(nil)
        previewModel.clear()
        launcher?.orderOut(nil)
        onLauncherVisibilityChange?()
        return true
    }

    func handleEscape() -> Bool {
        guard let launcher, launcher.isVisible else { return false }
        if launcher.isKeyWindow || launcherModel.isComposing
            || (launcher.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
        return launcherModel.escape()
    }

    func windowDidResignKey(_ notification: Notification) {
        if (notification.object as? NSWindow) === launcher, configuration.value.general.hideOnBlur,
           !launcherModel.executor.isChoosingApplication {
            _ = dismissLauncher()
        }
    }

    private func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        if let editor = launcher?.firstResponder as? NSTextView, !editor.hasMarkedText() {
            launcherModel.finishCompositionIfNeeded(editor.string)
        }
        guard !launcherModel.isComposing else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if launcherModel.isSnippetMode, flags == .command, event.keyCode == 36 || event.keyCode == 76 {
            launcherModel.insertSelectedSnippet()
            return true
        }
        if flags == .command, key == "c" || key == "x",
           let editor = launcher?.firstResponder as? NSTextView, editor.selectedRange().length > 0 { return false }
        if flags == .command, key == "r", launcherModel.handleSearchContinue() { return true }
        if flags == .command, key == "o" { return launcherModel.enterActionMode() }
        if flags == .option, key == "p" { launcherModel.previewEnabled.toggle(); return true }
        if launcherModel.executeActionHotkey(event) { return true }
        if launcherModel.executeLocalHotkey(event) { return true }
        if flags == .command, let key = event.charactersIgnoringModifiers, let number = Int(key), (1...9).contains(number) {
            launcherModel.executeVisible(number)
            return true
        }
        if flags == .control, let key = event.charactersIgnoringModifiers?.lowercased(), key == "n" || key == "p" {
            launcherModel.moveSelection(key == "n" ? 1 : -1)
            return true
        }
        return false
    }

    private func resizeLauncher() {
        guard let panel = launcher else { return }
        let height = launcherModel.contentHeight + 12
        guard abs(panel.frame.height - height) > 0.5 else { return }
        let frame = NSRect(x: panel.frame.minX, y: panel.frame.maxY - height, width: 582, height: height)
        panel.setFrame(frame, display: true)
    }

    private func updatePreview() {
        guard let launcher, launcher.isVisible, launcherModel.previewEnabled,
              launcherModel.previewItem != nil || launcherModel.searchSession != nil else {
            if previewPanel?.isVisible == true { previewPanel?.orderOut(nil) }
            previewModel.clear()
            return
        }
        if previewPanel == nil {
            let panel = PreviewPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
            panel.level = .floating
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.isOpaque = false
            panel.backgroundColor = ThemeToken.clear.nsColor
            panel.appearance = AppTheme.dark.appearance
            panel.hasShadow = true
            panel.contentView = NSHostingView(rootView: PreviewContent(model: previewModel))
            launcher.addChildWindow(panel, ordered: .above)
            previewPanel = panel
        }
        let item = launcherModel.previewItem
        previewModel.load(item)
        previewModel.featureDetails = launcherModel.searchSession?.presentation.detailsView(for: item)
        let height = max(400, launcherModel.contentHeight)
        let frame = NSRect(x: launcher.frame.maxX, y: launcher.frame.maxY - 6 - height,
                           width: 300, height: height)
        if previewPanel?.frame != frame { previewPanel?.setFrame(frame, display: true) }
        if previewPanel?.isVisible == false { previewPanel?.orderFrontRegardless() }
    }

    func windowDidMove(_ notification: Notification) {
        if (notification.object as? NSWindow) === launcher { updatePreview() }
    }

    func showFileSearch(using source: LauncherModel? = nil) {
        let origin = source ?? launcherModel
        if origin.searchContext == .launcher { origin.dismissLauncherTip() }
        guard let results = origin.makeFileResultsModel() else { return }
        origin.detachSearchForTransfer()
        _ = dismissLauncher()
        let id = UUID()
        let controller = FileSearchWindowController(model: results, theme: theme)
        controller.onClose = { [weak self] in self?.fileSearchWindows.removeValue(forKey: id) }
        fileSearchWindows[id] = controller
        controller.present()
    }

}

@MainActor
final class PermissionState: ObservableObject {
    @Published var accessibility = false
    @Published var inputMonitoring = false
    @Published var eventTapRunning = false
}

@MainActor
final class PermissionWindow {
    let state = PermissionState()
    var appearance: NSAppearance? = AppTheme.light.appearance { didSet { panel?.appearance = appearance } }
    var isVisible: Bool { panel?.isVisible == true }
    private var panel: FloatingCardPanel?
    private var hostingView: NSHostingView<PermissionContent>?
    private var stateSubscription: AnyCancellable?

    func show() {
        if panel == nil {
            let panel = FloatingCardPanel.make()
            panel.onCancel = { [weak self] in self?.hide() }
            let view = NSHostingView(rootView: PermissionContent(state: state, dismiss: { [weak self] in self?.hide() }))
            panel.contentView = view
            panel.appearance = appearance
            self.panel = panel
            self.hostingView = view
            stateSubscription = state.objectWillChange.sink { [weak self] in
                DispatchQueue.main.async { [weak self] in self?.resize(recenter: false) }
            }
            resize(recenter: true)
        } else {
            panel?.appearance = appearance
            resize(recenter: false)
        }
        panel?.orderFrontRegardless()
    }

    func closeWhenReady() {
        if state.accessibility && state.eventTapRunning { hide() }
    }

    func hide() { panel?.orderOut(nil) }

    private func resize(recenter: Bool) {
        guard let panel, let view = hostingView else { return }
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let previous = panel.frame
        panel.setContentSize(size)
        if recenter || previous.width == 0 {
            panel.setFrameOrigin(FloatingCardPanel.upperCenterOrigin(for: size, on: FloatingCardPanel.activeScreen()))
        } else {
            let area = (panel.screen ?? FloatingCardPanel.activeScreen())?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            panel.setFrameOrigin(FloatingCardPanel.clampedOrigin(NSPoint(x: previous.minX, y: previous.maxY - size.height), size: size, in: area))
        }
    }

    static func requestAccessibility() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        openPrivacySettings()
    }

    static func openPrivacySettings(_ pane: String = "Accessibility") {
        let link = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)")!
        if !NSWorkspace.shared.open(link) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security")!)
        }
    }
}

private struct PermissionContent: View {
    @ObservedObject var state: PermissionState
    let dismiss: () -> Void

    private var needsRetoggle: Bool { state.accessibility && !state.eventTapRunning }

    var body: some View {
        FloatingCardSurface(width: 380) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Color(nsColor: .systemRed))
                    Text(needsRetoggle ? L10n.text("快捷键暂不可用") : L10n.text("需要辅助功能权限"))
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    FloatingCardCloseButton(label: L10n.text("稍后处理"), action: dismiss)
                }

                Text(needsRetoggle
                     ? L10n.text("系统显示已授权，但监听未生效（常见于应用更新后）。请在「辅助功能」中先关闭 LessFinder 再重新开启。")
                     : L10n.text("用于全局呼出快捷键与文件窗口集成，普通搜索完全在本机完成。"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    PermissionWindow.requestAccessibility()
                } label: {
                    Text(L10n.text("打开辅助功能设置…"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                HStack {
                    Button(L10n.text("在 Finder 中显示")) {
                        FloatingCardPanel.revealAppInFinder()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11.5, weight: .medium))
                    Spacer()
                    Text(L10n.text("恢复后自动关闭"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                }
            }
        }
    }
}
