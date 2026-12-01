import AppKit
import CoreServices
import LightpathCore

@MainActor
public final class SpotlightProvider: NSObject {
    private var pending: Task<Void, Never>?
    private var query: MDQuery?
    private var explicitDirectories: [String] = []
    private var requestedAttributes: [CFString] = []
    private var completion: ((Result<[Candidate], Error>) -> Void)?

    public override init() { super.init() }

    deinit {
        CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetLocalCenter(), Unmanaged.passUnretained(self).toOpaque())
    }

    public func cancel() {
        pending?.cancel()
        pending = nil
        completion = nil
        if let query {
            CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetLocalCenter(), Unmanaged.passUnretained(self).toOpaque())
            self.query = nil
            MDQueryStop(query)
        }
    }

    public func search(expression: String, directories: [String] = [], includeSources: Bool = false, completion: @escaping (Result<[Candidate], Error>) -> Void) {
        cancel()
        guard !expression.isEmpty else { completion(.success([])); return }
        self.completion = completion
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(30)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.begin(expression: expression, directories: directories, includeSources: includeSources)
        }
    }

    // Value-list attributes arrive with the results; reading them per item is a synchronous IPC
    // each, which made a category of tens of thousands of files take most of a minute.
    private static let valueAttributes: [CFString] = [kMDItemContentTypeTree, kMDItemFSName, kMDItemFSContentChangeDate,
                                                                  kMDItemLastUsedDate, "kMDItemUseCount" as CFString,
                                                                  "kMDItemDateAdded" as CFString, kMDItemFSCreationDate,
                                                                  kMDItemFSSize]

    private func begin(expression: String, directories: [String], includeSources: Bool) {
        pending = nil
        requestedAttributes = Self.valueAttributes + (includeSources ? ["kMDItemWhereFroms" as CFString] : [])
        guard let query = MDQueryCreate(kCFAllocatorDefault, expression as CFString, requestedAttributes as CFArray, nil) else {
            finish(.failure(ItemExecutionError(message: L10n.text("无法创建文件搜索"))))
            return
        }
        self.query = query
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey], options: []) ?? []
        let localVolumes = volumes.filter { (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true }
        guard !localVolumes.isEmpty else {
            finish(.failure(ItemExecutionError(message: L10n.text("没有可搜索的本地磁盘"))))
            return
        }
        let scope = directories.isEmpty ? localVolumes : directories.map { URL(fileURLWithPath: $0).standardizedFileURL }
        guard scope.allSatisfy({ root in
            localVolumes.contains { volume in root.path == volume.path || volume.path == "/" || root.path.hasPrefix(volume.path + "/") }
                && (try? root.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
        }) else {
            finish(.failure(ItemExecutionError(message: L10n.text("搜索目录必须位于本地磁盘"))))
            return
        }
        explicitDirectories = directories
        MDQuerySetSearchScope(query, scope as CFArray, 0)
        CFNotificationCenterAddObserver(CFNotificationCenterGetLocalCenter(), Unmanaged.passUnretained(self).toOpaque(),
                                        { _, observer, _, object, _ in
            guard let observer, let object else { return }
            // MDQuery delivers notifications on the thread that called MDQueryExecute.
            MainActor.assumeIsolated {
                let provider = Unmanaged<SpotlightProvider>.fromOpaque(observer).takeUnretainedValue()
                provider.queryFinished(object)
            }
        }, kMDQueryDidFinishNotification, Unmanaged.passUnretained(query).toOpaque(), .deliverImmediately)
        // With no flags MDQuery gathers asynchronously on this main run loop, without live updates.
        guard MDQueryExecute(query, 0) else {
            finish(.failure(ItemExecutionError(message: L10n.text("系统未能开始文件搜索"))))
            return
        }
    }

    private func queryFinished(_ source: UnsafeRawPointer) {
        guard let query, source == UnsafeRawPointer(Unmanaged.passUnretained(query).toOpaque()) else { return }
        MDQueryDisableUpdates(query)
        // Filter and rank the complete recall in the engine; a source cap can be filled by
        // system files before any user files reach the search window.
        let rows = (0..<MDQueryGetResultCount(query)).compactMap { index -> MetadataRow? in
            guard let pointer = MDQueryGetResultAtIndex(query, index) else { return nil }
            let values = requestedAttributes.map { attribute in
                MDQueryGetAttributeValueOfResultAtIndex(query, attribute, index).map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() }
            }
            return MetadataRow(item: Unmanaged<MDItem>.fromOpaque(pointer).takeUnretainedValue(), values: values)
        }
        MDQueryEnableUpdates(query)
        MDQueryStop(query)
        // Retain the immutable result items before leaving the query's run loop.
        let batch = MetadataBatch(rows: rows, explicitDirectories: explicitDirectories)
        pending = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) { Self.readCandidates(batch) }
            let candidates = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard !Task.isCancelled else { return }
            self?.finish(.success(candidates))
        }
    }

    private struct MetadataRow {
        let item: MDItem
        let values: [AnyObject?]
    }

    // Immutable CF values and retained items; only this worker reads them.
    private struct MetadataBatch: @unchecked Sendable {
        let rows: [MetadataRow]
        let explicitDirectories: [String]
    }

    nonisolated private static func readCandidates(_ batch: MetadataBatch) -> [Candidate] {
        var candidates: [Candidate] = []
        var paths = Set<String>()
        for row in batch.rows {
            guard !Task.isCancelled else { break }
            guard let rawPath = MDItemCopyAttribute(row.item, kMDItemPath) as? String, rawPath.hasPrefix("/") else { continue }
            let url = URL(fileURLWithPath: rawPath).standardizedFileURL
            // Recheck the result volume so a mount inside a search root cannot admit a network file.
            guard let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .isHiddenKey]),
                  values.volumeIsLocal == true else { continue }
            let explicitlyScoped = batch.explicitDirectories.contains { root in
                let inside = url.path == root || root == "/" || url.path.hasPrefix(root + "/")
                let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path
                let uncommon = root.split(separator: "/").contains { $0 == "node_modules" || $0.hasPrefix(".") }
                    || root == library || root.hasPrefix(library + "/")
                    || (try? URL(fileURLWithPath: root).resourceValues(forKeys: [.isHiddenKey]).isHidden) == true
                return inside && uncommon
            }
            guard values.isHidden != true || explicitlyScoped else { continue }
            let path = url.path.precomposedStringWithCanonicalMapping
            // Data is a user-data mount beneath /System, not a system-file classification.
            // Keep the metadata path unchanged; this spelling is used only for classification.
            let dataRoot = "/System/Volumes/Data"
            let classificationPath = path.hasPrefix(dataRoot + "/") ? String(path.dropFirst(dataRoot.count)) : path
            let systemRoots = ["/System", "/bin", "/sbin", "/usr", "/private"]
            guard !systemRoots.contains(where: { classificationPath == $0 || classificationPath.hasPrefix($0 + "/") }) else { continue }
            guard paths.insert(path).inserted else { continue }
            let types = row.values[0] as? [String] ?? []
            let name = row.values[1] as? String ?? url.lastPathComponent
            let modified = row.values[2] as? Date
            let used = row.values[3] as? Date
            let count = row.values[4] as? NSNumber
            let added = row.values[5] as? Date
            let created = row.values[6] as? Date
            let size = row.values[7] as? NSNumber
            let sources = row.values.count > 8 ? row.values[8] as? [String] ?? [] : []
            candidates.append(Candidate(path: path, name: name.precomposedStringWithCanonicalMapping,
                                        isFolder: types.contains("public.folder"), contentTypes: types,
                                        modifiedAt: modified.map { Int64($0.timeIntervalSince1970) },
                                        lastUsedAt: used.map { Int64($0.timeIntervalSince1970) },
                                        useCount: count.map { UInt64(max(0, $0.int64Value)) } ?? 0,
                                        addedAt: added.map { Int64($0.timeIntervalSince1970) },
                                        createdAt: created.map { Int64($0.timeIntervalSince1970) },
                                        sizeBytes: types.contains("public.folder") ? nil : size.flatMap { $0.int64Value >= 0 ? UInt64($0.int64Value) : nil },
                                        whereFroms: sources))
        }
        return candidates
    }

    private func finish(_ result: Result<[Candidate], Error>) {
        let callback = completion
        cancel()
        callback?(result)
    }
}
