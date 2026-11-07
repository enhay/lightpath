import AppKit
import Combine
import ServiceManagement
import SwiftUI

@MainActor
final class SettingsWindow {
    private var window: NSWindow?
    private var appearanceObserver: AnyCancellable?

    func show(configuration: ConfigurationStore, index: FolderIndexController?) {
        if window == nil {
            let content = SettingsView(configuration: configuration, index: index)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 680),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "Listary 设置"
            window.minSize = NSSize(width: 760, height: 560)
            window.isReleasedWhenClosed = false
            window.backgroundColor = ThemeToken.standaloneBackground.nsColor
            window.contentView = NSHostingView(rootView: content)
            window.setContentSize(NSSize(width: 860, height: 680))
            window.center()
            self.window = window
            appearanceObserver = configuration.$value.sink { [weak window] value in
                window?.appearance = (AppTheme(rawValue: value.general.theme) ?? .light).appearance
            }
        }
        configuration.reload()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

private enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "通用", shortcuts = "快捷键", filters = "搜索过滤器", priorities = "搜索优先级"
    case index = "增强索引", web = "网页搜索", commands = "命令", actions = "文件动作"
    case favorites = "收藏目录", applications = "应用集成"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .shortcuts: "keyboard"
        case .filters: "line.3.horizontal.decrease.circle"
        case .priorities: "arrow.up.arrow.down"
        case .index: "externaldrive"
        case .web: "globe"
        case .commands: "terminal"
        case .actions: "bolt"
        case .favorites: "star"
        case .applications: "app.connected.to.app.below.fill"
        }
    }
    var path: [String] {
        switch self {
        case .filters: ["fileSearch", "filters"]
        case .priorities: ["fileSearch", "priorityRules"]
        case .web: ["webSearch"]
        case .commands: ["commands"]
        case .actions: ["actions"]
        case .favorites: ["favorites"]
        case .applications: ["applications"]
        default: []
        }
    }
    var hint: String {
        switch self {
        case .filters: "用关键词限定文件类型、目录或修改日期，例如 doc: 合同。"
        case .priorities: "调整文件结果的优先级，或隐藏不需要的结果。规则沿用当前搜索逻辑。"
        case .web: "输入关键词和搜索内容，直接打开对应网站。"
        case .commands: "输入关键词执行命令；自定义命令可打开应用或运行程序。"
        case .actions: "选中搜索结果后，使用动作菜单或快捷键操作文件。"
        case .favorites: "收藏目录会显示在 Finder 的目录导航菜单中。"
        case .applications: "未单独配置的应用默认启用集成。可为指定应用关闭冲突的功能。"
        default: ""
        }
    }
}

private struct SettingsField {
    enum Kind {
        case text, multiline, toggle, optionalText, optionalNumber, lines, arguments
        case choice([(String, String)], nullable: Bool = false)
        case path(directory: Bool), applicationID, launcherShortcut
    }
    var key: String
    var title: String
    var kind: Kind = .text
    var hint = ""
}

private struct SettingsEdit: Identifiable {
    let id = UUID()
    var title: String
    var fields: [SettingsField]
    var values: [String: Any]
    var save: ([String: Any]) throws -> Void
}

private struct SettingsView: View {
    @ObservedObject var configuration: ConfigurationStore
    let index: FolderIndexController?
    @State private var page: SettingsPage = .general
    @State private var edit: SettingsEdit?
    @State private var error: String?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(SettingsPage.allCases) { item in
                            Button { page = item } label: {
                                HStack(spacing: 8) {
                                    Capsule().fill(page == item ? ThemeToken.primaryAccent.color : .clear)
                                        .frame(width: 2, height: 16)
                                    Image(systemName: item.icon).frame(width: 18)
                                    Text(item.rawValue)
                                    Spacer(minLength: 0)
                                }
                                .font(.system(size: 13)).padding(.horizontal, 8).frame(height: 32)
                                .background(page == item ? ThemeToken.standaloneFilterSelected.color : .clear)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(page == item ? [.isSelected] : [])
                        }
                    }.padding(10)
                }
                Button("打开配置文件") { NSWorkspace.shared.open(configuration.url) }
                    .buttonStyle(.link).padding(16)
            }.frame(width: 180).background(ThemeToken.standaloneSearchBackground.color)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text(page.rawValue).font(.system(size: 18, weight: .medium))
                if let issue = configuration.issue {
                    Text(issue.localizedDescription).foregroundStyle(.red).textSelection(.enabled)
                }
                switch page {
                case .general: general
                case .shortcuts: shortcuts
                case .index: indexing
                default: collection
                }
            }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .foregroundStyle(ThemeToken.standaloneForeground.color)
        .background(ThemeToken.standaloneBackground.color)
        .tint(ThemeToken.primaryAccent.color)
        .sheet(item: $edit) { SettingsEditor(edit: $0) }
        .alert("无法保存设置", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private var general: some View {
        SettingsForm {
            SettingsSection("启动与外观") {
                LoginSettings()
                Picker("主题", selection: setting(["general", "theme"], fallback: "light")) {
                    Text("浅色").tag("light"); Text("深色").tag("dark"); Text("跟随系统").tag("system")
                }
                Toggle("失去焦点时隐藏启动器", isOn: setting(["general", "hideOnBlur"], fallback: true))
                Toggle("全屏应用中禁用启动热键", isOn: setting(["general", "ignoreFullScreen"], fallback: true))
                Picker("再次按启动热键", selection: setting(["general", "repeatAction"], fallback: "fileSearch")) {
                    Text("切换到文件搜索窗口").tag("fileSearch"); Text("隐藏启动器").tag("hide")
                }
                Button("重置启动器位置") { perform { try configuration.saveLauncherPosition(nil) } }
            }
            SettingsSection("文件窗口") {
                Toggle("切回打开／保存对话框时跳到 Finder 当前目录", isOn: setting(["general", "autoQuickSwitch"], fallback: true))
                HStack {
                    Text("终端应用")
                    Spacer()
                    Text(applicationName(configuration.value.general.terminal)).foregroundStyle(.secondary)
                    Button("选择…") {
                        editObject("终端应用", path: ["general"], fields: [
                            SettingsField(key: "terminal", title: "终端应用", kind: .applicationID)
                        ])
                    }
                }
            }
            SettingsSection("权限") {
                PermissionsSettings()
            }
        }
    }

    private var shortcuts: some View {
        SettingsForm {
            SettingsSection("启动快捷键") {
                LabeledContent("启动器", value: configuration.value.hotkeys.launcher == "doubleCommand" ? "双击 ⌘" : configuration.value.hotkeys.launcher)
                LabeledContent("目录菜单", value: configuration.value.hotkeys.menu.isEmpty ? "未设置" : configuration.value.hotkeys.menu)
                Button("编辑快捷键…") {
                    editObject("快捷键", path: ["hotkeys"], fields: [
                        SettingsField(key: "launcher", title: "启动器", kind: .launcherShortcut, hint: "组合键需包含修饰键，例如 cmd+space；也支持 F1–F20。"),
                        SettingsField(key: "menu", title: "目录菜单", hint: "留空表示不设置。例如 ctrl+option+space。")
                    ])
                }
            }
            SettingsSection("固定快捷键") {
                LabeledContent("跳到 Finder 当前目录", value: "⌘G")
                LabeledContent("上一个／下一个结果", value: "↑ / ↓")
                LabeledContent("文件预览", value: "⌥P")
                LabeledContent("动作菜单", value: "→ / ⌘O")
                Text("命令和文件动作的快捷键在各自页面编辑。目录菜单快捷键在文件窗口中使用。")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var indexing: some View {
        SettingsForm {
            SettingsSection("索引状态") {
                Text("普通文件搜索使用 Spotlight。增强索引用于指定目录的拼音首字母和模糊搜索，需要完全磁盘访问权限。")
                    .foregroundStyle(.secondary)
                Toggle("启用增强索引", isOn: setting(["fileSearch", "enhancedIndexEnabled"], fallback: false))
                if let index { IndexSettingsStatus(index: index, enabled: configuration.value.fileSearch.enhancedIndexEnabled) }
            }
            SettingsSection("索引范围") {
                Text(configuration.value.fileSearch.enhancedIndexDirectories.joined(separator: "\n"))
                    .textSelection(.enabled)
                Button("编辑索引目录…") {
                    editObject("增强索引范围", path: ["fileSearch"], fields: [
                        SettingsField(key: "enhancedIndexDirectories", title: "索引目录", kind: .lines, hint: "每行一个绝对路径或 ~/ 路径。"),
                        SettingsField(key: "enhancedIndexExcludedDirectories", title: "排除目录名称", kind: .lines, hint: "每行一个目录名称，例如 .git。所有索引目录下的同名子目录都会排除。")
                    ])
                }
                LabeledContent("排除目录名称", value: configuration.value.fileSearch.enhancedIndexExcludedDirectories.joined(separator: "、"))
            }
        }
    }

    private var collection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(page.hint).foregroundStyle(.secondary)
            List {
                ForEach(Array(rows.enumerated()), id: \.offset) { position, row in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(rowTitle(row)).fontWeight(.medium)
                            Text(rowDetail(row)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        if let enabled = row["enabled"] as? Bool, !enabled { Text("已停用").foregroundStyle(.secondary) }
                        Button("编辑") { editRow(position) }
                        Menu {
                            Button("上移") { moveRow(position, by: -1) }.disabled(position == 0 || page == .applications)
                            Button("下移") { moveRow(position, by: 1) }.disabled(position == rows.count - 1 || page == .applications)
                            Button("删除", role: .destructive) { deleteRow(position) }
                        } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).frame(width: 24)
                        .accessibilityLabel("\(rowTitle(row))的更多操作")
                    }.padding(.vertical, 6)
                }
            }.listStyle(.plain).scrollContentBackground(.hidden)
                .background(ThemeToken.standaloneGridBackground.color)
                .overlay { if rows.isEmpty { Text("尚未添加项目").foregroundStyle(.secondary) } }
            Button("添加…", systemImage: "plus") { editRow(nil) }
        }
    }

    private var rows: [[String: Any]] {
        // The publisher invalidates the view; the read includes unknown fields from advanced edits.
        _ = configuration.value
        guard let object = try? configuration.settingsObject(at: page.path) else { return [] }
        return collectionRows(object, page: page)
    }

    private func collectionRows(_ object: Any, page: SettingsPage) -> [[String: Any]] {
        if page == .applications {
            return (object as? [String: [String: Any]] ?? [:]).sorted { $0.key < $1.key }.map { key, value in
                var row = value; row["bundleID"] = key; return row
            }
        }
        return object as? [[String: Any]] ?? []
    }

    private func rowTitle(_ row: [String: Any]) -> String {
        if page == .applications { return applicationName(row["bundleID"] as? String ?? "") }
        if page == .priorities { return row["pattern"] as? String ?? "" }
        if row["builtin"] as? String == "opt", row["title"] as? String == "打开配置文件" { return "设置…" }
        return row["title"] as? String ?? ""
    }

    private func rowDetail(_ row: [String: Any]) -> String {
        switch page {
        case .favorites: return row["path"] as? String ?? ""
        case .applications: return row["bundleID"] as? String ?? ""
        case .priorities:
            return ["high": "高优先级", "normal": "普通", "low": "低优先级", "ignore": "隐藏结果", "notIndex": "不索引"] [row["level"] as? String ?? ""] ?? ""
        case .actions: return row["hotkey"] as? String ?? "未设置快捷键"
        default: return row["keyword"] as? String ?? ""
        }
    }

    private func setting<T>( _ path: [String], fallback: T) -> Binding<T> {
        Binding(get: { (try? configuration.settingsObject(at: path)) as? T ?? fallback }, set: { next in
            perform {
                let previous = try configuration.settingsObject(at: path)
                try configuration.saveSetting(at: path, value: next, expected: previous)
            }
        })
    }

    private func editObject(_ title: String, path: [String], fields: [SettingsField]) {
        perform {
            let previous = try configuration.settingsObject(at: path)
            let values = previous as? [String: Any] ?? [:]
            edit = SettingsEdit(title: title, fields: fields, values: values) { updated in
                // Only compare and replace fields shown by this editor, preserving unrelated live settings.
                let latest = try configuration.settingsObject(at: path) as? [String: Any] ?? [:]
                var result = latest
                for field in fields {
                    let old = values[field.key] ?? NSNull()
                    guard ((latest[field.key] ?? NSNull()) as? NSObject)?.isEqual(old) == true else {
                        throw ItemExecutionError(message: "此设置已在其他地方修改，请取消后重新编辑。")
                    }
                    result[field.key] = updated[field.key] ?? NSNull()
                }
                try configuration.saveSetting(at: path, value: result, expected: latest)
            }
        }
    }

    private func editRow(_ position: Int?) {
        let selectedPage = page
        perform {
            let previous = try configuration.settingsObject(at: selectedPage.path)
            var entries = collectionRows(previous, page: selectedPage)
            let row = position.map { entries[$0] } ?? newRow(for: selectedPage)
            edit = SettingsEdit(title: "\(position == nil ? "添加" : "编辑")\(selectedPage.rawValue)",
                                fields: fields(for: selectedPage, row: row), values: row) { updated in
                if let position { entries[position] = updated } else { entries.append(updated) }
                // Do not mutate the captured draft if validation fails and the user retries.
                defer { entries = collectionRows(previous, page: selectedPage) }
                try saveRows(entries, page: selectedPage, expected: previous)
            }
        }
    }

    private func saveRows(_ entries: [[String: Any]], page: SettingsPage, expected: Any) throws {
        if page == .favorites {
            for row in entries {
                let path = (row["path"] as? String ?? "") as NSString
                guard !(row["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      path.expandingTildeInPath.hasPrefix("/"), !path.contains("\0") else {
                    throw ItemExecutionError(message: "请填写收藏名称，并选择目录或填写绝对路径、~/ 路径。")
                }
            }
        }
        if page == .applications {
            var apps: [String: Any] = [:]
            for var row in entries {
                let key = (row.removeValue(forKey: "bundleID") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, apps[key] == nil else { throw ItemExecutionError(message: "请选择应用；同一个应用不能重复添加。") }
                apps[key] = row
            }
            try configuration.saveSetting(at: page.path, value: apps, expected: expected)
        } else {
            try configuration.saveSetting(at: page.path, value: entries, expected: expected)
        }
    }

    private func deleteRow(_ position: Int) {
        perform {
            let previous = try configuration.settingsObject(at: page.path)
            var entries = collectionRows(previous, page: page)
            guard entries.indices.contains(position) else { return }
            entries.remove(at: position)
            try saveRows(entries, page: page, expected: previous)
        }
    }

    private func moveRow(_ position: Int, by offset: Int) {
        perform {
            let previous = try configuration.settingsObject(at: page.path)
            var entries = collectionRows(previous, page: page)
            guard entries.indices.contains(position), entries.indices.contains(position + offset) else { return }
            entries.swapAt(position, position + offset)
            try saveRows(entries, page: page, expected: previous)
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { self.error = error.localizedDescription }
    }

    private func applicationName(_ id: String) -> String {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { $0.deletingPathExtension().lastPathComponent } ?? id
    }
}

private func newRow(for page: SettingsPage) -> [String: Any] {
    switch page {
    case .web:
        return ["id": UUID().uuidString, "title": "", "keyword": "", "url": "https://", "suggestionProvider": NSNull(), "enabled": true]
    case .commands, .actions:
        return ["id": UUID().uuidString, "title": "", "keyword": "", "programPath": "", "arguments": [String](),
                "workingDirectory": NSNull(), "silent": false, "hotkey": NSNull(), "hotkeyScope": "Local", "builtin": NSNull(), "enabled": true]
    case .filters:
        return ["title": "", "keyword": "", "searchForFiles": true, "searchForFolders": true,
                "extensions": "", "searchInFolders": "", "extraQuery": "", "dateModifiedRange": NSNull()]
    case .priorities: return ["kind": "folder", "pattern": "", "level": "ignore"]
    case .favorites: return ["title": "", "path": ""]
    case .applications:
        return ["bundleID": "", "enabled": true, "middleClick": true, "doubleClickBlank": true, "typeToSearch": true]
    default: return [:]
    }
}

private func fields(for page: SettingsPage, row: [String: Any]) -> [SettingsField] {
    let title = SettingsField(key: "title", title: "名称")
    let keyword = SettingsField(key: "keyword", title: "关键词")
    let enabled = SettingsField(key: "enabled", title: "启用", kind: .toggle)
    switch page {
    case .web:
        return [enabled, title, keyword,
                SettingsField(key: "url", title: "网址", hint: "用 {query} 表示搜索内容；不含此占位符时直接打开网页。"),
                SettingsField(key: "suggestionProvider", title: "搜索建议", kind: .choice([
                    ("", "关闭"), ("google", "Google"), ("bing", "Bing"), ("baidu", "百度")], nullable: true))]
    case .commands, .actions:
        var result = [enabled, title]
        if page == .commands { result.append(keyword) }
        if row["builtin"] as? String == nil {
            result += [SettingsField(key: "programPath", title: "程序", kind: .path(directory: false), hint: "选择应用或可执行文件。"),
                       SettingsField(key: "arguments", title: "参数", kind: .arguments,
                                     hint: "每项作为一个参数原样传递，无需添加 shell 引号。支持 {query}、{current_folder}、{selected_file}" + (page == .actions ? "、{action_path}。" : "。")),
                       SettingsField(key: "workingDirectory", title: "工作目录", kind: .optionalText, hint: "可留空；使用绝对路径或 ~/ 路径。打开 .app 时不支持指定工作目录。"),
                       SettingsField(key: "silent", title: "静默运行", kind: .toggle)]
        }
        result += [SettingsField(key: "hotkey", title: "快捷键", kind: .optionalText, hint: "例如 cmd+shift+c；留空表示不设置。"),
                   SettingsField(key: "hotkeyScope", title: "快捷键适用范围", kind: .choice([
                    ("Local", "搜索窗口"), ("FileManager", "文件管理器"), ("Global", "搜索窗口与文件管理器")]))]
        return result
    case .filters:
        return [title, keyword, SettingsField(key: "searchForFiles", title: "包含文件", kind: .toggle),
                SettingsField(key: "searchForFolders", title: "包含文件夹", kind: .toggle),
                SettingsField(key: "extensions", title: "扩展名", kind: .multiline, hint: "用分号分隔，例如 pdf;docx;md。留空不限。"),
                SettingsField(key: "searchInFolders", title: "搜索目录", kind: .multiline, hint: "用分号分隔绝对路径或 ~/ 路径。留空不限。"),
                SettingsField(key: "dateModifiedRange", title: "最近修改天数", kind: .optionalNumber, hint: "正整数；留空不限。"),
                SettingsField(key: "extraQuery", title: "附加搜索条件", hint: "自动附加到查询中的搜索文本，可留空。")]
    case .priorities:
        return [SettingsField(key: "kind", title: "匹配方式", kind: .choice([("folder", "文件夹路径"), ("regex", "文件名正则表达式")])),
                SettingsField(key: "pattern", title: "匹配内容", hint: "文件夹使用绝对路径或 ~/ 路径；正则表达式沿用现有搜索规则。"),
                SettingsField(key: "level", title: "优先级", kind: .choice([
                    ("high", "高"), ("normal", "普通"), ("low", "低"), ("ignore", "隐藏结果"), ("notIndex", "不索引")]))]
    case .favorites:
        return [title, SettingsField(key: "path", title: "目录", kind: .path(directory: true))]
    case .applications:
        return [SettingsField(key: "bundleID", title: "应用", kind: .applicationID), enabled,
                SettingsField(key: "typeToSearch", title: "直接输入搜索", kind: .toggle),
                SettingsField(key: "middleClick", title: "中键打开目录菜单", kind: .toggle),
                SettingsField(key: "doubleClickBlank", title: "双击空白打开目录菜单", kind: .toggle)]
    default: return []
    }
}

private struct SettingsEditor: View {
    let edit: SettingsEdit
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: Any]
    @State private var error: String?

    init(edit: SettingsEdit) {
        self.edit = edit
        _values = State(initialValue: edit.values)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(edit.title).font(.title2.bold())
            if let builtin = values["builtin"] as? String {
                Text("内置功能：\(builtin)。可调整名称、启用状态和快捷键。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            SettingsForm {
                ForEach(edit.fields, id: \.key) { field in
                    VStack(alignment: .leading, spacing: 4) {
                        control(field)
                        if !field.hint.isEmpty { Text(field.hint).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 600, height: 640)
            .foregroundStyle(ThemeToken.standaloneForeground.color)
            .background(ThemeToken.standaloneBackground.color)
            .tint(ThemeToken.primaryAccent.color)
            .interactiveDismissDisabled()
    }

    @ViewBuilder
    private func control(_ field: SettingsField) -> some View {
        switch field.kind {
        case .toggle:
            Toggle(field.title, isOn: Binding(get: { values[field.key] as? Bool ?? false }, set: { values[field.key] = $0 }))
        case .choice(let choices, _):
            Picker(field.title, selection: text(field.key)) {
                ForEach(choices, id: \.0) { key, title in Text(title).tag(key) }
            }
        case .multiline, .lines:
            VStack(alignment: .leading) {
                Text(field.title)
                TextEditor(text: field.kind.isLines ? lines(field.key) : text(field.key))
                    .font(.body).frame(minHeight: 64).accessibilityLabel(field.title)
            }
        case .arguments:
            argumentEditor(field)
        case .path(let directory):
            LabeledContent(field.title) {
                HStack {
                    TextField("", text: text(field.key)).textFieldStyle(.roundedBorder).accessibilityLabel(field.title)
                    Button("选择…") { choose(field.key, directory: directory) }
                }
            }
        case .applicationID:
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent(field.title) {
                    TextField("", text: text(field.key)).textFieldStyle(.roundedBorder).accessibilityLabel(field.title)
                }
                Button("选择应用…") { choose(field.key, application: true) }
                Text("可选择应用，或填写应用标识，例如 com.apple.finder。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .launcherShortcut:
            Picker(field.title, selection: Binding(get: {
                text(field.key).wrappedValue.lowercased() == "doublecommand" ? "doubleCommand" : "custom"
            }, set: { values[field.key] = $0 == "doubleCommand" ? "doubleCommand" : "" })) {
                Text("双击 ⌘").tag("doubleCommand")
                Text("自定义组合键").tag("custom")
            }
            if text(field.key).wrappedValue.lowercased() != "doublecommand" {
                LabeledContent("组合键") {
                    TextField("例如 ctrl+space", text: text(field.key)).textFieldStyle(.roundedBorder).accessibilityLabel("启动器组合键")
                }
            }
        default:
            LabeledContent(field.title) {
                TextField("", text: text(field.key)).textFieldStyle(.roundedBorder).accessibilityLabel(field.title)
            }
        }
    }

    private func argumentEditor(_ field: SettingsField) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(field.title)
            ForEach(Array((values[field.key] as? [String] ?? []).indices), id: \.self) { index in
                HStack {
                    TextField("参数 \(index + 1)", text: Binding(get: {
                        let arguments = values[field.key] as? [String] ?? []
                        return arguments.indices.contains(index) ? arguments[index] : ""
                    }, set: { next in
                        var arguments = values[field.key] as? [String] ?? []
                        guard arguments.indices.contains(index) else { return }
                        arguments[index] = next; values[field.key] = arguments
                    }))
                    Button("移除", systemImage: "minus.circle") {
                        var arguments = values[field.key] as? [String] ?? []
                        arguments.remove(at: index); values[field.key] = arguments
                    }.labelStyle(.iconOnly).accessibilityLabel("移除参数 \(index + 1)")
                }
            }
            Button("添加参数", systemImage: "plus") {
                var arguments = values[field.key] as? [String] ?? []
                arguments.append(""); values[field.key] = arguments
            }
        }
    }

    private func text(_ key: String) -> Binding<String> {
        Binding(get: {
            if let value = values[key] as? String { return value }
            if let value = values[key] as? Int { return String(value) }
            return ""
        }, set: { values[key] = $0 })
    }

    private func lines(_ key: String) -> Binding<String> {
        Binding(get: {
            (values[key] as? String) ?? (values[key] as? [String] ?? []).joined(separator: "\n")
        }, set: { values[key] = $0 })
    }

    private func choose(_ key: String, directory: Bool = false, application: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        panel.allowsMultipleSelection = false
        if application { panel.allowedContentTypes = [.application] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if application {
            guard let id = Bundle(url: url)?.bundleIdentifier else { error = "所选应用没有有效的应用标识。"; return }
            values[key] = id
        } else { values[key] = url.path }
    }

    private func save() {
        do {
            var output = values
            for field in edit.fields {
                switch field.kind {
                case .optionalText:
                    let value = values[field.key] as? String ?? ""
                    output[field.key] = value.isEmpty ? NSNull() : value as Any
                case .optionalNumber:
                    let text = text(field.key).wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if text.isEmpty { output[field.key] = NSNull() }
                    else if let days = Int(text), days > 0 { output[field.key] = days }
                    else { throw ItemExecutionError(message: "\(field.title)必须填写正整数，或留空。") }
                case .lines:
                    if let value = values[field.key] as? String {
                        output[field.key] = value.components(separatedBy: .newlines)
                            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    }
                case .choice(_, let nullable):
                    if nullable, (values[field.key] as? String ?? "").isEmpty { output[field.key] = NSNull() }
                default: break
                }
            }
            try edit.save(output)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private extension SettingsField.Kind {
    var isLines: Bool { if case .lines = self { return true }; return false }
}

private struct IndexSettingsStatus: View {
    @ObservedObject var index: FolderIndexController
    let enabled: Bool
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(index.message).foregroundStyle(.secondary)
            if index.needsPermission { Button("授权完全磁盘访问…") { index.showPermission() } }
            HStack {
                if index.isBusy { ProgressView().controlSize(.small) }
                Button("重建索引") {
                    do { try index.rebuild(); error = nil } catch { self.error = error.localizedDescription }
                }.disabled(!enabled || index.isBusy || index.needsPermission)
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
    }
}

private struct LoginSettings: View {
    @State private var status = SMAppService.mainApp.status
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("登录时启动", isOn: Binding(get: { status == .enabled || status == .requiresApproval }, set: { enabled in
                do {
                    if enabled { try SMAppService.mainApp.register() }
                    else { try SMAppService.mainApp.unregister() }
                    error = nil
                } catch { self.error = error.localizedDescription }
                status = SMAppService.mainApp.status
            }))
            if status == .requiresApproval { Text("需要在系统登录项中允许 Listary 启动。").foregroundStyle(.secondary) }
            Button("系统登录项设置…") { SMAppService.openSystemSettingsLoginItems() }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
        .onAppear { status = SMAppService.mainApp.status }
    }
}

private struct PermissionsSettings: View {
    @State private var accessibility = AXIsProcessTrusted()
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("辅助功能", value: accessibility ? "已授权" : "未授权")
            Text("辅助功能用于全局热键和文件窗口集成。完全磁盘访问仅在使用增强索引时需要。")
                .foregroundStyle(.secondary)
            Button("辅助功能设置…") { PermissionWindow.openPrivacySettings() }
        }
        .onAppear { accessibility = AXIsProcessTrusted() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibility = AXIsProcessTrusted()
        }
    }
}

private struct SettingsForm<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) { content }
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }.background(ThemeToken.standaloneGridBackground.color)
    }
}

private struct SettingsSection<Content: View>: View {
    let title: String
    let content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(ThemeToken.foregroundSecondary.color)
            VStack(alignment: .leading, spacing: 10) { content }
        }
    }
}
