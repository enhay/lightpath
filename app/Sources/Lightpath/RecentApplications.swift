import AppKit
import LightpathCore

/// Activation history has a different lifecycle from search execution learning.
@MainActor
final class RecentApplications {
    struct Entry: Codable {
        var path: String
        var name: String
        var activatedAt: TimeInterval
    }

    private let url: URL
    private(set) var entries: [Entry]

    init(directory: URL) throws {
        url = directory.appendingPathComponent("recent-applications.json")
        entries = FileManager.default.fileExists(atPath: url.path)
            ? try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url)) : []
    }

    @discardableResult
    func record(_ application: NSRunningApplication) throws -> Bool {
        guard application.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              application.activationPolicy == .regular, let bundle = application.bundleURL else { return false }
        let path = bundle.standardizedFileURL.path
        var updated = entries.filter { $0.path != path && FileManager.default.fileExists(atPath: $0.path) }
        updated.insert(Entry(path: path, name: application.localizedName ?? bundle.deletingPathExtension().lastPathComponent,
                             activatedAt: Date().timeIntervalSince1970), at: 0)
        // Keep extra history for the application excluded while invoking the launcher.
        updated = Array(updated.prefix(11))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(updated).write(to: url, options: .atomic)
        entries = updated
        return true
    }

    static func items(applications: [Entry], paths: [PathHistoryEntry], excluding currentPath: String?) -> [SearchItem] {
        var candidates: [(SearchItem, TimeInterval)] = applications.compactMap { entry in
            guard entry.path != currentPath, FileManager.default.fileExists(atPath: entry.path) else { return nil }
            return (item(kind: .application, path: entry.path, name: entry.name), entry.activatedAt)
        }
        candidates += paths.compactMap { entry in
            var directory: ObjCBool = false
            guard entry.path != currentPath, FileManager.default.fileExists(atPath: entry.path, isDirectory: &directory),
                  directory.boolValue == entry.isFolder else { return nil }
            return (item(kind: entry.isFolder ? .folder : .file, path: entry.path, name: URL(fileURLWithPath: entry.path).lastPathComponent),
                    TimeInterval(entry.lastVisit))
        }
        candidates.sort { $0.1 == $1.1 ? $0.0.target < $1.0.target : $0.1 > $1.1 }
        var seen = Set<String>()
        return Array(candidates.compactMap { candidate in
            seen.insert(URL(fileURLWithPath: candidate.0.target).standardizedFileURL.path).inserted ? candidate.0 : nil
        }.prefix(8))
    }

    private static func item(kind: SearchItemKind, path: String, name: String) -> SearchItem {
        SearchItem(kind: kind, id: path, title: name, subtitle: path, target: path, keyword: nil,
                   parameters: nil, highlightPositions: [], hotkey: nil, historyKey: HistoryKey(kind: kind, id: path))
    }
}
