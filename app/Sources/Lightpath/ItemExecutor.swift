import AppKit
import Darwin
import LightpathCore

private extension SearchEngine {
    enum Selection { case open, navigate, action }

    func recordSelection(_ item: SearchItem, query: String, operation: Selection) async throws {
        do {
            try await Task.detached(priority: .userInitiated) {
                try self.recordExecution(key: item.historyKey, usedQuery: query, parameters: item.parameters)
                // Finder and system dialogs record visits from their actual window locations.
                if operation == .open, [.file, .folder, .filterFolder].contains(item.kind) {
                    try self.recordPathVisit(path: item.target, isFolder: item.kind != .file, sourceApp: "LessFinder")
                }
            }.value
        } catch {
            let message = operation == .action
                ? L10n.text("动作已完成，但未能保存搜索历史：%1$@", String(describing: error.localizedDescription))
                : L10n.text("已打开，但未能保存使用记录：%1$@", String(describing: error.localizedDescription))
            throw ItemExecutionError(message: message)
        }
    }
}

extension CommandDefinition {
    private var templates: [String] { [programPath, workingDirectory].compactMap { $0 } + arguments }

    var needsQuery: Bool {
        ["mkdir", "touch"].contains(builtin ?? "") || templates.contains { $0.contains("{query}") }
    }

    fileprivate var needsWindow: Bool {
        if let builtin { return ["term", "..", "mkdir", "touch"].contains(builtin) }
        return templates.contains { $0.contains("{current_folder}") || $0.contains("{selected_file}") }
    }
}

typealias WindowContextProvider = @MainActor () async -> ExecutionContext

struct ExecutionContext: Sendable {
    var currentFolder: String? = nil
    var selectedFile: String? = nil
    var navigateFolder: (@Sendable (String) async throws -> Void)? = nil
}

struct ItemExecutionError: Error, LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class ItemExecutor {
    private let configuration: ConfigurationStore
    private let onOpenSettings: (SettingsPage?) -> Void
    private let onRebuildIndex: () throws -> Void

    init(configuration: ConfigurationStore, onOpenSettings: @escaping (SettingsPage?) -> Void,
         onRebuildIndex: @escaping () throws -> Void) {
        self.configuration = configuration
        self.onOpenSettings = onOpenSettings
        self.onRebuildIndex = onRebuildIndex
    }

    func openSettings(page: SettingsPage? = nil) { onOpenSettings(page) }

    func executeSelection(_ item: SearchItem, query: String, engine: SearchEngine?,
                          contextProvider: WindowContextProvider? = nil,
                          navigate: ((SearchItem) async throws -> Void)? = nil) async throws {
        if let navigate, [.file, .folder, .filterFolder].contains(item.kind) {
            try await navigate(item)
            try await engine?.recordSelection(item, query: query, operation: .navigate)
        } else {
            try await execute(item: item, contextProvider: contextProvider)
            try await engine?.recordSelection(item, query: query, operation: .open)
        }
    }

    func execute(item: SearchItem, contextProvider: WindowContextProvider? = nil) async throws {
        switch item.kind {
        case .application:
            let url = try absoluteFileURL(item.target)
            guard url.pathExtension.lowercased() == "app", Bundle(url: url)?.executableURL != nil else {
                throw ItemExecutionError(message: L10n.text("应用已不存在或不是有效的应用：%1$@", String(describing: url.path)))
            }
            try await openApplication(url, arguments: [], activates: true)
        case .file, .folder, .filterFolder:
            let url = try existingItemURL(item)
            guard NSWorkspace.shared.open(url) else {
                throw ItemExecutionError(message: L10n.text("系统未能打开：%1$@", String(describing: url.path)))
            }
        case .filter:
            throw ItemExecutionError(message: L10n.text("请选择筛选条件后输入文件名"))
        case .webSearch:
            guard let entry = configuration.value.webSearch.first(where: { $0.id == item.id && $0.enabled }) else {
                throw ItemExecutionError(message: L10n.text("此网页搜索已从配置中删除或停用"))
            }
            let parameters = item.parameters ?? ""
            if entry.url.contains("{query}") && parameters.isEmpty {
                throw ItemExecutionError(message: L10n.text("请输入搜索内容"))
            }
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            guard let escaped = parameters.addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw ItemExecutionError(message: L10n.text("无法编码搜索内容"))
            }
            try openWebURL(entry.url.replacingOccurrences(of: "{query}", with: escaped))
        case .url:
            try openWebURL(item.target)
        case .command:
            let configured = configuration.value.commands.first { $0.id == item.id && $0.enabled }
            var context = ExecutionContext()
            if configured?.needsWindow == true, let contextProvider { context = await contextProvider() }
            // Resolving the external window can suspend while commands are edited or disabled.
            guard let command = configuration.value.commands.first(where: { $0.id == item.id && $0.enabled }) else {
                throw ItemExecutionError(message: L10n.text("此命令已从配置中删除或停用"))
            }
            if let builtin = command.builtin {
                try await executeBuiltin(builtin, parameters: item.parameters ?? "", context: context)
            } else {
                try await executeCustom(command, parameters: item.parameters ?? "", context: context)
            }
        case .moreResults:
            throw ItemExecutionError(message: L10n.text("请从文件搜索窗口查看更多结果"))
        }
    }

    func availableActions(for items: [SearchItem], contextProvider: WindowContextProvider?) -> [CommandDefinition] {
        guard !items.isEmpty, items.allSatisfy(\.isPathItem) else { return [] }
        return configuration.value.actions.filter { action in
            action.enabled && (items.count == 1 || ["copy", "copyPath"].contains(action.builtin ?? ""))
                && (contextProvider != nil || !action.needsWindow)
        }
    }

    func executeAction(_ action: CommandDefinition, for items: [SearchItem], contextProvider: WindowContextProvider?,
                       engine: SearchEngine, query: String) async throws {
        let context = action.needsWindow ? await contextProvider?() : nil
        guard let first = items.first,
              let current = availableActions(for: items, contextProvider: contextProvider).first(where: { $0.id == action.id }) else {
            throw ItemExecutionError(message: L10n.text("此动作不适用于当前选择"))
        }
        if items.count > 1 {
            // Bulk copies do not teach the ranking.
            try copyItems(items, pathsOnly: current.builtin == "copyPath", to: .general)
            return
        }
        try await executeAction(current, for: first, context: context ?? ExecutionContext())
        try await engine.recordSelection(first, query: query, operation: .action)
    }

    func copyItems(_ items: [SearchItem], pathsOnly: Bool, to pasteboard: NSPasteboard) throws {
        let urls = try items.map { try existingItemURL($0) }
        guard !urls.isEmpty else { return }
        pasteboard.clearContents()
        let written = pathsOnly
            ? pasteboard.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
            : pasteboard.writeObjects(urls.map { $0 as NSURL })
        guard written else { throw ItemExecutionError(message: L10n.text("无法写入剪贴板")) }
    }

    private func executeAction(_ current: CommandDefinition, for item: SearchItem, context: ExecutionContext) async throws {
        let url = try existingItemURL(item)
        guard let builtin = current.builtin else {
            try await executeCustom(current, parameters: item.parameters ?? "", context: context, actionPath: url.path)
            return
        }
        switch builtin {
        case "reveal": NSWorkspace.shared.activateFileViewerSelecting([url])
        case "copy", "cut":
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.writeObjects([url as NSURL]) else {
                throw ItemExecutionError(message: L10n.text("无法将文件放入剪贴板"))
            }
        case "copyPath", "copyName":
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(builtin == "copyPath" ? url.path : url.lastPathComponent, forType: .string) else {
                throw ItemExecutionError(message: L10n.text("无法写入剪贴板"))
            }
        case "editInVSCode":
            guard let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode") else {
                throw ItemExecutionError(message: L10n.text("未安装 Visual Studio Code"))
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                NSWorkspace.shared.open([url], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration()) { app, error in
                    if let error { continuation.resume(throwing: error) }
                    else if app != nil { continuation.resume() }
                    else { continuation.resume(throwing: ItemExecutionError(message: L10n.text("系统未返回 Visual Studio Code"))) }
                }
            }
        default: throw ItemExecutionError(message: L10n.text("未知文件动作：%1$@", String(describing: builtin)))
        }
    }

    private func existingItemURL(_ item: SearchItem) throws -> URL {
        guard [.application, .file, .folder, .filterFolder].contains(item.kind) else {
            throw ItemExecutionError(message: L10n.text("当前条目不是文件或文件夹"))
        }
        let url = try absoluteFileURL(item.target)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ItemExecutionError(message: L10n.text("文件已不存在：%1$@", String(describing: url.path)))
        }
        return url
    }

    private func openWebURL(_ text: String) throws {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else {
            throw ItemExecutionError(message: L10n.text("只支持有效的 http 或 https 网页地址"))
        }
        guard NSWorkspace.shared.open(url) else { throw ItemExecutionError(message: L10n.text("系统未能打开网页：%1$@", String(describing: url.absoluteString))) }
    }

    private func openApplication(_ url: URL, arguments: [String], activates: Bool) async throws {
        let options = NSWorkspace.OpenConfiguration()
        options.arguments = arguments
        options.activates = activates
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.openApplication(at: url, configuration: options) { app, error in
                if let error { continuation.resume(throwing: error) }
                else if app != nil { continuation.resume() }
                else { continuation.resume(throwing: ItemExecutionError(message: L10n.text("系统未返回已打开的应用"))) }
            }
        }
    }

    private func executeBuiltin(_ command: String, parameters: String, context: ExecutionContext) async throws {
        switch command {
        case "opt": onOpenSettings(nil)
        case "rebuild": try onRebuildIndex()
        case "shutdown", "reboot":
            let confirmation = NSAlert()
            confirmation.messageText = command == "shutdown" ? L10n.text("要关闭电脑吗？") : L10n.text("要重新启动电脑吗？")
            confirmation.informativeText = L10n.text("请先保存其他应用中尚未保存的内容。")
            confirmation.alertStyle = .warning
            confirmation.addButton(withTitle: L10n.text("取消"))
            confirmation.addButton(withTitle: command == "shutdown" ? L10n.text("关机") : L10n.text("重新启动"))
            guard confirmation.runModal() == .alertSecondButtonReturn else { throw CancellationError() }
            let source = command == "shutdown" ? "tell application \"System Events\" to shut down"
                : "tell application \"System Events\" to restart"
            let result = await Self.runAppleScript(source)
            if let result { throw ItemExecutionError(message: result) }
        case "term":
            let folder = try currentDirectory(context)
            let bundleID = configuration.value.general.terminal
            guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                throw ItemExecutionError(message: L10n.text("没有找到配置的终端应用：%1$@", String(describing: bundleID)))
            }
            let options = NSWorkspace.OpenConfiguration()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                NSWorkspace.shared.open([folder], withApplicationAt: terminal, configuration: options) { app, error in
                    if let error { continuation.resume(throwing: error) }
                    else if app != nil { continuation.resume() }
                    else { continuation.resume(throwing: ItemExecutionError(message: L10n.text("系统未返回终端应用"))) }
                }
            }
        case "mkdir", "touch":
            let folder = try currentDirectory(context)
            let name = parameters.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.hasPrefix("/") else { throw ItemExecutionError(message: L10n.text("请输入当前文件夹内的相对名称")) }
            let destination = folder.appendingPathComponent(name).standardizedFileURL
            let resolvedParent = destination.deletingLastPathComponent().resolvingSymlinksInPath().path
            let root = folder.resolvingSymlinksInPath().path
            guard destination.path != folder.path, resolvedParent == root || resolvedParent.hasPrefix(root + "/") else {
                throw ItemExecutionError(message: L10n.text("新建目标必须位于当前文件夹内"))
            }
            if command == "mkdir" {
                // mkdir rejects an existing entry, including an existing directory.
                guard Darwin.mkdir(destination.path, 0o755) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } else {
                let descriptor = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
                guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                Darwin.close(descriptor)
            }
        case "..":
            let folder = try currentDirectory(context)
            guard let navigate = context.navigateFolder else { throw ItemExecutionError(message: L10n.text("当前文件窗口的目录跳转尚未接入")) }
            try await navigate(folder.deletingLastPathComponent().path)
        default: throw ItemExecutionError(message: L10n.text("未实现的命令：%1$@", String(describing: command)))
        }
    }

    private func executeCustom(_ command: CommandDefinition, parameters: String, context: ExecutionContext, actionPath: String? = nil) async throws {
        guard let programPath = command.programPath else { throw ItemExecutionError(message: L10n.text("命令未配置程序路径")) }
        let program = try absoluteFileURL(expand(programPath, parameters: parameters, context: context, actionPath: actionPath))
        let arguments = try command.arguments.map { try expand($0, parameters: parameters, context: context, actionPath: actionPath) }
        let workingDirectory = try command.workingDirectory.map { try absoluteFileURL(expand($0, parameters: parameters, context: context, actionPath: actionPath)) }
        if program.pathExtension.lowercased() == "app" {
            guard Bundle(url: program)?.executableURL != nil else { throw ItemExecutionError(message: L10n.text("程序不是有效应用：%1$@", String(describing: program.path))) }
            guard workingDirectory == nil else {
                throw ItemExecutionError(message: L10n.text("通过系统打开应用时不能指定工作目录；需要工作目录时请配置可执行文件路径"))
            }
            try await openApplication(program, arguments: arguments, activates: !command.silent)
            return
        }
        guard FileManager.default.isExecutableFile(atPath: program.path) else {
            throw ItemExecutionError(message: L10n.text("程序不存在或不可执行：%1$@", String(describing: program.path)))
        }
        if let workingDirectory { try requireDirectory(workingDirectory) }
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.standardInput = FileHandle.nullDevice
        if command.silent {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        // A configured executable may be a long-running tool. Launching it completes the action.
        try process.run()
    }

    private func expand(_ template: String, parameters: String, context: ExecutionContext, actionPath: String? = nil) throws -> String {
        let expression = try NSRegularExpression(pattern: #"\{(query|current_folder|selected_file|action_path)\}"#)
        let result = NSMutableString(string: template)
        let matches = expression.matches(in: template, range: NSRange(template.startIndex..., in: template))
        // Only tokens in the configured template are expanded; query text remains literal data.
        for match in matches.reversed() {
            let placeholder = (template as NSString).substring(with: match.range)
            let replacement: String
            switch placeholder {
            case "{query}": replacement = parameters
            case "{current_folder}":
                guard let path = context.currentFolder, !path.isEmpty else {
                    throw ItemExecutionError(message: L10n.text("这条命令需要当前文件夹，当前没有可用的文件窗口信息"))
                }
                replacement = path
            case "{selected_file}":
                guard let path = context.selectedFile, !path.isEmpty else {
                    throw ItemExecutionError(message: L10n.text("这条命令需要选中的文件，当前没有可用的文件窗口信息"))
                }
                replacement = path
            default:
                guard let actionPath else { throw ItemExecutionError(message: L10n.text("action_path 只用于条目动作，不能在此命令中使用")) }
                replacement = actionPath
            }
            result.replaceCharacters(in: match.range, with: replacement)
        }
        return result as String
    }

    private func absoluteFileURL(_ path: String) throws -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { throw ItemExecutionError(message: L10n.text("请配置绝对路径：%1$@", String(describing: path))) }
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    private func currentDirectory(_ context: ExecutionContext) throws -> URL {
        guard let path = context.currentFolder, !path.isEmpty else {
            throw ItemExecutionError(message: L10n.text("这条命令需要当前文件夹，请先激活一个文件窗口"))
        }
        let url = try absoluteFileURL(path)
        try requireDirectory(url)
        return url
    }

    private func requireDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ItemExecutionError(message: L10n.text("文件夹不存在：%1$@", String(describing: url.path)))
        }
    }

    nonisolated private static func runAppleScript(_ source: String) async -> String? {
        do { _ = try await PlatformProbeSupport.runAppleScript(source); return nil }
        catch { return L10n.text("系统命令未完成：%1$@", String(describing: error.localizedDescription)) }
    }
}
