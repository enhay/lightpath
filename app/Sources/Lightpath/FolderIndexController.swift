import AppKit
import Combine
import CoreServices
import Darwin
import LightpathCore

@MainActor
final class FolderIndexController: ObservableObject {
    @Published private(set) var message = L10n.text("增强索引未开启")
    @Published private(set) var needsPermission = false
    @Published private(set) var isPreparing = false
    private var isBusy = false
    @Published private(set) var entryCount: UInt64 = 0
    private let configuration: ConfigurationStore
    private let engine: SearchEngine
    private let content: ContentIndexController
    private let snapshotDirectory: String
    private let configurationQueue = DispatchQueue(label: "dev.zhaohua.lightpath.index-configuration", qos: .utility)
    private var subscription: AnyCancellable?
    private var mountSubscription: AnyCancellable?
    private var chatLocationsSubscription: AnyCancellable?
    private var permissionTimer: Timer?
    private var persistenceTimer: Timer?
    private var persistenceOperation: Task<Void, Never>?
    private var firstUnpersistedAt: TimeInterval?
    private var lastBatchCompletedAt: TimeInterval?
    private var stream: FSEventStreamRef?
    private var generation: UInt64 = 0
    private var coreGeneration: UInt64 = 0
    private var pending: [String: FolderIndexEvent] = [:]
    private var operation: Task<Void, Never>?
    private var configurationKey = ""
    private var stopped = false
    private var permissionWindow: NSWindow?

    init(configuration: ConfigurationStore, engine: SearchEngine) {
        self.configuration = configuration
        self.engine = engine
        content = ContentIndexController(engine: engine)
        snapshotDirectory = configuration.url.deletingLastPathComponent().appendingPathComponent("index").path
        content.onBatchSaved = { [weak self] in self?.noteChanges() }
    }

    func start() {
        stopped = false
        subscription = configuration.$value.sink { [weak self] value in
            guard let self else { return }
            // Capture every privacy change before deferring index setup. A subsequent
            // re-enable must not mask a request to delete the excerpts.
            let contentSettings = SearchFeatures.current?.contentSettings(configuration: self.configuration)
            DispatchQueue.main.async { [weak self] in self?.configure(value.fileSearch, contentSettings: contentSettings) }
        }
        chatLocationsSubscription = NotificationCenter.default.publisher(for: ChatFileLocationDiscovery.didChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self else { return }
                self.configure(self.configuration.value.fileSearch)
            }
        mountSubscription = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] notification in
                guard let self, self.configuration.value.fileSearch.enhancedIndexEnabled,
                      let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                let path = volume.standardizedFileURL.path
                let containsRoot = self.configuration.value.fileSearch.includingChatFiles.enhancedIndexDirectories.contains {
                    let root = URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.path
                    return root == path || root.hasPrefix(path + "/")
                }
                // An unmounted configured root stops its stream; mounting it is the recovery signal.
                if containsRoot { self.configure(self.configuration.value.fileSearch, forceRebuild: true) }
            }
    }

    func stop() {
        content.stop()
        persistenceTimer?.invalidate(); persistenceTimer = nil
        persistenceOperation?.cancel(); persistenceOperation = nil
        // The core's try-lock also covers work still running after Task cancellation.
        do { _ = try engine.flushFolderIndex(generation: coreGeneration, waitForWriter: false) }
        catch { NSLog("LessFinder: index shutdown flush failed: %@", error.localizedDescription) }
        stopped = true
        isPreparing = false
        generation += 1
        subscription?.cancel(); subscription = nil
        mountSubscription?.cancel(); mountSubscription = nil
        chatLocationsSubscription?.cancel(); chatLocationsSubscription = nil
        operation?.cancel(); operation = nil
        permissionTimer?.invalidate(); permissionTimer = nil
        stopStream()
        permissionWindow?.close()
    }

    func diagnose(_ url: URL) async -> String {
        if needsPermission { return L10n.text("增强索引需要完全磁盘访问权限") }
        let engine = engine
        let result = await Task.detached { engine.diagnoseIndex(path: url.path) }.value
        switch result {
        case .disabled: return L10n.text("增强索引未开启")
        case .missing: return L10n.text("文件不存在或无法访问")
        case .ignored: return L10n.text("搜索优先级已设为忽略")
        case .excluded: return L10n.text("已排除索引")
        case .outsideRoots: return L10n.text("不在索引目录内")
        case .preparing: return L10n.text("正在准备增强搜索，普通搜索仍可使用。")
        case .notIndexed: return L10n.text("未收录，请重建索引")
        case .lowPriority: return L10n.text("已收录，需勾选“不常用文件”")
        case .indexed: return L10n.text("已收录")
        }
    }

    func rebuild() throws {
        guard configuration.value.fileSearch.enhancedIndexEnabled else {
            throw Self.failure(L10n.text("请先在菜单中开启增强索引"))
        }
        guard Self.hasFullDiskAccess() else {
            showPermission()
            throw Self.failure(L10n.text("增强索引需要完全磁盘访问权限"))
        }
        guard !isPreparing else { throw Self.failure(L10n.text("索引正在更新，请稍后再试")) }
        configure(configuration.value.fileSearch, forceRebuild: true)
    }

    private func configure(_ settings: FileSearchConfiguration, forceRebuild: Bool = false,
                           contentSettings: (enabled: Bool, contentMatching: Bool)? = nil) {
        guard !stopped else { return }
        let settings = settings.includingChatFiles
        let key = (try? JSONEncoder().encode(settings)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let rebuild = forceRebuild || key != configurationKey
        if rebuild { needsPermission = settings.enhancedIndexEnabled && !Self.hasFullDiskAccess() }
        if let permissions = contentSettings ?? SearchFeatures.current?.contentSettings(configuration: configuration) {
            content.configure(permissions, enhanced: settings.enhancedIndexEnabled && !needsPermission, preparing: rebuild || isPreparing)
        }
        guard rebuild else { return }
        configurationKey = key
        generation += 1
        let token = generation
        operation?.cancel()
        persistenceTimer?.invalidate(); persistenceTimer = nil
        persistenceOperation?.cancel(); persistenceOperation = nil
        stopStream()
        pending.removeAll()
        permissionTimer?.invalidate(); permissionTimer = nil
        let enabled = settings.enhancedIndexEnabled && !needsPermission
        isBusy = enabled
        isPreparing = enabled
        message = enabled ? L10n.text("正在准备增强搜索，普通搜索仍可使用。") : needsPermission ? L10n.text("增强索引需要完全磁盘访问权限") : L10n.text("增强索引未开启")
        if needsPermission { showPermission(); watchPermission() }
        else { permissionWindow?.close() }
        let engine = engine
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                guard self.generation == token, !Task.isCancelled else { return }
                let (config, status): (FolderIndexConfig, FolderIndexStatus) = try await withCheckedThrowingContinuation { continuation in
                    self.configurationQueue.async {
                        do {
                            let roots = enabled ? try Self.roots(settings.enhancedIndexDirectories) : []
                            let config = FolderIndexConfig(enabled: enabled, roots: roots,
                                                           excludedDirectoryNames: settings.enhancedIndexExcludedDirectories)
                            continuation.resume(returning: (config, try engine.configureFolderIndex(config: config)))
                        } catch {
                            // A removed root must not leave results from the previous configuration active.
                            _ = try? engine.configureFolderIndex(config: FolderIndexConfig(enabled: false, roots: [], excludedDirectoryNames: []))
                            continuation.resume(throwing: error)
                        }
                    }
                }
                guard self.generation == token, !Task.isCancelled else { return }
                if self.coreGeneration != status.generation {
                    self.firstUnpersistedAt = nil
                    self.lastBatchCompletedAt = nil
                }
                self.coreGeneration = status.generation
                self.entryCount = UInt64(status.entryCount)
                guard enabled else {
                    self.isBusy = false
                    self.isPreparing = false
                    self.publishChange()
                    return
                }
                let rebuild = forceRebuild || status.needsRebuild || !status.ready
                let checkpoint = rebuild ? FSEventsGetCurrentEventId() : status.eventId
                // Watch before scanning: edits during a long first scan must be replayed afterward.
                try self.startStream(roots: config.roots, since: checkpoint)
                if rebuild {
                    self.message = L10n.text("正在建立索引，普通搜索仍可使用。")
                    let result = try await Task.detached(priority: .utility) {
                        try engine.rebuildFolderIndex(generation: status.generation, eventId: checkpoint)
                    }.value
                    guard self.generation == token, !Task.isCancelled else { return }
                    self.entryCount = UInt64(result.entryCount)
                    self.firstUnpersistedAt = nil
                    self.lastBatchCompletedAt = nil
                }
                self.isBusy = false
                self.isPreparing = false
                self.message = L10n.text("增强搜索已就绪")
                self.publishChange()
                self.schedulePersistence()
                self.processPending()
            } catch {
                guard self.generation == token, !Task.isCancelled else { return }
                self.isBusy = false
                self.isPreparing = false
                self.stopStream()
                self.message = L10n.text("索引未就绪：%1$@", String(describing: error.localizedDescription))
                self.publishChange()
            }
        }
    }

    private func startStream(roots: [FolderIndexRoot], since checkpoint: UInt64) throws {
        // FSEvents watches descendants recursively. WatchRoot opens descriptors along
        // each path, but explicit children are only needed by the index scanner.
        let paths = Set(roots).filter { child in
            !roots.contains { parent in
                parent.volumeId == child.volumeId && parent.path != child.path
                    && (parent.path == "/" || child.path.hasPrefix(parent.path + "/"))
            }
        }.map(\.path).sorted()

        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                          retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, context, count, rawPaths, flags, ids in
            guard let context else { return }
            let paths = unsafeBitCast(rawPaths, to: NSArray.self) as! [String]
            var events: [FolderIndexEvent] = []
            for index in 0..<count {
                events.append(FolderIndexEvent(path: paths[index], eventId: ids[index], flags: flags[index]))
            }
            MainActor.assumeIsolated {
                Unmanaged<FolderIndexController>.fromOpaque(context).takeUnretainedValue().receive(events)
            }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
        guard let created = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, paths as CFArray, checkpoint, 0.3, flags) else {
            throw Self.failure(L10n.text("无法创建文件变化监听"))
        }
        FSEventStreamSetDispatchQueue(created, .main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created); FSEventStreamRelease(created)
            throw Self.failure(L10n.text("无法启动文件变化监听"))
        }
        stream = created
    }

    private func stopStream() {
        if let stream {
            FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream)
        }
        stream = nil
    }

    private func receive(_ events: [FolderIndexEvent]) {
        guard !stopped else { return }
        for event in events {
            if event.path == snapshotDirectory || event.path.hasPrefix(snapshotDirectory + "/") { continue }
            if event.flags & UInt32(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped) != 0 {
                configure(configuration.value.fileSearch, forceRebuild: true)
                return
            }
            if let previous = pending[event.path] {
                pending[event.path] = FolderIndexEvent(path: event.path, eventId: max(previous.eventId, event.eventId), flags: previous.flags | event.flags)
            } else { pending[event.path] = event }
        }
        processPending()
    }

    private func processPending() {
        guard !isBusy, persistenceOperation == nil, !pending.isEmpty, !stopped, stream != nil else { return }
        let events = pending.values.sorted { $0.eventId < $1.eventId }
        pending.removeAll()
        let token = generation, coreToken = coreGeneration, engine = engine
        isBusy = true
        schedulePersistence()
        operation = Task { [weak self] in
            do {
                let result = try await Task.detached(priority: .utility) {
                    try engine.applyFsEvents(generation: coreToken, events: events)
                }.value
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.isBusy = false
                if self.entryCount != result.entryCount { self.entryCount = result.entryCount }
                if result.needsRebuild {
                    self.configure(self.configuration.value.fileSearch, forceRebuild: true)
                    return
                }
                self.publishChange()
                self.noteChanges()
                self.processPending()
            } catch {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.isBusy = false
                self.stopStream()
                self.message = L10n.text("索引更新失败：%1$@", String(describing: error.localizedDescription))
                self.schedulePersistence()
            }
        }
    }

    private func noteChanges() {
        let now = ProcessInfo.processInfo.systemUptime
        if firstUnpersistedAt == nil { firstUnpersistedAt = now }
        lastBatchCompletedAt = now
        schedulePersistence()
    }

    private func schedulePersistence() {
        persistenceTimer?.invalidate(); persistenceTimer = nil
        guard !stopped, persistenceOperation == nil, let first = firstUnpersistedAt, let last = lastBatchCompletedAt else { return }
        let deadline = isBusy ? first + 300 : min(last + 30, first + 300)
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        if !isBusy && delay == 0 { persist(); return }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.persist() }
        }
        RunLoop.main.add(timer, forMode: .common)
        persistenceTimer = timer
    }

    private func persist() {
        persistenceTimer = nil
        // An active batch reschedules on completion. Waiting here avoids racing
        // its detached task for the writer before that task has actually started.
        guard !stopped, !isBusy, let first = firstUnpersistedAt, let last = lastBatchCompletedAt else { return }
        // Content extraction can finish during this write and needs its own deadline.
        firstUnpersistedAt = nil
        lastBatchCompletedAt = nil
        let token = generation, coreToken = coreGeneration, engine = engine
        persistenceOperation = Task { [weak self] in
            do {
                _ = try await Task.detached(priority: .utility) {
                    try engine.flushFolderIndex(generation: coreToken, waitForWriter: true)
                }.value
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.persistenceOperation = nil
                self.content.refreshBytes()
                self.schedulePersistence()
                self.processPending()
            } catch {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.persistenceOperation = nil
                self.firstUnpersistedAt = first
                if self.lastBatchCompletedAt == nil { self.lastBatchCompletedAt = last }
                NSLog("LessFinder: index flush failed: %@", error.localizedDescription)
                self.processPending()
            }
        }
    }

    private func publishChange() {
        content.changed()
        NotificationCenter.default.post(name: Notification.Name("LightpathFolderIndexDidChange"), object: nil)
    }

    nonisolated private static func roots(_ directories: [String]) throws -> [FolderIndexRoot] {
        try directories.map { directory in
            let path = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath).standardizedFileURL.path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw failure(L10n.text("索引目录不存在或不是实际目录：%1$@", String(describing: directory)))
            }
            let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIsLocalKey, .volumeUUIDStringKey])
            guard values.volumeIsLocal == true else { throw failure(L10n.text("增强索引仅支持本地磁盘：%1$@", String(describing: directory))) }
            guard let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else {
                throw failure(L10n.text("无法读取磁盘的文件变化记录标识：%1$@", String(describing: directory)))
            }
            let logID = CFUUIDCreateString(kCFAllocatorDefault, uuid) as String
            return FolderIndexRoot(path: path, volumeId: (values.volumeUUIDString ?? "") + ":" + logID)
        }
    }

    nonisolated static func hasFullDiskAccess() -> Bool {
        // Opening the protected database checks access without reading private contents. macOS 27 has no
        // per-user TCC.db; the system one fails with EPERM unless Full Disk Access is granted.
        let descriptor = Darwin.open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        guard descriptor >= 0 else { return false }
        Darwin.close(descriptor)
        return true
    }

    private func watchPermission() {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, Self.hasFullDiskAccess() else { return }
                ChatFileLocationDiscovery.shared.refresh()
                self.configurationKey = ""
                self.configure(self.configuration.value.fileSearch)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }

    func showPermission() {
        if permissionWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 180),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = L10n.text("开启增强索引")
            window.isReleasedWhenClosed = false
            let text = NSTextField(wrappingLabelWithString: L10n.text("点下面的按钮，会打开“完全磁盘访问”设置，并在 Finder 中选中 LessFinder。把 LessFinder 拖进列表并打开开关即可。授权后自动索引配置中的目录，支持文件名拼音首字母和模糊搜索。"))
            text.frame = NSRect(x: 24, y: 70, width: 392, height: 80)
            let button = NSButton(title: L10n.text("前往完全磁盘访问"), target: self, action: #selector(openPrivacySettings))
            button.bezelStyle = .rounded
            button.frame = NSRect(x: 220, y: 20, width: 196, height: 32)
            window.contentView?.addSubview(text); window.contentView?.addSubview(button)
            window.center(); permissionWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        permissionWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func openPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        if !NSWorkspace.shared.open(url), let fallback = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
            NSWorkspace.shared.open(fallback)
        }
        // The list has no entry until the app is added, and ~/Applications is not where the add dialog opens.
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    nonisolated private static func failure(_ message: String) -> NSError {
        NSError(domain: "Lightpath.FolderIndex", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
