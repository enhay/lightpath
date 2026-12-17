import AppKit
import Combine
import LightpathCore

@MainActor
final class LauncherFileResultsModel: ObservableObject {
    @Published private(set) var searchSession: (any FeatureSearchSession)?
    private var featureSubscription: AnyCancellable?
    var isFeatureMode: Bool { searchSession != nil }
    var isFeatureSubmode: Bool { searchSession?.isSubmodeActive == true }
    var featureStatusHeight: CGFloat { searchSession?.statusHeight ?? 0 }
    var tableRows: [Int?] {
        var values = rows.indices.map { Optional($0) }
        for section in (searchSession?.sections ?? []).reversed() { values.insert(nil, at: section.startIndex) }
        return values
    }
    func sectionTitle(at tableRow: Int) -> String? {
        (searchSession?.sections ?? []).enumerated().first { $0.element.startIndex + $0.offset == tableRow }?.element.title
    }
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
    @Published var previewEnabled = false { didSet {
        if let searchSession, searchSession.previewEnabled != previewEnabled { searchSession.previewEnabled = previewEnabled }
        updatePreview()
    } }
    @Published private(set) var selectedIDs = Set<String>()
    @Published private(set) var selectedID: String?
    let preview = PreviewModel(generatesThumbnails: false)
    var focusInput: (() -> Void)?
    var focusResults: (() -> Void)?
    var items: [SearchItem] { rows.map(\.item) }
    var selectedItems: [SearchItem] { rows.map(\.item).filter { selectedIDs.contains($0.id) } }
    var selectedItem: SearchItem? { rows.first { $0.item.id == selectedID }?.item }
    var hasMore: Bool { !isFeatureMode && UInt64(rows.count) < total }
    private let engine: SearchEngine
    private let executor: ItemExecutor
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
            self.filters = value.fileSearch.filters
            if let keyword = self.filterKeyword, !self.filters.contains(where: { $0.keyword == keyword }) { self.filterKeyword = nil }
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
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filterKeyword != nil || modifiedWithinDays != nil else {
            rows = []; total = 0; selectedIDs = []; selectedID = nil; restoringSelection = nil; restoringPrimaryID = nil; provisionalID = nil
            isSearching = false; updatePreview(); return
        }
        let options = FileSearchOptions(criteria: nil, filterKeyword: filterKeyword, modifiedWithinDays: modifiedWithinDays,
                                        includeUncommon: includeUncommon, sort: sort, ascending: ascending)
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
        rows = result.rows; total = result.total
        let desired = restoringSelection ?? selectedIDs
        let ids = Set(rows.map(\.item.id))
        selectedIDs = desired.intersection(ids)
        var primary = restoringSelection == nil ? selectedID : restoringPrimaryID
        if !selectedIDs.isEmpty { provisionalID = nil }
        else if restoringSelection == nil || !selectionChangedDuringReload,
                let id = provisionalID.flatMap({ ids.contains($0) ? $0 : nil }) ?? rows.first?.item.id {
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
        guard !isFeatureMode, resultsQueryID == queryID, hasMore, loadedLimit <= UInt32.max - 200 else { return }
        loadedLimit += 200
        request?.loadMore(limit: loadedLimit)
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
            preview.featureDetails = searchSession?.detailsView(for: selectedItem)
        }
        else { preview.clear() }
    }
    func stop() {
        searchSession?.cancel(); featureSubscription?.cancel()
        stopped = true
        request?.cancel(); request = nil; preview.clear(); subscriptions.removeAll()
        if let session { let engine = engine; Task.detached { engine.releaseSession(session: session) } }
        session = nil
    }
    private func attachSearch(_ session: any FeatureSearchSession) {
        searchSession = session
        featureSubscription = session.changes.sink { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.syncFeatureSearch() }
        }
        syncFeatureSearch()
    }
    private func syncFeatureSearch() {
        guard let searchSession else { return }
        query = searchSession.draft
        rows = searchSession.rows; total = UInt64(rows.count)
        selectedIDs = searchSession.selectedIDs; selectedID = searchSession.selectedID
        isSearching = searchSession.isSearching; previewEnabled = searchSession.previewEnabled
        resultsQueryID = queryID
        updatePreview(); objectWillChange.send()
    }
    func exitSearchFeature() {
        searchSession?.cancel(); featureSubscription?.cancel(); featureSubscription = nil; searchSession = nil
        query = ""; rows = []; total = 0; selectedIDs = []; selectedID = nil; preview.clear()
        if session == nil { startRegularSession() } else { reload() }
        focusInput?()
    }
    func exitSearchSubmode() {
        guard let searchSession, searchSession.isSubmodeActive else { return }
        searchSession.exitSubmode()
        query = searchSession.draft
        focusInput?()
    }
    func submitFeatureSearch() {
        guard let searchSession, searchSession.shouldSubmit else { return }
        do {
            errorMessage = nil
            try searchSession.submit()
            query = searchSession.draft
        } catch { errorMessage = error.localizedDescription }
    }

    func performSearchStatusAction() {
        guard let searchSession else { return }
        if searchSession.isSubmodeActive { submitFeatureSearch(); return }
        if searchSession.statusActionEditsQuery { focusInput?(); return }
        errorMessage = nil
        searchSession.continueSearching()
        query = searchSession.draft
        if searchSession.isSubmodeActive { focusInput?() }
    }
    func handleSearchContinue() -> Bool {
        guard let searchSession else { return false }
        if searchSession.isSubmodeActive { submitFeatureSearch(); return true }
        if searchSession.canContinue {
            errorMessage = nil
            searchSession.continueSearching()
            query = searchSession.draft
            if searchSession.isSubmodeActive { focusInput?() }
        }
        return true
    }
    func inputReturn() {
        if let searchSession, searchSession.shouldSubmit { submitFeatureSearch(); return }
        if let selectedID, let index = rows.firstIndex(where: { $0.item.id == selectedID }) { open(index) }
    }
    func resultDecoration(for item: SearchItem) -> SearchResultDecoration? { searchSession?.decoration(for: item) }

    func openSettings(page: SettingsPage? = nil) { executor.openSettings(page: page) }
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
    func executeAction(_ action: CommandDefinition, targets: [SearchItem]? = nil) {
        let items = targets ?? selectedItems
        guard resultsQueryID == queryID, !items.isEmpty,
              availableActions(for: items).contains(where: { $0.id == action.id }) else { return }
        let usedQuery = query
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.executor.executeAction(action, for: items, contextProvider: nil,
                                                      engine: self.engine, query: usedQuery)
                if action.builtin == "cut" { self.errorMessage = L10n.movePrepared }
            } catch { self.errorMessage = error.localizedDescription }
        }
    }
}
