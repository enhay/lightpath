import AppKit
import Combine
import Foundation
import Darwin
import LightpathCore

struct LauncherPosition: Codable, Sendable, Equatable {
    var x: Double
    var y: Double
}

struct GeneralConfiguration: Codable, Sendable {
    var theme = "light"
    var hideOnBlur = true
    var ignoreFullScreen = true
    var repeatAction = "fileSearch"
    var launcherPosition: LauncherPosition?
    var terminal = "com.apple.Terminal"
    var autoQuickSwitch = true
}

struct HotkeyConfiguration: Codable, Sendable {
    var launcher = "doubleCommand"
    var menu = ""
}

struct WebSearchDefinition: Codable, Sendable {
    var id = ""
    var title = ""
    var keyword = ""
    var url = ""
    var suggestionProvider: String? = nil
    var enabled = true
}

struct CommandDefinition: Codable, Sendable {
    var id = ""
    var title = ""
    var keyword = ""
    var programPath: String?
    var arguments: [String] = []
    var workingDirectory: String?
    var silent = false
    var hotkey: String?
    var hotkeyScope = "Local"
    var builtin: String?
    var enabled = true

    var displayTitle: String {
        builtin == "opt" && title == "打开配置文件" ? "设置…" : title
    }
}

struct SearchFilterDefinition: Codable, Sendable {
    var keyword = ""
    var title = ""
    var searchForFiles = true
    var searchForFolders = true
    var extensions = ""
    var searchInFolders = ""
    var extraQuery = ""
    var dateModifiedRange: Int?
}

struct PriorityRuleDefinition: Codable, Sendable {
    var kind: String
    var pattern: String
    var level: String
}

struct FileSearchConfiguration: Codable, Sendable {
    var filters = ConfigurationDefaults.filters
    var priorityRules = [
        PriorityRuleDefinition(kind: "folder", pattern: "~/Library", level: "low"),
        PriorityRuleDefinition(kind: "regex", pattern: "(^|/)(node_modules|\\.git)(/|$)|/\\.[^/]+", level: "low")
    ]
    var enhancedIndexEnabled = false
    var enhancedIndexDirectories = ["~"]
    var enhancedIndexExcludedDirectories = [".git", "node_modules"]
}

struct FavoriteDefinition: Codable, Sendable {
    var title: String
    var path: String
}

struct AppIntegrationConfiguration: Codable, Sendable {
    var enabled = true
    var middleClick = true
    var doubleClickBlank = true
    var typeToSearch = true
}

struct AppConfiguration: Codable, Sendable {
    var general = GeneralConfiguration()
    var hotkeys = HotkeyConfiguration()
    var fileSearch = FileSearchConfiguration()
    var webSearch = ConfigurationDefaults.webSearch
    var commands = ConfigurationDefaults.commands
    var actions = ConfigurationDefaults.actions
    var favorites = [FavoriteDefinition(title: "个人目录", path: "~"),
                     FavoriteDefinition(title: "文稿", path: "~/Documents"),
                     FavoriteDefinition(title: "下载", path: "~/Downloads"),
                     FavoriteDefinition(title: "桌面", path: "~/Desktop")]
    var applications: [String: AppIntegrationConfiguration] = [:]
}

struct ConfigurationIssue: Error, LocalizedError, Sendable {
    let line: Int
    let message: String
    var errorDescription: String? { "配置第 \(line) 行：\(message)" }
}

private enum ConfigurationDefaults {
    static let webSearch: [WebSearchDefinition] = [
        ("g", "Google", "https://www.google.com/search?q={query}"),
        ("wiki", "Wikipedia", "https://en.wikipedia.org/wiki/Special:Search/{query}"),
        ("so", "Stack Overflow", "https://www.google.com/search?q=site%3Astackoverflow.com%20{query}"),
        ("bing", "Bing", "https://www.bing.com/search?q={query}"),
        ("b", "百度", "https://www.baidu.com/s?wd={query}"),
        ("youtube", "YouTube", "https://youtube.com/results?q={query}"),
        ("maps", "Google Maps", "https://maps.google.com/?q={query}"),
        ("amazon", "Amazon", "https://www.amazon.com/s?field-keywords={query}"),
        ("ebay", "eBay", "https://www.ebay.com/sch/?_nkw={query}"),
        ("imdb", "IMDb", "https://www.imdb.com/find?s=all&q={query}"),
        ("gmail", "Gmail", "https://mail.google.com/"),
        ("twitter", "Twitter", "https://twitter.com/"),
        ("facebook", "Facebook", "https://www.facebook.com/")
    ].map { keyword, title, url in
        WebSearchDefinition(id: "web.\(keyword)", title: title, keyword: keyword, url: url)
    }

    static let commands: [CommandDefinition] = [
        ("opt", "设置…"), ("rebuild", "重建索引"), ("..", "上级目录"),
        ("mkdir", "新建文件夹"), ("touch", "新建文件"), ("term", "打开终端"),
        ("shutdown", "关机"), ("reboot", "重新启动")
    ].map { keyword, title in
        CommandDefinition(id: "command.\(keyword)", title: title, keyword: keyword, builtin: keyword)
    }

    static let actions: [CommandDefinition] = [
        ("reveal", "打开所在文件夹", "⌘↩"), ("copy", "复制", "⌘C"),
        ("cut", "准备移动（Finder ⌥⌘V）", "⌘X"), ("copyPath", "复制路径", "⌘⇧C"),
        ("copyName", "复制文件名", ""), ("editInVSCode", "用 VS Code 编辑", "⌥⌘C")
    ].map { (entry: (String, String, String)) in
        CommandDefinition(id: "action.\(entry.0)", title: entry.1,
                          hotkey: entry.2.isEmpty ? nil : entry.2, builtin: entry.0)
    }

    static let filters = [
        SearchFilterDefinition(keyword: "folder", title: "文件夹", searchForFiles: false),
        SearchFilterDefinition(keyword: "file", title: "文件", searchForFolders: false),
        SearchFilterDefinition(keyword: "doc", title: "文档", searchForFolders: false, extensions: "c;chm;cpp;cxx;doc;docm;docx;dot;dotm;dotx;h;hpp;htm;html;hxx;ini;java;js;lua;mdb;mht;mhtml;pdf;potm;potx;ppam;pps;ppsm;ppsx;ppt;pptm;pptx;rtf;sldm;sldx;thmx;txt;vsd;wpd;wps;wri;xlam;xls;xlsb;xlsm;xlsx;xltm;xltx;xml;md;pages;numbers;key;swift;rs;py"),
        SearchFilterDefinition(keyword: "pic", title: "图片", searchForFolders: false, extensions: "ani;bmp;gif;ico;jpe;jpeg;jpg;pcx;png;psd;svg;tga;tif;tiff;webp;wmf;heic;heif"),
        SearchFilterDefinition(keyword: "video", title: "视频", searchForFolders: false, extensions: "3g2;3gp;3gp2;3gpp;amr;asf;avi;bdmv;bik;d2v;divx;drc;dsa;dsm;dss;dsv;f4v;flc;fli;flic;flv;ifo;ivf;m1v;m2ts;m2v;m4b;m4p;m4v;mkv;mod;mov;mp2v;mp4;mpe;mpeg;mpg;mpv2;mts;ogm;pss;pva;qt;ram;ratdvd;rm;rmm;rmvb;roq;rpm;smk;swf;tp;tpr;vob;vp6;webm;wm;wmp;wmv"),
        SearchFilterDefinition(keyword: "audio", title: "音频", searchForFolders: false, extensions: "aac;ac3;aif;aifc;aiff;amr;ape;au;cda;dts;fla;flac;gym;it;m1a;m2a;m3u;m4a;mid;midi;mka;mod;mp2;mp3;mpa;ogg;ogm;ra;rmi;snd;spc;umx;vgm;vgz;voc;wav;wma;xm")
    ]
}

@MainActor
final class ConfigurationStore: ObservableObject {
    let url: URL
    @Published private(set) var value = AppConfiguration()
    @Published private(set) var issue: ConfigurationIssue?
    private var watcher: DispatchSourceFileSystemObject?
    private var lastReadData: Data?

    init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Lightpath", isDirectory: true)
        url = base.appendingPathComponent("config.json")
    }

    // Preserve the previous app's data; import only before the new directory exists.
    static func importLegacyData(to destination: URL) throws {
        let manager = FileManager.default
        let source = destination.deletingLastPathComponent().appendingPathComponent("Listary", isDirectory: true)
        guard !manager.fileExists(atPath: destination.path), manager.fileExists(atPath: source.path) else { return }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "dev.zhaohua.listary").isEmpty else {
            throw ConfigurationIssue(line: 1, message: "请先退出旧版 Listary，再重新启动轻径以导入配置和历史。")
        }
        let pending = destination.deletingLastPathComponent()
            .appendingPathComponent(".Lightpath-import-" + UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: pending) }
        try manager.copyItem(at: source, to: pending)
        try manager.moveItem(at: pending, to: destination)
    }

    func start() {
        guard watcher == nil else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try encoder.encode(AppConfiguration()).write(to: url, options: .withoutOverwriting)
            }
            let descriptor = Darwin.open(url.deletingLastPathComponent().path, O_EVTONLY)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // Watch the directory because editors commonly replace config.json atomically.
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reload() } }
            source.setCancelHandler { Darwin.close(descriptor) }
            watcher = source
            source.resume()
            reload()
        } catch { issue = ConfigurationIssue(line: 1, message: error.localizedDescription) }
    }

    func stop() {
        watcher?.cancel()
        watcher = nil
    }

    // Read from disk before editing: Finder favorites and external editors also write this file.
    func settingsObject(at path: [String]) throws -> Any {
        let data = try Data(contentsOf: url)
        let current = try Self.decode(data)
        let source = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let effective = Self.settingsRoot(source, current: try Self.dictionary(current))
        return Self.object(in: effective, at: path)
    }

    func saveSetting(at path: [String], value: Any, expected: Any) throws {
        guard !path.isEmpty else { return }
        let data = try Data(contentsOf: url)
        let current = try Self.decode(data)
        var source = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let effective = Self.settingsRoot(source, current: try Self.dictionary(current))
        let actual = Self.object(in: effective, at: path)
        guard (actual as? NSObject)?.isEqual(expected) == true else {
            throw ConfigurationIssue(line: 1, message: "这项设置已在其他地方修改。请取消编辑后重新打开，以免覆盖新内容。")
        }
        Self.setObject(value, in: &source, at: path[...])
        let updated = try JSONSerialization.data(withJSONObject: source, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        _ = try Self.decode(updated)
        try updated.write(to: url, options: .atomic)
        reload()
    }

    private static func object(in root: [String: Any], at path: [String]) -> Any {
        var value: Any = root
        for key in path { value = (value as? [String: Any])?[key] ?? NSNull() }
        return value
    }

    private static func settingsRoot(_ source: [String: Any], current: [String: Any]) -> [String: Any] {
        var result = current
        for (key, value) in source {
            if let object = value as? [String: Any], let defaults = current[key] as? [String: Any] {
                result[key] = settingsRoot(object, current: defaults)
            } else if let entries = value as? [[String: Any]], let defaults = current[key] as? [[String: Any]] {
                // Both arrays describe the same decoded entries; fill omitted fields without losing extensions.
                result[key] = entries.enumerated().map { index, entry in settingsRoot(entry, current: defaults[index]) }
            } else { result[key] = value }
        }
        return result
    }

    private static func setObject(_ value: Any, in root: inout [String: Any], at path: ArraySlice<String>) {
        guard let key = path.first else { return }
        if path.count == 1 { root[key] = value; return }
        var child = root[key] as? [String: Any] ?? [:]
        setObject(value, in: &child, at: path.dropFirst())
        root[key] = child
    }

    func reload() {
        do {
            let data = try Data(contentsOf: url)
            guard data != lastReadData else { issue = nil; return }
            let next = try Self.decode(data)
            lastReadData = data
            value = next
            issue = nil
        } catch let problem as ConfigurationIssue { issue = problem }
        catch { issue = ConfigurationIssue(line: 1, message: error.localizedDescription) }
    }

    func saveLauncherPosition(_ position: LauncherPosition?) throws {
        let data = try Data(contentsOf: url)
        _ = try Self.decode(data)
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConfigurationIssue(line: 1, message: "配置最外层必须是 JSON 对象")
        }
        var general = root["general"] as? [String: Any] ?? [:]
        if let position {
            guard position.x.isFinite, position.y.isFinite else { throw ConfigurationIssue(line: 1, message: "窗口位置必须是有限数值") }
            general["launcherPosition"] = ["x": position.x, "y": position.y]
        } else { general.removeValue(forKey: "launcherPosition") }
        root["general"] = general
        let updated = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try updated.write(to: url, options: .atomic)
        reload()
    }

    func saveEnhancedIndexEnabled(_ enabled: Bool) throws {
        let data = try Data(contentsOf: url)
        _ = try Self.decode(data)
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConfigurationIssue(line: 1, message: "配置最外层必须是 JSON 对象")
        }
        var search = root["fileSearch"] as? [String: Any] ?? [:]
        search["enhancedIndexEnabled"] = enabled
        root["fileSearch"] = search
        let updated = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        _ = try Self.decode(updated)
        try updated.write(to: url, options: .atomic)
        reload()
    }

    func addFavorite(path: String) throws {
        let data = try Data(contentsOf: url)
        let current = try Self.decode(data)
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        guard !current.favorites.contains(where: {
            URL(fileURLWithPath: ($0.path as NSString).expandingTildeInPath).standardizedFileURL.path == path
        }) else { return }
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConfigurationIssue(line: 1, message: "配置最外层必须是 JSON 对象")
        }
        var favorites = try (root["favorites"] as? [[String: Any]])
            ?? current.favorites.map { try Self.dictionary($0) }
        favorites.append(["title": URL(fileURLWithPath: path).lastPathComponent, "path": path])
        root["favorites"] = favorites
        let updated = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        _ = try Self.decode(updated)
        try updated.write(to: url, options: .atomic)
        reload()
    }

    private static func dictionary<T: Encodable>(_ value: T) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as! [String: Any]
    }

    private static func merge(_ source: [String: Any], defaults: [String: Any]) -> [String: Any] {
        var result = defaults
        for (key, value) in source {
            if let object = value as? [String: Any], let defaultObject = defaults[key] as? [String: Any] {
                result[key] = merge(object, defaults: defaultObject)
            } else { result[key] = value }
        }
        return result
    }

    private static func decode(_ data: Data) throws -> AppConfiguration {
        let text = String(data: data, encoding: .utf8) ?? ""
        do {
            guard let source = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ConfigurationIssue(line: 1, message: "配置最外层必须是 JSON 对象")
            }
            var merged = merge(source, defaults: try dictionary(AppConfiguration()))
            for (key, defaults) in [("webSearch", try dictionary(WebSearchDefinition())),
                                    ("commands", try dictionary(CommandDefinition())),
                                    ("actions", try dictionary(CommandDefinition()))] {
                if let array = merged[key] as? [[String: Any]] { merged[key] = array.map { merge($0, defaults: defaults) } }
            }
            if var search = merged["fileSearch"] as? [String: Any], let filters = search["filters"] as? [[String: Any]] {
                let defaults = try dictionary(SearchFilterDefinition())
                search["filters"] = filters.map { merge($0, defaults: defaults) }
                merged["fileSearch"] = search
            }
            if let apps = merged["applications"] as? [String: [String: Any]] {
                let defaults = try dictionary(AppIntegrationConfiguration())
                merged["applications"] = apps.mapValues { merge($0, defaults: defaults) }
            }
            let configuration = try JSONDecoder().decode(AppConfiguration.self, from: JSONSerialization.data(withJSONObject: merged))
            try validate(configuration, text: text)
            return configuration
        } catch let issue as ConfigurationIssue { throw issue }
        catch {
            let nsError = error as NSError
            let detail = nsError.userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription
            var line = 1
            if let offset = nsError.userInfo["NSJSONSerializationErrorIndex"] as? Int {
                line = data.prefix(max(0, offset)).filter { $0 == 10 }.count + 1
            } else if let range = detail.range(of: #"line\s+[0-9]+"#, options: .regularExpression) {
                line = Int(detail[range].split(separator: " ").last ?? "1") ?? 1
            }
            if case DecodingError.typeMismatch(_, let context) = error {
                line = lineFor(context.codingPath.last?.stringValue ?? "", in: text)
            } else if case DecodingError.keyNotFound(let key, _) = error {
                line = lineFor(key.stringValue, in: text)
            }
            throw ConfigurationIssue(line: line, message: detail)
        }
    }

    private static func lineFor(_ key: String, in text: String) -> Int {
        guard !key.isEmpty, let range = text.range(of: "\"\(key)\"") else { return 1 }
        return text[..<range.lowerBound].filter { $0 == "\n" }.count + 1
    }

    private static func validate(_ config: AppConfiguration, text: String) throws {
        func require(_ condition: Bool, _ key: String, _ message: String) throws {
            if !condition { throw ConfigurationIssue(line: lineFor(key, in: text), message: message) }
        }
        try require(["light", "dark", "system"].contains(config.general.theme), "theme", "theme 必须是 light、dark 或 system")
        try require(["fileSearch", "hide"].contains(config.general.repeatAction), "repeatAction", "repeatAction 必须是 fileSearch 或 hide")
        try require(!config.general.terminal.isEmpty, "terminal", "terminal 不能为空")
        try require(ShortcutBinding.isValidLauncher(config.hotkeys.launcher), "launcher", "launcher 必须是 doubleCommand、含修饰键的组合（如 cmd+space）或 F1–F20")
        try require(config.hotkeys.menu.isEmpty || ShortcutBinding.parse(config.hotkeys.menu)?.isSuitableForLauncher == true,
                    "menu", "菜单快捷键须为空、含修饰键的组合或 F1–F20")
        if let position = config.general.launcherPosition {
            try require(position.x.isFinite && position.y.isFinite, "launcherPosition", "窗口位置必须是有限数值")
        }
        var ids = Set<String>()
        for entry in config.webSearch {
            try require(!entry.id.isEmpty && ids.insert(entry.id).inserted, "id", "网页搜索和命令的 id 必须非空且不重复")
            try require(!entry.title.isEmpty && !entry.keyword.isEmpty && !entry.keyword.contains(where: \.isWhitespace), "keyword", "网页搜索需有标题和不含空格的关键字")
            let expanded = entry.url.replacingOccurrences(of: "{query}", with: "query")
            let url = URL(string: expanded)
            try require(["http", "https"].contains(url?.scheme?.lowercased() ?? "") && url?.host?.isEmpty == false, "url", "网页搜索 URL 必须是有效的 http 或 https 地址")
            try require(entry.suggestionProvider == nil || ["google", "bing", "baidu"].contains(entry.suggestionProvider!), "suggestionProvider", "suggestionProvider 必须是 google、bing、baidu 或 null")
        }
        for entry in config.commands {
            try require(!entry.id.isEmpty && ids.insert(entry.id).inserted, "id", "网页搜索和命令的 id 必须非空且不重复")
            try require(!entry.title.isEmpty && !entry.keyword.isEmpty && !entry.keyword.contains(where: \.isWhitespace), "keyword", "命令需有标题和不含空格的关键字")
            try require(["Local", "FileManager", "Global"].contains(entry.hotkeyScope), "hotkeyScope", "hotkeyScope 必须是 Local、FileManager 或 Global")
            if let hotkey = entry.hotkey {
                try require(ShortcutBinding.parse(hotkey) != nil, "hotkey", "命令快捷键无效：\(hotkey)")
            }
            if let builtin = entry.builtin {
                try require(["opt", "rebuild", "..", "mkdir", "touch", "term", "shutdown", "reboot"].contains(builtin), "builtin", "未知内置命令：\(builtin)")
            } else { try require(entry.programPath?.isEmpty == false, "programPath", "自定义命令必须提供 programPath") }
        }
        var actionIDs = Set<String>()
        for action in config.actions {
            try require(!action.id.isEmpty && actionIDs.insert(action.id).inserted, "id", "动作 id 必须非空且不重复")
            try require(!action.title.isEmpty, "title", "动作必须提供标题")
            try require(["Local", "FileManager", "Global"].contains(action.hotkeyScope), "hotkeyScope", "hotkeyScope 必须是 Local、FileManager 或 Global")
            if let hotkey = action.hotkey {
                try require(ShortcutBinding.parse(hotkey) != nil, "hotkey", "动作快捷键无效：\(hotkey)")
            }
            if let builtin = action.builtin {
                try require(["reveal", "copy", "cut", "copyPath", "copyName", "editInVSCode"].contains(builtin), "builtin", "未知内置动作：\(builtin)")
            } else {
                try require(action.programPath?.isEmpty == false, "programPath", "自定义动作必须提供 programPath")
            }
        }
        var filterKeywords = Set<String>()
        try require(!config.fileSearch.enhancedIndexEnabled || !config.fileSearch.enhancedIndexDirectories.isEmpty,
                    "enhancedIndexDirectories", "开启增强索引时至少指定一个目录")
        for directory in config.fileSearch.enhancedIndexDirectories {
            let path = (directory as NSString).expandingTildeInPath
            try require(path.hasPrefix("/") && !path.contains("\0"), "enhancedIndexDirectories", "索引目录必须使用绝对路径或 ~/ 路径")
        }
        for name in config.fileSearch.enhancedIndexExcludedDirectories {
            try require(!name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0"),
                        "enhancedIndexExcludedDirectories", "排除项须为目录名称，不能包含路径分隔符")
        }
        for filter in config.fileSearch.filters {
            try require(!filter.keyword.isEmpty && !filter.keyword.contains(where: { $0.isWhitespace || $0 == ":" || $0 == "/" || $0 == "\\" })
                        && filterKeywords.insert(filter.keyword.lowercased()).inserted,
                        "keyword", "筛选关键字必须非空、不重复，不能包含空白或路径分隔符")
            try require(!filter.title.isEmpty, "title", "筛选条件必须提供标题")
            try require(filter.searchForFiles || filter.searchForFolders, "searchForFiles", "筛选条件至少要包含文件或文件夹")
            if let days = filter.dateModifiedRange {
                try require(days > 0 && UInt64(days) <= UInt64(UInt32.max), "dateModifiedRange", "修改日期范围必须是正整数天数，且不超过 4294967295")
            }
            for folder in filter.searchInFolders.split(separator: ";") {
                let path = folder.trimmingCharacters(in: .whitespacesAndNewlines)
                try require((path as NSString).expandingTildeInPath.hasPrefix("/"), "searchInFolders", "搜索文件夹必须使用绝对路径或 ~/ 路径")
            }
        }
        for rule in config.fileSearch.priorityRules {
            try require(["folder", "regex"].contains(rule.kind), "kind", "优先级规则 kind 必须是 folder 或 regex")
            try require(["high", "normal", "low", "ignore", "notIndex"].contains(rule.level), "level", "优先级必须是 high、normal、low、ignore 或 notIndex")
            try require(!rule.pattern.isEmpty, "pattern", "优先级规则必须提供 pattern")
            if rule.kind == "folder" {
                try require((rule.pattern as NSString).expandingTildeInPath.hasPrefix("/"), "pattern", "优先级文件夹必须使用绝对路径或 ~/ 路径")
            } else {
                do { try validateFilenameRegex(pattern: rule.pattern) }
                catch { throw ConfigurationIssue(line: lineFor("pattern", in: text), message: "文件名正则无效：\(error.localizedDescription)") }
            }
        }
    }
}
