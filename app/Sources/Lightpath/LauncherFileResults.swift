import AppKit
import Combine
import LightpathCore

@MainActor
final class LauncherFileResultsModel: ObservableObject {
    @Published private(set) var searchSession: (any FeatureSearchSession)?
    private(set) var featureState: FeatureSearchState?
    private var featureSubscription: AnyCancellable?
    var isFeatureMode: Bool { searchSession != nil }
    private(set) var isFeatureSubmode = false
    var featureStatusHeight: CGFloat { searchSession?.presentation.statusHeight ?? 0 }
    private var projectionTask: Task<Void, Never>?
    private var projectedIndices: [Int]?
    private var sections = [Int: String]()
    private(set) var tableRows: [Int?] = []
    private(set) var tableIndex = [String: Int]()
    private(set) var rowRevision = 0
    private var recycled = Set<String>()
    private var projectedOptions: FileSearchOptions?

    func sectionTitle(at tableRow: Int) -> String? { sections[tableRow] }
    private func display(_ page: [FileSearchRow], headers: [Int: String] = [:]) {
        var entries = [Int?]()
        var indexes = [String: Int]()
        sections.removeAll()
        for (index, row) in page.enumerated() {
            if let title = headers[index] {
                sections[entries.count] = title
                entries.append(nil)
            }
            indexes[row.item.id] = entries.count
            entries.append(index)
        }
        tableRows = entries
        tableIndex = indexes
        rowRevision += 1
        rows = page
    }
    @Published private(set) var query: String
    @Published private(set) var rows: [FileSearchRow] = []
    @Published private(set) var total: UInt64 = 0
    @Published private(set) var isSearching = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var filters: [SearchFilterDefinition]
    @Published private(set) var filterKeywords = Set<String>()
    @Published private(set) var filterCounts = [String: UInt64]()
    @Published private(set) var dateCounts = [UInt32: UInt64]()
    @Published private(set) var modifiedWithinDays: UInt32?
    @Published private(set) var includeUncommon = false
    @Published private(set) var sort: FileSearchSort = .relevance
    @Published private(set) var ascending = true
    @Published var previewEnabled = false { didSet {
        searchSession?.setPreviewEnabled(previewEnabled)
        updatePreview()
    } }
    @Published private(set) var selectedIDs = Set<String>()
    @Published private(set) var selectedID: String?
    let preview = PreviewModel(generatesThumbnails: false)
    var focusInput: (() -> Void)?
    var focusResults: (() -> Void)?
    var items: [SearchItem] { rows.map(\.item) }
    var selectedItems: [SearchItem] {
        selectedIDs.compactMap { tableIndex[$0] }.sorted().compactMap { tableRows[$0].map { rows[$0].item } }
    }
    var selectedItem: SearchItem? { selectedID.flatMap { tableIndex[$0] }.flatMap { tableRows[$0] }.map { rows[$0].item } }
    var hasMore: Bool { UInt64(rows.count) < total }
    private let engine: SearchEngine
    let executor: ItemExecutor
    private let configuration: ConfigurationStore
    private let searchFeature: (any SearchFeature)?
    private var subscriptions = Set<AnyCancellable>()
    private var session: UInt64?
    private var queryID: UInt64 = 0
    private var resultsQueryID: UInt64?
    private var loadedLimit: UInt32 = 200
    private var request: SearchRequest<FileSearchResults>?
    private var isRefreshingIndex = false
    private var needsIndexRefresh = false
    private var restoringSelection: Set<String>?
    private var restoringPrimaryID: String?
    private var provisionalID: String?
    private var selectionChangedDuringReload = false
    private var openingSession = false
    private var stopped = false

    init(engine: SearchEngine, executor: ItemExecutor, configuration: ConfigurationStore, query: String, searchSession: (any FeatureSearchSession)? = nil, searchFeature: (any SearchFeature)? = SearchFeatures.current) {
        self.engine = engine; self.executor = executor; self.configuration = configuration; self.query = query
        self.searchFeature = searchFeature
        filters = configuration.value.fileSearch.filters

        configuration.didReload.sink { [weak self] value in
            guard let self else { return }
            self.projectedOptions = nil
            self.filters = value.fileSearch.filters
            self.filterKeywords.formIntersection(self.filters.map(\.keyword))
            if self.searchSession?.configurationIsCurrent == false { self.exitSearchFeature() }
            else { self.reload() }
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: Notification.Name("LightpathFolderIndexDidChange"))
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshIndexResults() }.store(in: &subscriptions)
        if let searchSession { attachSearch(searchSession); return }
        startRegularSession()
    }

    private func startRegularSession() {
        guard !openingSession else { return }
        openingSession = true
        let engine = engine
        Task { [weak self] in
            let opened = await Task.detached { engine.openSession() }.value
            guard let self, !self.stopped else {
                Task.detached { engine.releaseSession(session: opened) }; return
            }
            self.openingSession = false
            self.session = opened; self.reload()
        }
    }

    func setQuery(_ value: String) {
        if let searchSession { query = value; searchSession.edit(value); return }
        do {
            if let activation = try searchFeature?.activate(query: value, configuration: configuration, engine: engine) {
                request?.cancel(); request = nil
                queryID += 1
                attachSearch(activation.session)
                query = activation.query
                activation.session.edit(query)
                return
            }
        } catch { errorMessage = error.localizedDescription; return }
        guard query != value else { return }
        query = value; loadedLimit = 200
        // New input starts from its own first row; refreshes of the same input restore the selection.
        restoringSelection = []; restoringPrimaryID = nil; provisionalID = nil; selectionChangedDuringReload = false
        reload()
    }
    func setFilter(_ keyword: String?, extending: Bool) {
        var next = Set<String>()
        if let keyword {
            if extending { next = filterKeywords }
            if !next.insert(keyword).inserted { next.remove(keyword) }
        }
        guard next != filterKeywords else { return }
        filterKeywords = next; loadedLimit = 200; reload()
    }

    private var options: FileSearchOptions {
        FileSearchOptions(criteria: nil, filterKeyword: nil, modifiedWithinDays: modifiedWithinDays,
                          includeUncommon: includeUncommon, sort: sort, ascending: ascending,
                          filterKeywords: filterKeywords.sorted(), removedPaths: recycled.sorted())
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

    private func refreshIndexResults() {
        guard !isFeatureMode, session != nil else { return }
        if isSearching || isRefreshingIndex { needsIndexRefresh = true; return }
        guard resultsQueryID == queryID else { return }
        reload(refreshingIndex: true)
    }

    func reload(refreshingIndex: Bool = false) {
        if isFeatureMode { syncFeatureSearch(); return }
        request?.cancel(); request = nil
        guard !stopped, let session else { return }
        isRefreshingIndex = refreshingIndex
        needsIndexRefresh = false
        let engine = engine
        queryID += 1
        let generation = queryID
        errorMessage = nil
        if restoringSelection == nil {
            restoringSelection = selectedIDs
            restoringPrimaryID = selectedID
            selectionChangedDuringReload = false
        }
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !filterKeywords.isEmpty || modifiedWithinDays != nil else {
            display([]); total = 0; filterCounts = [:]; dateCounts = [:]; selectedIDs = []; selectedID = nil; restoringSelection = nil; restoringPrimaryID = nil; provisionalID = nil
            isSearching = false; updatePreview(); return
        }
        let options = self.options
        let text = query, limit = loadedLimit
        if refreshingIndex { resultsQueryID = generation }
        else { isSearching = true }
        request = SearchRequest(engine: engine, session: session, queryID: generation, limit: limit,
                                refreshingIndex: refreshingIndex, includeFileSources: true, start: {
            engine.searchFiles(session: session, queryId: generation, query: text, options: options)
            return nil
        }, read: { limit in
            engine.getFileSearchResults(session: session, queryId: generation, offset: 0, limit: limit)
        }, update: { [weak self] result, final in
            self?.applyResults(result, final: final)
        }, onError: { [weak self] in self?.errorMessage = $0 })
    }

    private func applyResults(_ result: FileSearchResults, final: Bool) {
        guard result.queryId == queryID else { return }
        resultsQueryID = queryID
        display(result.rows)
        total = result.total
        filterCounts = result.filterCounts
        dateCounts = result.dateCounts
        let desired = restoringSelection ?? selectedIDs
        selectedIDs = desired.filter { tableIndex[$0] != nil }
        var primary = restoringSelection == nil ? selectedID : restoringPrimaryID
        if !selectedIDs.isEmpty { provisionalID = nil }
        else if restoringSelection == nil || !selectionChangedDuringReload,
                let id = provisionalID.flatMap({ tableIndex[$0] != nil ? $0 : nil }) ?? rows.first?.item.id {
            selectedIDs = [id]; primary = id
            if restoringSelection != nil, desired.isEmpty {
                restoringSelection = selectedIDs; restoringPrimaryID = id
            } else if restoringSelection != nil {
                // The restored selection may still arrive from a later source; keep a usable row meanwhile.
                provisionalID = id
            }
        }
        selectedID = primary.flatMap { selectedIDs.contains($0) ? $0 : nil } ?? selectedItems.first?.id
        if final {
            restoringSelection = nil; restoringPrimaryID = nil; provisionalID = nil; isSearching = false
        }
        updatePreview()
        if final {
            isRefreshingIndex = false
            if needsIndexRefresh { refreshIndexResults() }
        }
    }
    func loadMore() {
        guard resultsQueryID == queryID, hasMore, loadedLimit <= UInt32.max - 200 else { return }
        loadedLimit += 200
        if let featureState { displayFeaturePage(featureState) }
        else { request?.loadMore(limit: loadedLimit) }
    }
    func select(_ index: Int) {
        select(rows.indices.contains(index) ? IndexSet(integer: index) : IndexSet(), primary: index)
    }
    func select(_ indexes: IndexSet, primary: Int) {
        selectedIDs = Set(indexes.filter { rows.indices.contains($0) }.map { rows[$0].item.id })
        if rows.indices.contains(primary), selectedIDs.contains(rows[primary].item.id) { selectedID = rows[primary].item.id }
        else { selectedID = selectedItems.first?.id }
        provisionalID = nil
        if restoringSelection != nil {
            restoringSelection = selectedIDs; restoringPrimaryID = selectedID
            selectionChangedDuringReload = true
        }
        if let searchSession { searchSession.select(ids: selectedIDs, primary: selectedID) }
        updatePreview()
    }
    private func updatePreview() {
        if previewEnabled {
            preview.load(selectedItem)
            preview.featureDetails = searchSession?.presentation.detailsView(for: selectedItem)
        }
        else { preview.clear() }
    }
    func stop() {
        projectionTask?.cancel(); projectionTask = nil
        searchSession?.cancel(); featureSubscription?.cancel()
        stopped = true
        request?.cancel(); request = nil; preview.clear(); subscriptions.removeAll()
        if let session { let engine = engine; Task.detached { engine.releaseSession(session: session) } }
        session = nil
    }
    private func attachSearch(_ session: any FeatureSearchSession) {
        searchSession = session
        display([])
        filterCounts = [:]; dateCounts = [:]; total = 0
        selectedID = nil; selectedIDs = []
        loadedLimit = 200
        featureSubscription = session.changes.sink { [weak self] in self?.syncFeatureSearch() }
        syncFeatureSearch()
    }
    private func syncFeatureSearch() {
        guard let searchSession else { return }
        let state = searchSession.state
        isFeatureSubmode = state.isSubmodeActive
        query = state.draft
        isSearching = state.isSearching
        projectionTask?.cancel()
        let source = state.rows, options = self.options, engine = self.engine
        if source.isEmpty {
            loadedLimit = 200
            projectedIndices = nil; projectedOptions = nil
            filterCounts = [:]; dateCounts = [:]
            displayFeaturePage(state)
            return
        }
        let previous = projectedOptions == options ? featureState?.rows : nil
        let previousIndices = projectedIndices, selected = state.selectedIDs
        // A transferred session must immediately retain its current selection and group headings.
        if featureState == nil, source.count <= loadedLimit,
           filterKeywords.isEmpty, modifiedWithinDays == nil, sort == .relevance, recycled.isEmpty {
            displayFeaturePage(state)
        }
        projectionTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) { () -> (FileProjection?, [Int]?, UInt32) in
                // The session also publishes selection, preview and progress changes.
                if previous == source { return (nil, previousIndices, 0) }
                guard !Task.isCancelled else { return (nil, nil, 0) }
                let projection = engine.projectFileRows(rows: source, options: options)
                var limit: UInt32 = 0
                let indices = projection.indices.enumerated().map { position, index in
                    let original = Int(index)
                    // A handoff or a re-ranking may put the selection beyond the loaded page.
                    if selected.contains(source[original].item.id) { limit = UInt32(position + 1) }
                    return original
                }
                return (projection, indices, limit)
            }
            let (projection, indices, limit) = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard let self, !Task.isCancelled else { return }
            self.loadedLimit = max(self.loadedLimit, limit)
            if let projection {
                self.filterCounts = projection.filterCounts
                self.dateCounts = projection.dateCounts
                self.projectedOptions = options
                self.projectedIndices = indices
            }
            if projection == nil, self.featureState?.sections == state.sections, self.featureState?.decorations == state.decorations {
                self.featureState = state
                self.applyFeatureSelection(state)
            } else {
                self.displayFeaturePage(state)
            }
        }
    }

    private func displayFeaturePage(_ state: FeatureSearchState) {
        featureState = state
        let count = projectedIndices?.count ?? state.rows.count
        total = UInt64(count)
        let indices = projectedIndices.map { Array($0.prefix(Int(loadedLimit))) } ?? Array(state.rows.indices.prefix(Int(loadedLimit)))
        var headers = [Int: String]()
        if sort == .relevance {
            // Filtering can remove the first (or every) row of a section.
            for section in state.sections {
                if let first = indices.firstIndex(where: { $0 >= section.startIndex }) { headers[first] = section.title }
            }
        }
        display(indices.map { state.rows[$0] }, headers: headers)
        applyFeatureSelection(state)
    }

    private func applyFeatureSelection(_ state: FeatureSearchState) {
        selectedIDs = state.selectedIDs.filter { tableIndex[$0] != nil }
        if selectedIDs.isEmpty, !state.selectedIDs.isEmpty, let first = rows.first { selectedIDs = [first.item.id] }
        selectedID = state.selectedID.flatMap { selectedIDs.contains($0) ? $0 : nil } ?? selectedItems.first?.id
        if selectedIDs != state.selectedIDs || selectedID != state.selectedID {
            searchSession?.select(ids: selectedIDs, primary: selectedID)
        }
        resultsQueryID = queryID
        if previewEnabled != state.previewEnabled { previewEnabled = state.previewEnabled }
        else { updatePreview() }
    }
    func exitSearchFeature() {
        projectionTask?.cancel(); projectionTask = nil
        searchSession?.cancel(); featureSubscription?.cancel(); featureSubscription = nil; searchSession = nil; featureState = nil; isFeatureSubmode = false
        projectedIndices = nil; projectedOptions = nil; loadedLimit = 200
        query = ""; display([]); total = 0; filterCounts = [:]; dateCounts = [:]; selectedIDs = []; selectedID = nil; preview.clear()
        if session == nil { startRegularSession() } else { reload() }
        focusInput?()
    }
    func exitSearchSubmode() {
        if isFeatureSubmode { performFeatureAction(.exitSubmode) }
    }

    @discardableResult
    func performFeatureAction(_ action: FeatureSearchAction) -> Bool {
        guard let searchSession else { return false }
        do {
            return try searchSession.handle(action, focusInput: focusInput) {
                errorMessage = nil
                syncFeatureSearch()
            }
        } catch { errorMessage = error.localizedDescription }
        return true
    }

    func handleSearchContinue() -> Bool {
        if isFeatureMode { return performFeatureAction(.continueSearching) }
        reload()
        return true
    }

    func inputReturn() {
        if performFeatureAction(.submit) { return }
        if let selectedID, let index = rows.firstIndex(where: { $0.item.id == selectedID }) { open(index) }
    }
    func resultDecoration(for item: SearchItem) -> SearchResultDecoration? { featureState?.decorations[item.id] }

    func openSettings(page: SettingsPage? = nil) { executor.openSettings(page: page) }
    func shelfActionFinished(_ result: Result<CommandDefinition, Error>) {
        switch result {
        case .failure(let error): errorMessage = error.localizedDescription
        case .success(let action): errorMessage = action.builtin == "cut" ? L10n.movePrepared : nil
        }
    }
    func availableActions(for targets: [SearchItem]? = nil) -> [CommandDefinition] { executor.availableActions(for: targets ?? selectedItems, contextProvider: nil) }

    func open(_ index: Int) {
        guard selectedIDs.count == 1, resultsQueryID == queryID, rows.indices.contains(index) else { return }
        openItem(rows[index].item)
    }
    func openItem(_ item: SearchItem) {
        let usedQuery = query
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.executor.executeSelection(item, query: usedQuery, engine: self.engine)
            } catch { self.errorMessage = error.localizedDescription }
        }
    }
    func moveToTrash(_ targets: [SearchItem]) {
        guard resultsQueryID == queryID, !targets.isEmpty, targets.allSatisfy({
            ($0.kind == .file || $0.kind == .folder) && $0.isPathItem && tableIndex[$0.id] != nil
        }) else { return }
        let urls = targets.map { URL(fileURLWithPath: $0.target) }
        NSWorkspace.shared.recycle(urls) { [weak self] moved, error in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                if !moved.isEmpty {
                    self.recycled.formUnion(moved.keys.map { $0.path.precomposedStringWithCanonicalMapping })
                    self.projectedOptions = nil
                    self.reload()
                }
                if let error { self.errorMessage = error.localizedDescription }
                else if moved.count < urls.count {
                    self.errorMessage = L10n.text("%1$@ 个项目未移到废纸篓", String(urls.count - moved.count))
                }
            }
        }
    }

    func executeAction(_ action: CommandDefinition, targets: [SearchItem]? = nil) {
        let items = targets ?? selectedItems
        guard resultsQueryID == queryID, !items.isEmpty,
              items.allSatisfy({ tableIndex[$0.id] != nil }),
              availableActions(for: items).contains(action) else { return }
        let usedQuery = query
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.executor.executeAction(action, for: items, contextProvider: nil,
                                                      engine: self.engine, query: usedQuery)
                if action.builtin == "cut" { self.errorMessage = L10n.movePrepared }
            } catch is CancellationError {
                self.focusResults?()
            } catch { self.errorMessage = error.localizedDescription }
        }
    }
}
