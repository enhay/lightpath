import AppKit
import Combine
import LightpathCore

@MainActor
final class LauncherModel: ObservableObject {
    @Published private(set) var query = ""
    @Published private(set) var items: [SearchItem] = []
    @Published var selectedIndex = 0 {
        didSet {
            if actionTarget == nil, let searchSession, let selectedItem {
                searchSession.select(ids: [selectedItem.id], primary: selectedItem.id)
            }
        }
    }
    @Published private(set) var searchSession: (any FeatureSearchSession)?
    private var featureSubscription: AnyCancellable?
    var isFeatureMode: Bool { searchSession != nil }
    var isFeatureSubmode: Bool { actionTarget == nil && searchSession?.isSubmodeActive == true }

    @Published private(set) var visibleIndices: [Int] = []
    @Published private(set) var webMode: SearchItem?
    @Published private(set) var actionTarget: SearchItem?
    @Published var previewEnabled = false {
        didSet {
            if previewEnabled && searchContext == .launcher { dismissLauncherTip() }
            if let searchSession, searchSession.previewEnabled != previewEnabled { searchSession.previewEnabled = previewEnabled }
        }
    }
    @Published var inputFocused = false
    @Published var fileWindowFolder: String?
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
    var currentApplicationPath: () -> String? = { nil }
    private var recentApplications: RecentApplications?
    private var recentApplicationsError: String?
    var pathExecutor: ((SearchItem) async throws -> Void)?
    var onDismiss: (() -> Void)?
    var onFileSearch: (() -> Void)?
    var onPresentError: (() -> Void)?
    var focusInput: (() -> Void)?
    var contextProvider: () async -> ExecutionContext = { ExecutionContext() }
    let onboarding: OnboardingState
    private let configuration: ConfigurationStore
    private let executor: ItemExecutor
    private let searchFeature: (any SearchFeature)?
    private var engine: SearchEngine?
    var sharedSearchEngine: SearchEngine? { engine }
    private var session: UInt64?
    private var queryID: UInt64 = 0
    private var resultsQueryID: UInt64?
    // Index updates can restart the same search while its empty result is still visible.
    private var hasCompletedEmptySearch = false
    private var hasCurrentResults: Bool { isFeatureMode || actionTarget != nil || webMode != nil || resultsQueryID == queryID }
    private var subscriptions = Set<AnyCancellable>()
    private var suggestionTask: Task<Void, Never>?
    private var engineTask: Task<Void, Never>?
    private var indexTask: Task<Void, Never>?
    private var pendingFileSources = 0
    private var isRefreshingIndex = false
    private var needsIndexRefresh = false
    private let spotlight = SpotlightProvider()
    private var configurationError: String?
    private var actions: [CommandDefinition] = []
    private var restoredSelection: SearchItem?
    private var actionReturnState: (query: String, webMode: SearchItem?, selection: SearchItem?)?

    init(configuration: ConfigurationStore, index: ApplicationIndex?, executor: ItemExecutor, sharedEngine: SearchEngine? = nil, searchContext: SearchContext = .launcher,
         searchFeature: (any SearchFeature)? = SearchFeatures.current, onboarding: OnboardingState? = nil) {
        self.configuration = configuration
        self.executor = executor
        self.searchFeature = searchFeature
        self.searchContext = searchContext
        self.onboarding = onboarding ?? OnboardingState()
        if searchContext == .launcher {
            do { recentApplications = try RecentApplications(directory: configuration.url.deletingLastPathComponent()) }
            catch { recentApplicationsError = L10n.text("无法读取最近应用：%1$@", String(describing: error.localizedDescription)) }
        }
        do {
            let engine = try sharedEngine ?? SearchEngine(historyDir: configuration.url.deletingLastPathComponent().path)
            self.engine = engine
            session = engine.openSession()
        } catch {
            errorMessage = L10n.text("无法读取搜索历史：%1$@", String(describing: error.localizedDescription))
        }
        configuration.$value.sink { [weak self] value in
            if self?.searchSession?.configurationIsCurrent == false { self?.reset() }
            if sharedEngine == nil { self?.applyConfiguration(value) }
            else { self?.search() }
        }.store(in: &subscriptions)
        self.onboarding.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: Notification.Name("LightpathFolderIndexDidChange"))
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshIndexResults() }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: ChatFileLocationDiscovery.didChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self else { return }
                if sharedEngine == nil { self.applyConfiguration(self.configuration.value, refreshingIndex: true) }
                else { self.refreshIndexResults() }
            }.store(in: &subscriptions)
        index?.start { [weak self] applications in
            guard let self else { return }
            ChatFileLocationDiscovery.shared.refresh()
            self.engine?.replaceApps(items: applications.map {
                AppEntry(path: $0.path, displayName: $0.name, alternateName: $0.alternateName, searchTerms: $0.searchTerms)
            })
            self.refreshIndexResults()
        }
    }

    var selectedItem: SearchItem? { items.indices.contains(selectedIndex) ? items[selectedIndex] : nil }
    var rowHeight: CGFloat { [.dialog, .fileManager].contains(searchContext) ? 32 : actionTarget == nil ? 52 : 36 }
    var listHeight: CGFloat { min(CGFloat(items.count) * rowHeight + CGFloat(actionTarget == nil ? searchSession?.sections.count ?? 0 : 0) * 24, searchContext == .dialog ? 8 * rowHeight : searchContext == .fileManager ? 290 : 470) }
    var previewItem: SearchItem? { actionTarget ?? selectedItem }
    var modeTitle: String? { actionTarget != nil ? L10n.action : isFeatureMode ? searchSession?.title : webMode?.title }
    var showsNoResults: Bool {
        guard !isFeatureMode, items.isEmpty, !query.isEmpty, errorMessage == nil, !isComposing else { return false }
        return actionTarget != nil || webMode != nil ? !isSearching : hasCompletedEmptySearch
    }
    var emptyResultsSuggestion: SearchFeatureSuggestion? {
        guard showsNoResults, actionTarget == nil, webMode == nil else { return nil }
        return searchFeature?.emptyResultsSuggestion(query: query, configuration: configuration)
    }
    var launcherHotkeyDisplayName: String { ShortcutBinding.displayName(configuration.value.hotkeys.launcher) }
    var showsLauncherTip: Bool {
        searchContext == .launcher
            && launcherTipActiveForPresentation
            && !onboarding.isLauncherTipDismissed
            && !onboarding.isPracticeActive
            && query.isEmpty && !isComposing
            && !isFeatureMode && actionTarget == nil && webMode == nil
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
            + (isFeatureMode && actionTarget == nil ? (searchSession?.statusHeight ?? 26) : (errorMessage == nil ? 0 : 48) + (statusMessage == nil ? 0 : 36))
            + (showsLauncherTip ? Self.tipRowHeight : 0)
    }
    var placeholder: String { isFeatureMode && actionTarget == nil ? searchSession!.placeholder : actionTarget != nil ? L10n.actionCue : webMode == nil ? L10n.launcherCue : L10n.webSearchCue }

    func stop() {
        searchSession?.cancel(); featureSubscription?.cancel()
        suggestionTask?.cancel()
        engineTask?.cancel()
        indexTask?.cancel()
        spotlight.cancel()
        if let session, let engine { Task.detached { engine.releaseSession(session: session) } }
        session = nil
        subscriptions.removeAll()
    }

    func setQuery(_ text: String, composing: Bool = false) {
        restoredSelection = nil
        if text != query || composing { hasCompletedEmptySearch = false }
        query = text
        isComposing = composing
        if actionTarget == nil, let searchSession {
            searchSession.edit(text)
            return
        }
        if searchContext == .launcher, actionTarget == nil, webMode == nil, !composing, let engine {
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
              query.isEmpty, !isComposing, !isFeatureMode, actionTarget == nil, webMode == nil,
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
    }

    func hotkeyHint(at index: Int) -> String {
        if let hotkey = items[index].hotkey, !hotkey.isEmpty { return ShortcutBinding.displayName(hotkey) }
        guard let visible = visibleIndices.prefix(9).firstIndex(of: index) else { return "" }
        return "⌘\(visible + 1)"
    }

    func moveSelection(_ delta: Int) {
        guard !items.isEmpty else { return }
        selectedIndex = min(max(selectedIndex + delta, 0), items.count - 1)
    }

    func movePage(_ delta: Int) { moveSelection(delta * max(1, min(9, visibleIndices.count))) }

    func completeKeyword() {
        guard !isFeatureMode, actionTarget == nil, webMode == nil, let item = selectedItem,
              let keyword = item.keyword, !keyword.isEmpty else { return }
        setQuery(item.kind == .filter ? item.target : keyword + " ")
        focusInput?()
    }

    @discardableResult
    func escape() -> Bool {
        guard !isComposing else { return false }
        if let previous = actionReturnState {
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
        } else if let searchSession, searchSession.isSubmodeActive {
            searchSession.exitSubmode()
            query = searchSession.draft
            focusInput?()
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
        guard query.isEmpty, (isFeatureMode || webMode != nil || actionTarget != nil), !isComposing else { return false }
        return escape()
    }

    func executeSelected() {
        if emptyResultsSuggestion != nil { activateEmptyResultsSuggestion(); return }
        if actionTarget == nil, let searchSession, searchSession.shouldSubmit {
            submitFeatureSearch(); return
        }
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
        guard !isComposing else { return false }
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
        guard hasCurrentResults, !isComposing, !isExecuting, actionTarget == nil, searchSession?.isSubmodeActive != true else { return false }
        if let index, items.indices.contains(index) { selectedIndex = index }
        guard let target = selectedItem else { return false }
        let available = executor.availableActions(for: target)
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
              let action = executor.availableActions(for: target).first(where: {
                  scopes.contains($0.hotkeyScope.lowercased())
                    && $0.hotkey.map { LauncherHotkey.matches($0, event: event) } == true
              }) else { return false }
        performAction(action, target: target)
        return true
    }

    func subtitle(for item: SearchItem) -> String {
        guard let folder = fileWindowFolder, item.isPathItem else { return item.subtitle }
        let prefix = folder == "/" ? "/" : folder + "/"
        return item.target.hasPrefix(prefix) ? String(item.target.dropFirst(prefix.count)) : item.subtitle
    }

    func makeDialogModel() -> LauncherModel? {
        guard let engine else { return nil }
        return LauncherModel(configuration: configuration, index: nil, executor: executor,
                             sharedEngine: engine, searchContext: .dialog, onboarding: onboarding)
    }

    func makeFinderModel() -> LauncherModel? {
        guard let engine else { return nil }
        return LauncherModel(configuration: configuration, index: nil, executor: executor,
                             sharedEngine: engine, searchContext: .fileManager, onboarding: onboarding)
    }

    func executeFileWindowAction(_ action: CommandDefinition, target: SearchItem) {
        guard !isComposing, !isExecuting else { return }
        performAction(action, target: target)
    }

    func recordApplicationActivation(_ application: NSRunningApplication) {
        do {
            if try recentApplications?.record(application) == true { recentApplicationsError = nil }
        } catch { recentApplicationsError = L10n.text("无法保存最近应用：%1$@", String(describing: error.localizedDescription)) }
        if query.isEmpty, webMode == nil, actionTarget == nil { search() }
    }

    func refreshResults() { search() }
    func executeMenuItem(_ item: SearchItem) { execute(item) }
    func reset() {
        exitSearchFeature()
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
                                        query: actionReturnState?.query ?? query, searchSession: searchSession, searchFeature: searchFeature)
    }

    private func attachSearch(_ session: any FeatureSearchSession) {
        searchSession = session
        featureSubscription = session.changes.sink { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.syncFeatureSearch() }
        }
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
        if !isComposing, query != searchSession.draft { query = searchSession.draft }
        items = searchSession.rows.map(\.item)
        selectedIndex = items.firstIndex { $0.id == searchSession.selectedID } ?? 0
        previewEnabled = searchSession.previewEnabled
        isSearching = searchSession.isSearching
        objectWillChange.send()
    }
    private func submitFeatureSearch() {
        guard let searchSession, !isComposing, searchSession.shouldSubmit else { return }
        do {
            errorMessage = nil
            try searchSession.submit()
            if query != searchSession.draft { query = searchSession.draft }
        } catch { reportError(error.localizedDescription) }
    }
    func performSearchStatusAction() {
        guard let searchSession else { return }
        if searchSession.isSubmodeActive { submitFeatureSearch(); return }
        if searchSession.statusActionEditsQuery { focusInput?(); return }
        errorMessage = nil
        searchSession.continueSearching()
        if query != searchSession.draft { query = searchSession.draft }
        if searchSession.isSubmodeActive { focusInput?() }
    }
    func handleSearchContinue() -> Bool {
        guard let searchSession, actionTarget == nil else { return false }
        if searchSession.isSubmodeActive { submitFeatureSearch(); return true }
        if searchSession.canContinue {
            errorMessage = nil
            searchSession.continueSearching()
            if query != searchSession.draft { query = searchSession.draft }
            if searchSession.isSubmodeActive { focusInput?() }
        }
        return true
    }
    func detachSearchForTransfer() {
        featureSubscription?.cancel(); featureSubscription = nil
        searchSession = nil
    }
    private func exitSearchFeature() {
        searchSession?.cancel(); detachSearchForTransfer()
    }
    func resultDecoration(for item: SearchItem) -> SearchResultDecoration? {
        searchSession?.decoration(for: item)
    }

    func cancelSuggestions() {
        suggestionTask?.cancel()
        suggestionTask = nil
        isSearching = false
    }

    private func cancelPendingSearch() {
        isRefreshingIndex = false
        needsIndexRefresh = false
        cancelSuggestions()
        spotlight.cancel()
        engineTask?.cancel()
        indexTask?.cancel()
        if let session, let engine {
            let generation = queryID
            Task.detached { engine.cancelRequest(session: session, queryId: generation) }
        }
    }

    private func applyConfiguration(_ value: AppConfiguration, refreshingIndex: Bool = false) {
        let web = value.webSearch.filter(\.enabled).map {
            KeywordEntry(id: $0.id, title: $0.displayTitle, keyword: $0.keyword, kind: .webSearch,
                         target: $0.url, hotkey: nil)
        }
        let commands = value.commands.filter(\.enabled).map {
            KeywordEntry(id: $0.id, title: $0.displayTitle, keyword: $0.keyword, kind: .command,
                         target: $0.builtin ?? $0.programPath ?? "", hotkey: $0.hotkeyScope.lowercased() == "local" ? $0.hotkey : nil)
        }
        do {
            let filters = try value.fileSearch.filters.map { filter in
                let days: UInt32?
                if let raw = filter.dateModifiedRange {
                    guard let converted = UInt32(exactly: raw) else {
                        throw ConfigurationIssue(line: 1, message: L10n.text("修改日期范围必须是非负天数"))
                    }
                    days = converted
                } else { days = nil }
                return SearchFilter(keyword: filter.keyword, title: filter.displayTitle, searchForFiles: filter.searchForFiles,
                    searchForFolders: filter.searchForFolders,
                    extensions: filter.extensions.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                    searchInFolders: try filter.searchInFolders.split(separator: ";").map { try Self.absolutePath(String($0)) },
                    extraQuery: filter.extraQuery, modifiedWithinDays: days)
            }
            let priorities = try value.fileSearch.includingChatFiles.priorityRules.map { rule in
                let level: PriorityLevel
                switch rule.level {
                case "high": level = .high
                case "normal": level = .normal
                case "low": level = .low
                case "ignore": level = .ignore
                case "notIndex": level = .noIndex
                default: throw ConfigurationIssue(line: 1, message: L10n.text("未知优先级：%1$@", String(describing: rule.level)))
                }
                return PriorityRule(folder: rule.kind == "folder" ? try Self.absolutePath(rule.pattern) : nil,
                    filenameRegex: rule.kind == "regex" ? rule.pattern : nil, level: level)
            }
            try engine?.setConfig(config: SearchConfig(keywords: web + commands, filters: filters,
                priorityRules: priorities, homePath: FileManager.default.homeDirectoryForCurrentUser.path))
            configurationError = nil
        } catch {
            configurationError = L10n.text("无法应用搜索配置：%1$@", String(describing: error.localizedDescription))
            errorMessage = configurationError
            return
        }
        if refreshingIndex { refreshIndexResults(); return }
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
        guard isPresented, !isComposing, !isFeatureMode, actionTarget == nil, webMode == nil,
              !query.isEmpty || searchContext == .fileManager else { return }
        // Let Spotlight finish even when file events arrive faster than a search.
        if isSearching || isRefreshingIndex { needsIndexRefresh = true; return }
        search(refreshingIndex: true)
    }

    private func search(refreshingIndex: Bool = false) {
        if isFeatureMode, actionTarget == nil { syncFeatureSearch(); return }
        cancelPendingSearch()
        guard !isComposing, let engine, let session else { return }
        errorMessage = configurationError ?? recentApplicationsError
        statusMessage = nil
        queryID += 1
        if let actionTarget { searchActions(for: actionTarget); return }
        if let webMode { searchWeb(webMode, generation: queryID); return }
        if searchContext == .dialog, query.isEmpty { resultsQueryID = queryID; replaceItems([]); return }
        if searchContext == .launcher, query.isEmpty {
            resultsQueryID = queryID
            replaceItems(RecentApplications.items(applications: recentApplications?.entries ?? [],
                paths: pathHistory(sourceApp: nil, limit: 2000), excluding: currentApplicationPath()))
            return
        }
        let generation = queryID, text = query, context = searchContext
        isRefreshingIndex = refreshingIndex
        if refreshingIndex { resultsQueryID = generation }
        else { isSearching = true }
        engineTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) { () -> (Results?, String?, SearchItem?)? in
                guard !Task.isCancelled else { return nil }
                if (context == .fileManager || context == .dialog), let item = DialogSearchController.existingPathItem(text) {
                    return (nil, nil, item)
                }
                engine.search(session: session, queryId: generation, query: text, context: context)
                guard !Task.isCancelled else { return nil }
                return (refreshingIndex ? nil : engine.getSearchResults(session: session, queryId: generation, offset: 0, limit: 52),
                        engine.getSpotlightQuery(session: session, queryId: generation), nil)
            }
            let result = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard let self, !Task.isCancelled, self.session == session, self.queryID == generation, !self.isComposing,
                  let (results, expression, exactPath) = result else { return }
            if let exactPath {
                self.resultsQueryID = generation
                self.replaceItems([exactPath])
                self.finishSearch()
                return
            }
            if let results {
                self.resultsQueryID = generation
                self.replaceItems(results.items)
            }
            guard self.isPresented else { self.finishSearch(); return }
            // The enhanced index and Spotlight each merge in later; neither waits for the other.
            self.pendingFileSources = expression == nil ? 1 : 2
            self.indexTask = Task { [weak self] in
                let work = Task.detached(priority: .userInitiated) { () -> Results? in
                    guard !Task.isCancelled, engine.searchIndex(session: session, queryId: generation), !refreshingIndex, !Task.isCancelled else { return nil }
                    return engine.getSearchResults(session: session, queryId: generation, offset: 0, limit: 52)
                }
                let updated = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
                guard let self, !Task.isCancelled, self.session == session, self.queryID == generation,
                      !self.isComposing, self.isPresented else { return }
                if let updated { self.replaceItems(updated.items, preservingSelection: true) }
                self.finishFileSource()
            }
            guard let expression else { return }
            self.spotlight.search(expression: expression) { [weak self] result in
                guard let self, self.queryID == generation, !self.isComposing,
                      self.actionTarget == nil, self.webMode == nil, self.isPresented else { return }
                switch result {
                case .success(let candidates):
                    self.engineTask = Task { [weak self] in
                        let work = Task.detached(priority: .userInitiated) { () -> Results? in
                            guard !Task.isCancelled else { return nil }
                            engine.ingestCandidates(session: session, queryId: generation, items: candidates)
                            guard !refreshingIndex, !Task.isCancelled else { return nil }
                            return engine.getSearchResults(session: session, queryId: generation, offset: 0, limit: 52)
                        }
                        let updated = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
                        guard let self, !Task.isCancelled, self.session == session, self.queryID == generation,
                              !self.isComposing, self.isPresented else { return }
                        if let updated { self.replaceItems(updated.items, preservingSelection: true) }
                        self.finishFileSource()
                    }
                case .failure(let error):
                    self.errorMessage = L10n.text("无法查询文件：%1$@", String(describing: error.localizedDescription))
                    self.finishFileSource()
                }
            }
        }
    }

    private func finishFileSource() {
        pendingFileSources -= 1
        guard pendingFileSources == 0 else { return }
        guard isRefreshingIndex, let engine, let session else { finishSearch(); return }
        // The two callbacks can arrive out of order. Read the merged result once both have finished.
        let generation = queryID
        engineTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                engine.getSearchResults(session: session, queryId: generation, offset: 0, limit: 52)
            }.value
            guard let self, !Task.isCancelled, self.queryID == generation else { return }
            self.replaceItems(result.items, preservingSelection: true)
            self.finishSearch()
        }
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
        actions = executor.availableActions(for: target).map { action in
            var displayed = action
            displayed.title = action.displayTitle
            return displayed
        }
        let matches: [(CommandDefinition, TextMatch?)] = actions.compactMap { action in
            if query.isEmpty { return (action, nil) }
            guard let match = matchText(text: action.title, query: query) else { return nil }
            return (action, match)
        }.sorted { ($0.1?.score ?? 0) > ($1.1?.score ?? 0) }
        replaceItems(matches.map { action, match in
            SearchItem(kind: .command, id: action.id, title: action.title, subtitle: "", target: target.target,
                keyword: nil, parameters: nil, highlightPositions: match?.positions ?? [], hotkey: action.hotkey,
                historyKey: target.historyKey)
        })
    }

    private static func absolutePath(_ path: String) throws -> String {
        let expanded = (path.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { throw ConfigurationIssue(line: 1, message: L10n.text("搜索目录需要绝对路径或 ~/：%1$@", String(describing: path))) }
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    private func searchWeb(_ mode: SearchItem, generation: UInt64) {
        let typed = query
        replaceItems(typed.isEmpty ? [] : [webResult(mode, query: typed)])
        guard isPresented, !typed.isEmpty,
              let provider = configuration.value.webSearch.first(where: { $0.id == mode.id })?.suggestionProvider,
              let url = suggestionURL(provider: provider, query: typed) else { return }
        isSearching = true
        suggestionTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(20))
                var request = URLRequest(url: url)
                request.timeoutInterval = 8
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
                    throw URLError(.badServerResponse)
                }
                let decoded = try JSONSerialization.jsonObject(with: data) as? [Any]
                let suggestions = decoded.flatMap { $0.count > 1 ? $0[1] as? [String] : nil } ?? []
                try Task.checkCancellation()
                guard let self, self.queryID == generation, self.webMode?.id == mode.id else { return }
                var seen: Set<String> = [typed]
                let unique = suggestions.filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(20)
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

    private func suggestionURL(provider: String, query: String) -> URL? {
        let base: String
        var parameters: [URLQueryItem]
        switch provider.lowercased() {
        case "google":
            base = "https://www.google.com/complete/search"
            parameters = [URLQueryItem(name: "output", value: "chrome"), URLQueryItem(name: "q", value: query)]
        case "bing":
            base = "https://api.bing.com/osjson.aspx"
            parameters = [URLQueryItem(name: "query", value: query)]
        case "baidu":
            base = "https://suggestion.baidu.com/su"
            parameters = [URLQueryItem(name: "wd", value: query), URLQueryItem(name: "action", value: "opensearch"),
                          URLQueryItem(name: "ie", value: "utf-8"), URLQueryItem(name: "oe", value: "utf-8")]
        default: return nil
        }
        var components = URLComponents(string: base)
        components?.queryItems = parameters
        return components?.url
    }

    private func execute(_ item: SearchItem) {
        guard !isExecuting, !isComposing else { return }
        if let target = actionTarget, let action = actions.first(where: { $0.id == item.id }) {
            performAction(action, target: target)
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
        let command = item.kind == .command ? configuration.value.commands.first(where: { $0.id == item.id }) : nil
        let templates = command.map { [$0.programPath ?? "", $0.workingDirectory ?? ""] + $0.arguments } ?? []
        let needsContext = command.map { ["term", "..", "mkdir", "touch"].contains($0.builtin ?? "") } == true
            || templates.contains { $0.contains("{current_folder}") || $0.contains("{selected_file}") }
        isExecuting = true
        errorMessage = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let executionContext = needsContext ? await self.contextProvider() : ExecutionContext()
                if let pathExecutor = self.pathExecutor, [.file, .folder, .filterFolder].contains(item.kind) {
                    try await pathExecutor(item)
                } else { try await self.executor.execute(item: item, context: executionContext) }
                do {
                    try self.engine?.recordExecution(key: item.historyKey, usedQuery: usedQuery, parameters: item.parameters)
                    if self.pathExecutor == nil {
                        try self.engine?.recordOpenedPath(item)
                    }
                } catch {
                    self.errorMessage = L10n.text("已打开，但未能保存使用记录：%1$@", String(describing: error.localizedDescription))
                    self.isExecuting = false
                    self.onPresentError?()
                    return
                }
                self.webMode = nil
                self.actionTarget = nil
                self.actionReturnState = nil
                self.setQuery("")
                self.isExecuting = false
                self.onDismiss?()
            } catch is CancellationError {
                self.isExecuting = false
            } catch {
                self.errorMessage = error.localizedDescription
                self.isExecuting = false
                self.onPresentError?()
            }
        }
    }

    private func performAction(_ action: CommandDefinition, target: SearchItem) {
        let usedQuery = actionReturnState?.query ?? query
        let templates = [action.programPath ?? "", action.workingDirectory ?? ""] + action.arguments
        let needsContext = templates.contains { $0.contains("{current_folder}") || $0.contains("{selected_file}") }
        isExecuting = true
        errorMessage = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let context = needsContext ? await self.contextProvider() : ExecutionContext()
                try await self.executor.executeAction(action, for: target, context: context)
                do { try self.engine?.recordExecution(key: target.historyKey, usedQuery: usedQuery, parameters: target.parameters) }
                catch {
                    self.isExecuting = false
                    self.reportError(L10n.text("动作已完成，但未能保存搜索历史：%1$@", String(describing: error.localizedDescription)))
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
                } else { self.onDismiss?() }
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
