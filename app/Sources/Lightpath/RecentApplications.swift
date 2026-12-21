import AppKit
import LightpathCore

/// Activation history has a different lifecycle from search execution learning.
@MainActor
final class RecentApplications {
    struct Entry: Codable, Sendable {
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

    nonisolated static func items(applications: [Entry], paths: [PathHistoryEntry], excluding currentPath: String?,
                                  sourceApp: String? = nil) -> [SearchItem] {
        // Rank before checking the filesystem. A history can include thousands of paths on slow volumes.
        var candidates: [(path: String, name: String?, kind: SearchItemKind, time: TimeInterval, preferred: Bool)] = applications.map {
            ($0.path, $0.name, .application, $0.activatedAt, false)
        }
        candidates += paths.map {
            ($0.path, nil, $0.isFolder ? .folder : .file, TimeInterval($0.lastVisit), $0.sourceApp == sourceApp)
        }
        candidates.sort {
            if $0.preferred != $1.preferred { return $0.preferred }
            return $0.time == $1.time ? $0.path < $1.path : $0.time > $1.time
        }
        var items = [SearchItem]()
        var seen = Set<String>()
        for candidate in candidates where candidate.path != currentPath {
            if Task.isCancelled { break }
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &directory),
                  candidate.kind == .application || directory.boolValue == (candidate.kind == .folder) else { continue }
            let url = URL(fileURLWithPath: candidate.path, isDirectory: directory.boolValue)
            guard seen.insert(url.standardizedFileURL.path).inserted else { continue }
            items.append(SearchItem(kind: candidate.kind, id: candidate.path, title: candidate.name ?? url.lastPathComponent,
                                    subtitle: candidate.path, target: candidate.path, keyword: nil, parameters: nil,
                                    highlightPositions: [], hotkey: nil, historyKey: HistoryKey(kind: candidate.kind, id: candidate.path)))
            if items.count == 3 { break }
        }
        return items
    }
}
