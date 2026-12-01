import AppKit
import Combine
import ServiceManagement
import SwiftUI

@MainActor
final class SettingsWindow {
    private var window: NSWindow?
    private var appearanceObserver: AnyCancellable?
    private let navigation = SettingsNavigation()

    func show(configuration: ConfigurationStore, index: FolderIndexController?, page: SettingsPage? = nil) {
        if let page { navigation.page = page }
        if window == nil {
            let content = SettingsView(configuration: configuration, index: index, navigation: navigation)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 680),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = L10n.text("轻径设置")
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

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "通用", shortcuts = "快捷键", filters = "搜索过滤器", priorities = "搜索优先级"
    case index = "增强索引", web = "网页搜索", commands = "命令", actions = "文件动作"
    case favorites = "收藏目录", applications = "应用集成", feature = "feature"
    var id: String { rawValue }
    @MainActor var title: String { self == .feature ? SearchFeatures.current?.settings.title ?? "" : L10n.text(rawValue) }
    @MainActor var icon: String {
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
        case .feature: SearchFeatures.current?.settings.icon ?? ""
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
        case .filters: L10n.text("用关键词限定文件类型、目录或修改日期，例如 doc: 合同。")
        case .priorities: L10n.text("调整文件结果的优先级，或隐藏不需要的结果。")
        case .web: L10n.text("输入关键词和搜索内容，直接打开对应网站。")
        case .commands: L10n.text("输入关键词执行命令；自定义命令可打开应用或运行程序。")
        case .actions: L10n.text("选中搜索结果后，使用动作菜单或快捷键操作文件。")
        case .favorites: L10n.text("收藏目录会显示在 Finder 的目录导航菜单中。")
        case .applications: L10n.text("未单独配置的应用默认启用集成。可为指定应用关闭冲突的功能。")
        default: ""
        }
    }
}

@MainActor
private final class SettingsNavigation: ObservableObject {
    @Published var page: SettingsPage = .general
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
    @ObservedObject var navigation: SettingsNavigation
    private var page: SettingsPage { navigation.page }
    @State private var edit: SettingsEdit?
    @State private var error: String?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(SettingsPage.allCases.filter { $0 != .feature || SearchFeatures.current != nil }) { item in
                            Button { navigation.page = item } label: {
                                HStack(spacing: 8) {
                                    Capsule().fill(page == item ? ThemeToken.primaryAccent.color : .clear)
                                        .frame(width: 2, height: 16)
                                    Image(systemName: item.icon).frame(width: 18)
                                    Text(item.title)
                                    if item == .feature, let badge = SearchFeatures.current?.settings.badge {
                                        Text(badge).font(.system(size: 9, weight: .medium))
                                            .foregroundStyle(.secondary).padding(.horizontal, 5).padding(.vertical, 2)
                                            .background(.quaternary, in: Capsule())
                                    }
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
                Button(L10n.text("打开配置文件")) { NSWorkspace.shared.open(configuration.url) }
                    .buttonStyle(.link).padding(16)
            }.frame(width: 180).background(ThemeToken.standaloneSearchBackground.color)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text(page.title).font(.system(size: 18, weight: .medium))
                if let issue = configuration.issue {
                    Text(issue.localizedDescription).foregroundStyle(.red).textSelection(.enabled)
                }
                switch page {
                case .general: general
                case .shortcuts: shortcuts
                case .index: indexing
                case .feature: SearchFeatures.current?.settingsView(configuration: configuration)
                default: collection
                }
            }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .foregroundStyle(ThemeToken.standaloneForeground.color)
        .background(ThemeToken.standaloneBackground.color)
        .tint(ThemeToken.primaryAccent.color)
        .sheet(item: $edit) { SettingsEditor(edit: $0) }
        .alert(L10n.text("无法保存设置"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(L10n.text("好"), role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private var general: some View {
        SettingsForm {
            SettingsSection(L10n.text("启动与外观")) {
                LoginSettings()
                Picker(L10n.text("主题"), selection: setting(["general", "theme"], fallback: "light")) {
                    Text(L10n.text("浅色")).tag("light"); Text(L10n.text("深色")).tag("dark"); Text(L10n.text("跟随系统")).tag("system")
                }
                Toggle(L10n.text("失去焦点时隐藏启动器"), isOn: setting(["general", "hideOnBlur"], fallback: true))
                Toggle(L10n.text("全屏应用中禁用启动热键"), isOn: setting(["general", "ignoreFullScreen"], fallback: true))
                Picker(L10n.text("再次按启动热键"), selection: setting(["general", "repeatAction"], fallback: "fileSearch")) {
                    Text(L10n.text("切换到文件搜索窗口")).tag("fileSearch"); Text(L10n.text("隐藏启动器")).tag("hide")
                }
                Button(L10n.text("重置启动器位置")) { perform { try configuration.saveLauncherPosition(nil) } }
            }
            SettingsSection(L10n.text("文件窗口")) {
                Toggle(L10n.text("切回打开／保存对话框时跳到 Finder 当前目录"), isOn: setting(["general", "autoQuickSwitch"], fallback: true))
                HStack {
                    Text(L10n.text("终端应用"))
                    Spacer()
                    Text(applicationName(configuration.value.general.terminal)).foregroundStyle(.secondary)
                    Button(L10n.text("选择…")) {
                        editObject(L10n.text("终端应用"), path: ["general"], fields: [
                            SettingsField(key: "terminal", title: L10n.text("终端应用"), kind: .applicationID)
                        ])
                    }
                }
            }
            SettingsSection(L10n.text("权限")) {
                PermissionsSettings()
            }
        }
    }

    private var shortcuts: some View {
        SettingsForm {
            SettingsSection(L10n.text("启动快捷键")) {
                LabeledContent(L10n.text("启动器"), value: ShortcutBinding.displayName(configuration.value.hotkeys.launcher))
                LabeledContent(L10n.text("目录菜单"), value: configuration.value.hotkeys.menu.isEmpty ? L10n.text("未设置") : ShortcutBinding.displayName(configuration.value.hotkeys.menu))
                Button(L10n.text("编辑快捷键…")) {
                    editObject(L10n.text("快捷键"), path: ["hotkeys"], fields: [
                        SettingsField(key: "launcher", title: L10n.text("启动器"), kind: .launcherShortcut, hint: L10n.text("组合键需包含修饰键，例如 cmd+space；也支持 F1–F20。")),
                        SettingsField(key: "menu", title: L10n.text("目录菜单"), hint: L10n.text("留空表示不设置。例如 ctrl+option+space。"))
                    ])
                }
            }
            SettingsSection(L10n.text("固定快捷键")) {
                LabeledContent(L10n.text("跳到 Finder 当前目录"), value: "⌘G")
                LabeledContent(L10n.text("上一个／下一个结果"), value: "↑ / ↓")
                LabeledContent(L10n.text("文件预览"), value: "⌥P")
                LabeledContent(L10n.text("动作菜单"), value: "→ / ⌘O")
                Text(L10n.text("命令和文件动作的快捷键在各自页面编辑。目录菜单快捷键在文件窗口中使用。"))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var indexing: some View {
        SettingsForm {
            SettingsSection(L10n.text("索引状态")) {
                Text(L10n.text("普通文件搜索使用 Spotlight。增强索引用于指定目录的拼音首字母和模糊搜索，需要完全磁盘访问权限。"))
                    .foregroundStyle(.secondary)
                Toggle(L10n.text("启用增强索引"), isOn: setting(["fileSearch", "enhancedIndexEnabled"], fallback: false))
                if let index { IndexSettingsStatus(index: index, enabled: configuration.value.fileSearch.enhancedIndexEnabled) }
            }
            SettingsSection(L10n.text("索引范围")) {
                Text(L10n.text("常用聊天软件的文件目录会自动纳入，隐藏和不索引规则仍然生效。")).foregroundStyle(.secondary)
                Text(configuration.value.fileSearch.includingChatFiles.enhancedIndexDirectories.joined(separator: "\n"))
                    .textSelection(.enabled)
                Button(L10n.text("编辑索引目录…")) {
                    editObject(L10n.text("增强索引范围"), path: ["fileSearch"], fields: [
                        SettingsField(key: "enhancedIndexDirectories", title: L10n.text("索引目录"), kind: .lines, hint: L10n.text("每行一个绝对路径或 ~/ 路径。")),
                        SettingsField(key: "enhancedIndexExcludedDirectories", title: L10n.text("排除目录名称"), kind: .lines, hint: L10n.text("每行一个目录名称，例如 .git。所有索引目录下的同名子目录都会排除。"))
                    ])
                }
                LabeledContent(L10n.text("排除目录名称"), value: configuration.value.fileSearch.enhancedIndexExcludedDirectories.joined(separator: "、"))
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
                        if let enabled = row["enabled"] as? Bool, !enabled { Text(L10n.text("已停用")).foregroundStyle(.secondary) }
                        Button(L10n.text("编辑")) { editRow(position) }
                        Menu {
                            Button(L10n.text("上移")) { moveRow(position, by: -1) }.disabled(position == 0 || page == .applications)
                            Button(L10n.text("下移")) { moveRow(position, by: 1) }.disabled(position == rows.count - 1 || page == .applications)
                            Button(L10n.text("删除"), role: .destructive) { deleteRow(position) }
                        } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).frame(width: 24)
                        .accessibilityLabel(L10n.text("%1$@的更多操作", String(describing: rowTitle(row))))
                    }.padding(.vertical, 6)
                }
            }.listStyle(.plain).scrollContentBackground(.hidden)
                .background(ThemeToken.standaloneGridBackground.color)
                .overlay { if rows.isEmpty { Text(L10n.text("尚未添加项目")).foregroundStyle(.secondary) } }
            Button(L10n.text("添加…"), systemImage: "plus") { editRow(nil) }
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
        if page == .commands || page == .actions {
            return ConfigurationDefaults.commandTitle(row["title"] as? String ?? "", builtin: row["builtin"] as? String)
        }
        if page == .filters { return ConfigurationDefaults.filterTitle(row["title"] as? String ?? "", keyword: row["keyword"] as? String ?? "") }
        if page == .favorites { return ConfigurationDefaults.favoriteTitle(row["title"] as? String ?? "", path: row["path"] as? String ?? "") }
        if page == .web { return ConfigurationDefaults.webTitle(row["title"] as? String ?? "", id: row["id"] as? String ?? "") }
        return row["title"] as? String ?? ""
    }

    private func rowDetail(_ row: [String: Any]) -> String {
        switch page {
        case .favorites: return row["path"] as? String ?? ""
        case .applications: return row["bundleID"] as? String ?? ""
        case .priorities:
            return ["high": L10n.text("高优先级"), "normal": L10n.text("普通"), "low": L10n.text("低优先级"), "ignore": L10n.text("隐藏结果"), "notIndex": L10n.text("不索引")] [row["level"] as? String ?? ""] ?? ""
        case .actions: return (row["hotkey"] as? String).map(ShortcutBinding.displayName) ?? L10n.text("未设置快捷键")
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
                        throw ItemExecutionError(message: L10n.text("此设置已在其他地方修改，请取消后重新编辑。"))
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
            edit = SettingsEdit(title: position == nil ? L10n.text("添加%1$@", selectedPage.title) : L10n.text("编辑%1$@", selectedPage.title),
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
                    throw ItemExecutionError(message: L10n.text("请填写收藏名称，并选择目录或填写绝对路径、~/ 路径。"))
                }
            }
        }
        if page == .applications {
            var apps: [String: Any] = [:]
            for var row in entries {
                let key = (row.removeValue(forKey: "bundleID") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, apps[key] == nil else { throw ItemExecutionError(message: L10n.text("请选择应用；同一个应用不能重复添加。")) }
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
    let title = SettingsField(key: "title", title: L10n.text("名称"))
    let keyword = SettingsField(key: "keyword", title: L10n.text("关键词"))
    let enabled = SettingsField(key: "enabled", title: L10n.text("启用"), kind: .toggle)
    switch page {
    case .web:
        return [enabled, title, keyword,
                SettingsField(key: "url", title: L10n.text("网址"), hint: L10n.text("用 {query} 表示搜索内容；不含此占位符时直接打开网页。")),
                SettingsField(key: "suggestionProvider", title: L10n.text("搜索建议"), kind: .choice([
                    ("", L10n.text("搜索建议：关闭")), ("google", "Google"), ("bing", "Bing"), ("baidu", L10n.text("百度"))], nullable: true))]
    case .commands, .actions:
        var result = [enabled, title]
        if page == .commands { result.append(keyword) }
        if row["builtin"] as? String == nil {
            result += [SettingsField(key: "programPath", title: L10n.text("程序"), kind: .path(directory: false), hint: L10n.text("选择应用或可执行文件。")),
                       SettingsField(key: "arguments", title: L10n.text("参数"), kind: .arguments,
                                     hint: page == .actions
                                        ? L10n.text("每项作为一个参数原样传递，无需添加 shell 引号。支持 {query}、{current_folder}、{selected_file}、{action_path}。")
                                        : L10n.text("每项作为一个参数原样传递，无需添加 shell 引号。支持 {query}、{current_folder}、{selected_file}。")),
                       SettingsField(key: "workingDirectory", title: L10n.text("工作目录"), kind: .optionalText, hint: L10n.text("可留空；使用绝对路径或 ~/ 路径。打开 .app 时不支持指定工作目录。")),
                       SettingsField(key: "silent", title: L10n.text("静默运行"), kind: .toggle)]
        }
        result += [SettingsField(key: "hotkey", title: L10n.text("快捷键"), kind: .optionalText, hint: L10n.text("例如 cmd+shift+c；留空表示不设置。")),
                   SettingsField(key: "hotkeyScope", title: L10n.text("快捷键适用范围"), kind: .choice([
                    ("Local", L10n.text("搜索窗口")), ("FileManager", L10n.text("文件管理器")), ("Global", L10n.text("搜索窗口与文件管理器"))]))]
        return result
    case .filters:
        return [title, keyword, SettingsField(key: "searchForFiles", title: L10n.text("包含文件"), kind: .toggle),
                SettingsField(key: "searchForFolders", title: L10n.text("包含文件夹"), kind: .toggle),
                SettingsField(key: "extensions", title: L10n.text("扩展名"), kind: .multiline, hint: L10n.text("用分号分隔，例如 pdf;docx;md。留空不限。")),
                SettingsField(key: "searchInFolders", title: L10n.text("搜索目录"), kind: .multiline, hint: L10n.text("用分号分隔绝对路径或 ~/ 路径。留空不限。")),
                SettingsField(key: "dateModifiedRange", title: L10n.text("最近修改天数"), kind: .optionalNumber, hint: L10n.text("正整数；留空不限。")),
                SettingsField(key: "extraQuery", title: L10n.text("附加搜索条件"), hint: L10n.text("自动附加到查询中的搜索文本，可留空。"))]
    case .priorities:
        return [SettingsField(key: "kind", title: L10n.text("匹配方式"), kind: .choice([("folder", L10n.text("文件夹路径")), ("regex", L10n.text("文件名正则表达式"))])),
                SettingsField(key: "pattern", title: L10n.text("匹配内容"), hint: L10n.text("文件夹填写绝对路径或 ~/ 路径；正则表达式用于匹配文件名。")),
                SettingsField(key: "level", title: L10n.text("优先级"), kind: .choice([
                    ("high", L10n.text("高")), ("normal", L10n.text("普通")), ("low", L10n.text("低")), ("ignore", L10n.text("隐藏结果")), ("notIndex", L10n.text("不索引"))]))]
    case .favorites:
        return [title, SettingsField(key: "path", title: L10n.text("目录"), kind: .path(directory: true))]
    case .applications:
        return [SettingsField(key: "bundleID", title: L10n.text("应用"), kind: .applicationID), enabled,
                SettingsField(key: "typeToSearch", title: L10n.text("直接输入搜索"), kind: .toggle),
                SettingsField(key: "middleClick", title: L10n.text("中键打开目录菜单"), kind: .toggle),
                SettingsField(key: "doubleClickBlank", title: L10n.text("双击空白打开目录菜单"), kind: .toggle)]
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
            if values["builtin"] is String {
                Text(L10n.text("这是内置功能，可调整名称、启用状态和快捷键。"))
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
                Button(L10n.text("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("保存")) { save() }.keyboardShortcut(.defaultAction)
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
                    Button(L10n.text("选择…")) { choose(field.key, directory: directory) }
                }
            }
        case .applicationID:
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent(field.title) {
                    TextField("", text: text(field.key)).textFieldStyle(.roundedBorder).accessibilityLabel(field.title)
                }
                Button(L10n.text("选择应用…")) { choose(field.key, application: true) }
                Text(L10n.text("可选择应用，或填写应用标识，例如 com.apple.finder。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .launcherShortcut:
            Picker(field.title, selection: Binding(get: {
                text(field.key).wrappedValue.lowercased() == "doublecommand" ? "doubleCommand" : "custom"
            }, set: { values[field.key] = $0 == "doubleCommand" ? "doubleCommand" : "" })) {
                Text(L10n.text("双击 ⌘")).tag("doubleCommand")
                Text(L10n.text("自定义组合键")).tag("custom")
            }
            if text(field.key).wrappedValue.lowercased() != "doublecommand" {
                LabeledContent(L10n.text("组合键")) {
                    TextField(L10n.text("例如 ctrl+space"), text: text(field.key)).textFieldStyle(.roundedBorder).accessibilityLabel(L10n.text("启动器组合键"))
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
                    TextField(L10n.text("参数 %1$@", String(describing: index + 1)), text: Binding(get: {
                        let arguments = values[field.key] as? [String] ?? []
                        return arguments.indices.contains(index) ? arguments[index] : ""
                    }, set: { next in
                        var arguments = values[field.key] as? [String] ?? []
                        guard arguments.indices.contains(index) else { return }
                        arguments[index] = next; values[field.key] = arguments
                    }))
                    Button(L10n.text("移除"), systemImage: "minus.circle") {
                        var arguments = values[field.key] as? [String] ?? []
                        arguments.remove(at: index); values[field.key] = arguments
                    }.labelStyle(.iconOnly).accessibilityLabel(L10n.text("移除参数 %1$@", String(describing: index + 1)))
                }
            }
            Button(L10n.text("添加参数"), systemImage: "plus") {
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
            guard let id = Bundle(url: url)?.bundleIdentifier else { error = L10n.text("所选应用没有有效的应用标识。"); return }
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
                    else { throw ItemExecutionError(message: L10n.text("%1$@必须填写正整数，或留空。", String(describing: field.title))) }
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
            if enabled && !index.isPreparing && !index.needsPermission {
                Text(L10n.text("已索引 %1$@ 个项目", String(describing: index.entryCount)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if index.needsPermission { Button(L10n.text("授权完全磁盘访问…")) { index.showPermission() } }
            HStack {
                if index.isPreparing { ProgressView().controlSize(.small) }
                Button(L10n.text("重建索引")) {
                    do { try index.rebuild(); error = nil } catch { self.error = error.localizedDescription }
                }.disabled(!enabled || index.isPreparing || index.needsPermission)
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
            Toggle(L10n.text("登录时启动"), isOn: Binding(get: { status == .enabled || status == .requiresApproval }, set: { enabled in
                do {
                    if enabled { try SMAppService.mainApp.register() }
                    else { try SMAppService.mainApp.unregister() }
                    error = nil
                } catch { self.error = error.localizedDescription }
                status = SMAppService.mainApp.status
            }))
            if status == .requiresApproval { Text(L10n.text("需要在系统登录项中允许轻径 启动。")).foregroundStyle(.secondary) }
            Button(L10n.text("系统登录项设置…")) { SMAppService.openSystemSettingsLoginItems() }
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
            LabeledContent(L10n.text("辅助功能"), value: accessibility ? L10n.text("已授权") : L10n.text("未授权"))
            Text(L10n.text("辅助功能用于全局热键和文件窗口集成。完全磁盘访问仅在使用增强索引时需要。"))
                .foregroundStyle(.secondary)
            Button(L10n.text("辅助功能设置…")) { PermissionWindow.openPrivacySettings() }
        }
        .onAppear { accessibility = AXIsProcessTrusted() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibility = AXIsProcessTrusted()
        }
    }
}

public struct SettingsForm<Content: View>: View {
    private let content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }
    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) { content }
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }.background(ThemeToken.standaloneGridBackground.color)
    }
}

public struct SettingsSection<Content: View>: View {
    private let title: String
    private let content: Content
    public init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title; self.content = content()
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(ThemeToken.foregroundSecondary.color)
            VStack(alignment: .leading, spacing: 10) { content }
        }
    }
}
