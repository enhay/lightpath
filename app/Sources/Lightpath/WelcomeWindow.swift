import AppKit
import SwiftUI

private final class GuidePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The guide observes the real launcher and Finder. Only its own save panel is controlled here.
@MainActor
final class WelcomeWindow {
    private enum Scene { case launcher, finder, parentMenu, save, finished, failed }
    private var scene: Scene = .launcher
    private var panel: NSPanel?
    private var savePanel: NSSavePanel?
    private weak var launcherModel: LauncherModel?
    private var practice: URL?
    private var lastHint: GuideHint?
    private var failure = ""
    private var destination: URL?
    private var refresh: (() -> Void)?
    var isVisible: Bool { panel != nil }

    func start(model: LauncherModel, refresh: @escaping () -> Void) {
        stop()
        launcherModel = model
        self.refresh = refresh
        let window = GuidePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.level = .floating
        window.hidesOnDeactivate = false
        window.worksWhenModal = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel = window
        failure = ""
        scene = .launcher
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("LessFinder", isDirectory: true)
            .appendingPathComponent(L10n.text("轻径练习"), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            practice = folder
            model.practiceFolder = folder
        } catch {
            failure = error.localizedDescription
            scene = .failed
        }
        refresh()
    }

    func stop() {
        destination = nil
        let save = savePanel
        savePanel = nil
        save?.cancel(nil)
        panel?.orderOut(nil)
        panel = nil
        refresh = nil
        lastHint = nil
        practice = nil
        if let model = launcherModel, model.practiceFolder != nil {
            model.practiceFolder = nil
            model.refreshResults()
        }
    }

    func openedFolder(_ path: String) {
        guard scene == .launcher, path == practice?.path else { return }
        scene = .finder
        launcherModel?.practiceFolder = nil
        refresh?()
    }

    private func isPracticeFolder(_ path: String?) -> Bool {
        guard let practice, let path else { return false }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == practice.path
    }

    func finderMenu(folder: String?, open: Bool) {
        guard isPracticeFolder(folder), scene == .finder || scene == .parentMenu else { return }
        scene = open ? .parentMenu : .finder
        refresh?()
    }

    func navigated(from origin: String?, to path: String) {
        guard let practice, isPracticeFolder(origin), scene == .finder || scene == .parentMenu,
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path == practice.deletingLastPathComponent().path else { return }
        destination = URL(fileURLWithPath: path, isDirectory: true)
        scene = .save
        let save = NSSavePanel()
        savePanel = save
        save.title = L10n.text("轻径练习")
        save.nameFieldStringValue = L10n.text("轻径练习") + ".txt"
        save.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        NSApp.activate(ignoringOtherApps: true)
        save.begin { [weak self, weak save] _ in
            guard let self, let save, self.savePanel === save else { return }
            self.stop()
        }
        refresh?()
    }

    func intercept(_ type: CGEventType, event: CGEvent) -> Bool {
        // The system save service can own key focus while our keyWindow is nil.
        guard scene == .save, type == .keyDown, ShortcutBinding.isFinderJump(event),
              let save = savePanel, save.isVisible, let destination,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(),
              NSApp.keyWindow == nil || NSApp.keyWindow === save else { return false }
        DispatchQueue.main.async { [weak self, weak save] in
            guard let self, let save, self.scene == .save, self.savePanel === save else { return }
            // Finder verified this exact folder after the parent-menu action.
            save.directoryURL = destination
            if save.directoryURL?.resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path {
                self.scene = .finished
                self.failure = ""
            } else {
                self.failure = L10n.text("按 ⌘G 再试一次")
            }
            self.refresh?()
        }
        return true
    }

    func update(configuration: ConfigurationStore, permissions: PermissionState,
                statusAnchor: NSRect?, launcher: NSWindow?, finderLocation: FinderLocation?, finderAutomationDenied: Bool) {
        guard let panel else { return }
        var anchor = statusAnchor
        var permission: GuidePermission?
        let message: String
        if scene == .failed { message = failure }
        else if !permissions.accessibility || !permissions.eventTapRunning {
            message = permissions.accessibility ? L10n.text("快捷键暂不可用，请在系统设置中重新开启 LessFinder 的辅助功能权限。") : L10n.text("开启辅助功能，开始快捷键练习")
            permission = .accessibility
        } else {
            switch scene {
            case .launcher:
                if let launcher, launcher.isVisible {
                    message = L10n.text("输入「%1$@」，按回车打开文件夹", practice?.lastPathComponent ?? "")
                    anchor = launcher.frame
                } else {
                    message = L10n.text("%1$@，呼出启动器", ShortcutBinding.displayName(configuration.value.hotkeys.launcher))
                }
            case .finder, .parentMenu:
                let options = configuration.value.applications["com.apple.finder"] ?? AppIntegrationConfiguration()
                let inPractice = isPracticeFolder(finderLocation?.folder)
                if !options.enabled {
                    message = L10n.text("在「设置 → 应用集成」中启用 Finder")
                } else if finderAutomationDenied {
                    message = L10n.text("允许轻径控制 Finder，然后切回练习文件夹")
                    permission = .finderAutomation
                } else if scene == .parentMenu {
                    message = L10n.text("选择「返回上级」")
                } else if !inPractice {
                    message = L10n.text("切回 Finder 中的「%1$@」", practice?.lastPathComponent ?? "")
                } else if options.doubleClickBlank {
                    message = L10n.text("双击 Finder 文件列表的空白处")
                } else if !configuration.value.hotkeys.menu.isEmpty {
                    message = L10n.text("按 %1$@，打开目录菜单", ShortcutBinding.displayName(configuration.value.hotkeys.menu))
                } else if options.middleClick {
                    message = L10n.text("在 Finder 窗口中按鼠标中键，打开目录菜单")
                } else {
                    message = L10n.text("在「设置 → 应用集成 → Finder」中开启「双击空白打开目录菜单」")
                }
                if inPractice, let bounds = finderLocation?.bounds, let top = NSScreen.screens.first?.frame.maxY {
                    anchor = NSRect(x: bounds.minX, y: top - bounds.maxY, width: bounds.width, height: bounds.height)
                }
            case .save:
                anchor = savePanel?.frame
                message = failure.isEmpty ? L10n.text("按 ⌘G，跳到「%1$@」", destination?.lastPathComponent ?? "") : failure
            case .finished:
                anchor = savePanel?.frame
                message = L10n.text("已跳到 Finder 目录，练习完成")
            case .failed: message = failure
            }
        }

        let hint = GuideHint(message: message, permission: permission)
        panel.appearance = configuration.themeAppearance
        if hint != lastHint {
            let view = NSHostingView(rootView: GuideCard(hint: hint, dismiss: { [weak self] in self?.stop() }))
            panel.contentView = view
            panel.setContentSize(view.fittingSize)
            lastHint = hint
        }
        let screen = anchor.flatMap { rect in NSScreen.screens.first { $0.frame.intersects(rect) } } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let target = anchor ?? NSRect(x: area.midX, y: area.maxY, width: 1, height: 1)
        let size = panel.frame.size
        let below = target.minY - size.height - 8
        let above = target.maxY + 8
        let nextToInput = scene == .launcher && launcher?.isVisible == true && permission == nil
        let y = nextToInput && above + size.height <= area.maxY ? above :
            (below >= area.minY ? below : min(above, area.maxY - size.height))
        let x = min(max(area.minX, target.midX - size.width / 2), area.maxX - size.width)
        panel.setFrameOrigin(NSPoint(x: x, y: max(area.minY, y)))
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}

private struct GuideHint: Equatable {
    let message: String
    let permission: GuidePermission?
}

private enum GuidePermission { case accessibility, finderAutomation }

private struct GuideCard: View {
    let hint: GuideHint
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(L10n.text("轻径练习"), systemImage: "magnifyingglass")
                    .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark").frame(width: 20, height: 20) }
                    .buttonStyle(.plain).accessibilityLabel(L10n.text("关闭"))
            }
            Text(hint.message).font(.headline).fixedSize(horizontal: false, vertical: true)
            switch hint.permission {
            case .accessibility:
                Button(L10n.text("打开辅助功能设置…")) { PermissionWindow.requestAccessibility() }
            case .finderAutomation:
                Button(L10n.text("打开自动化设置…")) { PermissionWindow.openPrivacySettings("Automation") }
            case nil:
                EmptyView()
            }
        }
        .padding(14).frame(width: 300, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}
