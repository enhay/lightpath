import AppKit
import Combine
import CoreServices
import Darwin
import ListaryCore

@MainActor
final class FolderIndexController: ObservableObject {
    @Published private(set) var message = "增强索引未开启"
    @Published private(set) var needsPermission = false
    @Published private(set) var isBusy = false
    @Published private(set) var entryCount: UInt64 = 0
    private let configuration: ConfigurationStore
    private let engine: SearchEngine
    private let snapshotDirectory: String
    private let configurationQueue = DispatchQueue(label: "dev.zhaohua.listary.index-configuration", qos: .utility)
    private var subscription: AnyCancellable?
    private var mountSubscription: AnyCancellable?
    private var permissionTimer: Timer?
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
        snapshotDirectory = configuration.url.deletingLastPathComponent().appendingPathComponent("index").path
    }

    func start() {
        stopped = false
        subscription = configuration.$value.sink { [weak self] value in
            // Configuration's publisher fires before its stored value changes.
            DispatchQueue.main.async { self?.configure(value.fileSearch) }
        }
        mountSubscription = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] notification in
                guard let self, self.configuration.value.fileSearch.enhancedIndexEnabled,
                      let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                let path = volume.standardizedFileURL.path
                let containsRoot = self.configuration.value.fileSearch.enhancedIndexDirectories.contains {
                    let root = URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.path
                    return root == path || root.hasPrefix(path + "/")
                }
                // An unmounted configured root stops its stream; mounting it is the recovery signal.
                if containsRoot { self.configure(self.configuration.value.fileSearch, forceRebuild: true) }
            }
    }

    func stop() {
        stopped = true
        generation += 1
        subscription?.cancel(); subscription = nil
        mountSubscription?.cancel(); mountSubscription = nil
        operation?.cancel(); operation = nil
        permissionTimer?.invalidate(); permissionTimer = nil
        stopStream()
        permissionWindow?.close()
    }

    func rebuild() throws {
        guard configuration.value.fileSearch.enhancedIndexEnabled else {
            throw Self.failure("请先在菜单中开启增强索引")
        }
        guard Self.hasFullDiskAccess() else {
            showPermission()
            throw Self.failure("增强索引需要完全磁盘访问权限")
        }
        guard !isBusy else { throw Self.failure("索引正在更新，请稍后再试") }
        configure(configuration.value.fileSearch, forceRebuild: true)
    }

    private func configure(_ settings: FileSearchConfiguration, forceRebuild: Bool = false) {
        guard !stopped else { return }
        let key = (try? JSONEncoder().encode(settings)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        guard forceRebuild || key != configurationKey else { return }
        configurationKey = key
        generation += 1
        let token = generation
        operation?.cancel()
        stopStream()
        pending.removeAll()
        permissionTimer?.invalidate(); permissionTimer = nil
        needsPermission = settings.enhancedIndexEnabled && !Self.hasFullDiskAccess()
        let enabled = settings.enhancedIndexEnabled && !needsPermission
        isBusy = enabled
        message = enabled ? "正在准备文件索引…" : needsPermission ? "增强索引需要完全磁盘访问权限" : "增强索引未开启"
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
                self.coreGeneration = status.generation
                self.entryCount = UInt64(status.entryCount)
                guard enabled else {
                    self.isBusy = false
                    self.publishChange()
                    return
                }
                let rebuild = forceRebuild || status.needsRebuild || !status.ready
                let checkpoint = rebuild ? FSEventsGetCurrentEventId() : status.eventId
                // Watch before scanning: edits during a long first scan must be replayed afterward.
                try self.startStream(paths: config.roots.map(\.path), since: checkpoint)
                if rebuild {
                    self.message = "正在建立文件索引…"
                    let result = try await Task.detached(priority: .utility) {
                        try engine.rebuildFolderIndex(generation: status.generation, eventId: checkpoint)
                    }.value
                    guard self.generation == token, !Task.isCancelled else { return }
                    self.entryCount = UInt64(result.entryCount)
                }
                self.isBusy = false
                self.message = "已索引 \(self.entryCount) 个项目"
                self.publishChange()
                self.processPending()
            } catch {
                guard self.generation == token, !Task.isCancelled else { return }
                self.isBusy = false
                self.stopStream()
                self.message = "索引未就绪：\(error.localizedDescription)"
                self.publishChange()
            }
        }
    }

    private func startStream(paths: [String], since checkpoint: UInt64) throws {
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
            throw Self.failure("无法创建文件变化监听")
        }
        FSEventStreamSetDispatchQueue(created, .main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created); FSEventStreamRelease(created)
            throw Self.failure("无法启动文件变化监听")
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
        guard !isBusy, !pending.isEmpty, !stopped, stream != nil else { return }
        let events = pending.values.sorted { $0.eventId < $1.eventId }
        pending.removeAll()
        let token = generation, coreToken = coreGeneration, engine = engine
        isBusy = true
        operation = Task { [weak self] in
            do {
                let result = try await Task.detached(priority: .utility) {
                    try engine.applyFsEvents(generation: coreToken, events: events)
                }.value
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.isBusy = false
                self.entryCount = UInt64(result.entryCount)
                if result.needsRebuild {
                    self.configure(self.configuration.value.fileSearch, forceRebuild: true)
                    return
                }
                self.message = "已索引 \(self.entryCount) 个项目"
                self.publishChange()
                self.processPending()
            } catch {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.isBusy = false
                self.stopStream()
                self.message = "索引更新失败：\(error.localizedDescription)"
            }
        }
    }

    private func publishChange() {
        NotificationCenter.default.post(name: Notification.Name("ListaryFolderIndexDidChange"), object: nil)
    }

    nonisolated private static func roots(_ directories: [String]) throws -> [FolderIndexRoot] {
        try directories.map { directory in
            let path = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath).standardizedFileURL.path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw failure("索引目录不存在或不是实际目录：\(directory)")
            }
            let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIsLocalKey, .volumeUUIDStringKey])
            guard values.volumeIsLocal == true else { throw failure("增强索引仅支持本地磁盘：\(directory)") }
            guard let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else {
                throw failure("无法读取磁盘的文件变化记录标识：\(directory)")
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
            window.title = "开启增强索引"
            window.isReleasedWhenClosed = false
            let text = NSTextField(wrappingLabelWithString: "点下面的按钮，会打开“完全磁盘访问”设置，并在 Finder 中选中 Listary。把 Listary 拖进列表并打开开关即可。授权后自动索引配置中的目录，支持文件名拼音首字母和模糊搜索。")
            text.frame = NSRect(x: 24, y: 70, width: 392, height: 80)
            let button = NSButton(title: "前往完全磁盘访问", target: self, action: #selector(openPrivacySettings))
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
        NSError(domain: "Listary.FolderIndex", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
