import AppKit
import Combine
import ServiceManagement
import SwiftUI
import LightpathCore

@MainActor
final class OnboardingState: ObservableObject {
    static let launcherTipMaxShows = 3

    private enum Key {
        static let completed = "didShowWelcome"
        static let dialogTipDismissed = "onboarding.dialogTipDismissed"
        static let launcherTipDismissed = "onboarding.launcherTipDismissed"
        static let launcherTipShownCount = "onboarding.launcherTipShownCount"
    }

    private let defaults: UserDefaults

    @Published private(set) var hasCompletedOnboarding: Bool
    @Published private(set) var isDialogTipDismissed: Bool
    @Published private(set) var isLauncherTipDismissed: Bool
    @Published private(set) var launcherTipShownCount: Int
    @Published var isPracticeActive = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hasCompletedOnboarding = defaults.bool(forKey: Key.completed)
        isDialogTipDismissed = defaults.bool(forKey: Key.dialogTipDismissed)
        isLauncherTipDismissed = defaults.bool(forKey: Key.launcherTipDismissed)
        launcherTipShownCount = defaults.integer(forKey: Key.launcherTipShownCount)
    }

    var shouldShowDialogTip: Bool { !isDialogTipDismissed }

    func markOnboardingCompleted() {
        guard !hasCompletedOnboarding else { return }
        hasCompletedOnboarding = true
        defaults.set(true, forKey: Key.completed)
    }

    func dismissDialogTip() {
        guard !isDialogTipDismissed else { return }
        isDialogTipDismissed = true
        defaults.set(true, forKey: Key.dialogTipDismissed)
    }

    func dismissLauncherTip() {
        guard !isLauncherTipDismissed else { return }
        isLauncherTipDismissed = true
        defaults.set(true, forKey: Key.launcherTipDismissed)
    }

    func beginLauncherEmptyPresentation() -> Bool {
        guard hasCompletedOnboarding, !isPracticeActive, !isLauncherTipDismissed else { return false }
        if launcherTipShownCount >= Self.launcherTipMaxShows {
            dismissLauncherTip()
            return false
        }
        launcherTipShownCount += 1
        defaults.set(launcherTipShownCount, forKey: Key.launcherTipShownCount)
        return true
    }
}

final class FloatingCardPanel: NSPanel {
    var allowsKeyFocus = false
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, let onCancel {
            onCancel()
            return
        }
        super.keyDown(with: event)
    }

    static func make() -> FloatingCardPanel {
        let panel = FloatingCardPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: false)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.worksWhenModal = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        return panel
    }

    static func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    static func upperCenterOrigin(for size: NSSize, on screen: NSScreen?) -> NSPoint {
        guard let area = (screen ?? activeScreen())?.visibleFrame else { return .zero }
        let x = area.midX - size.width / 2
        let y = max(area.minY + 24, area.maxY - area.height / 4 - size.height)
        return NSPoint(x: x, y: min(y, area.maxY - size.height - 16))
    }

    static func clampedOrigin(_ origin: NSPoint, size: NSSize, in area: NSRect) -> NSPoint {
        let x = min(max(area.minX + 12, origin.x), max(area.minX + 12, area.maxX - size.width - 12))
        let y = min(max(area.minY + 12, origin.y), max(area.minY + 12, area.maxY - size.height - 12))
        return NSPoint(x: x, y: y)
    }

    static func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}

@MainActor
final class WelcomeWindow {
    enum Step: Equatable {
        case permission
        case launcherTry
        case fileWindows
    }

    enum Mode: Equatable {
        case onboarding(Step)
        case launcherPracticeOnly
        case cheatSheet
    }

    var isVisible: Bool { panel?.isVisible == true }
    var onPracticeStateChange: ((Bool) -> Void)?
    var onDismissLauncher: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    private let onboarding: OnboardingState
    private let configuration: ConfigurationStore
    private let model: WelcomeViewModel
    private var panel: FloatingCardPanel?
    private var hostingView: NSHostingView<WelcomeRootView>?
    private weak var launcherModel: LauncherModel?
    private var launcherSubscriptions = Set<AnyCancellable>()
    private var modelSubscription: AnyCancellable?
    private var configSubscription: AnyCancellable?
    private var lastLauncherFrame: NSRect?
    private var lastCenteredMode: Mode?
    private var lastCompanionState = false
    private var lastPracticeActive = false

    init(onboarding: OnboardingState, configuration: ConfigurationStore) {
        self.onboarding = onboarding
        self.configuration = configuration
        self.model = WelcomeViewModel(configuration: configuration)
        wireViewModel()
    }

    func showOnboarding(launcherModel: LauncherModel, permissions: PermissionState) {
        let initialStep: Step = (permissions.accessibility && permissions.eventTapRunning) ? .launcherTry : .permission
        present(mode: .onboarding(initialStep), launcherModel: launcherModel, permissions: permissions)
    }

    func showGuide(launcherModel: LauncherModel, permissions: PermissionState) {
        if onboarding.hasCompletedOnboarding {
            present(mode: .cheatSheet, launcherModel: launcherModel, permissions: permissions)
        } else {
            showOnboarding(launcherModel: launcherModel, permissions: permissions)
        }
    }

    func showLauncherPractice(launcherModel: LauncherModel, permissions: PermissionState) {
        guard permissions.accessibility && permissions.eventTapRunning else {
            present(mode: .onboarding(.permission), launcherModel: launcherModel, permissions: permissions)
            return
        }
        present(mode: .launcherPracticeOnly, launcherModel: launcherModel, permissions: permissions)
    }

    func bringToFront() {
        guard let panel else { return }
        if panel.allowsKeyFocus {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    func stop() {
        launcherSubscriptions.removeAll()
        launcherModel = nil
        lastLauncherFrame = nil
        lastCenteredMode = nil
        lastCompanionState = false
        model.isEditingHotkey = false
        panel?.allowsKeyFocus = false
        panel?.orderOut(nil)
        panel = nil
        hostingView = nil
        updatePracticeActive(false)
    }

    func update(permissions: PermissionState, launcher: NSWindow?) {
        guard panel != nil else { return }
        let ready = permissions.accessibility && permissions.eventTapRunning
        model.accessibilityGranted = permissions.accessibility
        model.eventTapRunning = permissions.eventTapRunning

        if case .onboarding(.permission) = model.mode, ready {
            model.matchedTitle = nil
            model.isEditingHotkey = false
            model.mode = .onboarding(.launcherTry)
        } else if case .onboarding = model.mode, !ready {
            model.isEditingHotkey = false
            model.mode = .onboarding(.permission)
        } else if model.mode == .launcherPracticeOnly, !ready {
            model.isEditingHotkey = false
            model.mode = .onboarding(.permission)
        }

        let launcherFrame = (launcher?.isVisible == true) ? launcher?.frame : nil
        lastLauncherFrame = launcherFrame
        model.launcherVisible = launcherFrame != nil
        if model.launcherVisible, let launcherModel {
            checkPracticeMatch(launcherModel)
        }
        syncPanelState(recenterIfModeChanged: true)
    }

    static func practiceMatchTitle(query: String, items: [SearchItem], isComposing: Bool, inSubmode: Bool) -> String? {
        guard !isComposing, !inSubmode,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let hit = items.first(where: { $0.kind != .moreResults }) else { return nil }
        return hit.title
    }

    private func present(mode: Mode, launcherModel: LauncherModel, permissions: PermissionState) {
        self.launcherModel = launcherModel
        model.accessibilityGranted = permissions.accessibility
        model.eventTapRunning = permissions.eventTapRunning
        model.matchedTitle = nil
        model.isEditingHotkey = false
        model.launcherVisible = false
        model.hotkeyError = nil
        model.guideTab = .keys
        model.mode = mode
        lastLauncherFrame = nil
        lastCenteredMode = nil
        lastCompanionState = false

        observeLauncher(launcherModel)

        if panel == nil {
            let panel = FloatingCardPanel.make()
            panel.onCancel = { [weak self] in self?.handleCancel() }
            let view = NSHostingView(rootView: WelcomeRootView(model: model))
            panel.contentView = view
            self.panel = panel
            self.hostingView = view
        }
        panel?.appearance = configuration.themeAppearance
        syncPanelState(recenterIfModeChanged: true)
        bringToFront()
    }

    private func wireViewModel() {
        model.onClose = { [weak self] in self?.handleCloseButton() }
        model.onAdvanceFromTry = { [weak self] in self?.handleAdvanceFromTry() }
        model.onFinishOnboarding = { [weak self] in
            guard let self else { return }
            self.onboarding.markOnboardingCompleted()
            self.stop()
        }
        model.onReplayPractice = { [weak self] in
            guard let self, let launcherModel = self.launcherModel else { return }
            let state = PermissionState()
            state.accessibility = self.model.accessibilityGranted
            state.eventTapRunning = self.model.eventTapRunning
            self.showLauncherPractice(launcherModel: launcherModel, permissions: state)
        }
        model.onOpenSettings = { [weak self] in
            self?.stop()
            self?.onOpenSettings?()
        }
        model.onLayoutChange = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.syncPanelState(recenterIfModeChanged: false)
            }
        }
        modelSubscription = model.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.syncPanelState(recenterIfModeChanged: true)
            }
        }
        configSubscription = configuration.$value.sink { [weak self] value in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.panel?.appearance = (AppTheme(rawValue: value.general.theme) ?? .light).appearance
                self.model.launcherHotkey = value.hotkeys.launcher
                self.syncPanelState(recenterIfModeChanged: false)
            }
        }
    }

    private func observeLauncher(_ launcherModel: LauncherModel) {
        launcherSubscriptions.removeAll()
        Publishers.CombineLatest(launcherModel.$query, launcherModel.$items)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak launcherModel] _, _ in
                guard let self, let launcherModel else { return }
                self.checkPracticeMatch(launcherModel)
            }
            .store(in: &launcherSubscriptions)
    }

    private func checkPracticeMatch(_ launcherModel: LauncherModel) {
        guard isInPracticeMode, model.launcherVisible else { return }
        let inSubmode = launcherModel.actionTarget != nil || launcherModel.webMode != nil || launcherModel.isFeatureMode
        if let title = Self.practiceMatchTitle(query: launcherModel.query, items: launcherModel.items,
                                               isComposing: launcherModel.isComposing, inSubmode: inSubmode) {
            if model.matchedTitle != title { model.matchedTitle = title }
        }
    }

    private var isInPracticeMode: Bool {
        model.mode == .onboarding(.launcherTry) || model.mode == .launcherPracticeOnly
    }

    private func updatePracticeActive(_ active: Bool) {
        guard lastPracticeActive != active else { return }
        lastPracticeActive = active
        onboarding.isPracticeActive = active
        onPracticeStateChange?(active)
    }

    private func handleCancel() {
        if model.mode == .cheatSheet {
            stop()
        } else if model.isEditingHotkey {
            model.isEditingHotkey = false
        }
    }

    private func handleCloseButton() {
        switch model.mode {
        case .onboarding(.permission):
            // Leave didShowWelcome unset before Accessibility is granted so next launch resumes Step 1.
            stop()
        case .onboarding(.launcherTry), .onboarding(.fileWindows):
            onboarding.markOnboardingCompleted()
            stop()
        case .launcherPracticeOnly, .cheatSheet:
            stop()
        }
    }

    private func handleAdvanceFromTry() {
        onDismissLauncher?()
        model.isEditingHotkey = false
        if model.mode == .launcherPracticeOnly {
            stop()
        } else {
            model.mode = .onboarding(.fileWindows)
        }
    }

    private func syncPanelState(recenterIfModeChanged: Bool) {
        guard let panel, let view = hostingView else { return }
        let practiceActive = isInPracticeMode && !model.isEditingHotkey
        updatePracticeActive(practiceActive)

        let companion = isInPracticeMode && model.launcherVisible && lastLauncherFrame != nil
        let wantsKey = (model.mode == .cheatSheet || (isInPracticeMode && model.isEditingHotkey)) && !companion
        if panel.allowsKeyFocus != wantsKey {
            panel.allowsKeyFocus = wantsKey
            if wantsKey {
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
            } else if panel.isKeyWindow {
                panel.orderOut(nil)
                panel.orderFrontRegardless()
            }
        }

        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let previousFrame = panel.frame
        panel.setContentSize(size)

        if companion, let launcherRect = lastLauncherFrame {
            let screen = NSScreen.screens.first { $0.frame.intersects(launcherRect) } ?? FloatingCardPanel.activeScreen()
            let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let aboveY = launcherRect.maxY + 10
            let belowY = launcherRect.minY - size.height - 10
            let y = aboveY + size.height <= area.maxY - 8 ? aboveY : max(area.minY + 12, belowY)
            let origin = FloatingCardPanel.clampedOrigin(NSPoint(x: launcherRect.midX - size.width / 2, y: y),
                                                         size: size, in: area)
            panel.setFrameOrigin(origin)
        } else if recenterIfModeChanged && (lastCenteredMode != model.mode || lastCompanionState) {
            let origin = FloatingCardPanel.upperCenterOrigin(for: size, on: panel.screen ?? FloatingCardPanel.activeScreen())
            panel.setFrameOrigin(origin)
            lastCenteredMode = model.mode
        } else if previousFrame.width > 0 {
            let area = (panel.screen ?? FloatingCardPanel.activeScreen())?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let pinnedTop = previousFrame.maxY - size.height
            let origin = FloatingCardPanel.clampedOrigin(NSPoint(x: previousFrame.minX, y: pinnedTop), size: size, in: area)
            panel.setFrameOrigin(origin)
        }
        lastCompanionState = companion
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}

@MainActor
private final class WelcomeViewModel: ObservableObject {
    @Published var mode: WelcomeWindow.Mode = .onboarding(.permission)
    @Published var accessibilityGranted = false
    @Published var eventTapRunning = false
    @Published var launcherVisible = false
    @Published var matchedTitle: String?
    @Published var isEditingHotkey = false
    @Published var launcherHotkey: String
    @Published var hotkeyError: String?
    @Published var guideTab: GuideTab = .keys

    let configuration: ConfigurationStore
    var onClose: (() -> Void)?
    var onAdvanceFromTry: (() -> Void)?
    var onFinishOnboarding: (() -> Void)?
    var onReplayPractice: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onLayoutChange: (() -> Void)?

    init(configuration: ConfigurationStore) {
        self.configuration = configuration
        self.launcherHotkey = configuration.value.hotkeys.launcher
    }

    var isDoubleCommand: Bool {
        launcherHotkey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "doublecommand"
    }

    var hotkeyDisplayName: String { ShortcutBinding.displayName(launcherHotkey) }

    var isCompanionVisible: Bool {
        (mode == .onboarding(.launcherTry) || mode == .launcherPracticeOnly) && launcherVisible
    }

    func saveLauncherHotkey(_ value: String) {
        do {
            let previous = try configuration.settingsObject(at: ["hotkeys", "launcher"])
            try configuration.saveSetting(at: ["hotkeys", "launcher"], value: value, expected: previous)
            launcherHotkey = value
            hotkeyError = nil
        } catch {
            hotkeyError = error.localizedDescription
        }
    }
}

// MARK: - Shared Borderless Card Chrome

struct FloatingCardSurface<Content: View>: View {
    let width: CGFloat
    var padding: CGFloat = 20
    var accentBorder = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(width: width, alignment: .leading)
            .foregroundStyle(ThemeToken.foregroundPrimary.color)
            .background(ThemeToken.solidBackground.color, in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(accentBorder ? ThemeToken.primaryAccent.color : ThemeToken.border.color, lineWidth: 1)
            )
            .tint(ThemeToken.primaryAccent.color)
    }
}

struct FloatingCardCloseButton: View {
    let label: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovered ? ThemeToken.foregroundPrimary.color : ThemeToken.foregroundSecondary.color)
                .frame(width: 24, height: 24)
                .background(hovered ? ThemeToken.hoverBackground.color : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(label)
    }
}

private struct StepDots: View {
    let current: Int // 0, 1, 2
    let total = 3

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<total, id: \.self) { index in
                Capsule()
                    .fill(index == current ? ThemeToken.primaryAccent.color
                          : index < current ? ThemeToken.foregroundSecondary.color
                          : ThemeToken.divider.color)
                    .frame(width: index == current ? 18 : 6, height: 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("第 %1$@ 步，共 %2$@ 步", String(current + 1), String(total)))
    }
}

private struct OnboardingKeycap: View {
    let text: String
    var accent = false

    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
            .foregroundStyle(accent ? ThemeToken.primaryAccent.color : ThemeToken.foregroundPrimary.color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                accent ? ThemeToken.primaryAccent.color.opacity(0.14) : ThemeToken.standaloneSearchBackground.color,
                in: RoundedRectangle(cornerRadius: 5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(accent ? ThemeToken.primaryAccent.color.opacity(0.55) : ThemeToken.divider.color, lineWidth: 1)
            )
            .fixedSize()
    }
}

// MARK: - Root Switcher

private struct WelcomeRootView: View {
    @ObservedObject var model: WelcomeViewModel

    var body: some View {
        if model.isCompanionVisible {
            CompanionStripView(model: model)
        } else {
            switch model.mode {
            case .onboarding(.permission):
                PermissionStepView(model: model)
            case .onboarding(.launcherTry), .launcherPracticeOnly:
                LauncherTryStepView(model: model)
            case .onboarding(.fileWindows):
                FileWindowsStepView(model: model)
            case .cheatSheet:
                CheatSheetCardView(model: model)
            }
        }
    }
}

// MARK: - Step 1: Accessibility Permission

private struct PermissionStepView: View {
    @ObservedObject var model: WelcomeViewModel

    private var needsRetoggle: Bool { model.accessibilityGranted && !model.eventTapRunning }

    var body: some View {
        FloatingCardSurface(width: 400) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    SearchLogo(searching: false)
                        .frame(width: 22, height: 22)
                        .padding(4)
                        .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(ThemeToken.divider.color, lineWidth: 1))
                    Text(L10n.text("轻径"))
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    FloatingCardCloseButton(label: L10n.text("关闭")) { model.onClose?() }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(needsRetoggle ? L10n.text("快捷键暂不可用") : L10n.text("开启辅助功能，开始使用"))
                        .font(.system(size: 17, weight: .semibold))
                    Text(needsRetoggle
                         ? L10n.text("系统显示已授权，但监听未生效（常见于应用更新后）。请在「辅助功能」中先关闭 LessFinder 再重新开启。")
                         : L10n.text("用于全局呼出快捷键与文件窗口集成，普通搜索完全在本机完成。"))
                        .font(.system(size: 13))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 10) {
                    Button {
                        PermissionWindow.requestAccessibility()
                    } label: {
                        Text(L10n.text("打开辅助功能设置…"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    HStack(spacing: 4) {
                        Text(L10n.text("列表里没找到？"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        Button(L10n.text("在 Finder 中显示 LessFinder")) {
                            FloatingCardPanel.revealAppInFinder()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11.5, weight: .medium))
                    }
                }

                HStack {
                    StepDots(current: 0)
                    Spacer()
                    Text(L10n.text("常驻菜单栏 · 无需输入监控"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                }
            }
        }
    }
}

// MARK: - Step 2: Try the Real Launcher

private struct LauncherTryStepView: View {
    @ObservedObject var model: WelcomeViewModel
    @State private var customMode = false

    private var sampleQuery: String { L10n.text("onboarding.sampleQuery") }
    private var sampleAppName: String { L10n.text("onboarding.sampleAppName") }
    private var isStandalonePractice: Bool { model.mode == .launcherPracticeOnly }

    var body: some View {
        FloatingCardSurface(width: 420) {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    if isStandalonePractice {
                        Text(L10n.text("练习启动器"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    } else {
                        StepDots(current: 1)
                    }
                    Spacer()
                    FloatingCardCloseButton(label: L10n.text("关闭")) { model.onClose?() }
                }

                if let matched = model.matchedTitle {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(ThemeToken.primaryAccent.color)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.text("已搜到「%1$@」", matched))
                                .font(.system(size: 16, weight: .semibold))
                            Text(L10n.text("平时留空呼出时，会直接列出最近用过的应用、文件和目录。"))
                                .font(.system(size: 13))
                                .foregroundStyle(ThemeToken.foregroundSecondary.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.isDoubleCommand
                             ? L10n.text("按两下 ⌘，试输 %1$@", sampleQuery)
                             : L10n.text("按 %1$@，试输 %2$@", model.hotkeyDisplayName, sampleQuery))
                            .font(.system(size: 17, weight: .semibold))
                        Text(L10n.text("不用切输入法，直接用首字母就能搜到本机的「%1$@」。", sampleAppName))
                            .font(.system(size: 13))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 10) {
                        HStack(spacing: 4) {
                            if model.isDoubleCommand {
                                OnboardingKeycap(text: "⌘", accent: true)
                                OnboardingKeycap(text: "⌘", accent: true)
                            } else {
                                OnboardingKeycap(text: model.hotkeyDisplayName, accent: true)
                            }
                        }
                        Text(L10n.text("呼出后输入"))
                            .font(.system(size: 12))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        OnboardingKeycap(text: sampleQuery)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThemeToken.divider.color, lineWidth: 1))
                }

                if model.isEditingHotkey {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(L10n.text("启动热键"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(ThemeToken.foregroundSecondary.color)
                            Spacer()
                            Picker(L10n.text("启动热键"), selection: Binding(
                                get: { customMode ? "custom" : "doubleCommand" },
                                set: { next in
                                    if next == "doubleCommand" {
                                        customMode = false
                                        if !model.isDoubleCommand { model.saveLauncherHotkey("doubleCommand") }
                                    } else {
                                        customMode = true
                                    }
                                }
                            )) {
                                Text(L10n.text("双击 ⌘")).tag("doubleCommand")
                                Text(L10n.text("自定义组合键")).tag("custom")
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .controlSize(.small)
                            .fixedSize()
                        }

                        if customMode {
                            HStack {
                                Text(L10n.text("组合键"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                                Spacer()
                                ShortcutRecorderView(
                                    value: model.isDoubleCommand ? "" : model.launcherHotkey,
                                    placeholder: L10n.text("点击录制快捷键"),
                                    allowClear: false,
                                    requireModifiersOrFunctionKey: true
                                ) { recorded in
                                    model.saveLauncherHotkey(recorded)
                                }
                            }
                        }

                        if let error = model.hotkeyError {
                            Text(error)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color(nsColor: .systemRed))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(12)
                    .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThemeToken.divider.color, lineWidth: 1))
                }

                HStack {
                    Button(model.isEditingHotkey ? L10n.text("收起快捷键") : L10n.text("换个快捷键")) {
                        customMode = !model.isDoubleCommand
                        model.isEditingHotkey.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12, weight: .medium))

                    Spacer()

                    if model.matchedTitle != nil {
                        Button(isStandalonePractice ? L10n.text("完成") : L10n.text("下一步")) {
                            model.onAdvanceFromTry?()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button(L10n.text("跳过")) {
                            model.onAdvanceFromTry?()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    }
                }
            }
        }
        .onAppear { customMode = !model.isDoubleCommand }
    }
}

private struct CompanionStripView: View {
    @ObservedObject var model: WelcomeViewModel

    private var sampleQuery: String { L10n.text("onboarding.sampleQuery") }
    private var isStandalonePractice: Bool { model.mode == .launcherPracticeOnly }

    var body: some View {
        FloatingCardSurface(width: 460, padding: 12, accentBorder: model.matchedTitle != nil) {
            HStack(spacing: 10) {
                if let matched = model.matchedTitle {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(ThemeToken.primaryAccent.color)
                    Text(L10n.text("已搜到「%1$@」 · 留空时可直达最近应用与文件", matched))
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button(isStandalonePractice ? L10n.text("完成") : L10n.text("下一步")) {
                        model.onAdvanceFromTry?()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ThemeToken.primaryAccent.color)
                    Text(L10n.text("输入「%1$@」试试，搜出结果即完成", sampleQuery))
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button(L10n.text("跳过")) {
                        model.onAdvanceFromTry?()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                }
                FloatingCardCloseButton(label: L10n.text("关闭")) { model.onClose?() }
            }
        }
    }
}

// MARK: - Step 3: Dialog & Finder Micro-Demos + Finish

private struct FileWindowsStepView: View {
    @ObservedObject var model: WelcomeViewModel
    @State private var dialogJumped = false
    @State private var finderMenuOpen = true
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?

    var body: some View {
        FloatingCardSurface(width: 440) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(L10n.text("对话框和 Finder 里也能用"))
                        .font(.system(size: 16, weight: .semibold))
                    Spacer()
                    FloatingCardCloseButton(label: L10n.text("关闭")) { model.onClose?() }
                }

                VStack(spacing: 0) {
                    dialogSceneRow
                    Rectangle().fill(ThemeToken.divider.color).frame(height: 1)
                    finderSceneRow
                }

                if let loginError {
                    Text(loginError)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .fixedSize(horizontal: false, vertical: true)
                } else if loginStatus == .requiresApproval {
                    HStack(spacing: 6) {
                        Text(L10n.text("需要在系统登录项中允许轻径 启动。"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        Button(L10n.text("系统登录项设置…")) { SMAppService.openSystemSettingsLoginItems() }
                            .buttonStyle(.link)
                            .font(.system(size: 11.5))
                    }
                }

                HStack(spacing: 12) {
                    StepDots(current: 2)
                    Toggle(L10n.text("登录时启动"), isOn: Binding(
                        get: { loginStatus == .enabled },
                        set: { enabled in
                            do {
                                if enabled { try SMAppService.mainApp.register() }
                                else { try SMAppService.mainApp.unregister() }
                                loginError = nil
                            } catch {
                                loginError = error.localizedDescription
                            }
                            loginStatus = SMAppService.mainApp.status
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)

                    Spacer()

                    Button(L10n.text("开始使用")) {
                        model.onFinishOnboarding?()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .onAppear { loginStatus = SMAppService.mainApp.status }
        .onChange(of: loginError) { _, _ in model.onLayoutChange?() }
        .onChange(of: loginStatus) { _, _ in model.onLayoutChange?() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
        }
    }

    private var dialogSceneRow: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("打开 / 保存对话框"))
                    .font(.system(size: 13.5, weight: .semibold))
                Text(L10n.text("底部自动附着搜索条；按 ⌘G 跳到 Finder 当前目录（切回默认自动跳）。"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { dialogJumped.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        OnboardingKeycap(text: "⌘G")
                        Text(dialogJumped ? L10n.text("已跳转") : L10n.text("试一下"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 5) {
                HStack {
                    Text(L10n.text("位置"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    Spacer()
                    Text(dialogJumped ? L10n.text("2026 合同") : L10n.text("文稿"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(dialogJumped ? ThemeToken.primaryAccent.color : ThemeToken.foregroundPrimary.color)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            dialogJumped ? ThemeToken.primaryAccent.color.opacity(0.14) : ThemeToken.standaloneFilterSelected.color,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(dialogJumped ? ThemeToken.primaryAccent.color.opacity(0.5) : ThemeToken.divider.color, lineWidth: 1)
                        )
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(ThemeToken.solidBackground.color, in: RoundedRectangle(cornerRadius: 5))

                VStack(alignment: .leading, spacing: 3) {
                    if dialogJumped {
                        Text(L10n.text("报价单-第三版.pdf"))
                        Text(L10n.text("合同模板.docx"))
                    } else {
                        Text(L10n.text("周报.md"))
                        Text(L10n.text("项目资料"))
                    }
                }
                .font(.system(size: 10.5))
                .foregroundStyle(ThemeToken.foregroundSecondary.color)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(ThemeToken.solidBackground.color, in: RoundedRectangle(cornerRadius: 5))

                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 9.5))
                        .foregroundStyle(ThemeToken.primaryAccent.color)
                    Text(L10n.text("轻径搜索条"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    Spacer()
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(ThemeToken.solidBackground.color, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(ThemeToken.primaryAccent.color.opacity(0.65), lineWidth: 1))
            }
            .padding(7)
            .frame(width: 192)
            .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThemeToken.divider.color, lineWidth: 1))
        }
        .padding(.vertical, 12)
    }

    private var finderSceneRow: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("Finder 窗口"))
                    .font(.system(size: 13.5, weight: .semibold))
                Text(L10n.text("列表直接打字搜；双击空白处弹出目录菜单。"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                Button(finderMenuOpen ? L10n.text("收起菜单") : L10n.text("看菜单")) {
                    withAnimation(.easeInOut(duration: 0.16)) { finderMenuOpen.toggle() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ZStack(alignment: .topTrailing) {
                VStack(spacing: 5) {
                    HStack {
                        Text(L10n.text("2026 合同"))
                            .font(.system(size: 10.5, weight: .semibold))
                        Spacer()
                        Text(L10n.text("双击空白"))
                            .font(.system(size: 10))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(ThemeToken.solidBackground.color, in: RoundedRectangle(cornerRadius: 5))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.text("合同模板.docx"))
                        Text(L10n.text("报价单-第三版.pdf"))
                        Text(L10n.text("（空白处）"))
                            .foregroundStyle(ThemeToken.foregroundCue.color)
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(ThemeToken.solidBackground.color, in: RoundedRectangle(cornerRadius: 5))
                }
                .padding(7)
                .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThemeToken.divider.color, lineWidth: 1))

                if finderMenuOpen {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.text("返回上级：%1$@", L10n.text("文稿")))
                            .font(.system(size: 10.5, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ThemeToken.primaryAccent.color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        Text(L10n.text("最近访问 · 下载"))
                            .font(.system(size: 10.5))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                        Text(L10n.text("在此处打开终端"))
                            .font(.system(size: 10.5))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                    }
                    .padding(4)
                    .frame(width: 132, alignment: .leading)
                    .background(ThemeToken.solidBackground.color, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(ThemeToken.border.color, lineWidth: 1))
                    .shadow(color: .black.opacity(0.14), radius: 6, y: 3)
                    .offset(x: -6, y: 22)
                }
            }
            .frame(width: 192)
        }
        .padding(.vertical, 12)
    }
}

// MARK: - Cheat-Sheet Card (Menu Bar "使用指南…")

private enum GuideTab: String, CaseIterable, Identifiable {
    case keys, syntax, windows
    var id: String { rawValue }
}

private struct CheatSheetCardView: View {
    @ObservedObject var model: WelcomeViewModel

    var body: some View {
        FloatingCardSurface(width: 460) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Text(L10n.text("使用指南"))
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Picker(L10n.text("使用指南"), selection: $model.guideTab) {
                        Text(L10n.text("快捷键")).tag(GuideTab.keys)
                        Text(L10n.text("语法")).tag(GuideTab.syntax)
                        Text(L10n.text("文件窗口")).tag(GuideTab.windows)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .fixedSize()
                    FloatingCardCloseButton(label: L10n.text("关闭")) { model.onClose?() }
                }

                switch model.guideTab {
                case .keys:
                    keysContent
                case .syntax:
                    syntaxContent
                case .windows:
                    windowsContent
                }

                HStack(spacing: 14) {
                    Button(L10n.text("重新练习启动器")) { model.onReplayPractice?() }
                        .buttonStyle(.link)
                        .font(.system(size: 12, weight: .medium))
                    Button(L10n.text("打开设置…")) { model.onOpenSettings?() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    Spacer()
                    Text(L10n.text("Esc 关闭"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                }
                .padding(.top, 2)
            }
        }
    }

    private var keysContent: some View {
        let hotkeyCaps = model.isDoubleCommand ? ["⌘", "⌘"] : [model.hotkeyDisplayName]
        return VStack(spacing: 0) {
            flatRow(L10n.text("呼出启动器"), keys: hotkeyCaps)
            divider
            flatRow(L10n.text("切到文件搜索大窗口"), prefix: L10n.text("再按"), keys: hotkeyCaps)
            divider
            flatRow(L10n.text("文件动作菜单"), keys: ["→", "⌘O"])
            divider
            flatRow(L10n.text("切换内容预览"), keys: ["⌥P"])
            divider
            flatRow(L10n.text("直达列表前 9 项"), keys: ["⌘1–9"])
            divider
            flatRow(L10n.text("对话框跳到 Finder 当前目录"), keys: ["⌘G"])
        }
    }

    private var syntaxContent: some View {
        VStack(spacing: 0) {
            flatRow(L10n.text("按类型筛选（文档 / 图片 / 视频）"), keys: ["doc:", "pic:"])
            divider
            flatRow(L10n.text("只搜文件（排除应用）"), keys: ["Space"], suffix: L10n.text("关键词"))
            divider
            flatRow(L10n.text("限定目录查找"), keys: [L10n.text("目录/ 词")])
            divider
            flatRow(L10n.text("网页搜索 / 终端与设置"), keys: ["g", "term", "opt"])
            if SearchFeatures.current != nil {
                divider
                flatRow(L10n.text("用线索找文件"), keys: ["AI:"])
            }
        }
    }

    private var windowsContent: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text("打开与保存对话框"))
                    .font(.system(size: 13, weight: .semibold))
                Text(L10n.text("底部搜索条搜文件或 ⌘V 粘贴路径与截图；从 Finder 切回默认自动跳转，也可按 ⌘G。"))
                    .font(.system(size: 12))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)

            divider

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text("Finder 窗口"))
                    .font(.system(size: 13, weight: .semibold))
                Text(L10n.text("文件列表直接打字搜索；双击空白处或按鼠标中键打开目录菜单，直达上级、最近与收藏目录。"))
                    .font(.system(size: 12))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)
        }
    }

    private var divider: some View {
        Rectangle().fill(ThemeToken.divider.color).frame(height: 1)
    }

    private func flatRow(_ title: String, prefix: String? = nil, keys: [String], suffix: String? = nil) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12.5))
                .lineLimit(1)
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                if let prefix {
                    Text(prefix)
                        .font(.system(size: 11.5))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                }
                ForEach(keys.indices, id: \.self) { index in
                    OnboardingKeycap(text: keys[index])
                }
                if let suffix {
                    Text(suffix)
                        .font(.system(size: 11.5))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                }
            }
        }
        .padding(.vertical, 8)
    }
}
