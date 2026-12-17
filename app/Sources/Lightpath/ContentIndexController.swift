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
    private var foreground = 0

    init(engine: SearchEngine) {
        self.engine = engine
        Self.active = self
    }

    public static func beginSearch() { active?.foreground += 1 }
    public static func endSearch() { active?.foreground -= 1 }

    func stop() {
        worker?.cancel()
        worker = nil
    }

    func configure(_ settings: (enabled: Bool, contentMatching: Bool), enhanced: Bool, preparing: Bool) {
        let next: Mode = !settings.contentMatching ? .disabled : !settings.enabled ? .suspended : enhanced ? .indexed : .onDemand
        guard next != mode || (preparing && mode == .indexed) else { return }
        mode = next
        reset(removeFiles: next == .disabled || !enhanced)
        if !preparing { changed() }
    }

    private func reset(removeFiles: Bool) {
        // Finish any in-flight Rust write before resetting the snapshot. Even a rapid
        // re-enable must wait for the preceding privacy clear to complete.
        let previous = worker
        previous?.cancel()
        needsRefresh = false
        Self.status.phase = mode == .onDemand ? .onDemand : .idle
        worker = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            do {
                try await Task.detached(priority: .utility) { [engine] in
                    try engine.resetContentIndex(removeFiles: removeFiles)
                }.value
                guard !Task.isCancelled else { return }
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
        while foreground > 0 || ProcessInfo.processInfo.isLowPowerModeEnabled {
            if Self.status.phase != .paused { Self.status.phase = .paused }
            try await Task.sleep(for: .milliseconds(500))
        }
        if Self.status.phase != .running { Self.status.phase = .running }
    }

    func changed() {
        guard mode != nil else { return }
        Self.status.bytes = engine.contentIndexBytes()
        guard mode == .indexed else { return }
        needsRefresh = true
        guard worker == nil else { return }
        worker = Task { [weak self] in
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
                        Self.status.bytes = engine.contentIndexBytes()
                        Self.status.phase = .complete
                        worker = nil
                        return
                    }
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
                    Self.status.bytes = engine.contentIndexBytes()
                }
            } catch is CancellationError {
            } catch { failed(error) }
        }
    }

    nonisolated public static func extract(_ input: ContentTask, engine: SearchEngine) -> ContentTask? {
        guard ContentExtractor.isResident(path: input.path) else { return nil }
        var task = input
        if task.excerpt == nil {
            task.excerpt = task.native ? ContentExtractor.extract(path: task.path)
                : ContentExtractor.withoutDownloads { engine.extractText(task: input) } ?? nil
        }
        return task
    }
}
