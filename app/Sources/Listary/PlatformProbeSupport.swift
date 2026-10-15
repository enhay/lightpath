import AppKit
import ApplicationServices
import Carbon
import CoreServices

final class ProbePathField: @unchecked Sendable {
    let element: AXUIElement
    let owner: pid_t
    let path: String
    init(element: AXUIElement, owner: pid_t, path: String) {
        self.element = element
        self.owner = owner
        self.path = path
    }
}

enum ProbePathPreparation: Sendable {
    case ready(ProbePathField)
    case failed(String)
}

/// AX calls run on the probe queue, never in the event tap callback.
enum PlatformProbeSupport {
    static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String {
        guard let value = value(element, attribute) else { return "" }
        return String(describing: value)
    }

    static func element(_ source: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = value(source, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func children(_ element: AXUIElement) -> [AXUIElement] {
        value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    static func tree(_ root: AXUIElement, limit: Int = 350) -> String {
        var lines: [String] = []
        var seen = Set<CFHashCode>()
        func visit(_ node: AXUIElement, _ depth: Int) {
            guard lines.count < limit, depth <= 12, seen.insert(CFHash(node)).inserted else { return }
            let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
                              kAXDescriptionAttribute, kAXIdentifierAttribute, kAXDocumentAttribute,
                              kAXValueAttribute, kAXSelectedAttribute]
            let fields = attributes.compactMap { name -> String? in
                let raw = string(node, name)
                return raw.isEmpty ? nil : "\(name)=\(raw.prefix(300))"
            }
            lines.append(String(repeating: "  ", count: depth) + fields.joined(separator: " | "))
            for child in children(node) { visit(child, depth + 1) }
            for sheet in value(node, "AXSheets") as? [AXUIElement] ?? [] { visit(sheet, depth + 1) }
        }
        visit(root, 0)
        if lines.count >= limit { lines.append("[树达到 \(limit) 个节点上限；不能据此认定其他节点不存在]") }
        return lines.joined(separator: "\n")
    }

    static func panelEvidence(pid: pid_t, hosts: [(pid_t, String)]) -> String {
        var blocks: [String] = ["前台进程 PID=\(pid)"]
        for (processID, label) in [(pid, "前台应用")] + hosts where processID > 0 {
            let app = AXUIElementCreateApplication(processID)
            AXUIElementSetMessagingTimeout(app, 1)
            let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            blocks.append("\n\(label) PID=\(processID)，AX 窗口数=\(windows.count)")
            for window in windows { blocks.append(tree(window)) }
        }
        blocks.append("\n[未验证] AXDialog / AXSheet 只代表候选。请确认这里对应实际的打开/保存对话框，并分别记录 TextEdit 和非沙盒应用；系统托管进程的窗口不自动归属于前台应用。")
        return blocks.joined(separator: "\n")
    }

    static func hitTest(_ point: CGPoint) -> String {
        var hit: AXUIElement?
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 1)
        let result = AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit)
        guard result == .success, let hit else { return "[失败] 点击位置 AX hit test: \(result.rawValue)" }
        var lines = ["位置=(\(point.x), \(point.y))"]
        var current: AXUIElement? = hit
        var roles: [String] = []
        var fileLists: [Bool] = []
        for level in 0..<8 {
            guard let node = current else { break }
            roles.append(string(node, kAXRoleAttribute))
            fileLists.append(FocusTracker.isFileListContainer(node))
            lines.append("祖先 \(level): role=\(string(node, kAXRoleAttribute)) subrole=\(string(node, kAXSubroleAttribute)) title=\(string(node, kAXTitleAttribute)) description=\(string(node, kAXDescriptionAttribute))")
            current = element(node, kAXParentAttribute)
        }
        let items = [kAXRowRole, kAXCellRole, kAXImageRole, kAXTextFieldRole, kAXTextAreaRole]
        let classification: String
        if let index = fileLists.firstIndex(of: true) {
            if roles.prefix(index).contains(where: { items.contains($0) }) {
                classification = "文件项或编辑控件，不能作为空白"
            } else if index == 0 {
                classification = "列表容器空白候选（需对照实际点击）"
            } else {
                classification = "列表内未识别子元素，不能确认空白"
            }
        } else { classification = "非文件列表或无可识别列表祖先" }
        lines.append("分类=\(classification)")
        lines.append("[未验证] 根据实际点击的空白/文件/侧栏位置对照上述角色；命中容器不自动证明是空白。")
        return lines.joined(separator: "\n")
    }

    static func appleScript(_ source: String) -> String {
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return "[失败] AppleScript 无法编译" }
        let result = script.executeAndReturnError(&error)
        if let error { return "[失败] AppleScript: \(error)" }
        return result.stringValue ?? result.description
    }

    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static let finderReadScript = """
    tell application "Finder"
        set windowList to get Finder windows
        set report to "Finder window/tab folders:" & linefeed
        repeat with windowReference in windowList
            set currentWindow to contents of windowReference
            try
                set windowID to get id of currentWindow
                set windowTarget to get target of currentWindow
                set targetPath to POSIX path of (windowTarget as alias)
                set report to report & "id=" & (windowID as text) & " target=" & targetPath & linefeed
            on error msg number code
                set report to report & "error=" & code & " " & msg & linefeed
            end try
        end repeat
        return report
    end tell
    """

    static func postKey(_ code: CGKeyCode, flags: CGEventFlags = [], pid: pid_t) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { return false }
        down.flags = flags
        up.flags = flags
        // Open/save panels render in another process even when AX exposes the host PID.
        // Posting to the session lets WindowServer route the event to that panel.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }

    static func writeFocusedPath(_ path: String, allowedPIDs: Set<pid_t>) -> ProbePathPreparation {
        guard let focus = element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else {
            return .failed("没有读到路径输入框；已停止，未发送回车")
        }
        var owner: pid_t = 0
        AXUIElementGetPid(focus, &owner)
        guard allowedPIDs.contains(owner) else { return .failed("焦点所属 PID=\(owner) 不属于本次目标；未写入路径") }
        let role = string(focus, kAXRoleAttribute)
        let subrole = string(focus, kAXSubroleAttribute)
        guard (role == kAXTextFieldRole || role == kAXComboBoxRole), subrole != kAXSecureTextFieldSubrole else {
            return .failed("焦点不是普通路径输入框（\(role)/\(subrole)，PID=\(owner)）；已停止")
        }
        // The Go to Folder field must be inside a visible sheet/dialog, not the save-name field.
        var ancestor = element(focus, kAXParentAttribute)
        var isGoTo = false
        for _ in 0..<8 {
            guard let node = ancestor else { break }
            let identifier = string(node, kAXIdentifierAttribute).lowercased()
            let title = string(node, kAXTitleAttribute) + string(node, kAXDescriptionAttribute)
            if identifier.contains("goto") || title.contains("前往文件夹") || title.contains("Go to Folder") {
                isGoTo = true
            }
            ancestor = element(node, kAXParentAttribute)
        }
        let focusID = string(focus, kAXIdentifierAttribute).lowercased()
        isGoTo = isGoTo || focusID.contains("goto")
        guard isGoTo else { return .failed("无法确认焦点属于“前往文件夹”；未写入路径，未发送回车。请用 P1 检查此对话框的 AX 标识。") }
        let result = AXUIElementSetAttributeValue(focus, kAXValueAttribute as CFString, path as CFString)
        guard result == .success else { return .failed("AX 路径写入失败：\(result.rawValue)；未发送回车") }
        return .ready(ProbePathField(element: focus, owner: owner, path: path))
    }

    static func confirmPath(_ token: ProbePathField) -> String? {
        guard let focus = element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute), CFEqual(focus, token.element),
              string(focus, kAXValueAttribute) == token.path else { return "焦点或路径已变化，未发送回车" }
        var owner: pid_t = 0
        AXUIElementGetPid(focus, &owner)
        guard owner == token.owner else { return "输入框所属进程已变化，未发送回车" }
        return postKey(36, pid: owner) ? nil : "前台应用已变化或无法创建确认按键，未发送回车"
    }

    static func metadataEvidence() -> String {
        let manager = FileManager.default
        return ["Desktop", "Documents", "Downloads"].map { name in
            let directory = manager.homeDirectoryForCurrentUser.appendingPathComponent(name)
            do {
                guard let query = MDQueryCreate(kCFAllocatorDefault, "kMDItemContentTypeTree == 'public.item'" as CFString, nil, nil) else { return "\(name)：[失败] 无法创建 Spotlight 查询" }
                MDQuerySetSearchScope(query, [directory.path] as CFArray, 0)
                MDQuerySetMaxCount(query, 1)
                guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return "\(name)：[失败] Spotlight 查询未执行" }
                defer { MDQueryStop(query) }
                guard MDQueryGetResultCount(query) > 0, let raw = MDQueryGetResultAtIndex(query, 0) else { return "\(name)：[未验证] Spotlight 无候选，未读取图标/元数据" }
                let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
                guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { return "\(name)：[未验证] Spotlight 候选缺少路径" }
                let sample = URL(fileURLWithPath: path)
                let values = try sample.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .effectiveIconKey])
                return "\(name)：样本=\(sample.lastPathComponent) directory=\(String(describing: values.isDirectory)) size=\(String(describing: values.fileSize)) modified=\(String(describing: values.contentModificationDate)) icon=\(values.effectiveIcon != nil)"
            } catch { return "\(name)：[失败] \(error.localizedDescription)" }
        }.joined(separator: "\n") + "\n[未验证] 请记录读取时是否出现系统文件夹授权弹窗。已有授权时的成功不能证明首次访问无需授权。"
    }
}
