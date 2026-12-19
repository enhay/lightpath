import Combine
import Foundation
import LightpathCore

@MainActor
final class SearchService {
    let configuration: ConfigurationStore
    let engine: SearchEngine?
    private(set) var configurationError: String?
    let indexChanged = PassthroughSubject<Void, Never>()
    private var subscriptions = Set<AnyCancellable>()

    init(configuration: ConfigurationStore, index: ApplicationIndex? = nil, engine: SearchEngine? = nil) {
        self.configuration = configuration
        do {
            self.engine = try engine ?? SearchEngine(historyDir: configuration.url.deletingLastPathComponent().path)
        } catch {
            self.engine = nil
            configurationError = L10n.text("无法读取搜索历史：%1$@", String(describing: error.localizedDescription))
            return
        }
        // Apply the incoming snapshot before ConfigurationStore notifies search consumers.
        configuration.$value.sink { [weak self] value in
            self?.applyConfiguration(value)
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: ChatFileLocationDiscovery.didChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self else { return }
                self.applyConfiguration(self.configuration.value)
                self.indexChanged.send()
            }.store(in: &subscriptions)
        index?.start { [weak self] applications in
            guard let self else { return }
            ChatFileLocationDiscovery.shared.refresh()
            self.engine?.replaceApps(items: applications.map {
                AppEntry(path: $0.path, displayName: $0.name, alternateName: $0.alternateName, searchTerms: $0.searchTerms)
            })
            self.indexChanged.send()
        }
    }

    static func searchConfig(_ value: AppConfiguration) throws -> SearchConfig {
        let web = value.webSearch.filter(\.enabled).map {
            KeywordEntry(id: $0.id, title: $0.displayTitle, keyword: $0.keyword, kind: .webSearch,
                         target: $0.url, hotkey: nil)
        }
        let commands = value.commands.filter(\.enabled).map {
            KeywordEntry(id: $0.id, title: $0.displayTitle, keyword: $0.keyword, kind: .command,
                         target: $0.builtin ?? $0.programPath ?? "", hotkey: $0.hotkeyScope.lowercased() == "local" ? $0.hotkey : nil)
        }
        let filters = try value.fileSearch.filters.map { filter in
            let days: UInt32?
            if let raw = filter.dateModifiedRange {
                guard let converted = UInt32(exactly: raw) else {
                    throw ConfigurationIssue(line: 1, message: L10n.text("修改日期范围必须是非负天数"))
                }
                days = converted
            } else { days = nil }
            return SearchFilter(keyword: filter.keyword, title: filter.displayTitle, searchForFiles: filter.searchForFiles,
                searchForFolders: filter.searchForFolders,
                extensions: filter.extensions.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                searchInFolders: try filter.searchInFolders.split(separator: ";").map { try Self.absolutePath(String($0)) },
                extraQuery: filter.extraQuery, modifiedWithinDays: days)
        }
        let priorities = try value.fileSearch.includingChatFiles.priorityRules.map { rule in
            let level: PriorityLevel
            switch rule.level {
            case "high": level = .high
            case "normal": level = .normal
            case "low": level = .low
            case "ignore": level = .ignore
            case "notIndex": level = .noIndex
            default: throw ConfigurationIssue(line: 1, message: L10n.text("未知优先级：%1$@", String(describing: rule.level)))
            }
            return PriorityRule(folder: rule.kind == "folder" ? try Self.absolutePath(rule.pattern) : nil,
                filenameRegex: rule.kind == "regex" ? rule.pattern : nil, level: level)
        }
        return SearchConfig(keywords: web + commands, filters: filters, priorityRules: priorities,
                            homePath: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    private func applyConfiguration(_ value: AppConfiguration) {
        do {
            try engine?.setConfig(config: Self.searchConfig(value))
            configurationError = nil
        } catch {
            configurationError = L10n.text("无法应用搜索配置：%1$@", String(describing: error.localizedDescription))
        }
    }

    private static func absolutePath(_ path: String) throws -> String {
        let expanded = (path.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { throw ConfigurationIssue(line: 1, message: L10n.text("搜索目录需要绝对路径或 ~/：%1$@", String(describing: path))) }
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }
}
