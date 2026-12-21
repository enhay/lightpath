import Foundation
import LightpathCore

/// One ordinary query. The engine owns merging and ranking, the window owns selection.
@MainActor
final class SearchRequest<Output: Sendable> {
    private let engine: SearchEngine
    private let session: UInt64
    private let queryID: UInt64
    private let spotlight = SpotlightProvider()
    private var searchTask: Task<Void, Never>?
    private var indexTask: Task<Void, Never>?
    private var readTask: Task<Void, Never>?
    // A refresh can request another page before the initial search returns. Wait for the index.
    private var pending = 1
    private var limit: UInt32
    private let refreshingIndex: Bool
    private let read: @Sendable (UInt32) -> Output
    private let update: (Output, Bool) -> Void

    init(engine: SearchEngine, session: UInt64, queryID: UInt64, limit: UInt32,
         refreshingIndex: Bool, includeFileSources: Bool,
         start: @escaping @Sendable () -> Output?,
         read: @escaping @Sendable (UInt32) -> Output,
         update: @escaping (Output, Bool) -> Void,
         onError: @escaping (String) -> Void) {
        self.engine = engine
        self.session = session
        self.queryID = queryID
        self.limit = limit
        self.refreshingIndex = refreshingIndex
        self.read = read
        self.update = update
        searchTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) { () -> (Output?, String?, Bool)? in
                guard !Task.isCancelled else { return nil }
                // A literal path in a file picker bypasses keyword parsing and all other sources.
                if let exact = start() { return (exact, nil, true) }
                guard !Task.isCancelled else { return nil }
                let initial = refreshingIndex ? nil : read(limit)
                let expression = includeFileSources ? engine.getSpotlightQuery(session: session, queryId: queryID) : nil
                return (initial, expression, !includeFileSources)
            }
            let result = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard let self, !Task.isCancelled, let (initial, expression, final) = result else { return }
            if let initial { update(initial, final) }
            if !final { self.searchFiles(expression, onError: onError) }
        }
    }

    func cancel() {
        spotlight.cancel()
        searchTask?.cancel()
        indexTask?.cancel()
        readTask?.cancel()
        Task.detached { [engine, session, queryID] in engine.cancelRequest(session: session, queryId: queryID) }
    }

    private func searchFiles(_ expression: String?, onError: @escaping (String) -> Void) {
        if expression != nil { pending += 1 }
        let engine = engine, session = session, queryID = queryID
        indexTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            ContentIndexController.beginSearch()
            defer { ContentIndexController.endSearch() }
            let changed = await Task.detached(priority: .userInitiated) {
                engine.searchIndex(session: session, queryId: queryID)
            }.value
            if !Task.isCancelled { self?.finishSource(changed: changed) }
        }
        guard let expression else { return }
        spotlight.search(expression: expression) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let candidates):
                self.searchTask = Task { [weak self] in
                    await Task.detached(priority: .userInitiated) {
                        engine.ingestCandidates(session: session, queryId: queryID, items: candidates)
                    }.value
                    if !Task.isCancelled { self?.finishSource(changed: !candidates.isEmpty) }
                }
            case .failure(let error):
                onError(L10n.text("无法查询文件：%1$@", String(describing: error.localizedDescription)))
                self.finishSource(changed: false)
            }
        }
    }

    private func finishSource(changed: Bool) {
        pending -= 1
        // The last read follows both merges, even if the two sources completed out of order.
        if pending == 0 || (changed && !refreshingIndex) { readResults() }
    }

    func loadMore(limit: UInt32) {
        self.limit = limit
        if !refreshingIndex || pending == 0 { readResults() }
    }

    private func readResults() {
        readTask?.cancel()
        readTask = Task { [weak self, read, limit] in
            let result = await Task.detached(priority: .userInitiated) { read(limit) }.value
            guard let self, !Task.isCancelled else { return }
            self.update(result, self.pending == 0)
        }
    }
}

extension SearchItem {
    var isPathItem: Bool { [.application, .file, .folder, .filterFolder].contains(kind) && target.hasPrefix("/") }

    static func existingPathItem(_ text: String) -> SearchItem? {
        guard text.hasPrefix("/") || text.hasPrefix("~/"), !text.contains("\0") else { return nil }
        let path = (text as NSString).expandingTildeInPath
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory) else { return nil }
        return pathItem(path, isFolder: directory.boolValue)
    }

    static func pathItem(_ path: String, isFolder: Bool) -> SearchItem {
        let kind: SearchItemKind = isFolder ? .folder : .file
        return SearchItem(kind: kind, id: path, title: URL(fileURLWithPath: path).lastPathComponent,
            subtitle: path, target: path, keyword: nil, parameters: nil, highlightPositions: [], hotkey: nil,
            historyKey: HistoryKey(kind: kind, id: path))
    }
}
