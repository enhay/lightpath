import AppKit
import CoreServices
import ListaryCore

@MainActor
final class SpotlightProvider: NSObject {
    private var pending: Task<Void, Never>?
    private var query: MDQuery?
    private var completion: ((Result<[Candidate], Error>) -> Void)?

    deinit {
        CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetLocalCenter(), Unmanaged.passUnretained(self).toOpaque())
    }

    func cancel() {
        pending?.cancel()
        pending = nil
        completion = nil
        if let query {
            CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetLocalCenter(), Unmanaged.passUnretained(self).toOpaque())
            self.query = nil
            MDQueryStop(query)
        }
    }

    func search(terms: [String], completion: @escaping (Result<[Candidate], Error>) -> Void) {
        cancel()
        let usable = terms.filter { $0.count > 1 }
        guard !usable.isEmpty else { completion(.success([])); return }
        self.completion = completion
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(30)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.begin(terms: usable)
        }
    }

    private func begin(terms: [String]) {
        pending = nil
        let expression = terms.map { term in
            let escaped = term.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "*", with: "\\*")
            return "kMDItemFSName == \"*\(escaped)*\"cd"
        }.joined(separator: " && ")
        guard let query = MDQueryCreate(kCFAllocatorDefault, expression as CFString, nil, nil) else {
            finish(.failure(ItemExecutionError(message: "无法创建文件搜索")))
            return
        }
        self.query = query
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey], options: []) ?? []
        let localVolumes = volumes.filter { (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true }
        guard !localVolumes.isEmpty else {
            finish(.failure(ItemExecutionError(message: "没有可搜索的本地磁盘")))
            return
        }
        MDQuerySetSearchScope(query, localVolumes as CFArray, 0)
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
            finish(.failure(ItemExecutionError(message: "系统未能开始文件搜索")))
            return
        }
    }

    private func queryFinished(_ source: UnsafeRawPointer) {
        guard let query, source == UnsafeRawPointer(Unmanaged.passUnretained(query).toOpaque()) else { return }
        MDQueryDisableUpdates(query)
        // Filter and rank the complete recall in the engine; a source cap can be filled by
        // system files before any user files reach the search window.
        let items = (0..<MDQueryGetResultCount(query)).compactMap { index -> MDItem? in
            guard let pointer = MDQueryGetResultAtIndex(query, index) else { return nil }
            return Unmanaged<MDItem>.fromOpaque(pointer).takeUnretainedValue()
        }
        MDQueryEnableUpdates(query)
        MDQueryStop(query)
        // Retain the immutable result items before leaving the query's run loop.
        let batch = MetadataBatch(items: items)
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

    // MDItem attribute reads are synchronous IPC. Only this worker reads the retained items.
    private struct MetadataBatch: @unchecked Sendable {
        let items: [MDItem]
    }

    nonisolated private static func readCandidates(_ batch: MetadataBatch) -> [Candidate] {
        var candidates: [Candidate] = []
        var paths = Set<String>()
        for item in batch.items {
            guard !Task.isCancelled else { break }
            guard let rawPath = MDItemCopyAttribute(item, kMDItemPath) as? String, rawPath.hasPrefix("/") else { continue }
            let url = URL(fileURLWithPath: rawPath).standardizedFileURL
            // Recheck the result volume so a mount inside a search root cannot admit a network file.
            guard let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .isHiddenKey]),
                  values.volumeIsLocal == true, values.isHidden != true else { continue }
            let path = url.path.precomposedStringWithCanonicalMapping
            // Data is a user-data mount beneath /System, not a system-file classification.
            // Keep the metadata path unchanged; this spelling is used only for classification.
            let dataRoot = "/System/Volumes/Data"
            let classificationPath = path.hasPrefix(dataRoot + "/") ? String(path.dropFirst(dataRoot.count)) : path
            let systemRoots = ["/System", "/bin", "/sbin", "/usr", "/private"]
            guard !systemRoots.contains(where: { classificationPath == $0 || classificationPath.hasPrefix($0 + "/") }) else { continue }
            guard paths.insert(path).inserted else { continue }
            let types = MDItemCopyAttribute(item, kMDItemContentTypeTree) as? [String] ?? []
            let name = MDItemCopyAttribute(item, kMDItemFSName) as? String ?? url.lastPathComponent
            let modified = MDItemCopyAttribute(item, kMDItemFSContentChangeDate) as? Date
            let used = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
            let count = MDItemCopyAttribute(item, "kMDItemUseCount" as CFString) as? NSNumber
            candidates.append(Candidate(path: path, name: name.precomposedStringWithCanonicalMapping,
                                        isFolder: types.contains("public.folder"), contentTypes: types,
                                        modifiedAt: modified.map { Int64($0.timeIntervalSince1970) },
                                        lastUsedAt: used.map { Int64($0.timeIntervalSince1970) },
                                        useCount: count.map { UInt64(max(0, $0.int64Value)) } ?? 0))
        }
        return candidates
    }

    private func finish(_ result: Result<[Candidate], Error>) {
        let callback = completion
        cancel()
        callback?(result)
    }
}
