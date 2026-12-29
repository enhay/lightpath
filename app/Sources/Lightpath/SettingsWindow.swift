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
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = L10n.text("轻径设置")
            window.minSize = NSSize(width: 800, height: 560)
            window.isReleasedWhenClosed = false
            window.backgroundColor = ThemeToken.standaloneBackground.nsColor
            window.contentView = NSHostingView(rootView: content)
            window.setContentSize(NSSize(width: 900, height: 680))
            if !window.setFrameUsingName("LessFinderSettings") { window.center() }
            window.setFrameAutosaveName("LessFinderSettings")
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
    case snippets = "文本片段"
    case favorites = "收藏目录", applications = "应用集成", feature = "feature"

    var id: String { rawValue }

    @MainActor var title: String {
        self == .feature ? SearchFeatures.current?.settings.title ?? "" : L10n.text(rawValue)
    }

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
        case .snippets: "text.quote"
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
        case .snippets: ["snippets"]
        case .favorites: ["favorites"]
        case .applications: ["applications"]
        default: []
        }
    }

    var isCollection: Bool { !path.isEmpty }
    var hasEnabledToggle: Bool { [.web, .commands, .actions, .snippets, .applications].contains(self) }
    var isOrdered: Bool { isCollection && self != .applications }

    var hint: String {
        switch self {
        case .filters: L10n.text("用关键词限定文件类型、目录或修改日期，例如 doc: 合同。")
        case .priorities: L10n.text("调整文件结果的优先级，或隐藏不需要的结果。")
        case .web: L10n.text("输入关键词和搜索内容，直接打开对应网站。")
        case .commands: L10n.text("输入关键词执行命令；自定义命令可打开应用或运行程序。")
        case .actions: L10n.text("选中结果后打开动作菜单。多选时，只显示适用于所有选中项的动作。")
        case .snippets: L10n.text("在启动器输入 ; 和关键词。回车复制，⌘↩ 插入原输入框。片段以明文保存在本机，请勿保存密码。")
        case .favorites: L10n.text("收藏目录会显示在 Finder 的目录导航菜单中。")
        case .applications: L10n.text("未单独配置的应用默认启用集成。可为指定应用关闭冲突的功能。")
        default: ""
        }
    }

    struct SidebarGroup: Identifiable {
        let id: String
        let title: String?
        let pages: [SettingsPage]
    }

    @MainActor static var sidebarGroups: [SidebarGroup] {
        var searchPages: [SettingsPage] = [.index]
        if SearchFeatures.current != nil { searchPages.append(.feature) }
        searchPages += [.filters, .priorities, .web]
        return [
            SidebarGroup(id: "core", title: nil, pages: [.general, .shortcuts]),
            SidebarGroup(id: "search", title: L10n.text("搜索"), pages: searchPages),
            SidebarGroup(id: "tools", title: L10n.text("工具与集成"), pages: [.commands, .actions, .snippets, .favorites, .applications])
        ]
    }
}

@MainActor
private final class SettingsNavigation: ObservableObject {
    @Published var page: SettingsPage = .general
}

private struct SettingsField {
    enum Kind {
        case text, compactText, multiline, folderList, toggle, optionalNumber, arguments
        case choice([(String, String)], nullable: Bool = false, segmented: Bool = false)
        case path(directory: Bool), optionalPath(directory: Bool), priorityPattern, applicationID, shortcut
    }
    var key: String
    var title: String
    var kind: Kind = .text
    var hint = ""
    var placeholder = ""
    var unit = ""
    var disabledWhenKeyFalse: String? = nil
    var disabledWhenKeyEmpty: String? = nil
}

private struct SettingsEdit: Identifiable {
    let id = UUID()
    var title: String
    var fields: [SettingsField]
    var values: [String: Any]
    var autoFillTitleFromPath: Bool = false
    var save: ([String: Any]) throws -> Void
}

private struct PendingDeletion: Identifiable {
    let id = UUID()
    let position: Int
    let title: String
    let page: SettingsPage
}

private struct SettingsView: View {
    @ObservedObject var configuration: ConfigurationStore
    let index: FolderIndexController?
    @ObservedObject var navigation: SettingsNavigation
    private var page: SettingsPage { navigation.page }
    @State private var edit: SettingsEdit?
    @State private var pendingDeletion: PendingDeletion?
    @State private var error: String?

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                header
                if let issue = configuration.issue {
                    configIssueBanner(issue)
                }
                pageContent
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .foregroundStyle(ThemeToken.standaloneForeground.color)
        .background(ThemeToken.standaloneBackground.color)
        .tint(ThemeToken.primaryAccent.color)
        .sheet(item: $edit) { SettingsEditor(edit: $0) }
        .alert(L10n.text("无法保存设置"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(L10n.text("好"), role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .alert(
            pendingDeletion.map { L10n.text("删除“%1$@”？", $0.title) } ?? "",
            isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
            presenting: pendingDeletion
        ) { target in
            Button(L10n.text("删除"), role: .destructive) {
                deleteRow(target.position, on: target.page)
                pendingDeletion = nil
            }
            Button(L10n.text("取消"), role: .cancel) { pendingDeletion = nil }
        } message: { _ in
            Text(L10n.text("删除后无法撤销，需重新添加才能恢复。"))
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(SettingsPage.sidebarGroups) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            if let title = group.title {
                                Text(title)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                                    .padding(.horizontal, 10)
                                    .padding(.bottom, 4)
                            }
                            ForEach(group.pages) { item in
                                SettingsSidebarRow(
                                    title: item.title,
                                    icon: item.icon,
                                    badge: item == .feature ? SearchFeatures.current?.settings.badge : nil,
                                    selected: page == item
                                ) {
                                    navigation.page = item
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 12)
            }
            Divider()
            SidebarConfigFooter(url: configuration.url)
        }
        .frame(width: 228)
        .background(ThemeToken.standaloneGridBackground.color)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(page.title)
                    .font(.system(size: 20, weight: .semibold))
                if !page.hint.isEmpty {
                    Text(page.hint)
                        .font(.system(size: 12.5))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                }
            }
            Spacer(minLength: 8)
            if page.isCollection {
                Button {
                    editRow(nil)
                } label: {
                    Label(L10n.text("添加…"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 14)
    }

    private func configIssueBanner(_ issue: ConfigurationIssue) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color(nsColor: .systemRed))
            Text(issue.localizedDescription)
                .font(.system(size: 12.5))
                .foregroundStyle(ThemeToken.standaloneForeground.color)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(L10n.text("打开配置文件")) { NSWorkspace.shared.open(configuration.url) }
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .systemRed).opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .systemRed).opacity(0.30), lineWidth: 1))
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var pageContent: some View {
        switch page {
        case .general:
            general
        case .shortcuts:
            ShortcutsSettingsView(configuration: configuration, onError: { error = $0 })
        case .index:
            EnhancedIndexSettingsView(configuration: configuration, index: index, onError: { error = $0 })
        case .feature:
            SearchFeatures.current?.settingsView(configuration: configuration, openIndex: { navigation.page = .index })
        default:
            collection
        }
    }

    // MARK: - General Page

    private var general: some View {
        let generalConfig = configuration.value.general
        return SettingsForm {
            SettingsCard(L10n.text("启动与外观")) {
                LoginSettingsRow()
                SettingsCardDivider()
                SettingsRow(L10n.text("主题")) {
                    Picker(L10n.text("主题"), selection: setting(["general", "theme"], current: generalConfig.theme)) {
                        Text(L10n.text("浅色")).tag("light")
                        Text(L10n.text("深色")).tag("dark")
                        Text(L10n.text("跟随系统")).tag("system")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }

            SettingsCard(L10n.text("启动器")) {
                SettingsToggleRow(
                    L10n.text("失去焦点时隐藏启动器"),
                    isOn: setting(["general", "hideOnBlur"], current: generalConfig.hideOnBlur)
                )
                SettingsCardDivider()
                SettingsToggleRow(
                    L10n.text("全屏应用中禁用启动热键"),
                    isOn: setting(["general", "ignoreFullScreen"], current: generalConfig.ignoreFullScreen)
                )
                SettingsCardDivider()
                SettingsRow(L10n.text("再次按启动热键")) {
                    Picker(L10n.text("再次按启动热键"), selection: setting(["general", "repeatAction"], current: generalConfig.repeatAction)) {
                        Text(L10n.text("切换到文件搜索窗口")).tag("fileSearch")
                        Text(L10n.text("隐藏启动器")).tag("hide")
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                SettingsCardDivider()
                SettingsRow(
                    L10n.text("启动器位置"),
                    subtitle: generalConfig.launcherPosition == nil
                        ? L10n.text("默认居中显示")
                        : L10n.text("已固定在自定义位置")
                ) {
                    Button(L10n.text("重置启动器位置")) {
                        perform { try configuration.saveLauncherPosition(nil) }
                    }
                    .disabled(generalConfig.launcherPosition == nil)
                }
            }

            SettingsCard(L10n.text("文件窗口")) {
                SettingsToggleRow(
                    L10n.text("切回打开／保存对话框时跳到 Finder 当前目录"),
                    isOn: setting(["general", "autoQuickSwitch"], current: generalConfig.autoQuickSwitch)
                )
                SettingsCardDivider()
                TerminalAppRow(
                    bundleID: generalConfig.terminal,
                    onSelect: { bundleID in
                        perform {
                            let previous = try configuration.settingsObject(at: ["general", "terminal"])
                            try configuration.saveSetting(at: ["general", "terminal"], value: bundleID, expected: previous)
                        }
                    },
                    onError: { error = $0 }
                )
            }

            SettingsCard(L10n.text("权限")) {
                PermissionsSettingsRows(index: index)
            }
        }
    }

    // MARK: - Collection Pages

    private var collection: some View {
        let entries = rows
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if entries.isEmpty {
                    emptyCollectionCard
                } else {
                    SettingsCard {
                        ForEach(Array(entries.enumerated()), id: \.offset) { position, row in
                            if position > 0 { SettingsCardDivider() }
                            SettingsCollectionRow(
                                page: page,
                                row: row,
                                title: rowTitle(row),
                                canMoveUp: page.isOrdered && position > 0,
                                canMoveDown: page.isOrdered && position < entries.count - 1,
                                onToggleEnabled: page.hasEnabledToggle ? { enabled in toggleRowEnabled(position, enabled: enabled) } : nil,
                                onEdit: { editRow(position) },
                                onMoveUp: { moveRow(position, by: -1) },
                                onMoveDown: { moveRow(position, by: 1) },
                                onDelete: {
                                    pendingDeletion = PendingDeletion(position: position, title: rowTitle(row), page: page)
                                }
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: 740, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 4)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var emptyCollectionCard: some View {
        VStack(spacing: 12) {
            Image(systemName: page.icon)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(ThemeToken.foregroundSecondary.color)
            Text(L10n.text("尚未添加项目"))
                .font(.system(size: 13))
                .foregroundStyle(ThemeToken.foregroundSecondary.color)
            Button {
                editRow(nil)
            } label: {
                Label(L10n.text("添加…"), systemImage: "plus")
            }
            .controlSize(.regular)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(ThemeToken.divider.color, lineWidth: 1))
    }

    private var rows: [[String: Any]] {
        // The publisher invalidates the view; currentSettingsObject reads in-memory data including unknown fields.
        _ = configuration.value
        guard let object = try? configuration.currentSettingsObject(at: page.path) else { return [] }
        return collectionRows(object, page: page)
    }

    private func collectionRows(_ object: Any, page: SettingsPage) -> [[String: Any]] {
        if page == .applications {
            return (object as? [String: [String: Any]] ?? [:]).sorted { $0.key < $1.key }.map { key, value in
                var row = value
                row["bundleID"] = key
                return row
            }
        }
        return object as? [[String: Any]] ?? []
    }

    private func rowTitle(_ row: [String: Any]) -> String {
        if page == .applications { return applicationDisplayName(row["bundleID"] as? String ?? "") }
        if page == .priorities { return row["pattern"] as? String ?? "" }
        if page == .commands || page == .actions {
            return ConfigurationDefaults.commandTitle(row["title"] as? String ?? "", builtin: row["builtin"] as? String)
        }
        if page == .filters { return ConfigurationDefaults.filterTitle(row["title"] as? String ?? "", keyword: row["keyword"] as? String ?? "") }
        if page == .favorites { return ConfigurationDefaults.favoriteTitle(row["title"] as? String ?? "", path: row["path"] as? String ?? "") }
        if page == .web { return ConfigurationDefaults.webTitle(row["title"] as? String ?? "", id: row["id"] as? String ?? "") }
        return row["title"] as? String ?? ""
    }

    private func setting<T>(_ path: [String], current: T) -> Binding<T> {
        Binding(get: { current }, set: { next in
            perform {
                let previous = try configuration.settingsObject(at: path)
                try configuration.saveSetting(at: path, value: next, expected: previous)
            }
        })
    }

    private func editRow(_ position: Int?) {
        let selectedPage = page
        perform {
            let previous = try configuration.settingsObject(at: selectedPage.path)
            var entries = collectionRows(previous, page: selectedPage)
            let row = position.map { entries[$0] } ?? newRow(for: selectedPage)
            edit = SettingsEdit(
                title: position == nil ? L10n.text("添加%1$@", selectedPage.title) : L10n.text("编辑%1$@", selectedPage.title),
                fields: fields(for: selectedPage, row: row),
                values: row,
                autoFillTitleFromPath: selectedPage == .favorites || selectedPage == .commands || selectedPage == .actions
            ) { updated in
                if let position { entries[position] = updated } else { entries.append(updated) }
                // Do not mutate the captured draft if validation fails and the user retries.
                defer { entries = collectionRows(previous, page: selectedPage) }
                try saveRows(entries, page: selectedPage, expected: previous)
            }
        }
    }

    private func toggleRowEnabled(_ position: Int, enabled: Bool) {
        let selectedPage = page
        perform {
            let previous = try configuration.settingsObject(at: selectedPage.path)
            var entries = collectionRows(previous, page: selectedPage)
            guard entries.indices.contains(position) else { return }
            entries[position]["enabled"] = enabled
            try saveRows(entries, page: selectedPage, expected: previous)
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
                guard !key.isEmpty, apps[key] == nil else {
                    throw ItemExecutionError(message: L10n.text("请选择应用；同一个应用不能重复添加。"))
                }
                apps[key] = row
            }
            try configuration.saveSetting(at: page.path, value: apps, expected: expected)
        } else {
            try configuration.saveSetting(at: page.path, value: entries, expected: expected)
        }
    }

    private func deleteRow(_ position: Int, on selectedPage: SettingsPage) {
        perform {
            let previous = try configuration.settingsObject(at: selectedPage.path)
            var entries = collectionRows(previous, page: selectedPage)
            guard entries.indices.contains(position) else { return }
            entries.remove(at: position)
            try saveRows(entries, page: selectedPage, expected: previous)
        }
    }

    private func moveRow(_ position: Int, by offset: Int) {
        let selectedPage = page
        perform {
            let previous = try configuration.settingsObject(at: selectedPage.path)
            var entries = collectionRows(previous, page: selectedPage)
            guard entries.indices.contains(position), entries.indices.contains(position + offset) else { return }
            entries.swapAt(position, position + offset)
            try saveRows(entries, page: selectedPage, expected: previous)
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { self.error = error.localizedDescription }
    }
}

// MARK: - Sidebar Subviews

private struct SettingsSidebarRow: View {
    let title: String
    let icon: String
    let badge: String?
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Capsule()
                    .fill(selected ? ThemeToken.primaryAccent.color : .clear)
                    .frame(width: 3, height: 16)
                Image(systemName: icon)
                    .font(.system(size: 13, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? ThemeToken.primaryAccent.color : ThemeToken.foregroundSecondary.color)
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 13, weight: selected ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let badge {
                    Text(badge)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(ThemeToken.standaloneFilterSelected.color, in: Capsule())
                        .fixedSize()
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(
                selected ? ThemeToken.standaloneFilterSelected.color :
                    hovered ? ThemeToken.hoverBackground.color : .clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct SidebarConfigFooter: View {
    let url: URL
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 12))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    Text(L10n.text("打开配置文件"))
                        .font(.system(size: 12))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(hovered ? ThemeToken.hoverBackground.color : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .help(url.path)

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 12))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    .frame(width: 26, height: 26)
                    .contentShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help(L10n.text("在 Finder 中显示配置文件"))
            .accessibilityLabel(L10n.text("在 Finder 中显示配置文件"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}

// MARK: - General Subviews

private struct LoginSettingsRow: View {
    @State private var status = SMAppService.mainApp.status
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(
                L10n.text("登录时启动"),
                subtitle: status == .requiresApproval ? L10n.text("需要在系统登录项中允许轻径 启动。") : nil
            ) {
                HStack(spacing: 10) {
                    Button(L10n.text("系统登录项设置…")) { SMAppService.openSystemSettingsLoginItems() }
                        .controlSize(.small)
                    Toggle(L10n.text("登录时启动"), isOn: Binding(get: {
                        status == .enabled || status == .requiresApproval
                    }, set: { enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                            error = nil
                        } catch { self.error = error.localizedDescription }
                        status = SMAppService.mainApp.status
                    }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
            }
            if let error {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
        .onAppear { status = SMAppService.mainApp.status }
    }
}

private struct TerminalAppRow: View {
    let bundleID: String
    let onSelect: (String) -> Void
    let onError: (String) -> Void

    private static let knownTerminals = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "org.alacritty",
        "co.zeit.hyper"
    ]

    private var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    private var installedKnownTerminals: [(id: String, name: String)] {
        Self.knownTerminals.compactMap { id in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
            return (id, url.deletingPathExtension().lastPathComponent)
        }
    }

    var body: some View {
        SettingsRow(L10n.text("终端应用"), subtitle: appURL == nil ? bundleID : nil) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    if let appURL {
                        FileIconView(path: appURL.path, isFolder: false)
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "terminal")
                            .font(.system(size: 13))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                            .frame(width: 18, height: 18)
                    }
                    Text(applicationDisplayName(bundleID))
                        .font(.system(size: 13))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        .lineLimit(1)
                }
                .help(bundleID)

                Menu(L10n.text("选择…")) {
                    let known = installedKnownTerminals
                    if !known.isEmpty {
                        ForEach(known, id: \.id) { item in
                            Button {
                                onSelect(item.id)
                            } label: {
                                if item.id == bundleID {
                                    Label(item.name, systemImage: "checkmark")
                                } else {
                                    Text(item.name)
                                }
                            }
                        }
                        Divider()
                    }
                    Button(L10n.text("选择其他应用…")) { chooseCustomApp() }
                }
                .fixedSize()
            }
        }
    }

    private func chooseCustomApp() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let id = Bundle(url: url)?.bundleIdentifier else {
            onError(L10n.text("所选应用没有有效的应用标识。"))
            return
        }
        onSelect(id)
    }
}

private struct PermissionsSettingsRows: View {
    let index: FolderIndexController?
    @State private var accessibility = AXIsProcessTrusted()
    @State private var fullDiskAccess = FolderIndexController.hasFullDiskAccess()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(
                L10n.text("辅助功能"),
                subtitle: L10n.text("用于全局热键和文件窗口集成。")
            ) {
                HStack(spacing: 10) {
                    SettingsStatusBadge(
                        text: accessibility ? L10n.text("已授权") : L10n.text("未授权"),
                        icon: accessibility ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        tone: accessibility ? .positive : .warning
                    )
                    Button(L10n.text("辅助功能设置…")) { PermissionWindow.openPrivacySettings() }
                }
            }
            SettingsCardDivider()
            SettingsRow(
                L10n.text("完全磁盘访问"),
                subtitle: L10n.text("仅在使用增强索引时需要。")
            ) {
                HStack(spacing: 10) {
                    SettingsStatusBadge(
                        text: fullDiskAccess ? L10n.text("已授权") : L10n.text("未授权"),
                        icon: fullDiskAccess ? "checkmark.circle.fill" : "lock.fill",
                        tone: fullDiskAccess ? .positive : .neutral
                    )
                    Button(L10n.text("前往完全磁盘访问")) {
                        if let index { index.showPermission() }
                        else { PermissionWindow.openPrivacySettings("AllFiles") }
                    }
                }
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func refresh() {
        accessibility = AXIsProcessTrusted()
        fullDiskAccess = FolderIndexController.hasFullDiskAccess()
    }
}

// MARK: - Shortcuts Page

private struct ShortcutsSettingsView: View {
    @ObservedObject var configuration: ConfigurationStore
    let onError: (String) -> Void
    @State private var customLauncherMode = false

    private var launcherHotkey: String { configuration.value.hotkeys.launcher }
    private var isDoubleCommand: Bool { launcherHotkey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "doublecommand" }

    var body: some View {
        SettingsForm {
            SettingsCard(L10n.text("启动快捷键")) {
                SettingsRow(L10n.text("启动器")) {
                    Picker(L10n.text("启动器"), selection: Binding(
                        get: { customLauncherMode ? "custom" : "doubleCommand" },
                        set: { mode in
                            if mode == "doubleCommand" {
                                customLauncherMode = false
                                if !isDoubleCommand { saveHotkey("launcher", value: "doubleCommand") }
                            } else {
                                customLauncherMode = true
                            }
                        }
                    )) {
                        Text(L10n.text("双击 ⌘")).tag("doubleCommand")
                        Text(L10n.text("自定义组合键")).tag("custom")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                if customLauncherMode {
                    SettingsCardDivider()
                    SettingsRow(
                        L10n.text("组合键"),
                        subtitle: L10n.text("组合键需包含修饰键（如 ⌘、⌥、⌃）或使用 F1–F20。")
                    ) {
                        ShortcutRecorderView(
                            value: isDoubleCommand ? "" : launcherHotkey,
                            placeholder: L10n.text("点击录制快捷键"),
                            allowClear: false,
                            requireModifiersOrFunctionKey: true
                        ) { recorded in
                            saveHotkey("launcher", value: recorded)
                        }
                    }
                }
                SettingsCardDivider()
                SettingsRow(
                    L10n.text("目录菜单"),
                    subtitle: L10n.text("在文件窗口中呼出目录菜单；留空表示不设置。")
                ) {
                    ShortcutRecorderView(
                        value: configuration.value.hotkeys.menu,
                        placeholder: L10n.text("未设置"),
                        allowClear: true,
                        requireModifiersOrFunctionKey: true
                    ) { recorded in
                        saveHotkey("menu", value: recorded)
                    }
                }
            }

            SettingsCard(
                L10n.text("固定快捷键"),
                subtitle: L10n.text("命令和文件动作的快捷键在各自页面编辑。")
            ) {
                SettingsRow(L10n.text("跳到 Finder 当前目录")) { KeycapBadge(text: "⌘G") }
                SettingsCardDivider()
                SettingsRow(L10n.text("上一个／下一个结果")) { KeycapBadge(text: "↑ / ↓") }
                SettingsCardDivider()
                SettingsRow(L10n.text("文件预览")) { KeycapBadge(text: "⌥P") }
                SettingsCardDivider()
                SettingsRow(L10n.text("动作菜单")) { KeycapBadge(text: "→ / ⌘O") }
            }
        }
        .onAppear { customLauncherMode = !isDoubleCommand }
        .onChange(of: launcherHotkey) { _, next in
            customLauncherMode = next.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "doublecommand"
        }
    }

    private func saveHotkey(_ key: String, value: String) {
        do {
            let previous = try configuration.settingsObject(at: ["hotkeys", key])
            try configuration.saveSetting(at: ["hotkeys", key], value: value, expected: previous)
        } catch {
            onError(error.localizedDescription)
        }
    }
}

// MARK: - Enhanced Index Page

private struct EnhancedIndexSettingsView: View {
    @ObservedObject var configuration: ConfigurationStore
    let index: FolderIndexController?
    let onError: (String) -> Void

    @State private var newExcludedName = ""
    @State private var excludedError: String?

    private var fileSearch: FileSearchConfiguration { configuration.value.fileSearch }
    private var userDirectories: [String] { fileSearch.enhancedIndexDirectories }
    private var autoIncludedDirectories: [String] {
        let userCanonical = Set(userDirectories.map(canonicalPath))
        return fileSearch.includingChatFiles.enhancedIndexDirectories.filter {
            !userCanonical.contains(canonicalPath($0))
        }
    }

    var body: some View {
        SettingsForm {
            SettingsCard(L10n.text("索引状态")) {
                SettingsToggleRow(
                    L10n.text("启用增强索引"),
                    subtitle: L10n.text("普通文件搜索使用 Spotlight。增强索引用于指定目录的拼音首字母和模糊搜索，需要完全磁盘访问权限。"),
                    isOn: Binding(
                        get: { fileSearch.enhancedIndexEnabled },
                        set: { enabled in
                            do {
                                let previous = try configuration.settingsObject(at: ["fileSearch", "enhancedIndexEnabled"])
                                try configuration.saveSetting(at: ["fileSearch", "enhancedIndexEnabled"], value: enabled, expected: previous)
                            } catch { onError(error.localizedDescription) }
                        }
                    )
                )
                if let index {
                    SettingsCardDivider()
                    IndexSettingsStatusRow(index: index, enabled: fileSearch.enhancedIndexEnabled)
                }
            }

            SettingsCard(
                L10n.text("索引目录"),
                subtitle: L10n.text("常用聊天软件的文件目录会自动纳入，隐藏和不索引规则仍然生效。")
            ) {
                if userDirectories.isEmpty && autoIncludedDirectories.isEmpty {
                    Text(L10n.text("尚未添加项目"))
                        .font(.system(size: 13))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        .padding(16)
                } else {
                    ForEach(Array(userDirectories.enumerated()), id: \.offset) { position, directory in
                        if position > 0 { SettingsCardDivider() }
                        indexDirectoryRow(directory: directory, removable: true, position: position)
                    }
                    ForEach(Array(autoIncludedDirectories.enumerated()), id: \.offset) { offset, directory in
                        if !userDirectories.isEmpty || offset > 0 { SettingsCardDivider() }
                        indexDirectoryRow(directory: directory, removable: false, position: offset)
                    }
                }
                SettingsCardDivider(inset: 0)
                HStack {
                    Button {
                        addDirectories()
                    } label: {
                        Label(L10n.text("添加目录…"), systemImage: "plus")
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }

            SettingsCard(L10n.text("默认排除"), subtitle: L10n.text("要索引以下目录，请在“索引目录”中单独添加。")) {
                SettingsRow(L10n.text("目录名称（不区分大小写）")) {
                    Text(FileSearchConfiguration.skippedDirectoryNames.joined(separator: "  "))
                        .font(.system(size: 12, design: .monospaced))
                }
                SettingsCardDivider()
                SettingsRow(L10n.text("目录前缀")) {
                    Text(L10n.text("以点（.）开头的目录"))
                }
                SettingsCardDivider()
                SettingsRow(L10n.text("指定路径")) {
                    Text(FileSearchConfiguration.skippedDirectoryPaths.joined(separator: "\n"))
                        .font(.system(size: 12, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                }
            }

            SettingsCard(L10n.text("排除目录名称")) {
                VStack(alignment: .leading, spacing: 12) {
                    if !fileSearch.enhancedIndexExcludedDirectories.isEmpty {
                        SettingsFlowLayout(spacing: 6) {
                            ForEach(Array(fileSearch.enhancedIndexExcludedDirectories.enumerated()), id: \.offset) { position, name in
                                HStack(spacing: 5) {
                                    Text(name)
                                        .font(.system(size: 12, design: .monospaced))
                                    Button {
                                        removeExcludedName(at: position)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(L10n.text("移除"))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(ThemeToken.standaloneFilterSelected.color, in: Capsule())
                                .overlay(Capsule().stroke(ThemeToken.divider.color, lineWidth: 1))
                            }
                        }
                    }
                    HStack(spacing: 8) {
                        TextField(L10n.text("输入目录名称，例如 vendor"), text: $newExcludedName)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 240)
                            .onSubmit(addExcludedName)
                        Button(L10n.text("添加"), action: addExcludedName)
                            .disabled(newExcludedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let excludedError {
                        Text(excludedError)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(nsColor: .systemRed))
                    }
                }
                .padding(16)
            }
        }
    }

    private func indexDirectoryRow(directory: String, removable: Bool, position: Int) -> some View {
        let expanded = (directory as NSString).expandingTildeInPath
        let display = abbreviatedHomePath(directory)
        let cannotRemoveLast = fileSearch.enhancedIndexEnabled && userDirectories.count <= 1
        return HStack(spacing: 10) {
            FileIconView(path: expanded, isFolder: true)
                .frame(width: 18, height: 18)
            Text(display)
                .font(.system(size: 13))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(expanded)
            Spacer(minLength: 8)
            if removable {
                Button {
                    removeDirectory(at: position)
                } label: {
                    Image(systemName: "minus.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(cannotRemoveLast ? ThemeToken.foregroundCue.color : ThemeToken.foregroundSecondary.color)
                }
                .buttonStyle(.plain)
                .disabled(cannotRemoveLast)
                .help(cannotRemoveLast ? L10n.text("开启增强索引时至少指定一个目录") : L10n.text("移除"))
                .accessibilityLabel(L10n.text("移除"))
            } else {
                SettingsStatusBadge(text: L10n.text("自动纳入"), tone: .neutral)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    private func addDirectories() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        do {
            let previous = try configuration.settingsObject(at: ["fileSearch", "enhancedIndexDirectories"])
            var list = previous as? [String] ?? userDirectories
            var existing = Set(list.map(canonicalPath))
            var changed = false
            for url in panel.urls {
                let canonical = canonicalPath(url.path)
                if existing.insert(canonical).inserted {
                    list.append(abbreviatedHomePath(url.path))
                    changed = true
                }
            }
            guard changed else { return }
            try configuration.saveSetting(at: ["fileSearch", "enhancedIndexDirectories"], value: list, expected: previous)
        } catch {
            onError(error.localizedDescription)
        }
    }

    private func removeDirectory(at position: Int) {
        do {
            let previous = try configuration.settingsObject(at: ["fileSearch", "enhancedIndexDirectories"])
            var list = previous as? [String] ?? userDirectories
            guard list.indices.contains(position) else { return }
            list.remove(at: position)
            try configuration.saveSetting(at: ["fileSearch", "enhancedIndexDirectories"], value: list, expected: previous)
        } catch {
            onError(error.localizedDescription)
        }
    }

    private func addExcludedName() {
        let trimmed = newExcludedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed != ".", trimmed != "..", !trimmed.contains("/"), !trimmed.contains("\0") else {
            excludedError = L10n.text("排除项须为目录名称，不能包含路径分隔符")
            return
        }
        do {
            let previous = try configuration.settingsObject(at: ["fileSearch", "enhancedIndexExcludedDirectories"])
            var list = previous as? [String] ?? fileSearch.enhancedIndexExcludedDirectories
            if list.contains(trimmed) {
                excludedError = nil
                newExcludedName = ""
                return
            }
            list.append(trimmed)
            try configuration.saveSetting(at: ["fileSearch", "enhancedIndexExcludedDirectories"], value: list, expected: previous)
            excludedError = nil
            newExcludedName = ""
        } catch {
            excludedError = error.localizedDescription
        }
    }

    private func removeExcludedName(at position: Int) {
        do {
            let previous = try configuration.settingsObject(at: ["fileSearch", "enhancedIndexExcludedDirectories"])
            var list = previous as? [String] ?? fileSearch.enhancedIndexExcludedDirectories
            guard list.indices.contains(position) else { return }
            list.remove(at: position)
            try configuration.saveSetting(at: ["fileSearch", "enhancedIndexExcludedDirectories"], value: list, expected: previous)
            excludedError = nil
        } catch {
            onError(error.localizedDescription)
        }
    }
}

private struct IndexSettingsStatusRow: View {
    @ObservedObject var index: FolderIndexController
    let enabled: Bool
    @State private var diagnosis = ""
    @State private var diagnosing = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                statusLeadingIcon
                VStack(alignment: .leading, spacing: 2) {
                    Text(index.message)
                        .font(.system(size: 13))
                    if enabled && !index.isPreparing && !index.needsPermission {
                        Text(L10n.text("已索引 %1$@ 个项目", index.entryCount.formatted()))
                            .font(.system(size: 11.5))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    }
                }
                Spacer(minLength: 8)
                if index.needsPermission {
                    Button(L10n.text("授权完全磁盘访问…")) { index.showPermission() }
                }
                Button {
                    do { try index.rebuild(); error = nil }
                    catch { self.error = error.localizedDescription }
                } label: {
                    Label(L10n.text("重建索引"), systemImage: "arrow.clockwise")
                }
                .disabled(!enabled || index.isPreparing || index.needsPermission)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            HStack {
                Text(diagnosis).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(L10n.text("检查文件索引…")) {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.begin { response in
                        guard response == .OK, let url = panel.url else { return }
                        diagnosing = true
                        diagnosis = L10n.text("加载中")
                        Task {
                            let result = await index.diagnose(url)
                            diagnosis = url.lastPathComponent + " · " + result
                            diagnosing = false
                        }
                    }
                }.disabled(diagnosing)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 11)
            if let error {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
        }
    }

    @ViewBuilder
    private var statusLeadingIcon: some View {
        if index.isPreparing {
            ProgressView().controlSize(.small).frame(width: 18, height: 18)
        } else if index.needsPermission {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color(nsColor: .systemOrange))
                .frame(width: 18, height: 18)
        } else if enabled {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color(nsColor: .systemGreen))
                .frame(width: 18, height: 18)
        } else {
            Image(systemName: "pause.circle")
                .foregroundStyle(ThemeToken.foregroundSecondary.color)
                .frame(width: 18, height: 18)
        }
    }
}

// MARK: - Collection Row View

private struct SettingsCollectionRow: View {
    let page: SettingsPage
    let row: [String: Any]
    let title: String
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onToggleEnabled: ((Bool) -> Void)?
    let onEdit: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onDelete: () -> Void

    @State private var hovered = false

    private var isEnabled: Bool {
        (row["enabled"] as? Bool) ?? true
    }

    var body: some View {
        HStack(spacing: 12) {
            leadingVisual
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(titleFont)
                        .lineLimit(1)
                        .truncationMode(page == .priorities ? .middle : .tail)
                    titleBadge
                }
                if let subtitle = subtitleText, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        .lineLimit(1)
                        .truncationMode(page == .favorites || page == .web ? .middle : .tail)
                }
            }
            .opacity(isEnabled ? 1 : 0.52)
            .frame(maxWidth: .infinity, alignment: .leading)

            trailingMetadata
                .opacity(isEnabled ? 1 : 0.52)

            if let onToggleEnabled {
                Toggle(title, isOn: Binding(get: { isEnabled }, set: { onToggleEnabled($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel(L10n.text("启用"))
            }

            Button(L10n.text("编辑"), action: onEdit)
                .controlSize(.small)

            Menu {
                if page.isOrdered {
                    Button(L10n.text("上移"), action: onMoveUp).disabled(!canMoveUp)
                    Button(L10n.text("下移"), action: onMoveDown).disabled(!canMoveDown)
                    Divider()
                }
                Button(L10n.text("删除"), role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(L10n.text("%1$@的更多操作", title))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(hovered ? ThemeToken.hoverBackground.color : .clear)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture(count: 2, perform: onEdit)
    }

    private var titleFont: Font {
        if page == .priorities && (row["kind"] as? String) == "regex" {
            return .system(size: 12.5, weight: .medium, design: .monospaced)
        }
        return .system(size: 13, weight: .medium)
    }

    @ViewBuilder
    private var leadingVisual: some View {
        switch page {
        case .filters:
            let keyword = row["keyword"] as? String ?? ""
            keywordPill(keyword.isEmpty ? "—" : "\(keyword):")
                .opacity(isEnabled ? 1 : 0.52)
        case .snippets:
            keywordPill(";" + (row["keyword"] as? String ?? ""))
                .opacity(isEnabled ? 1 : 0.52)
        case .web, .commands:
            let keyword = row["keyword"] as? String ?? ""
            keywordPill(keyword.isEmpty ? "—" : keyword)
                .opacity(isEnabled ? 1 : 0.52)
        case .priorities:
            let isRegex = (row["kind"] as? String) == "regex"
            Image(systemName: isRegex ? "curlybraces" : "folder")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ThemeToken.foregroundSecondary.color)
                .frame(width: 26, height: 26)
                .background(ThemeToken.standaloneFilterSelected.color, in: RoundedRectangle(cornerRadius: 6))
        case .actions:
            Image(systemName: actionIcon(for: row["builtin"] as? String))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ThemeToken.foregroundSecondary.color)
                .frame(width: 26, height: 26)
                .background(ThemeToken.standaloneFilterSelected.color, in: RoundedRectangle(cornerRadius: 6))
                .opacity(isEnabled ? 1 : 0.52)
        case .favorites:
            let path = ((row["path"] as? String ?? "") as NSString).expandingTildeInPath
            FileIconView(path: path, isFolder: true)
                .frame(width: 22, height: 22)
        case .applications:
            let bundleID = row["bundleID"] as? String ?? ""
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                FileIconView(path: url.path, isFolder: false)
                    .frame(width: 24, height: 24)
                    .opacity(isEnabled ? 1 : 0.52)
            } else {
                Image(systemName: "app.dashed")
                    .font(.system(size: 16))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    .frame(width: 24, height: 24)
                    .opacity(isEnabled ? 1 : 0.52)
            }
        default:
            EmptyView()
        }
    }

    private func keywordPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            .foregroundStyle(ThemeToken.standaloneForeground.color)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .frame(minWidth: 46)
            .background(ThemeToken.standaloneFilterSelected.color, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(ThemeToken.divider.color, lineWidth: 1))
    }

    @ViewBuilder
    private var titleBadge: some View {
        switch page {
        case .commands, .actions:
            if row["builtin"] is String {
                SettingsStatusBadge(text: L10n.text("内置"), tone: .neutral)
            } else if row["openWith"] as? Bool == true {
                SettingsStatusBadge(text: L10n.text("打开方式"), tone: .neutral)
            } else if (row["arguments"] as? [String])?.contains("{action_paths}") == true {
                SettingsStatusBadge(text: L10n.text("支持多选"), tone: .neutral)
            }
        case .web:
            if let provider = row["suggestionProvider"] as? String, !provider.isEmpty {
                let label = provider == "google" ? "Google" : provider == "bing" ? "Bing" : provider == "baidu" ? L10n.text("百度") : provider
                SettingsStatusBadge(text: L10n.text("搜索建议：%1$@", label), tone: .accent)
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var trailingMetadata: some View {
        switch page {
        case .priorities:
            priorityBadge(for: row["level"] as? String ?? "")
        case .commands, .actions:
            if let hotkey = row["hotkey"] as? String, !hotkey.isEmpty {
                KeycapBadge(text: ShortcutBinding.displayName(hotkey))
            }
        default:
            EmptyView()
        }
    }

    private var subtitleText: String? {
        switch page {
        case .filters:
            return filterSummary(row)
        case .priorities:
            return (row["kind"] as? String) == "regex" ? L10n.text("文件名正则表达式") : L10n.text("文件夹路径")
        case .web:
            return row["url"] as? String
        case .snippets:
            let template = SnippetTemplate(row["text"] as? String ?? "")
            var labels = template.fields
            if template.usesClipboard { labels.append(L10n.text("使用剪贴板")) }
            return labels.isEmpty ? nil : labels.joined(separator: " · ")
        case .commands, .actions:
            if let program = row["programPath"] as? String, !program.isEmpty {
                if page == .actions {
                    var scope = row["actionExtensions"] as? String ?? ""
                    if scope.isEmpty {
                        switch row["actionTarget"] as? String {
                        case "folder": scope = L10n.text("仅文件夹")
                        case "file": scope = L10n.text("仅文件")
                        default: break
                        }
                    }
                    if !scope.isEmpty { return scope + " · " + abbreviatedHomePath(program) }
                }
                return abbreviatedHomePath(program)
            }
            if let hotkey = row["hotkey"] as? String, !hotkey.isEmpty {
                return hotkeyScopeTitle(row["hotkeyScope"] as? String ?? "Local")
            }
            return page == .actions ? L10n.text("未设置快捷键") : nil
        case .favorites:
            return row["path"] as? String
        case .applications:
            return applicationSummary(row)
        default:
            return nil
        }
    }

    private func filterSummary(_ row: [String: Any]) -> String {
        var parts: [String] = []
        let files = row["searchForFiles"] as? Bool ?? true
        let folders = row["searchForFolders"] as? Bool ?? true
        if files && !folders { parts.append(L10n.text("仅文件")) }
        else if !files && folders { parts.append(L10n.text("仅文件夹")) }
        if let rawExt = row["extensions"] as? String {
            let exts = rawExt.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if !exts.isEmpty {
                let preview = exts.prefix(4).joined(separator: ", ")
                parts.append(exts.count > 4 ? "\(preview)… (\(exts.count))" : preview)
            }
        }
        if let rawFolders = row["searchInFolders"] as? String {
            let folders = rawFolders.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if !folders.isEmpty { parts.append(folders.joined(separator: ", ")) }
        }
        if let days = row["dateModifiedRange"] as? Int, days > 0 {
            parts.append(L10n.text("最近 %1$@ 天", String(days)))
        }
        if let extra = row["extraQuery"] as? String, !extra.trimmingCharacters(in: .whitespaces).isEmpty {
            parts.append(extra)
        }
        return parts.joined(separator: " · ")
    }

    private func applicationSummary(_ row: [String: Any]) -> String {
        let bundleID = row["bundleID"] as? String ?? ""
        guard isEnabled else {
            return "\(bundleID) · \(L10n.text("已停用"))"
        }
        var disabled: [String] = []
        if row["typeToSearch"] as? Bool == false { disabled.append(L10n.text("直接输入搜索")) }
        if row["middleClick"] as? Bool == false { disabled.append(L10n.text("中键打开目录菜单")) }
        if row["doubleClickBlank"] as? Bool == false { disabled.append(L10n.text("双击空白打开目录菜单")) }
        if disabled.isEmpty { return bundleID }
        return "\(bundleID) · \(L10n.text("已关闭：%1$@", disabled.joined(separator: L10n.text("列表分隔符"))))"
    }

    private func priorityBadge(for level: String) -> SettingsStatusBadge {
        switch level {
        case "high": SettingsStatusBadge(text: L10n.text("高优先级"), tone: .accent)
        case "normal": SettingsStatusBadge(text: L10n.text("普通"), tone: .neutral)
        case "low": SettingsStatusBadge(text: L10n.text("低优先级"), tone: .neutral)
        case "ignore": SettingsStatusBadge(text: L10n.text("隐藏结果"), tone: .warning)
        case "notIndex": SettingsStatusBadge(text: L10n.text("不索引"), tone: .danger)
        default: SettingsStatusBadge(text: level, tone: .neutral)
        }
    }

    private func actionIcon(for builtin: String?) -> String {
        switch builtin {
        case "reveal": "folder"
        case "copy": "doc.on.doc"
        case "cut": "scissors"
        case "copyPath": "link"
        case "copyName": "textformat"
        case "editInVSCode": "chevron.left.forwardslash.chevron.right"
        default: "bolt"
        }
    }

    private func hotkeyScopeTitle(_ scope: String) -> String {
        switch scope {
        case "FileManager": L10n.text("文件管理器")
        case "Global": L10n.text("搜索窗口与文件管理器")
        default: L10n.text("搜索窗口")
        }
    }
}

// MARK: - Collection Defaults & Field Specs

private func newRow(for page: SettingsPage) -> [String: Any] {
    switch page {
    case .snippets:
        return ["id": UUID().uuidString, "title": "", "keyword": "", "text": "", "enabled": true]
    case .web:
        return ["id": UUID().uuidString, "title": "", "keyword": "", "url": "https://", "suggestionProvider": NSNull(), "enabled": true]
    case .commands, .actions:
        var row: [String: Any] = ["id": UUID().uuidString, "title": "", "keyword": "", "programPath": "", "arguments": [String](),
                "workingDirectory": NSNull(), "silent": false, "hotkey": NSNull(), "hotkeyScope": "Local", "builtin": NSNull(), "enabled": true]
        if page == .actions {
            row["actionTarget"] = "any"
            row["actionExtensions"] = ""
            row["openWith"] = false
        }
        return row
    case .filters:
        return ["title": "", "keyword": "", "searchForFiles": true, "searchForFolders": true,
                "extensions": "", "searchInFolders": "", "extraQuery": "", "dateModifiedRange": NSNull()]
    case .priorities:
        return ["kind": "folder", "pattern": "", "level": "ignore"]
    case .favorites:
        return ["title": "", "path": ""]
    case .applications:
        return ["bundleID": "", "enabled": true, "middleClick": true, "doubleClickBlank": true, "typeToSearch": true]
    default:
        return [:]
    }
}

private func fields(for page: SettingsPage, row: [String: Any]) -> [SettingsField] {
    let title = SettingsField(key: "title", title: L10n.text("名称"))
    let keyword = SettingsField(key: "keyword", title: L10n.text("关键词"), kind: .compactText)
    let enabled = SettingsField(key: "enabled", title: L10n.text("启用"), kind: .toggle)
    switch page {
    case .snippets:
        return [
            enabled, title,
            SettingsField(key: "keyword", title: L10n.text("关键词"), kind: .compactText,
                          hint: L10n.text("无需填写分号。例如填 addr，在启动器输入 ;addr。"), placeholder: "addr"),
            SettingsField(key: "text", title: L10n.text("正文"), kind: .multiline,
                          hint: L10n.text("支持多行、{date:yyyy-MM-dd}、{time} 和 {input:姓名}。{clipboard} 在使用时读取剪贴板文本。"))
        ]
    case .web:
        return [
            enabled,
            title,
            keyword,
            SettingsField(key: "url", title: L10n.text("网址"),
                          hint: L10n.text("用 {query} 表示搜索内容；不含此占位符时直接打开网页。"),
                          placeholder: "https://example.com/search?q={query}"),
            SettingsField(key: "suggestionProvider", title: L10n.text("搜索建议"), kind: .choice([
                ("", L10n.text("搜索建议：关闭")), ("google", "Google"), ("bing", "Bing"), ("baidu", L10n.text("百度"))
            ], nullable: true))
        ]
    case .commands, .actions:
        var result = [enabled, title]
        if page == .commands { result.append(keyword) }
        if row["builtin"] as? String == nil {
            if page == .actions {
                result += [
                    SettingsField(key: "actionTarget", title: L10n.text("适用对象"), kind: .choice([
                        ("any", L10n.text("文件和文件夹")), ("file", L10n.text("仅文件")), ("folder", L10n.text("仅文件夹"))
                    ])),
                    SettingsField(key: "actionExtensions", title: L10n.text("扩展名"),
                                  hint: L10n.text("留空不限。填写后只匹配这些文件，忽略大小写。"), placeholder: "jpg;png;webp"),
                    SettingsField(key: "openWith", title: L10n.text("用指定应用打开所选项目"), kind: .toggle)
                ]
            }
            result += [
                SettingsField(key: "programPath", title: L10n.text("程序"), kind: .path(directory: false),
                              hint: L10n.text("选择应用或可执行文件。")),
                SettingsField(key: "arguments", title: L10n.text("参数"), kind: .arguments,
                              hint: page == .actions
                                ? L10n.text("多选用 {action_paths} 单独一项，每条路径各占一个参数。单选可用 {action_path}、{action_dir}、{action_name}、{action_stem}、{action_ext}。另支持 {query}、{current_folder}、{selected_file}。")
                                : L10n.text("每项作为一个参数原样传递，无需添加 shell 引号。支持 {query}、{current_folder}、{selected_file}。")),
                SettingsField(key: "workingDirectory", title: L10n.text("工作目录"), kind: .optionalPath(directory: true),
                              hint: L10n.text("可留空；使用绝对路径或 ~/ 路径。打开 .app 时不支持指定工作目录。")),
                SettingsField(key: "silent", title: L10n.text("静默运行"), kind: .toggle)
            ]
        }
        result += [
            SettingsField(key: "hotkey", title: L10n.text("快捷键"), kind: .shortcut,
                          hint: L10n.text("留空表示不设置。")),
            SettingsField(key: "hotkeyScope", title: L10n.text("快捷键适用范围"),
                          kind: .choice([
                            ("Local", L10n.text("搜索窗口")),
                            ("FileManager", L10n.text("文件管理器")),
                            ("Global", L10n.text("搜索窗口与文件管理器"))
                          ]),
                          disabledWhenKeyEmpty: "hotkey")
        ]
        return result
    case .filters:
        return [
            title,
            keyword,
            SettingsField(key: "searchForFiles", title: L10n.text("包含文件"), kind: .toggle),
            SettingsField(key: "searchForFolders", title: L10n.text("包含文件夹"), kind: .toggle),
            SettingsField(key: "extensions", title: L10n.text("扩展名"), kind: .multiline,
                          hint: L10n.text("用分号分隔，例如 pdf;docx;md。留空不限。")),
            SettingsField(key: "searchInFolders", title: L10n.text("搜索目录"), kind: .folderList,
                          hint: L10n.text("用分号分隔绝对路径或 ~/ 路径。留空不限。")),
            SettingsField(key: "dateModifiedRange", title: L10n.text("最近修改天数"), kind: .optionalNumber,
                          hint: L10n.text("正整数；留空不限。"), unit: L10n.text("天")),
            SettingsField(key: "extraQuery", title: L10n.text("附加搜索条件"),
                          hint: L10n.text("自动附加到查询中的搜索文本，可留空。"))
        ]
    case .priorities:
        return [
            SettingsField(key: "kind", title: L10n.text("匹配方式"), kind: .choice([
                ("folder", L10n.text("文件夹路径")), ("regex", L10n.text("文件名正则表达式"))
            ], segmented: true)),
            SettingsField(key: "pattern", title: L10n.text("匹配内容"), kind: .priorityPattern),
            SettingsField(key: "level", title: L10n.text("优先级"), kind: .choice([
                ("high", L10n.text("高")), ("normal", L10n.text("普通")), ("low", L10n.text("低")),
                ("ignore", L10n.text("隐藏结果")), ("notIndex", L10n.text("不索引"))
            ]))
        ]
    case .favorites:
        return [
            title,
            SettingsField(key: "path", title: L10n.text("目录"), kind: .path(directory: true))
        ]
    case .applications:
        return [
            SettingsField(key: "bundleID", title: L10n.text("应用"), kind: .applicationID),
            enabled,
            SettingsField(key: "typeToSearch", title: L10n.text("直接输入搜索"), kind: .toggle, disabledWhenKeyFalse: "enabled"),
            SettingsField(key: "middleClick", title: L10n.text("中键打开目录菜单"), kind: .toggle, disabledWhenKeyFalse: "enabled"),
            SettingsField(key: "doubleClickBlank", title: L10n.text("双击空白打开目录菜单"), kind: .toggle, disabledWhenKeyFalse: "enabled")
        ]
    default:
        return []
    }
}

// MARK: - Modal Sheet Editor

private struct SettingsEditor: View {
    let edit: SettingsEdit
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: Any]
    @State private var error: String?

    private let labelWidth: CGFloat = 148

    init(edit: SettingsEdit) {
        self.edit = edit
        _values = State(initialValue: edit.values)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(edit.title)
                    .font(.system(size: 16, weight: .semibold))
                if values["builtin"] is String {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 12))
                        Text(L10n.text("这是内置功能，可调整名称、启用状态和快捷键。"))
                            .font(.system(size: 12))
                    }
                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Divider()

            ViewThatFits(in: .vertical) {
                formBody
                ScrollView { formBody }
                    .frame(height: 460)
            }

            if let error {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .padding(.top, 1)
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .systemRed).opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }

            Divider()

            HStack {
                Spacer()
                Button(L10n.text("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("保存")) { save() }.keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 560)
        .foregroundStyle(ThemeToken.standaloneForeground.color)
        .background(ThemeToken.standaloneBackground.color)
        .tint(ThemeToken.primaryAccent.color)
        .interactiveDismissDisabled()
    }

    private var groupedFields: [[SettingsField]] {
        var groups: [[SettingsField]] = []
        for field in edit.fields {
            if values["openWith"] as? Bool == true {
                if field.key == "arguments", (values["arguments"] as? [String] ?? []).isEmpty { continue }
                if field.key == "workingDirectory", text(field.key).wrappedValue.isEmpty { continue }
            }
            if field.key == "actionExtensions", values["actionTarget"] as? String == "folder", text(field.key).wrappedValue.isEmpty { continue }
            if case .toggle = field.kind, let last = groups.last, case .toggle = last.first?.kind {
                groups[groups.count - 1].append(field)
            } else {
                groups.append([field])
            }
        }
        return groups
    }

    private var formBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(groupedFields.enumerated()), id: \.offset) { _, group in
                if group.count > 1 {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(group.enumerated()), id: \.element.key) { index, field in
                            if index > 0 { SettingsCardDivider(inset: 12) }
                            let disabled = isFieldDisabled(field)
                            toggleRowContent(field)
                                .disabled(disabled)
                                .opacity(disabled ? 0.48 : 1)
                        }
                    }
                    .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThemeToken.divider.color, lineWidth: 1))
                } else if let field = group.first {
                    let disabled = isFieldDisabled(field)
                    fieldRow(field)
                        .disabled(disabled)
                        .opacity(disabled ? 0.48 : 1)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toggleRowContent(_ field: SettingsField) -> some View {
        HStack(spacing: 12) {
            Text(field.title)
                .font(.system(size: 13))
            Spacer()
            Toggle(field.title, isOn: Binding(
                get: { values[field.key] as? Bool ?? false },
                set: { values[field.key] = $0 }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func isFieldDisabled(_ field: SettingsField) -> Bool {
        if let key = field.disabledWhenKeyFalse, (values[key] as? Bool) == false { return true }
        if let key = field.disabledWhenKeyEmpty, text(key).wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }

    @ViewBuilder
    private func fieldRow(_ field: SettingsField) -> some View {
        switch field.kind {
        case .toggle:
            toggleRowContent(field)
                .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThemeToken.divider.color, lineWidth: 1))

        case .choice(let choices, _, let segmented):
            labeledRow(field.title, hint: field.hint) {
                if segmented {
                    Picker(field.title, selection: text(field.key)) {
                        ForEach(choices, id: \.0) { key, title in Text(title).tag(key) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                } else {
                    Picker(field.title, selection: text(field.key)) {
                        ForEach(choices, id: \.0) { key, title in Text(title).tag(key) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }

        case .compactText:
            labeledRow(field.title, hint: field.hint) {
                TextField(field.placeholder, text: text(field.key))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 160)
                    .accessibilityLabel(field.title)
            }

        case .optionalNumber:
            labeledRow(field.title, hint: field.hint) {
                HStack(spacing: 6) {
                    TextField(field.placeholder, text: text(field.key))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 92)
                        .accessibilityLabel(field.title)
                    if !field.unit.isEmpty {
                        Text(field.unit)
                            .font(.system(size: 12.5))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    }
                }
            }

        case .multiline:
            labeledRow(field.title, hint: field.hint, alignTop: true) {
                styledTextEditor(text: text(field.key), title: field.title)
            }

        case .folderList:
            labeledRow(field.title, hint: field.hint, alignTop: true) {
                VStack(alignment: .leading, spacing: 6) {
                    styledTextEditor(text: text(field.key), title: field.title)
                    Button {
                        appendFolderToSemicolonList(key: field.key)
                    } label: {
                        Label(L10n.text("添加目录…"), systemImage: "folder.badge.plus")
                    }
                    .controlSize(.small)
                }
            }

        case .arguments:
            labeledRow(field.title, hint: field.hint, alignTop: true) {
                argumentEditor(field)
            }

        case .path(let directory), .optionalPath(let directory):
            labeledRow(field.title, hint: field.hint) {
                HStack(spacing: 8) {
                    TextField(field.placeholder, text: text(field.key))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(field.title)
                    Button(L10n.text("选择…")) { choose(field.key, directory: directory) }
                }
            }

        case .priorityPattern:
            let isRegex = (values["kind"] as? String) == "regex"
            let dynamicHint = isRegex
                ? L10n.text("正则表达式用于匹配文件名。")
                : L10n.text("文件夹填写绝对路径或 ~/ 路径。")
            labeledRow(isRegex ? L10n.text("正则表达式") : L10n.text("文件夹路径"), hint: dynamicHint) {
                HStack(spacing: 8) {
                    TextField("", text: text(field.key))
                        .textFieldStyle(.roundedBorder)
                        .font(isRegex ? .system(size: 13, design: .monospaced) : .system(size: 13))
                        .accessibilityLabel(field.title)
                    if !isRegex {
                        Button(L10n.text("选择…")) { choose(field.key, directory: true) }
                    }
                }
            }

        case .applicationID:
            let currentID = text(field.key).wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let appURL = currentID.isEmpty ? nil : NSWorkspace.shared.urlForApplication(withBundleIdentifier: currentID)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    if let appURL {
                        FileIconView(path: appURL.path, isFolder: false)
                            .frame(width: 28, height: 28)
                    } else {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 18))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                            .frame(width: 28, height: 28)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appURL?.deletingPathExtension().lastPathComponent ?? (currentID.isEmpty ? L10n.text("未选择应用") : currentID))
                            .font(.system(size: 13, weight: .medium))
                        if !currentID.isEmpty {
                            Text(currentID)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(ThemeToken.foregroundSecondary.color)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer()
                    Button(L10n.text("选择应用…")) { choose(field.key, application: true) }
                }
                .padding(10)
                .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThemeToken.divider.color, lineWidth: 1))

                labeledRow(L10n.text("应用标识"), hint: L10n.text("可选择应用，或填写应用标识，例如 com.apple.finder。")) {
                    TextField("com.apple.finder", text: text(field.key))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .accessibilityLabel(field.title)
                }
            }

        case .shortcut:
            labeledRow(field.title, hint: field.hint) {
                ShortcutRecorderView(
                    value: text(field.key).wrappedValue,
                    placeholder: L10n.text("未设置"),
                    allowClear: true,
                    requireModifiersOrFunctionKey: true,
                    alignment: .leading
                ) { recorded in
                    values[field.key] = recorded.isEmpty ? NSNull() : recorded
                }
            }

        case .text:
            labeledRow(field.title, hint: field.hint) {
                TextField(field.placeholder, text: text(field.key))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(field.title)
            }
        }
    }

    private func labeledRow<Control: View>(
        _ title: String,
        hint: String = "",
        alignTop: Bool = false,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: alignTop ? .top : .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(ThemeToken.standaloneForeground.color)
                .multilineTextAlignment(.trailing)
                .frame(width: labelWidth, alignment: .trailing)
                .padding(.top, alignTop ? 4 : 0)
            VStack(alignment: .leading, spacing: 4) {
                control()
                if !hint.isEmpty {
                    Text(hint)
                        .font(.system(size: 11.5))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func styledTextEditor(text: Binding<String>, title: String) -> some View {
        TextEditor(text: text)
            .font(.system(size: 12.5, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(6)
            .frame(height: 76)
            .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeToken.divider.color, lineWidth: 1))
            .accessibilityLabel(title)
    }

    private func argumentEditor(_ field: SettingsField) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let arguments = values[field.key] as? [String] ?? []
            ForEach(Array(arguments.indices), id: \.self) { index in
                HStack(spacing: 6) {
                    TextField(L10n.text("参数 %1$@", String(describing: index + 1)), text: Binding(get: {
                        let current = values[field.key] as? [String] ?? []
                        return current.indices.contains(index) ? current[index] : ""
                    }, set: { next in
                        var current = values[field.key] as? [String] ?? []
                        guard current.indices.contains(index) else { return }
                        current[index] = next
                        values[field.key] = current
                    }))
                    .textFieldStyle(.roundedBorder)
                    Button {
                        var current = values[field.key] as? [String] ?? []
                        guard current.indices.contains(index) else { return }
                        current.remove(at: index)
                        values[field.key] = current
                    } label: {
                        Image(systemName: "minus.circle")
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.text("移除参数 %1$@", String(describing: index + 1)))
                }
            }
            Button {
                var current = values[field.key] as? [String] ?? []
                current.append("")
                values[field.key] = current
            } label: {
                Label(L10n.text("添加参数"), systemImage: "plus")
            }
            .controlSize(.small)
        }
    }

    private func text(_ key: String) -> Binding<String> {
        Binding(get: {
            if let value = values[key] as? String { return value }
            if let value = values[key] as? Int { return String(value) }
            return ""
        }, set: { values[key] = $0 })
    }

    private func choose(_ key: String, directory: Bool = false, application: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        panel.allowsMultipleSelection = false
        if application { panel.allowedContentTypes = [.application] }
        if key == "programPath", values["openWith"] as? Bool == true {
            panel.allowedContentTypes = [.applicationBundle]
            panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if application {
            guard let id = Bundle(url: url)?.bundleIdentifier else {
                error = L10n.text("所选应用没有有效的应用标识。")
                return
            }
            values[key] = id
        } else {
            let chosen = directory ? abbreviatedHomePath(url.path) : url.path
            values[key] = chosen
            if edit.autoFillTitleFromPath, key == "path" || key == "programPath",
               (values["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                values["title"] = url.deletingPathExtension().lastPathComponent
            }
        }
    }

    private func appendFolderToSemicolonList(key: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let existing = (values[key] as? String ?? "")
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var combined = existing
        var seen = Set(existing.map(canonicalPath))
        for url in panel.urls {
            let path = abbreviatedHomePath(url.path)
            if seen.insert(canonicalPath(path)).inserted {
                combined.append(path)
            }
        }
        values[key] = combined.joined(separator: ";")
    }

    private func save() {
        do {
            var output = values
            for field in edit.fields {
                switch field.kind {
                case .optionalPath, .shortcut:
                    let value = (values[field.key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    output[field.key] = value.isEmpty ? NSNull() : value as Any
                case .optionalNumber:
                    let raw = text(field.key).wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if raw.isEmpty { output[field.key] = NSNull() }
                    else if let days = Int(raw), days > 0 { output[field.key] = days }
                    else { throw ItemExecutionError(message: L10n.text("%1$@必须填写正整数，或留空。", String(describing: field.title))) }
                case .choice(_, let nullable, _):
                    if nullable, (values[field.key] as? String ?? "").isEmpty { output[field.key] = NSNull() }
                default:
                    break
                }
            }
            try edit.save(output)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Path & App Helpers

private func applicationDisplayName(_ id: String) -> String {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        .map { $0.deletingPathExtension().lastPathComponent } ?? id
}

private func abbreviatedHomePath(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
    if path == home { return "~" }
    if path.hasPrefix(home + "/") { return "~" + String(path.dropFirst(home.count)) }
    return path
}

private func canonicalPath(_ path: String) -> String {
    URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path.precomposedStringWithCanonicalMapping
}
