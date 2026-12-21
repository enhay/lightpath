import Combine
import Foundation
import LightpathCore

@MainActor
public final class ContentIndexController {
    private static weak var active: ContentIndexController?
    @MainActor
    public final class Status: ObservableObject {
        public enum Phase { case idle, running, paused, complete, failed, onDemand }
        @Published public fileprivate(set) var phase = Phase.idle
        @Published public fileprivate(set) var bytes: Int64 = 0
        public func clear() { ContentIndexController.active?.reset(removeFiles: true) }
    }
    public static let status = Status()

    private enum Mode { case disabled, suspended, onDemand, indexed }
    private var mode: Mode?
    private let engine: SearchEngine
    private var worker: Task<Void, Never>?
    private var needsRefresh = false
    private var clearPending = false
    private var foreground = 0
    private var paused: CheckedContinuation<Void, Never>?
    private var powerObserver: AnyCancellable?
    private let memory = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
    private var memoryLimited = false
    var onBatchSaved: (() -> Void)?

    init(engine: SearchEngine) {
        self.engine = engine
        Self.active = self
        powerObserver = NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .merge(with: NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.wake() }
        memory.setEventHandler { [weak self] in
            guard let self else { return }
            self.memoryLimited = !self.memory.data.contains(.normal)
            self.wake()
        }
        memory.activate()
    }

    public static func beginSearch() { active?.foreground += 1 }
    public static func endSearch() {
        active?.foreground -= 1
        if active?.foreground == 0 { active?.wake() }
    }

    private func wake() {
        paused?.resume()
        paused = nil
    }

    func refreshBytes() {
        guard mode == .indexed else { return }
        let bytes = engine.contentIndexBytes()
        if Self.status.bytes != bytes { Self.status.bytes = bytes }
    }

    func stop() {
        worker?.cancel()
        wake()
        worker = nil
        // Termination may arrive while a privacy clear is waiting for extraction.
        // Finish that request before the ordinary shutdown checkpoint can save excerpts.
        if clearPending {
            do {
                try engine.resetContentIndex(removeFiles: true)
                clearPending = false
            } catch { failed(error) }
        }
    }

    func configure(_ settings: (enabled: Bool, contentMatching: Bool), enhanced: Bool, preparing: Bool) {
        let next: Mode = !settings.contentMatching ? .disabled : !settings.enabled ? .suspended : enhanced ? .indexed : .onDemand
        guard next != mode || (preparing && mode == .indexed) else { return }
        mode = next
        reset(removeFiles: next == .disabled || !enhanced)
        if !preparing { changed() }
    }

    private func reset(removeFiles: Bool) {
        // A rapid re-enable can cancel the task, but must carry its clear request forward.
        clearPending = clearPending || removeFiles
        let clear = clearPending
        let previous = worker
        previous?.cancel()
        wake()
        needsRefresh = false
        Self.status.phase = mode == .onDemand ? .onDemand : .idle
        worker = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            do {
                try await Task.detached(priority: .utility) { [engine] in
                    try engine.resetContentIndex(removeFiles: clear)
                }.value
                guard !Task.isCancelled else { return }
                clearPending = false
                Self.status.bytes = engine.contentIndexBytes()
                worker = nil
                if needsRefresh { changed() }
            } catch { failed(error) }
        }
    }

    private func failed(_ error: Error) {
        NSLog("LessFinder: content index update failed: %@", error.localizedDescription)
        guard !Task.isCancelled else { return }
        worker = nil
        Self.status.bytes = engine.contentIndexBytes()
        Self.status.phase = .failed
    }

    private func waitUntilAvailable() async throws {
        try Task.checkCancellation()
        let process = ProcessInfo.processInfo
        while foreground > 0 || memoryLimited || process.isLowPowerModeEnabled
                || process.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            if Self.status.phase != .paused { Self.status.phase = .paused }
            // Reset and stop also resume the sole worker so cancellation cannot block a privacy clear.
            await withCheckedContinuation { paused = $0 }
            try Task.checkCancellation()
        }
        if Self.status.phase == .paused { Self.status.phase = .running }
    }

    func changed() {
        guard mode == .indexed else { return }
        needsRefresh = true
        guard worker == nil else { return }
        // Awaiting a detached extraction from a foreground task would raise its priority.
        worker = Task(priority: .background) { [weak self] in
            guard let self else { return }
            do {
                while !Task.isCancelled {
                    try await waitUntilAvailable()
                    let status = engine.folderIndexStatus()
                    guard status.ready else {
                        Self.status.phase = .failed
                        worker = nil
                        return
                    }
                    let generation = status.generation
                    if needsRefresh {
                        needsRefresh = false
                        try await Task.detached(priority: .background) { [engine] in
                            try engine.refreshContentIndex(generation: generation)
                        }.value
                        try Task.checkCancellation()
                    }
                    let batch = await Task.detached(priority: .background) { [engine] in
                        engine.contentTasks(generation: generation)
                    }.value
                    try Task.checkCancellation()
                    if batch.isEmpty {
                        if needsRefresh { continue }
                        if Self.status.phase != .complete {
                            refreshBytes()
                            Self.status.phase = .complete
                        }
                        // A removal can change the snapshot without queuing a new extraction.
                        onBatchSaved?()
                        worker = nil
                        return
                    }
                    if Self.status.phase != .running { Self.status.phase = .running }
                    var completed = [ContentTask]()
                    for task in batch {
                        try await waitUntilAvailable()
                        guard engine.folderIndexStatus().generation == generation else { break }
                        if let result = await Task.detached(priority: .background, operation: { [engine] in
                            Self.extract(task, engine: engine)
                        }).value { completed.append(result) }
                    }
                    try Task.checkCancellation()
                    try await Task.detached(priority: .background) { [engine, completed] in
                        try engine.saveContent(generation: generation, tasks: completed)
                    }.value
                    try Task.checkCancellation()
                    refreshBytes()
                }
            } catch is CancellationError {
            } catch { failed(error) }
        }
    }

    nonisolated public static func extract(_ input: ContentTask, engine: SearchEngine) -> ContentTask? {
        ContentExtractor.withResidentFile(path: input.path) { readNative in
            var task = input
            if task.excerpt == nil {
                task.excerpt = task.native ? readNative() : engine.extractText(task: input)
            }
            return task
        }
    }
}
