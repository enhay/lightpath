import AppKit
import ApplicationServices
import Carbon

@MainActor
final class PlatformDiagnostics: NSObject {
    private let eventMonitor: GlobalEventMonitor
    private let focusTracker: FocusTracker
    private let showLauncher: () -> Void
    private var resultWindow: NSWindow?
    private var output: NSTextView?
    private var transcript = "平台验证尚未执行。结果中的系统返回值只作观测，P1–P7 均需实际操作确认。\n"
    private var observationID = UUID()
    private var terminalRun: String?
    private let fixtureRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ListaryPlatformProbe", isDirectory: true)

    init(eventMonitor: GlobalEventMonitor, focusTracker: FocusTracker, showLauncher: @escaping () -> Void) {
        self.eventMonitor = eventMonitor
        self.focusTracker = focusTracker
        self.showLauncher = showLauncher
        super.init()
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "平台验证")
        add("查看验证记录…", #selector(showResults), to: menu)
        add("显示空启动器", #selector(openLauncher), to: menu)
        menu.addItem(.separator())
        add("P1 · 5 秒后读取前台对话框与托管进程", #selector(probePanels), to: menu)
        add("P2 · 选择测试路径，验证对话框跳转…", #selector(probeGoTo), to: menu)
        add("P3 · 读取 Finder 窗口与标签 AX / AppleScript", #selector(probeFinder), to: menu)
        add("P3 · Finder 跳转测试文件夹 / 选中文件…", #selector(probeFinderNavigation), to: menu)
        add("P4 · 观察 15 秒键盘与焦点（不拦截）", #selector(observeKeys), to: menu)
        add("P4 · 试拦截文件列表字母键 15 秒…", #selector(interceptKeys), to: menu)
        add("P5 · 观察 15 秒中键 / 双击命中位置…", #selector(observeClicks), to: menu)
        menu.addItem(.separator())
        add("P6 · 权限、安全输入及事件监听状态", #selector(probePermissions), to: menu)
        add("P6 · 5 秒后读取安全输入状态…", #selector(probeSecureInput), to: menu)
        add("P6 · 明确申请输入监控（仅在实测需要时）…", #selector(requestInputMonitoring), to: menu)
        for (label, pane) in [("辅助功能", "Accessibility"), ("输入监控", "ListenEvent"), ("自动化", "Automation"), ("完全磁盘访问", "AllFiles")] {
            let item = add("P6 · 打开\(label)设置", #selector(openPrivacy(_:)), to: menu)
            item.representedObject = pane
        }
        add("P6 · 读取桌面 / 文稿 / 下载样本元数据…", #selector(probeMetadata), to: menu)
        menu.addItem(.separator())
        for (label, bundle) in [("cmux", "com.cmuxterm.app"), ("Ghostty", "com.mitchellh.ghostty")] {
            let item = add("P7 · 用 \(label) 打开测试目录…", #selector(probeTerminal(_:)), to: menu)
            item.representedObject = bundle
        }
        add("P7 · 记录最近一次终端实测结果…", #selector(recordTerminal), to: menu)
        add("补充本次人工观察…", #selector(recordObservation), to: menu)
        return menu
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector, to menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    private func confirm(_ title: String, _ message: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "开始")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func append(_ section: String, _ message: String, reveal: Bool = true) {
        transcript += "\n—— \(section) · \(Date().formatted(date: .numeric, time: .standard)) ——\n\(message)\n"
        output?.string = transcript
        output?.scrollToEndOfDocument(nil)
        if reveal { showResults() }
    }

    @objc private func showResults() {
        if resultWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 640), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "Listary · 平台验证记录"
            window.isReleasedWhenClosed = false
            let scroll = NSScrollView(frame: window.contentView!.bounds)
            scroll.autoresizingMask = [.width, .height]
            scroll.hasVerticalScroller = true
            let text = NSTextView(frame: scroll.bounds)
            text.isEditable = false
            text.isSelectable = true
            text.autoresizingMask = [.width]
            text.textContainer?.widthTracksTextView = true
            text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            text.string = transcript
            scroll.documentView = text
            window.contentView?.addSubview(scroll)
            output = text
            resultWindow = window
            window.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        resultWindow?.makeKeyAndOrderFront(nil)
    }

    private func background(_ section: String, work: @escaping @Sendable () -> String) {
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated, operation: work).value
            append(section, result)
        }
    }

    private func afterSwitch(_ instruction: String, work: @escaping @MainActor () -> Void) {
        guard confirm("5 秒后开始", instruction + "\n点击开始后，请在 5 秒内切回目标窗口。") else { return }
        resultWindow?.orderOut(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func hostProcesses() -> [(pid_t, String)] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            let bundle = app.bundleIdentifier ?? ""
            return bundle.lowercased().contains("openandsave") ? (app.processIdentifier, bundle) : nil
        }
    }

    @objc private func openLauncher() { showLauncher() }

    @objc private func probePanels() {
        afterSwitch("请先在 TextEdit 或非沙盒应用里打开“打开 / 保存”对话框。读取 AX 窗口、嵌套 sheet 和系统托管服务；不会修改窗口。") { [self] in
            guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() else {
                append("P1", "[失败] 前台仍是 Listary，请切到目标对话框后重试")
                return
            }
            let pid = front.processIdentifier
            let hosts = hostProcesses()
            background("P1 · \(front.bundleIdentifier ?? "未知应用")") {
                PlatformProbeSupport.panelEvidence(pid: pid, hosts: hosts)
            }
        }
    }

    private func fixture() -> URL? {
        do {
            try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
            let file = fixtureRoot.appendingPathComponent("Listary-测试文件.txt")
            if !FileManager.default.fileExists(atPath: file.path) { try "Listary platform probe\n".write(to: file, atomically: true, encoding: .utf8) }
            let panel = NSOpenPanel()
            panel.title = "选择测试文件夹或测试文件"
            panel.message = "只允许此测试目录及其内容；不会打开或保存真实文档。"
            panel.directoryURL = fixtureRoot
            panel.canChooseDirectories = true
            panel.canChooseFiles = true
            panel.allowsMultipleSelection = false
            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK, let url = panel.url else { return nil }
            let path = url.resolvingSymlinksInPath().path
            let root = fixtureRoot.resolvingSymlinksInPath().path
            guard path == root || path.hasPrefix(root + "/") else {
                append("测试路径", "[失败] 请选择 \(root) 内的测试文件或该文件夹")
                return nil
            }
            return url
        } catch { append("测试路径", "[失败] \(error.localizedDescription)"); return nil }
    }

    @objc private func probeGoTo() {
        guard let url = fixture() else { return }
        afterSwitch("请切回待验证的打开 / 保存对话框。将发送 ⌘⇧G，确认路径输入框后写入：\n\(url.path)\n只确认“前往文件夹”，不会再次按回车打开或保存文件。") { [self] in
            guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else {
                append("P2", "[失败] 辅助功能未授权，或前台仍是 Listary")
                return
            }
            let pid = app.processIdentifier
            var focusedOwner: pid_t = pid
            if let focused = PlatformProbeSupport.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) {
                AXUIElementGetPid(focused, &focusedOwner)
            }
            let allowedPIDs = Set([pid, focusedOwner])
            guard PlatformProbeSupport.postKey(5, flags: [.maskCommand, .maskShift], pid: pid) else {
                append("P2", "[失败] 前台应用已变化或无法创建按键事件，未发送 ⌘⇧G"); return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                    append("P2", "[失败] 前台应用已变化，停止路径写入"); return
                }
                Task { @MainActor in
                    let preparation = await Task.detached { PlatformProbeSupport.writeFocusedPath(url.path, allowedPIDs: allowedPIDs) }.value
                    let token: ProbePathField
                    switch preparation {
                    case .failed(let failure): append("P2", "[失败] \(failure)"); return
                    case .ready(let field): token = field
                    }
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                        append("P2", "[失败] 路径已写入但前台应用变化，未发送回车"); return
                    }
                    let confirmFailure = await Task.detached { PlatformProbeSupport.confirmPath(token) }.value
                    if let confirmFailure { append("P2", "[失败] \(confirmFailure)"); return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
                        let hosts = hostProcesses()
                        background("P2 · 跳转后读回") {
                            "目标=\(url.path)\n[观测] 已写入路径并确认一次。请对照 AXDocument / 已选中项和实际窗口，记录文件夹是否跳转、文件是否选中。\n" + PlatformProbeSupport.panelEvidence(pid: pid, hosts: hosts)
                        }
                    }
                }
            }
        }
    }

    @objc private func probeFinder() {
        guard confirm("读取 Finder", "将读取 Finder 的窗口与标签 AX，并运行 AppleScript 读取各窗口路径；可能请求“自动化 → Finder”授权。请先手动打开包含多个标签页的 Finder 窗口。") else { return }
        let finderPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier
        background("P3 · Finder 读回") {
            let ax = finderPID.map { PlatformProbeSupport.panelEvidence(pid: $0, hosts: []) } ?? "[失败] Finder 未运行"
            return PlatformProbeSupport.appleScript(PlatformProbeSupport.finderReadScript) + "\n\n" + ax + "\n请对照各目录标签的路径；“最近使用”等虚拟位置没有可转换的文件夹路径。"
        }
    }

    @objc private func probeFinderNavigation() {
        guard let url = fixture(), confirm("Finder 跳转", "将激活 Finder 并打开或选中测试路径：\n\(url.path)\n随后读回 Finder 路径与选中项。") else { return }
        let path = PlatformProbeSupport.quoted(url.path)
        let source = """
        tell application "Finder"
            activate
            set probeItem to POSIX file \(path) as alias
            if (folder of (info for probeItem)) then
                open probeItem
            else
                reveal probeItem
            end if
            set report to "selection="
            set selectedItems to get selection
            repeat with selectedItem in selectedItems
                set report to report & (POSIX path of (contents of selectedItem as alias)) & linefeed
            end repeat
            return report
        end tell
        """
        background("P3 · Finder 跳转") {
            "目标=\(url.path)\n" + PlatformProbeSupport.appleScript(source) + "\n" + PlatformProbeSupport.appleScript(PlatformProbeSupport.finderReadScript) + "\n[未验证] 请确认实际跳转与选中结果。"
        }
    }

    @objc private func observeKeys() { startKeyObservation(intercept: false) }
    @objc private func interceptKeys() { startKeyObservation(intercept: true) }

    private func startKeyObservation(intercept: Bool) {
        afterSwitch("P4：切到 Finder 或待验证的打开 / 保存对话框，5 秒后将捕获该应用和窗口。接下来 15 秒内，在这个窗口的文件列表、重命名框、搜索框分别输入几个字母。\n\(intercept ? "只在捕获窗口的列表候选里吞掉无 ⌘ / ⌃ / ⌥ 的字母键；编辑框必须正常输入。" : "仅记录事件类型与焦点角色，不保存输入内容。")\n安全输入开启时事件可能不可见。") { [self] in
            beginKeyObservation(intercept: intercept)
        }
    }

    private func beginKeyObservation(intercept: Bool) {
        focusTracker.refresh()
        let target = focusTracker.snapshot
        guard target.isExternalApplicationActive, let targetPID = target.pid, let targetWindow = target.windowHash else {
            append("P4", "[失败] 未捕获到外部目标窗口，请打开 Finder 或目标对话框重试")
            return
        }
        let id = UUID()
        observationID = id
        var lines: [String] = ["主动捕获目标：PID=\(targetPID) windowHash=\(targetWindow) app=\(target.bundleIdentifier ?? "?") title=\(target.windowTitle ?? "?")"]
        var swallowed = 0
        let before = eventMonitor.snapshot
        eventMonitor.diagnosticObserver = { [weak self] type, _ in
            guard let self, type == .keyDown || type == .flagsChanged else { return }
            let focus = self.focusTracker.snapshot
            if lines.count < 150 {
                lines.append("event=\(type.rawValue) app=\(focus.bundleIdentifier ?? "?") role=\(focus.focusedRole ?? "?") subrole=\(focus.focusedSubrole ?? "?") listAncestor=\(focus.hasFileListAncestor) targetWindow=\(focus.windowHash == targetWindow) externalActive=\(focus.isExternalApplicationActive)")
            }
        }
        eventMonitor.diagnosticInterceptor = { [weak self] type, event in
            guard let self, intercept, type == .keyDown, NSApp.keyWindow == nil else { return false }
            let focus = self.focusTracker.snapshot
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            let letters: Set<Int64> = [0,1,2,3,4,5,6,7,8,9,11,12,13,14,15,16,17,31,32,34,35,37,38,40,45,46]
            let editable = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(focus.focusedRole ?? "")
            let shouldIntercept = focus.isExternalApplicationActive && focus.pid == targetPID && focus.windowHash == targetWindow
                && focus.hasFileListAncestor && !editable && letters.contains(key)
                && event.flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty
            if shouldIntercept { swallowed += 1 }
            return shouldIntercept
        }
        resultWindow?.orderOut(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [self] in
            guard observationID == id else { return }
            eventMonitor.diagnosticObserver = nil
            eventMonitor.diagnosticInterceptor = nil
            let after = eventMonitor.snapshot
            append("P4", "[观测] keyDown=\(after.keyDownCount - before.keyDownCount)，flagsChanged=\(after.flagsChangedCount - before.flagsChangedCount)，吞掉=\(swallowed)\n" + lines.joined(separator: "\n") + "\n[未验证] 请记录列表拦截和编辑框正常输入是否都成立；零事件不能单凭此判断缺哪个权限。")
        }
    }

    @objc private func observeClicks() {
        guard confirm("P5 · 15 秒点击验证", "开始后，在 Finder / 对话框文件列表的空白、文件、侧栏分别中键或双击。不会拦截点击，系统原有动作仍会执行。点击位置的 AX 检测在后台运行。") else { return }
        observationID = UUID()
        let id = observationID
        eventMonitor.diagnosticInterceptor = nil
        eventMonitor.diagnosticObserver = { [weak self] type, event in
            guard let self else { return }
            let middle = type == .otherMouseDown && event.getIntegerValueField(.mouseEventButtonNumber) == 2
            let double = type == .leftMouseDown && event.getIntegerValueField(.mouseEventClickState) == 2
            guard middle || double else { return }
            let point = event.location
            Task { @MainActor [weak self] in
                let evidence = await Task.detached { PlatformProbeSupport.hitTest(point) }.value
                self?.append("P5 · \(middle ? "中键" : "双击")", evidence, reveal: false)
            }
        }
        resultWindow?.orderOut(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [self] in
            guard observationID == id else { return }
            eventMonitor.diagnosticObserver = nil
            append("P5", "[观测] 点击观察结束。若无点击证据，需检查权限或重新操作；尚未证明空白识别可靠。")
        }
    }

    @objc private func probePermissions() {
        let state = eventMonitor.snapshot
        append("P6", "[观测] 辅助功能=\(AXIsProcessTrusted())\n输入监控 preflight=\(CGPreflightListenEventAccess())\n安全输入=\(IsSecureEventInputEnabled())\n单一 CGEventTap 运行=\(state.isRunning)\n累计 keyDown=\(state.keyDownCount) flagsChanged=\(state.flagsChangedCount) mouseDown=\(state.mouseDownCount)\n[未验证] 请在系统设置里分别保留“只给辅助功能”和“两项都给”，各执行 P4。不要仅凭 preflight=false 就认定必须申请输入监控。")
    }

    @objc private func requestInputMonitoring() {
        guard confirm("申请输入监控", "仅在“只给辅助功能”实测无法收到键盘事件时执行。此操作会调用系统输入监控授权请求；不会替你修改系统开关。") else { return }
        append("P6 · 输入监控", "[观测] CGRequestListenEventAccess 返回 \(CGRequestListenEventAccess())；实际必要性仍需两种授权状态下分别验证。")
    }

    @objc private func probeSecureInput() {
        afterSwitch("切到准备测试的密码输入框，只需获得焦点，不必输入密码。") { [self] in
            let enabled = IsSecureEventInputEnabled()
            append("P6 · 安全输入", "[观测] 延时采样 IsSecureEventInputEnabled=\(enabled)\n安全输入开启时，其他应用键盘事件可能不可见。探针没有读取密码内容。")
        }
    }

    @objc private func openPrivacy(_ item: NSMenuItem) {
        guard let pane = item.representedObject as? String,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") else { return }
        let accepted = NSWorkspace.shared.open(url)
        append("P6 · 设置深链接", "\(url.absoluteString)\n[观测] NSWorkspace.open=\(accepted)\n[未验证] 请检查系统设置实际落在哪个面板，再用“补充本次人工观察”记录。", reveal: false)
        if !accepted, let fallback = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
            append("P6 · 设置回退", "隐私与安全性总页 open=\(NSWorkspace.shared.open(fallback))", reveal: false)
        }
    }

    @objc private func probeMetadata() {
        guard confirm("读取受保护文件夹样本", "通过 Spotlight 为桌面、文稿、下载各取一个候选，再读取该文件的图标与元数据；不枚举目录。可能出现系统文件夹访问弹窗，请观察并记录。") else { return }
        background("P6 · 文件夹访问") { PlatformProbeSupport.metadataEvidence() }
    }

    @objc private func probeTerminal(_ item: NSMenuItem) {
        guard let bundle = item.representedObject as? String else { return }
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty
        guard confirm("P7 · 打开终端测试目录", "\(bundle) 当前\(running ? "已运行" : "未运行")。\n将通过 NSWorkspace 把测试目录交给该终端。请观察新建的是窗口、标签还是工作区，在新会话运行 pwd 核对目录，再回菜单记录。\n验证未运行状态时请自行退出终端，探针不会终止你的会话。") else { return }
        do { try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true) }
        catch { append("P7", "[失败] \(error.localizedDescription)"); return }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { append("P7", "[失败] 未找到 \(bundle)"); return }
        let context = "终端=\(bundle)\n启动前运行=\(running)\n目标目录=\(fixtureRoot.path)\n应用=\(app.path)"
        terminalRun = context
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([fixtureRoot], withApplicationAt: app, configuration: configuration) { [weak self] runningApp, error in
            let evidence = context + "\n[观测] NSWorkspace 返回 PID=\(runningApp?.processIdentifier ?? 0) error=\(error?.localizedDescription ?? "无")\n[未验证] API 接受不代表已创建会话或工作目录正确；请实测 pwd 并记录窗口 / 标签 / 工作区及相关配置。"
            Task { @MainActor in self?.append("P7 · D11", evidence, reveal: false) }
        }
    }

    private func observation(_ title: String, message: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 600, height: 110))
        field.placeholderString = "填写实际观察、是否成立、应用名和条件"
        field.maximumNumberOfLines = 5
        alert.accessoryView = field
        alert.addButton(withTitle: "记录")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return field.stringValue
    }

    @objc private func recordTerminal() {
        guard let run = terminalRun else { append("P7", "[未验证] 先执行一次终端打开探针"); return }
        if let text = observation("记录终端实测", message: run + "\n请填写：pwd 结果、新窗口 / 标签 / 工作区、是否受配置控制（配置项名）；失败也请记录。") { append("P7 · 用户观察", run + "\n" + text) }
    }

    @objc private func recordObservation() {
        if let text = observation("补充人工观察", message: "请注明 P 编号、应用、权限状态、真实操作和结果。P1–P7 的最终结论由验收确认。记录仅在本次运行保留，可从结果窗口复制。") { append("用户观察", text) }
    }
}
