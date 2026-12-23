import AppKit
import Combine
import CoreServices

/// These are file-receiving directories, rather than whole application containers or caches.
/// Discovery reads directory entries only; message databases and attachment contents are not read.
public enum ChatFileLocations {
    private static let patterns = [
        ("wechat", "Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/*/msg/file"),
        ("wechat", "Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/*/*/Message/MessageTemp"),
        ("qq", "Library/Containers/com.tencent.qq/Data/Library/Application Support/QQ/*/FileRecv"),
        ("qq", "Library/Containers/com.tencent.qq/Data/Library/Application Support/QQ/nt_qq_*/nt_data/File"),
        ("telegram", "Downloads/Telegram Desktop"),
        ("whatsapp", "Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media")
    ]

    public static var applicationIDs: [String] { Array(Set(patterns.map { $0.0 })).sorted() }

    public static func directories(application: String? = nil, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        var found = Set<String>()
        for (token, pattern) in patterns where application == nil || application == token {
            var paths = [home]
            for segment in pattern.split(separator: "/").map(String.init) {
                paths = paths.flatMap { directory in
                    if segment.contains("*") {
                        let children = (try? FileManager.default.contentsOfDirectory(at: directory,
                            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
                        return children.filter { NSPredicate(format: "SELF LIKE %@", segment).evaluate(with: $0.lastPathComponent) }
                    }
                    return [directory.appendingPathComponent(segment, isDirectory: true)]
                }
            }
            for path in paths {
                guard let values = try? path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .volumeIsLocalKey]),
                      values.isDirectory == true, values.isSymbolicLink != true, values.volumeIsLocal == true else { continue }
                found.insert(path.standardizedFileURL.path.precomposedStringWithCanonicalMapping)
            }
        }
        return found.sorted()
    }

    static func applying(to settings: FileSearchConfiguration, directories: [String] = ChatFileLocations.directories()) -> FileSearchConfiguration {
        var result = settings
        var roots = Set(settings.enhancedIndexDirectories.map(canonical))
        for directory in directories where !roots.contains(where: { within(directory, root: $0) }) {
            result.enhancedIndexDirectories.append(directory)
            roots.insert(directory)
        }
        // The shipped broad Library/noise demotions precede the discovered defaults. All
        // user rules follow them, so an explicit hidden, excluded, low or high rule still wins.
        let defaults = settings.priorityRules.filter(isShippedDemotion)
        let explicit = settings.priorityRules.filter { !isShippedDemotion($0) }
        // An automatic exception must not outrank a user rule on its parent.
        let parents = explicit.filter { $0.kind == "folder" }.map { canonical($0.pattern) }
        let skippedPaths = FileSearchConfiguration.skippedDirectoryPaths.map(canonical)
        let manual = settings.enhancedIndexEnabled ? settings.enhancedIndexDirectories.map(canonical).filter { path in
            skippedPaths.contains { within(path, root: $0) } || path.split(separator: "/").contains {
                $0.hasPrefix(".") || FileSearchConfiguration.skippedDirectoryNames.contains($0.lowercased())
            }
        } : []
        let exceptions = (directories + manual).filter { path in
            !parents.contains { $0 != path && within(path, root: $0) }
        }
        result.priorityRules = defaults + exceptions.map {
            PriorityRuleDefinition(kind: "folder", pattern: $0, level: "normal")
        } + explicit
        return result
    }

    private static func isShippedDemotion(_ rule: PriorityRuleDefinition) -> Bool {
        guard rule.level == "low" else { return false }
        if rule.kind == "folder" {
            return canonical(rule.pattern) == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path
        }
        return rule.kind == "regex" && rule.pattern == "(^|/)(node_modules|\\.git)(/|$)|/\\.[^/]+"
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path.precomposedStringWithCanonicalMapping
    }

    private static func within(_ path: String, root: String) -> Bool {
        path == root || root == "/" || path.hasPrefix(root + "/")
    }
}

/// One app-lifetime discovery owner keeps the engine and index on the same directory set.
/// Refreshes are driven by native events and presenting search, never by keystrokes.
@MainActor
final class ChatFileLocationDiscovery {
    static let shared = ChatFileLocationDiscovery()
    static let didChange = Notification.Name("LightpathChatFileLocationsDidChange")
    private(set) var directories: [String]
    private var stream: FSEventStreamRef?
    private var subscriptions = Set<AnyCancellable>()
    private let home = FileManager.default.homeDirectoryForCurrentUser

    private init() {
        directories = ChatFileLocations.directories()
        startWatching()
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didMountNotification] {
            NSWorkspace.shared.notificationCenter.publisher(for: name)
                .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }.store(in: &subscriptions)
        }
    }

    func refresh() {
        let next = ChatFileLocations.directories()
        guard next != directories else { return }
        directories = next
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private var supportedRoots: [String] {
        ["Library/Containers/com.tencent.xinWeChat", "Library/Containers/com.tencent.qq",
         "Library/Group Containers/group.net.whatsapp.WhatsApp.shared", "Downloads/Telegram Desktop"]
            .map { home.appendingPathComponent($0).path }
    }

    private func startWatching() {
        var roots = Set<String>()
        for directory in ["Library/Containers", "Library/Group Containers", "Downloads"] {
            var root = home.appendingPathComponent(directory)
            var isDirectory: ObjCBool = false
            while root.path != home.path && !(FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) && isDirectory.boolValue) {
                root.deleteLastPathComponent()
            }
            roots.insert(root.path)
        }
        let paths = roots.sorted().filter { path in !roots.contains { $0 != path && path.hasPrefix($0 + "/") } }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, context, count, rawPaths, flags, _ in
            guard let context else { return }
            let paths = unsafeBitCast(rawPaths, to: NSArray.self) as! [String]
            let changes = (0..<count).map { (paths[$0], flags[$0]) }
            MainActor.assumeIsolated {
                Unmanaged<ChatFileLocationDiscovery>.fromOpaque(context).takeUnretainedValue().receive(changes)
            }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
        guard let created = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags) else {
            NSLog("LessFinder: could not watch supported attachment directories")
            return
        }
        FSEventStreamSetDispatchQueue(created, .main)
        if FSEventStreamStart(created) { stream = created }
        else {
            FSEventStreamInvalidate(created); FSEventStreamRelease(created)
            NSLog("LessFinder: could not start attachment directory discovery")
        }
    }

    private func receive(_ changes: [(String, FSEventStreamEventFlags)]) {
        let directoryChanges = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
        let rescan = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
        let relevant = changes.contains { rawPath, flags in
            if flags & rescan != 0 { return true }
            guard flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0, flags & directoryChanges != 0 else { return false }
            let path = rawPath.hasPrefix("/System/Volumes/Data/") ? String(rawPath.dropFirst("/System/Volumes/Data".count)) : rawPath
            return supportedRoots.contains { root in path == root || path.hasPrefix(root + "/") || root.hasPrefix(path + "/") }
        }
        if relevant { refresh() }
    }
}
