import AppKit
import CoreServices

struct IndexedApplication: Sendable, Equatable {
    let path: String
    let name: String
    let alternateName: String
    let bundleID: String?
    let searchTerms: [String]
}

@MainActor
final class ApplicationIndex {
    private let roots = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                         URL(fileURLWithPath: "/System/Applications", isDirectory: true),
                         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
    private var stream: FSEventStreamRef?
    private var onChange: (([IndexedApplication]) -> Void)?
    private var scanTask: Task<Void, Never>?
    private var generation = 0

    init() {}

    func start(onChange: @escaping ([IndexedApplication]) -> Void) {
        self.onChange = onChange
        if stream == nil {
            var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, context, _, _, _, _ in
                guard let context else { return }
                MainActor.assumeIsolated {
                    Unmanaged<ApplicationIndex>.fromOpaque(context).takeUnretainedValue().rescan()
                }
            }
            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
            if let newStream = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, roots.map(\.path) as CFArray,
                                                  FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags) {
                FSEventStreamSetDispatchQueue(newStream, .main)
                if FSEventStreamStart(newStream) { stream = newStream }
                else {
                    FSEventStreamInvalidate(newStream)
                    FSEventStreamRelease(newStream)
                    NSLog(L10n.text("LessFinder: 无法启动应用目录的 FSEvents 监听"))
                }
            } else { NSLog(L10n.text("LessFinder: 无法创建应用目录的 FSEvents 监听")) }
        }
        rescan()
    }

    func rescan() {
        generation += 1
        let request = generation
        let directories = roots
        scanTask?.cancel()
        scanTask = Task { @MainActor [weak self] in
            let applications = await Task.detached(priority: .userInitiated) { Self.scan(directories) }.value
            guard !Task.isCancelled, let self, self.generation == request else { return }
            self.onChange?(applications)
        }
    }

    func stop() {
        scanTask?.cancel()
        scanTask = nil
        generation += 1
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        onChange = nil
    }

    nonisolated private static func scan(_ roots: [URL]) -> [IndexedApplication] {
        let manager = FileManager.default
        var applications: [String: IndexedApplication] = [:]
        let systemAppLinks = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let cryptexApps = URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications", isDirectory: true).resolvingSymlinksInPath()
        func visit(_ directory: URL, depth: Int) {
            let includesSystemLinks = directory == systemAppLinks
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey]
            let entries: [URL]
            do {
                entries = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: includesSystemLinks ? [] : [.skipsHiddenFiles])
            } catch {
                if manager.fileExists(atPath: directory.path) { NSLog(L10n.text("LessFinder: 无法扫描应用目录 %@：%@"), directory.path, error.localizedDescription) }
                return
            }
            for entry in entries {
                guard let values = try? entry.resourceValues(forKeys: keys) else { continue }
                let isApplication = entry.pathExtension.lowercased() == "app"
                if values.isHidden == true {
                    // macOS exposes Cryptex apps such as Safari through hidden links in /Applications.
                    guard includesSystemLinks, isApplication, values.isSymbolicLink == true,
                          entry.resolvingSymlinksInPath().deletingLastPathComponent().path == cryptexApps.path else { continue }
                }
                if isApplication {
                    guard let bundle = Bundle(url: entry), bundle.executableURL != nil else { continue }
                    let path = entry.standardizedFileURL.path
                    let filename = entry.deletingPathExtension().lastPathComponent
                    let displayName = manager.displayName(atPath: path)
                    let name = displayName.lowercased().hasSuffix(".app") ? String(displayName.dropLast(4)) : displayName
                    applications[path] = IndexedApplication(path: path, name: name, alternateName: filename,
                                                            bundleID: bundle.bundleIdentifier,
                                                            searchTerms: ApplicationCatalog.bundled.searchTerms(for: bundle.bundleIdentifier))
                } else if depth == 0, values.isDirectory == true, values.isPackage != true {
                    visit(entry, depth: 1)
                }
            }
        }
        for root in roots { visit(root, depth: 0) }
        return applications.values.sorted { $0.path < $1.path }
    }
}
