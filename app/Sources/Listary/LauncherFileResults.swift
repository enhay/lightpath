import AppKit
import Combine
import ListaryCore

@MainActor
final class LauncherFileResultsModel: ObservableObject {
    @Published private(set) var query: String
    @Published private(set) var rows: [FileSearchRow] = []
    @Published private(set) var total: UInt64 = 0
    @Published private(set) var isSearching = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var filters: [SearchFilterDefinition]
    @Published private(set) var filterKeyword: String?
    @Published private(set) var modifiedWithinDays: UInt32?
    @Published private(set) var includeUncommon = false
    @Published private(set) var sort: FileSearchSort = .relevance
    @Published private(set) var ascending = true
    @Published var previewEnabled = false { didSet { updatePreview() } }
    @Published private(set) var selectedID: String?
    let preview = PreviewModel(generatesThumbnails: false)
    var focusInput: (() -> Void)?
    var focusResults: (() -> Void)?
    var items: [SearchItem] { rows.map(\.item) }
    var selectedItem: SearchItem? { rows.first { $0.item.id == selectedID }?.item }
    var hasMore: Bool { UInt64(rows.count) < total }
    private let engine: SearchEngine
    private let executor: ItemExecutor
    private let configuration: ConfigurationStore
    private let spotlight = SpotlightProvider()
    private var subscriptions = Set<AnyCancellable>()
    private var session: UInt64?
    private var queryID: UInt64 = 0
    private var resultsQueryID: UInt64?
    private var loadedLimit: UInt32 = 200
    private var requestTask: Task<Void, Never>?
    private var resultTask: Task<Void, Never>?
    private var indexTask: Task<Void, Never>?
    private var pendingSources = 0
    private var stopped = false

    init(engine: SearchEngine, executor: ItemExecutor, configuration: ConfigurationStore, query: String) {
        self.engine = engine; self.executor = executor; self.configuration = configuration; self.query = query
        filters = configuration.value.fileSearch.filters

        configuration.$value.dropFirst().sink { [weak self] value in
            guard let self else { return }
            self.filters = value.fileSearch.filters
            if let keyword = self.filterKeyword, !self.filters.contains(where: { $0.keyword == keyword }) { self.filterKeyword = nil }
            // The shared engine receives configuration through LauncherModel first.
            DispatchQueue.main.async { [weak self] in self?.reload() }
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: Notification.Name("ListaryFolderIndexDidChange"))
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.reload() }.store(in: &subscriptions)
        requestTask = Task { [weak self] in
            let opened = await Task.detached { engine.openSession() }.value
            guard let self, !self.stopped else {
                Task.detached { engine.releaseSession(session: opened) }; return
            }
            self.session = opened; self.reload()
        }
    }

    func setQuery(_ value: String) {
        guard query != value else { return }
        query = value; loadedLimit = 200; reload()
    }
    func setFilter(_ keyword: String?) {
        guard filterKeyword != keyword else { return }
        filterKeyword = keyword; loadedLimit = 200; reload()
    }
    func setModifiedWithinDays(_ days: UInt32?) {
        guard modifiedWithinDays != days else { return }
        modifiedWithinDays = days; loadedLimit = 200; reload()
    }
    func setIncludeUncommon(_ enabled: Bool) {
        guard includeUncommon != enabled else { return }
        includeUncommon = enabled; loadedLimit = 200; reload()
    }
    func setSort(_ value: FileSearchSort, ascending: Bool) {
        guard sort != value || self.ascending != ascending else { return }
        sort = value; self.ascending = ascending; reload()
    }

    func reload() {
        spotlight.cancel(); requestTask?.cancel(); resultTask?.cancel(); indexTask?.cancel()
        guard !stopped, let session else { return }
        let previous = queryID
        let engine = engine
        Task.detached { engine.cancelRequest(session: session, queryId: previous) }
        queryID += 1
        let generation = queryID
        errorMessage = nil
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            rows = []; total = 0; selectedID = nil; isSearching = false; updatePreview(); return
        }
        let options = FileSearchOptions(filterKeyword: filterKeyword, modifiedWithinDays: modifiedWithinDays,
                                        includeUncommon: includeUncommon, sort: sort, ascending: ascending)
        let text = query, limit = loadedLimit
        isSearching = true
        requestTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) { () -> (FileSearchResults, [String])? in
                guard !Task.isCancelled else { return nil }
                engine.searchFiles(session: session, queryId: generation, query: text, options: options)
                guard !Task.isCancelled else { return nil }
                return (engine.getFileSearchResults(session: session, queryId: generation, offset: 0, limit: limit),
                        engine.getRecallTerms(session: session, queryId: generation))
            }
            let result = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard let self, !Task.isCancelled, self.session == session, self.queryID == generation, let (results, terms) = result else { return }
            self.applyResults(results)
            if self.loadedLimit != limit { self.readResults() }
            // The enhanced index and Spotlight each merge in later; neither waits for the other.
            self.pendingSources = terms.isEmpty ? 1 : 2
            self.indexTask = Task { [weak self] in
                let changed = await Task.detached(priority: .userInitiated) {
                    engine.searchIndex(session: session, queryId: generation)
                }.value
                guard let self, !Task.isCancelled, self.session == session, self.queryID == generation else { return }
                self.finishSource()
                if changed { self.readResults() }
            }
            guard !terms.isEmpty else { return }
            self.spotlight.search(terms: terms) { [weak self] result in
                guard let self, self.session == session, self.queryID == generation else { return }
                switch result {
                case .success(let candidates): self.readResults(candidates: candidates)
                case .failure(let error):
                    self.finishSource(); self.errorMessage = "无法查询文件：\(error.localizedDescription)"
                }
            }
        }
    }

    private func readResults(candidates: [Candidate]? = nil) {
        guard !stopped, let session else { return }
        let engine = engine, generation = queryID, limit = loadedLimit
        resultTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) { () -> FileSearchResults? in
                guard !Task.isCancelled else { return nil }
                if let candidates { engine.ingestCandidates(session: session, queryId: generation, items: candidates) }
                guard !Task.isCancelled else { return nil }
                return engine.getFileSearchResults(session: session, queryId: generation, offset: 0, limit: limit)
            }
            let result = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard let self, !Task.isCancelled, self.session == session, self.queryID == generation, let result else { return }
            if candidates != nil { self.finishSource() }
            guard self.loadedLimit == limit else {
                if candidates != nil { self.readResults() }
                return
            }
            self.applyResults(result)
        }
    }
    private func finishSource() {
        pendingSources -= 1
        isSearching = pendingSources > 0
    }
    private func applyResults(_ result: FileSearchResults) {
        guard result.queryId == queryID else { return }
        resultsQueryID = queryID
        rows = result.rows; total = result.total
        if !rows.contains(where: { $0.item.id == selectedID }) { selectedID = rows.first?.item.id }
        updatePreview()
    }
    func loadMore() {
        guard resultsQueryID == queryID, hasMore, loadedLimit <= UInt32.max - 200 else { return }
        loadedLimit += 200; readResults()
    }
    func select(_ index: Int) {
        selectedID = rows.indices.contains(index) ? rows[index].item.id : nil
        updatePreview()
    }
    private func updatePreview() {
        if previewEnabled { preview.load(selectedItem) }
        else { preview.clear() }
    }
    func stop() {
        stopped = true
        spotlight.cancel(); requestTask?.cancel(); resultTask?.cancel(); indexTask?.cancel(); preview.clear(); subscriptions.removeAll()
        if let session { let engine = engine; Task.detached { engine.releaseSession(session: session) } }
        session = nil
    }
    func openConfiguration() { NSWorkspace.shared.open(configuration.url) }
    func availableActions() -> [CommandDefinition] { selectedItem.map { executor.availableActions(for: $0) } ?? [] }

    func open(_ index: Int) {
        guard resultsQueryID == queryID, rows.indices.contains(index) else { return }
        let item = rows[index].item
        let usedQuery = query
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.executor.execute(item: item, context: ExecutionContext())
                do { let engine = self.engine; try await Task.detached { try engine.recordExecution(key: item.historyKey, usedQuery: usedQuery, parameters: item.parameters) }.value }
                catch { self.errorMessage = "已打开，但未能保存搜索历史：\(error.localizedDescription)" }
            } catch { self.errorMessage = error.localizedDescription }
        }
    }
    func executeAction(_ action: CommandDefinition) {
        guard resultsQueryID == queryID, let item = selectedItem else { return }
        let usedQuery = query
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.executor.executeAction(action, for: item, context: ExecutionContext())
                let engine = self.engine
                try await Task.detached { try engine.recordExecution(key: item.historyKey, usedQuery: usedQuery, parameters: item.parameters) }.value
                if action.builtin == "cut" { self.errorMessage = L10n.movePrepared }
            } catch { self.errorMessage = error.localizedDescription }
        }
    }
}
