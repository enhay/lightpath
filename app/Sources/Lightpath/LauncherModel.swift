import AppKit
import Combine
import LightpathCore

@MainActor
final class LauncherModel: ObservableObject {
    @Published private(set) var query = ""
    @Published private(set) var items: [SearchItem] = []
    @Published var selectedIndex = 0 {
        didSet {
            if actionTarget == nil, let searchSession, let selectedItem, selectedItem.id != featureState?.selectedID || selectedIndex != oldValue {
                searchSession.select(ids: [selectedItem.id], primary: selectedItem.id)
            }
        }
    }
    @Published private(set) var searchSession: (any FeatureSearchSession)?
    private(set) var featureState: FeatureSearchState?
    private var featureLimit = 200
    private var featureSubscription: AnyCancellable?
    var isFeatureMode: Bool { searchSession != nil }
    var isFeatureSubmode: Bool { actionTarget == nil && featureState?.isSubmodeActive == true }
    var featureStatusHeight: CGFloat { actionTarget == nil ? searchSession?.presentation.statusHeight ?? 0 : 0 }

    @Published private(set) var visibleIndices: [Int] = []
    @Published private(set) var webMode: SearchItem?
    @Published private(set) var actionTarget: SearchItem?
    @Published private(set) var snippetDraft: SnippetDraft?
    var snippetPasteboard = NSPasteboard.general
    var insertSnippet: ((String) -> Bool)?
    var isSnippetMode: Bool {
        searchContext == .launcher && !isFeatureMode && actionTarget == nil && webMode == nil &&
            (snippetDraft != nil || query.first == ";" || query.first == "；")
    }
    @Published var previewEnabled = false {
        didSet {
            if previewEnabled && searchContext == .launcher { dismissLauncherTip() }
            searchSession?.setPreviewEnabled(previewEnabled)
        }
    }
    @Published var inputFocused = false
    @Published var fileWindowFolder: String?
    @Published var finderTarget: FinderJumpTarget?

    @Published private var clipboardItem: SearchItem?
    var onClipboardItem: ((SearchItem) -> Void)?

    private var showsRecommendations: Bool {
        query.isEmpty && !isComposing && !isFeatureMode && !isSnippetMode && actionTarget == nil && webMode == nil
            && errorMessage == nil && statusMessage == nil
    }

    var finderRecommendation: SearchItem? {
        guard showsRecommendations, let finderTarget else { return nil }
        if !dialogPrefersFolders, let file = finderTarget.selectedFile { return file }
        return finderTarget.folder.target == fileWindowFolder ? nil : finderTarget.folder
    }

    var clipboardRecommendation: SearchItem? {
        guard showsRecommendations, let clipboardItem, clipboardItem.target != finderRecommendation?.target,
              clipboardItem.target != fileWindowFolder else { return nil }
        return clipboardItem
    }

    func refreshClipboard() {
        clipboardItem = NSPasteboard.general.singleItem?.fileOrPath
    }

    @Published private(set) var isSearching = false
    @Published private(set) var isExecuting = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var statusMessage: String?
    private(set) var isComposing = false
    private var isPresented = false
    private var countedLauncherTipForPresentation = false
    private var launcherTipActiveForPresentation = false
    static let tipRowHeight: CGFloat = 30
    let searchContext: SearchContext
    var dialogPrefersFolders = false
    private var movedDialogSelection = false
    var currentApplication: () -> NSRunningApplication? = { nil }
    private var recentApplications: RecentApplications?
    private var recentApplicationsError: String?
    var pathExecutor: ((SearchItem) async throws -> Void)?
    var onDismiss: (() -> Void)?
    var onFileSearch: (() -> Void)?
    var onPresentError: (() -> Void)?
    var focusInput: (() -> Void)?
    var contextProvider: WindowContextProvider?
    let onboarding: OnboardingState
    private let configuration: ConfigurationStore
    let executor: ItemExecutor
    private let searchFeature: (any SearchFeature)?
    private let service: SearchService
    private var engine: SearchEngine? { service.engine }
    private var session: UInt64?
    private var queryID: UInt64 = 0
    private var resultsQueryID: UInt64?
    // Index updates can restart the same search while its empty result is still visible.
    private var hasCompletedEmptySearch = false
    private var hasCurrentResults: Bool { isFeatureMode || actionTarget != nil || webMode != nil || resultsQueryID == queryID }
    private var subscriptions = Set<AnyCancellable>()
    private var suggestionTask: Task<Void, Never>?
    private var request: SearchRequest<[SearchItem]>?
    private var isRefreshingIndex = false
    private var needsIndexRefresh = false
    private var actions: [CommandDefinition] = []
    private var restoredSelection: SearchItem?
    private var actionReturnState: (query: String, webMode: SearchItem?, selection: SearchItem?)?

    convenience init(configuration: ConfigurationStore, index: ApplicationIndex?, executor: ItemExecutor,
                     sharedEngine: SearchEngine? = nil, searchContext: SearchContext = .launcher,
                     searchFeature: (any SearchFeature)? = SearchFeatures.current, onboarding: OnboardingState? = nil) {
        self.init(service: SearchService(configuration: configuration, index: index, engine: sharedEngine),
                  executor: executor, searchContext: searchContext, searchFeature: searchFeature, onboarding: onboarding)
    }

    init(service: SearchService, executor: ItemExecutor, searchContext: SearchContext = .launcher,
         searchFeature: (any SearchFeature)? = SearchFeatures.current, onboarding: OnboardingState? = nil) {
        self.service = service
        self.configuration = service.configuration
        self.executor = executor
        self.searchFeature = searchFeature
        self.searchContext = searchContext
        self.onboarding = onboarding ?? OnboardingState()
        if searchContext == .launcher {
            do { recentApplications = try RecentApplications(directory: configuration.url.deletingLastPathComponent()) }
            catch { recentApplicationsError = L10n.text("无法读取最近应用：%1$@", String(describing: error.localizedDescription)) }
        }
        session = engine?.openSession()
        configuration.didReload.sink { [weak self] value in
            self?.applyConfiguration(value)
        }.store(in: &subscriptions)
        applyConfiguration(configuration.value)
        self.onboarding.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: Notification.Name("LightpathFolderIndexDidChange"))
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshIndexResults() }.store(in: &subscriptions)
        service.indexChanged.sink { [weak self] in self?.refreshIndexResults() }.store(in: &subscriptions)
    }

    var selectedItem: SearchItem? { items.indices.contains(selectedIndex) ? items[selectedIndex] : nil }
    var rowHeight: CGFloat { [.dialog, .fileManager].contains(searchContext) ? 32 : actionTarget == nil ? 52 : 36 }
    var listHeight: CGFloat { min(CGFloat(items.count) * rowHeight + CGFloat(actionTarget == nil ? featureState?.sections.count ?? 0 : 0) * 24, searchContext == .dialog ? 8 * rowHeight : searchContext == .fileManager ? 290 : 470) }
    var previewItem: SearchItem? { isSnippetMode ? nil : actionTarget ?? selectedItem }
    var modeTitle: String? {
        if isSnippetMode { return snippetDraft?.nextField ?? L10n.text("文本片段") }
        return actionTarget != nil ? L10n.action : isFeatureMode ? searchSession?.presentation.title : webMode?.title
    }
    var showsNoResults: Bool {
        guard !isFeatureMode, items.isEmpty, !query.isEmpty, errorMessage == nil, !isComposing else { return false }
        return actionTarget != nil || webMode != nil ? !isSearching : hasCompletedEmptySearch
    }
    var emptyResultsSuggestion: SearchFeatureSuggestion? {
        guard showsNoResults, !isSnippetMode, actionTarget == nil, webMode == nil else { return nil }
        return searchFeature?.emptyResultsSuggestion(query: query, configuration: configuration)
    }
    var launcherHotkeyDisplayName: String { ShortcutBinding.displayName(configuration.value.hotkeys.launcher) }
    var showsLauncherTip: Bool {
        searchContext == .launcher
            && launcherTipActiveForPresentation
            && !onboarding.isLauncherTipDismissed
            && !onboarding.isPracticeActive
            && query.isEmpty && !isComposing
            && !isFeatureMode && !isSnippetMode && actionTarget == nil && webMode == nil
            && errorMessage == nil && statusMessage == nil
            && !items.isEmpty
    }
    var showsDialogTip: Bool {
        searchContext == .dialog
            && onboarding.shouldShowDialogTip
            && !isFeatureMode && actionTarget == nil
            && errorMessage == nil && statusMessage == nil
    }
    var contentHeight: CGFloat {
        58 + (items.isEmpty ? (showsNoResults ? 44 : 0) : 9 + listHeight)
            + (isFeatureMode && actionTarget == nil ? featureStatusHeight : (errorMessage == nil ? 0 : 48) + (statusMessage == nil ? 0 : 36))
            + (showsLauncherTip ? Self.tipRowHeight : 0)
    }
    var placeholder: String {
        if let field = snippetDraft?.nextField { return L10n.text("请填写%1$@", field) }
        return isFeatureMode && actionTarget == nil ? searchSession!.presentation.placeholder : actionTarget != nil ? L10n.actionCue : webMode == nil ? L10n.launcherCue : L10n.webSearchCue
    }

    func stop() {
        searchSession?.cancel(); featureSubscription?.cancel()
        cancelPendingSearch()
        if let session, let engine { Task.detached { engine.releaseSession(session: session) } }
        session = nil
        subscriptions.removeAll()
    }

    func setQuery(_ text: String, composing: Bool = false) {
        restoredSelection = nil
        movedDialogSelection = false
        if text != query || composing { hasCompletedEmptySearch = false }
        query = text
        isComposing = composing
        if actionTarget == nil, let searchSession {
            searchSession.edit(text)
            return
        }
        if searchContext == .launcher, !isSnippetMode, actionTarget == nil, webMode == nil, !composing, let engine {
            do {
                if try activateSearchFeature(text, engine: engine) { return }
            } catch { reportError(error.localizedDescription); return }
        }
        if composing { cancelPendingSearch() }
        else { search() }
    }

    func reportError(_ message: String) {
        errorMessage = message
        onPresentError?()
    }

    func setPresented(_ presented: Bool) {
        isPresented = presented
        if !presented {
            countedLauncherTipForPresentation = false
            launcherTipActiveForPresentation = false
            cancelPendingSearch()
            exitSearchFeature()
        } else {
            ChatFileLocationDiscovery.shared.refresh()
            if errorMessage == nil { search() }
            updateLauncherTipEligibility()
        }
    }

    func dismissLauncherTip() {
        launcherTipActiveForPresentation = false
        onboarding.dismissLauncherTip()
    }

    func dismissDialogTip() {
        onboarding.dismissDialogTip()
    }

    private func updateLauncherTipEligibility() {
        guard isPresented, searchContext == .launcher, !countedLauncherTipForPresentation,
              query.isEmpty, !isComposing, !isFeatureMode, !isSnippetMode, actionTarget == nil, webMode == nil,
              !items.isEmpty else { return }
        countedLauncherTipForPresentation = true
        launcherTipActiveForPresentation = onboarding.beginLauncherEmptyPresentation()
    }

    func finishCompositionIfNeeded(_ text: String) {
        if isComposing { setQuery(text) }
    }

    func setVisibleIndices(_ indices: [Int]) {
        let valid = indices.filter { items.indices.contains($0) }.sorted()
        if visibleIndices != valid { visibleIndices = valid }
        if valid.last == items.indices.last, !valid.isEmpty { loadNextFeaturePage() }
    }

    private func loadNextFeaturePage() {
        guard actionTarget == nil, let state = featureState, items.count < state.rows.count else { return }
        featureLimit = min(items.count + 200, state.rows.count)
        items.append(contentsOf: state.rows[items.count..<featureLimit].map(\.item))
    }

    func hotkeyHint(at index: Int) -> String {
        if let hotkey = items[index].hotkey, !hotkey.isEmpty { return ShortcutBinding.displayName(hotkey) }
        guard let visible = visibleIndices.prefix(9).firstIndex(of: index) else { return "" }
        return "⌘\(visible + 1)"
    }

    func moveSelection(_ delta: Int) {
        guard !items.isEmpty else { return }
        if searchContext == .dialog { movedDialogSelection = true }
        if selectedIndex + delta >= items.count { loadNextFeaturePage() }
        selectedIndex = min(max(selectedIndex + delta, 0), items.count - 1)
    }

    func movePage(_ delta: Int) { moveSelection(delta * max(1, min(9, visibleIndices.count))) }

    func completeKeyword() {
        guard !isFeatureMode, actionTarget == nil, webMode == nil, let item = selectedItem,
              let keyword = item.keyword, !keyword.isEmpty else { return }
        setQuery(item.kind == .filter ? item.target : isSnippetMode ? keyword : keyword + " ")
        focusInput?()
    }

    @discardableResult
    func escape() -> Bool {
        guard !isComposing else { return false }
        if let draft = snippetDraft {
            snippetDraft = nil
            setQuery(draft.originalQuery)
            focusInput?()
        } else if let previous = actionReturnState {
            actionTarget = nil
            actionReturnState = nil
            actions = []
            webMode = previous.webMode
            setQuery(previous.query)
            if let selection = previous.selection {
                if let index = items.firstIndex(where: { $0.id == selection.id && $0.kind == selection.kind }) { selectedIndex = index }
                else { restoredSelection = selection }
            }
            focusInput?()
        } else if isFeatureSubmode {
            performFeatureAction(.exitSubmode)
        } else if isFeatureMode {
            exitSearchFeature(); setQuery(""); focusInput?()
        } else if webMode != nil {
            webMode = nil
            setQuery("")
            focusInput?()
        } else { onDismiss?() }
        return true
    }

    func backspaceFromEmpty() -> Bool {
        guard query.isEmpty, (isFeatureMode || snippetDraft != nil || webMode != nil || actionTarget != nil), !isComposing else { return false }
        return escape()
    }

    func executeSelected() {
        if emptyResultsSuggestion != nil { activateEmptyResultsSuggestion(); return }
        if performFeatureAction(.submit) { return }
        guard hasCurrentResults, let item = selectedItem else { return }
        execute(item)
    }

    func executeVisible(_ number: Int) {
        guard hasCurrentResults else { return }
        let visible = Array(visibleIndices.prefix(9))
        guard visible.indices.contains(number - 1) else { return }
        execute(items[visible[number - 1]])
    }

    func executeRow(_ index: Int) {
        guard hasCurrentResults, items.indices.contains(index) else { return }
        selectedIndex = index
        execute(items[index])
    }

    func executeLocalHotkey(_ event: NSEvent) -> Bool {
        guard !isComposing, !isSnippetMode else { return false }
        let scopes = searchContext == .fileManager ? ["local", "filemanager", "global"] : ["local"]
        guard let command = configuration.value.commands.first(where: {
            $0.enabled && scopes.contains($0.hotkeyScope.lowercased())
                && $0.hotkey.map { LauncherHotkey.matches($0, event: event) } == true
        }) else { return false }
        let item = SearchItem(kind: .command, id: command.id, title: command.displayTitle,
                              subtitle: command.programPath ?? "", target: command.builtin ?? command.programPath ?? "",
                              keyword: command.keyword, parameters: nil, highlightPositions: [], hotkey: command.hotkey,
                              historyKey: HistoryKey(kind: .command, id: command.id))
        execute(item)
        return true
    }

    @discardableResult
    func enterActionMode(at index: Int? = nil) -> Bool {
        guard hasCurrentResults, !isComposing, !isExecuting, actionTarget == nil, featureState?.isSubmodeActive != true else { return false }
        if let index, items.indices.contains(index) { selectedIndex = index }
        guard let target = selectedItem else { return false }
        let available = executor.availableActions(for: [target], contextProvider: contextProvider)
        guard !available.isEmpty else { return false }
        actionReturnState = (query, webMode, target)
        actionTarget = target
        actions = available
        webMode = nil
        if searchContext == .launcher { dismissLauncherTip() }
        setQuery("")
        focusInput?()
        return true
    }

    func executeActionHotkey(_ event: NSEvent) -> Bool {
        let scopes = searchContext == .fileManager ? ["local", "filemanager", "global"] : ["local", "global"]
        guard hasCurrentResults, !isComposing, !isExecuting, let target = actionTarget ?? selectedItem,
              let action = executor.availableActions(for: [target], contextProvider: contextProvider).first(where: {
                  scopes.contains($0.hotkeyScope.lowercased())
                    && $0.hotkey.map { LauncherHotkey.matches($0, event: event) } == true
              }) else { return false }
        performAction(action, targets: [target])
        return true
    }

    func subtitle(for item: SearchItem) -> String {
        guard let folder = fileWindowFolder, item.isPathItem else { return item.subtitle }
        let prefix = folder == "/" ? "/" : folder + "/"
        return item.target.hasPrefix(prefix) ? String(item.target.dropFirst(prefix.count)) : item.subtitle
    }

    func executeFileWindowAction(_ action: CommandDefinition, targets: [SearchItem]) {
        guard !isComposing, !isExecuting else { return }
        performAction(action, targets: targets)
    }

    func recordApplicationActivation(_ application: NSRunningApplication) {
        do {
            if try recentApplications?.record(application) == true { recentApplicationsError = nil }
        } catch { recentApplicationsError = L10n.text("无法保存最近应用：%1$@", String(describing: error.localizedDescription)) }
        if query.isEmpty, webMode == nil, actionTarget == nil { search() }
    }

    func refreshResults() { search() }
    func executeMenuItem(_ item: SearchItem, navigate: ((SearchItem) async throws -> Void)? = nil) {
        execute(item, navigate: navigate)
    }
    func reset() {
        exitSearchFeature()
        snippetDraft = nil
        actionTarget = nil
        actionReturnState = nil
        webMode = nil
        actions = []
        // Drop the old rows now so a hidden panel never reappears with them before the new search lands.
        replaceItems([])
        setQuery("")
    }
    func recordPathVisit(_ path: String, isFolder: Bool, sourceApp: String) throws {
        try engine?.recordPathVisit(path: path, isFolder: isFolder, sourceApp: sourceApp)
    }
    func pathHistory(sourceApp: String?, limit: UInt32 = 100) -> [PathHistoryEntry] {
        engine?.getPathHistory(limit: limit, sourceApp: sourceApp) ?? []
    }

    func makeFileResultsModel() -> LauncherFileResultsModel? {
        guard let engine else { return nil }
        return LauncherFileResultsModel(engine: engine, executor: executor, configuration: configuration,
                                        query: isSnippetMode ? "" : actionReturnState?.query ?? query, searchSession: searchSession, searchFeature: searchFeature)
    }

    private func attachSearch(_ session: any FeatureSearchSession) {
        searchSession = session
        featureSubscription = session.changes.sink { [weak self] in self?.syncFeatureSearch() }
    }
    @discardableResult
    private func activateSearchFeature(_ text: String, engine: SearchEngine) throws -> Bool {
        guard let activation = try searchFeature?.activate(query: text, configuration: configuration, engine: engine) else { return false }
        cancelPendingSearch(); queryID += 1
        attachSearch(activation.session)
        query = activation.query; activation.session.edit(query)
        errorMessage = nil; statusMessage = nil; previewEnabled = false
        syncFeatureSearch()
        return true
    }
    func activateEmptyResultsSuggestion() {
        guard let suggestion = emptyResultsSuggestion, let engine else { return }
        do { if try activateSearchFeature(suggestion.activationQuery, engine: engine) { focusInput?() } }
        catch { reportError(error.localizedDescription) }
    }
    private func syncFeatureSearch() {
        guard let searchSession, actionTarget == nil else { return }
        let state = searchSession.state
        featureState = state
        if !isComposing, query != state.draft { query = state.draft }
        let selection = state.rows.firstIndex { $0.item.id == state.selectedID } ?? 0
        if state.rows.isEmpty { featureLimit = 200 }
        featureLimit = max(featureLimit, selection + 1)
        let page = state.rows.prefix(featureLimit).map(\.item)
        if items != page { items = page }
        if selectedIndex != selection { selectedIndex = selection }
        previewEnabled = state.previewEnabled
        isSearching = state.isSearching
        objectWillChange.send()
    }

    @discardableResult
    func performFeatureAction(_ action: FeatureSearchAction) -> Bool {
        guard let searchSession, actionTarget == nil else { return false }
        guard !isComposing else { return true }
        do {
            return try searchSession.handle(action, focusInput: focusInput) {
                errorMessage = nil
                syncFeatureSearch()
            }
        } catch { reportError(error.localizedDescription) }
        return true
    }

    func handleSearchContinue() -> Bool { performFeatureAction(.continueSearching) }

    func detachSearchForTransfer() {
        featureSubscription?.cancel(); featureSubscription = nil
        searchSession = nil; featureState = nil; featureLimit = 200
    }
    private func exitSearchFeature() {
        searchSession?.cancel(); detachSearchForTransfer()
    }
    func resultDecoration(for item: SearchItem) -> SearchResultDecoration? {
        featureState?.decorations[item.id]
    }

    private func cancelPendingSearch() {
        isRefreshingIndex = false
        needsIndexRefresh = false
        suggestionTask?.cancel()
        suggestionTask = nil
        isSearching = false
        request?.cancel()
        request = nil
    }

    private func applyConfiguration(_ value: AppConfiguration) {
        if searchSession?.configurationIsCurrent == false { reset(); return }
        if let draft = snippetDraft, !value.snippets.contains(draft.definition) {
            snippetDraft = nil
            setQuery(draft.originalQuery)
            return
        }
        if let error = service.configurationError {
            cancelPendingSearch()
            errorMessage = error
            return
        }
        if let mode = webMode {
            if let updated = value.webSearch.first(where: { $0.id == mode.id && $0.enabled && $0.url.contains("{query}") }) {
                webMode = SearchItem(kind: .webSearch, id: updated.id, title: updated.displayTitle, subtitle: updated.url,
                                     target: updated.url, keyword: updated.keyword, parameters: nil,
                                     highlightPositions: [], hotkey: nil, historyKey: mode.historyKey)
            } else { webMode = nil }
        }
        search()
    }

    private func refreshIndexResults() {
        guard isPresented, !isComposing, !isFeatureMode, !isSnippetMode, actionTarget == nil, webMode == nil,
              !query.isEmpty || searchContext == .fileManager else { return }
        // Let Spotlight finish even when file events arrive faster than a search.
        if isSearching || isRefreshingIndex { needsIndexRefresh = true; return }
        search(refreshingIndex: true)
    }

    private func search(refreshingIndex: Bool = false) {
        if isFeatureMode, actionTarget == nil { syncFeatureSearch(); return }
        cancelPendingSearch()
        if isSnippetMode, !isComposing {
            errorMessage = nil
            statusMessage = nil
            queryID += 1
            resultsQueryID = queryID
            let rows = snippetDraft.map { [$0.prompt] } ?? SnippetSearch.results(query: query, snippets: configuration.value.snippets)
            replaceItems(rows)
            hasCompletedEmptySearch = rows.isEmpty
            return
        }
        guard !isComposing, let engine, let session else { return }
        errorMessage = service.configurationError ?? recentApplicationsError
        statusMessage = nil
        queryID += 1
        if let actionTarget { searchActions(for: actionTarget); return }
        if let webMode { searchWeb(webMode, generation: queryID); return }
        if searchContext == .dialog, query.isEmpty { resultsQueryID = queryID; replaceItems([]); return }
        let showRecent = searchContext == .launcher && query.isEmpty
        if showRecent && !isPresented { return }
        let applications = showRecent ? recentApplications?.entries ?? [] : nil
        let current = showRecent ? currentApplication() : nil
        let currentPath = current?.bundleURL?.standardizedFileURL.path
        let sourceApp = current?.localizedName ?? current?.bundleIdentifier
        let generation = queryID, text = query, context = searchContext
        let rankingContext: SearchContext = dialogPrefersFolders ? .folderDialog : context
        isRefreshingIndex = refreshingIndex
        if refreshingIndex { resultsQueryID = generation }
        else { isSearching = true }
        request = SearchRequest(engine: engine, session: session, queryID: generation, limit: 52,
                                refreshingIndex: refreshingIndex, includeFileSources: isPresented, start: {
            if let applications {
                return RecentApplications.items(applications: applications,
                    paths: engine.getPathHistory(limit: 2000, sourceApp: nil), excluding: currentPath, sourceApp: sourceApp)
            }
            if (context == .fileManager || context == .dialog), let item = SearchItem.existingPathItem(text) {
                return [item]
            }
            engine.search(session: session, queryId: generation, query: text, context: rankingContext)
            return nil
        }, read: { limit in
            engine.getSearchResults(session: session, queryId: generation, offset: 0, limit: limit).items
        }, update: { [weak self] items, final in
            guard let self else { return }
            let preserve = self.resultsQueryID == generation && (context != .dialog || self.movedDialogSelection)
            self.resultsQueryID = generation
            self.replaceItems(items, preservingSelection: preserve)
            if final { self.finishSearch() }
        }, onError: { [weak self] in self?.errorMessage = $0 })
    }

    private func finishSearch() {
        hasCompletedEmptySearch = items.isEmpty && errorMessage == nil
        isRefreshingIndex = false
        isSearching = false
        if needsIndexRefresh { refreshIndexResults() }
    }

    private func replaceItems(_ incoming: [SearchItem], preservingSelection: Bool = false) {
        let results = incoming
        let selection = restoredSelection ?? (preservingSelection ? selectedItem : nil)
        if !results.isEmpty { hasCompletedEmptySearch = false }
        items = results.map { result in
            var item = result
            switch item.kind {
            case .moreResults: item.title = L10n.text("展示更多“%1$@”的文件搜索结果", item.target)
            case .url: item.subtitle = L10n.text("在浏览器中打开")
            default: break
            }
            return item
        }
        selectedIndex = selection.flatMap { previous in
            results.firstIndex { $0.id == previous.id && $0.kind == previous.kind }
        } ?? 0
        if let restoredSelection, results.contains(where: { $0.id == restoredSelection.id && $0.kind == restoredSelection.kind }) {
            self.restoredSelection = nil
        }
        if preservingSelection || searchContext == .dialog { setVisibleIndices(visibleIndices) }
        else { visibleIndices = Array(results.indices.prefix(9)) }
        updateLauncherTipEligibility()
    }

    private func searchActions(for target: SearchItem) {
        actions = executor.availableActions(for: [target], contextProvider: contextProvider)
        let matches: [(CommandDefinition, TextMatch?)] = actions.compactMap { action in
            if query.isEmpty { return (action, nil) }
            guard let match = matchText(text: action.displayTitle, query: query) else { return nil }
            return (action, match)
        }.sorted { ($0.1?.score ?? 0) > ($1.1?.score ?? 0) }
        replaceItems(matches.map { action, match in
            SearchItem(kind: .command, id: action.id, title: action.displayTitle, subtitle: "", target: target.target,
                keyword: nil, parameters: nil, highlightPositions: match?.positions ?? [], hotkey: action.hotkey,
                historyKey: target.historyKey)
        })
    }

    private func searchWeb(_ mode: SearchItem, generation: UInt64) {
        let typed = query
        replaceItems(typed.isEmpty ? [] : [webResult(mode, query: typed)])
        guard isPresented, !typed.isEmpty,
              let entry = configuration.value.webSearch.first(where: { $0.id == mode.id }),
              let suggestions = WebSuggestions(entry: entry, query: typed) else { return }
        isSearching = true
        suggestionTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(20))
                let unique = try await suggestions.fetch()
                guard let self, !Task.isCancelled, self.queryID == generation, self.webMode?.id == mode.id else { return }
                self.replaceItems(([typed] + Array(unique)).map { self.webResult(mode, query: $0) })
                self.isSearching = false
            } catch {
                guard let self, !Task.isCancelled, self.queryID == generation else { return }
                // Remote suggestions are optional; the first row still executes the user's exact query.
                self.isSearching = false
            }
        }
    }

    private func webResult(_ mode: SearchItem, query: String) -> SearchItem {
        SearchItem(kind: .webSearch, id: mode.id, title: query, subtitle: mode.title,
                   target: mode.target, keyword: mode.keyword, parameters: query,
                   highlightPositions: [], hotkey: nil, historyKey: mode.historyKey)
    }

    private func execute(_ item: SearchItem, navigate: ((SearchItem) async throws -> Void)? = nil) {
        guard !isExecuting, !isComposing else { return }
        if isSnippetMode { useSnippet(item, insert: false); return }
        if let target = actionTarget, let action = actions.first(where: { $0.id == item.id }) {
            performAction(action, targets: [target])
            return
        }
        if item.kind == .filter { setQuery(item.target); focusInput?(); return }
        if item.kind == .webSearch, item.target.contains("{query}"), (item.parameters ?? "").isEmpty {
            webMode = item
            setQuery("")
            focusInput?()
            return
        }
        if item.kind == .moreResults { onFileSearch?(); return }
        let usedQuery = webMode.map { ($0.keyword ?? "") + " " + query } ?? query
        isExecuting = true
        errorMessage = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.executor.executeSelection(item, query: usedQuery, engine: self.engine,
                                                         contextProvider: self.contextProvider, navigate: navigate ?? self.pathExecutor)
                self.webMode = nil
                self.actionTarget = nil
                self.actionReturnState = nil
                self.setQuery("")
                self.isExecuting = false
                if self.searchContext != .dialog { self.onDismiss?() }
            } catch is CancellationError {
                self.isExecuting = false
            } catch {
                self.errorMessage = error.localizedDescription
                self.isExecuting = false
                self.onPresentError?()
            }
        }
    }

    func insertSelectedSnippet() {
        guard hasCurrentResults, isSnippetMode, !isComposing, !isExecuting, let item = selectedItem else { return }
        useSnippet(item, insert: true)
    }

    private func useSnippet(_ item: SearchItem, insert: Bool) {
        if item.id == SnippetSearch.settingsID { executor.openSettings(page: .snippets); return }
        guard let definition = configuration.value.snippets.first(where: { $0.enabled && $0.rowID == item.id }) else { return }
        var draft = snippetDraft ?? SnippetDraft(definition: definition, originalQuery: query,
                                                 insert: insert, template: definition.template)
        if snippetDraft != nil, let field = draft.nextField {
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                errorMessage = L10n.text("请填写%1$@", field)
                return
            }
            draft.answers[field] = query
        }
        if draft.nextField != nil {
            snippetDraft = draft
            setQuery("")
            focusInput?()
            return
        }
        do {
            let result = try draft.template.render(answers: draft.answers) { snippetPasteboard.string(forType: .string) }
            snippetPasteboard.clearContents()
            guard snippetPasteboard.setString(result, forType: .string) else {
                throw ItemExecutionError(message: L10n.text("无法写入剪贴板"))
            }
            let fallback = (draft.insert || insert) && insertSnippet?(result) != true
            snippetDraft = nil
            setQuery("")
            if fallback {
                statusMessage = L10n.text("已复制。原输入框不可用，请手动粘贴。")
                focusInput?()
            } else { onDismiss?() }
        } catch { errorMessage = error.localizedDescription }
    }

    func shelfActionFinished(_ result: Result<CommandDefinition, Error>) {
        switch result {
        case .failure(let error): reportError(error.localizedDescription)
        case .success(let action):
            if action.builtin == "cut" { statusMessage = L10n.movePrepared }
            else { onDismiss?() }
        }
    }

    private func performAction(_ action: CommandDefinition, targets: [SearchItem]) {
        let usedQuery = actionReturnState?.query ?? query
        guard let engine else { return }
        isExecuting = true
        errorMessage = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.executor.executeAction(action, for: targets, contextProvider: self.contextProvider,
                                                      engine: engine, query: usedQuery)
                if action.editsShelf {
                    self.isExecuting = false
                    if self.actionReturnState != nil { self.escape() }
                    if !self.isFeatureMode {
                        self.statusMessage = action.id == CommandDefinition.addToShelf.id
                            ? L10n.text("已加入暂存区，可继续搜索。") : L10n.text("已从暂存区移除。")
                    }
                    self.focusInput?()
                    return
                }
                self.actionTarget = nil
                self.actionReturnState = nil
                self.actions = []
                self.webMode = nil
                self.setQuery("")
                self.isExecuting = false
                if action.builtin == "cut" {
                    self.replaceItems([])
                    self.statusMessage = L10n.movePrepared
                    self.focusInput?()
                } else if self.searchContext != .dialog { self.onDismiss?() }
            } catch is CancellationError {
                self.isExecuting = false
                self.focusInput?()
            } catch {
                self.isExecuting = false
                self.reportError(error.localizedDescription)
            }
        }
    }
}

enum LauncherHotkey {
    static func matches(_ text: String, event: NSEvent) -> Bool {
        ShortcutBinding.parse(text)?.matches(event) == true
    }
}

extension NSPasteboard {
    var singleItem: NSPasteboardItem? {
        guard let items = pasteboardItems, items.count == 1 else { return nil }
        return items.first
    }
}

extension NSPasteboardItem {
    var fileOrPath: SearchItem? {
        if let raw = string(forType: .fileURL), let url = URL(string: raw), url.isFileURL,
           let result = SearchItem.existingPathItem(url.path) { return result }
        return string(forType: .string).flatMap(SearchItem.existingPathItem)
    }
}
