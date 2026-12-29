import Foundation
import LightpathCore

struct SnippetDefinition: Codable, Sendable, Equatable {
    var id = ""
    var title = ""
    var keyword = ""
    var text = ""
    var enabled = true

    var template: SnippetTemplate { SnippetTemplate(text) }
    var rowID: String { "snippet." + id }
}

/// Parse a user-authored template once. Neither clipboard text nor answers are reinterpreted.
struct SnippetTemplate {
    private enum Part {
        case literal(String), date(String), clipboard, input(String)
    }
    private var parts: [Part] = []
    private(set) var fields: [String] = []
    private(set) var usesClipboard = false

    init(_ text: String) {
        let pattern = #"\{(date(?::[^{}\r\n]{1,64})?|time|clipboard|input:[^{}\r\n]+)\}"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { parts = [.literal(text)]; return }
        var start = text.startIndex
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            if start < range.lowerBound { parts.append(.literal(String(text[start..<range.lowerBound]))) }
            let name = text[range].dropFirst().dropLast()
            switch name {
            case "date": parts.append(.date("yyyy-MM-dd"))
            case "time": parts.append(.date("HH:mm"))
            case "clipboard": parts.append(.clipboard); usesClipboard = true
            default:
                if name.hasPrefix("date:") {
                    parts.append(.date(String(name.dropFirst(5))))
                } else {
                    let label = name.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    if label.isEmpty { parts.append(.literal(String(text[range]))) }
                    else {
                        if !fields.contains(label) { fields.append(label) }
                        parts.append(.input(label))
                    }
                }
            }
            start = range.upperBound
        }
        parts.append(.literal(String(text[start...])))
    }

    func render(answers: [String: String], date: Date = Date(), timeZone: TimeZone = .current,
                clipboard: () -> String?) throws -> String {
        let original = usesClipboard ? clipboard() : nil
        var result = ""
        for part in parts {
            let value: String
            switch part {
            case .literal(let text): value = text
            case .date(let format):
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = timeZone
                formatter.dateFormat = format
                value = formatter.string(from: date)
            case .clipboard:
                guard let original else { throw ItemExecutionError(message: L10n.text("剪贴板中没有可用的文本。")) }
                value = original
            case .input(let label):
                guard let answer = answers[label], !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ItemExecutionError(message: L10n.text("请填写%1$@", label))
                }
                value = answer
            }
            // A small template can otherwise repeat a very large clipboard value arbitrarily.
            guard value.utf8.count <= 1_048_576 - result.utf8.count else {
                throw ItemExecutionError(message: L10n.text("片段展开后超过 1 MB，请缩短文本。"))
            }
            result += value
        }
        return result
    }
}

struct SnippetDraft {
    let definition: SnippetDefinition
    let originalQuery: String
    let insert: Bool
    let template: SnippetTemplate
    var answers = [String: String]()

    var nextField: String? { template.fields.first { answers[$0] == nil } }
    var prompt: SearchItem {
        let progress = "\(answers.count + 1)/\(template.fields.count)"
        let hint: String
        if answers.count + 1 < template.fields.count { hint = L10n.text("回车继续，Esc 取消填写") }
        else { hint = insert ? L10n.text("回车插入原输入框，Esc 取消填写") : L10n.text("↩ 复制 · ⌘↩ 插入原输入框") }
        return SnippetSearch.row(id: definition.rowID, title: definition.title, subtitle: progress + " · " + hint)
    }
}

enum SnippetSearch {
    static let settingsID = "snippet-settings"

    static func row(id: String, title: String, subtitle: String, keyword: String? = nil) -> SearchItem {
        SearchItem(kind: .command, id: id, title: title, subtitle: subtitle, target: "", keyword: keyword, parameters: nil,
                   highlightPositions: [], hotkey: nil, historyKey: HistoryKey(kind: .command, id: id))
    }

    // Never expose the body to ranking, suggestions, file search or a model.
    static func results(query: String, snippets: [SnippetDefinition]) -> [SearchItem] {
        let needle = query.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches = snippets.filter { snippet in
            snippet.enabled && (needle.isEmpty || snippet.keyword.lowercased().contains(needle) || snippet.title.localizedCaseInsensitiveContains(needle))
        }
        func priority(_ snippet: SnippetDefinition) -> Int {
            let keyword = snippet.keyword.lowercased()
            return keyword == needle ? 0 : keyword.hasPrefix(needle) ? 1 : 2
        }
        var rows = matches.sorted { priority($0) < priority($1) }.map { snippet in
            var info = [";" + snippet.keyword]
            if snippet.text.contains("{input:") { info.append(L10n.text("填写后使用")) }
            if snippet.text.contains("{clipboard}") { info.append(L10n.text("使用剪贴板")) }
            info.append(L10n.text("↩ 复制 · ⌘↩ 插入原输入框"))
            return row(id: snippet.rowID, title: snippet.title, subtitle: info.joined(separator: " · "), keyword: ";" + snippet.keyword)
        }
        if needle.isEmpty {
            rows.append(row(id: settingsID, title: L10n.text("管理文本片段…"), subtitle: L10n.text("在设置中添加或编辑片段")))
        }
        return rows
    }
}
