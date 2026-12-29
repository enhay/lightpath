import Foundation
import LightpathCore

enum ActionTarget: String, Codable, Sendable {
    case any, file, folder
}

extension SearchItem {
    var isActionFolder: Bool { kind == .folder || kind == .filterFolder }
}

extension CommandDefinition {
    // These entries also appear for existing installations with a customized actions array.
    static let chooseApplication = CommandDefinition(
        id: "system.chooseApplication", title: L10n.text("打开方式…"), builtin: "chooseApplication"
    )
    static let addToShelf = CommandDefinition(id: "system.addToShelf", title: L10n.text("加入暂存区"), hotkey: "⌘B", builtin: "addToShelf")
    static let removeFromShelf = CommandDefinition(id: "system.removeFromShelf", title: L10n.text("从暂存区移除"), hotkey: "⌘B", builtin: "removeFromShelf")
    var editsShelf: Bool { builtin == "addToShelf" || builtin == "removeFromShelf" }

    var templates: [String] { [programPath, workingDirectory].compactMap { $0 } + arguments }

    private var allowedExtensions: Set<String> {
        Set(actionExtensions.split { $0.isWhitespace || ";,；，".contains($0) }.map {
            let value = $0.lowercased()
            return value.hasPrefix(".") ? String(value.dropFirst()) : value
        })
    }

    var actionValidationError: (key: String, message: String)? {
        let extensions = allowedExtensions
        if !actionExtensions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           extensions.isEmpty || extensions.contains(where: { $0.isEmpty || $0.contains(where: { "./\\*?\0".contains($0) }) }) {
            return ("actionExtensions", L10n.text("请填写扩展名，多项用分号分隔，例如 jpg;png。"))
        }
        if actionTarget == .folder && !extensions.isEmpty {
            return ("actionExtensions", L10n.text("仅限文件夹时，请清空扩展名。"))
        }
        if templates.contains(where: { $0.contains("\0") }) {
            return ("arguments", L10n.text("程序路径、参数和工作目录不能含有空字符。"))
        }
        if openWith {
            guard builtin == nil, let path = programPath, (path as NSString).expandingTildeInPath.hasPrefix("/"),
                  (path as NSString).pathExtension.lowercased() == "app", arguments.isEmpty, workingDirectory == nil else {
                return ("programPath", L10n.text("打开方式需要选择 .app，且不能指定参数或工作目录。"))
            }
        }
        if templates.contains(where: { $0.contains("{action_paths}") }) {
            let single = ["{action_path}", "{action_dir}", "{action_name}", "{action_stem}", "{action_ext}"]
            guard builtin == nil, arguments.filter({ $0 == "{action_paths}" }).count == 1,
                  ![programPath, workingDirectory].compactMap({ $0 }).contains(where: { $0.contains("{action_paths}") }),
                  !templates.contains(where: { text in
                      (text != "{action_paths}" && text.contains("{action_paths}")) ||
                          single.contains(where: { text.contains($0) })
                  }) else {
                return ("arguments", L10n.text("{action_paths} 须单独占一项参数，只能出现一次，不能与单选变量混用。"))
            }
        }
        return nil
    }

    func accepts(_ items: [SearchItem]) -> Bool {
        guard enabled, !items.isEmpty else { return false }
        if items.count > 1 {
            let multiple = ["copy", "copyPath", "editInVSCode", "chooseApplication"]
            guard multiple.contains(builtin ?? "") || editsShelf || openWith || arguments.contains("{action_paths}") else { return false }
        }
        let extensions = allowedExtensions
        return items.allSatisfy { item in
            guard item.isPathItem else { return false }
            if item.isActionFolder { return actionTarget != .file && extensions.isEmpty }
            return actionTarget != .folder &&
                (extensions.isEmpty || extensions.contains((item.target as NSString).pathExtension.lowercased()))
        }
    }
}

/// Expand only the original template. A path or query containing braces remains literal data.
struct CommandExpansion {
    let parameters: String
    let context: ExecutionContext
    let files: [URL]

    func arguments(_ templates: [String]) throws -> [String] {
        var result: [String] = []
        for template in templates {
            if template == "{action_paths}" {
                guard !files.isEmpty else { throw missingFile }
                result.append(contentsOf: files.map(\.path))
            } else {
                result.append(try expand(template))
            }
        }
        return result
    }

    private var missingFile: ItemExecutionError {
        ItemExecutionError(message: L10n.text("文件变量只能用于匹配的文件动作。"))
    }

    func expand(_ template: String) throws -> String {
        let expression = try NSRegularExpression(pattern: #"\{(query|current_folder|selected_file|action_path|action_dir|action_name|action_stem|action_ext)\}"#)
        let result = NSMutableString(string: template)
        for match in expression.matches(in: template, range: NSRange(template.startIndex..., in: template)).reversed() {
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
                guard files.count == 1, let file = files.first else { throw missingFile }
                switch placeholder {
                case "{action_dir}": replacement = file.deletingLastPathComponent().path
                case "{action_name}": replacement = file.lastPathComponent
                case "{action_stem}": replacement = file.deletingPathExtension().lastPathComponent
                case "{action_ext}": replacement = file.pathExtension
                default: replacement = file.path
                }
            }
            result.replaceCharacters(in: match.range, with: replacement)
        }
        return result as String
    }
}
