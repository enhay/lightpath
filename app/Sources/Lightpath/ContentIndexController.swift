import Foundation
import LightpathCore

@MainActor
public final class ContentIndexController {
    private static weak var active: ContentIndexController?
    private static let preference = "contentIndexUsedV1"
    private let engine: SearchEngine
    private var worker: Task<Void, Never>?
    private var needsRefresh = false
    private var foreground = 0

    init(engine: SearchEngine) {
        self.engine = engine
        Self.active = self
    }

    public static func enable() {
        guard let active, !UserDefaults.standard.bool(forKey: preference) else { return }
        UserDefaults.standard.set(true, forKey: preference)
        active.changed()
    }

    public static func beginSearch() { active?.foreground += 1 }
    public static func endSearch() { active?.foreground -= 1 }

    func stop() {
        worker?.cancel()
        worker = nil
    }

    func changed() {
        guard SearchFeatures.current != nil, UserDefaults.standard.bool(forKey: Self.preference) else { return }
        needsRefresh = true
        guard worker == nil else { return }
        worker = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { worker = nil } }
            do {
                while !Task.isCancelled {
                    while ProcessInfo.processInfo.isLowPowerModeEnabled {
                        try await Task.sleep(for: .seconds(2))
                    }
                    let generation = engine.folderIndexStatus().generation
                    if needsRefresh {
                        needsRefresh = false
                        try await Task.detached(priority: .background) { [engine] in
                            try engine.refreshContentIndex(generation: generation)
                        }.value
                    }
                    let batch = await Task.detached(priority: .background) { [engine] in
                        engine.contentTasks(generation: generation)
                    }.value
                    if batch.isEmpty {
                        if needsRefresh { continue }
                        return
                    }
                    var completed = [ContentTask]()
                    for task in batch {
                        while foreground > 0 || ProcessInfo.processInfo.isLowPowerModeEnabled {
                            try await Task.sleep(for: .milliseconds(500))
                        }
                        try Task.checkCancellation()
                        guard engine.folderIndexStatus().generation == generation else { break }
                        if let result = await Task.detached(priority: .background, operation: { [engine] in
                            Self.extract(task, engine: engine)
                        }).value { completed.append(result) }
                    }
                    try Task.checkCancellation()
                    try await Task.detached(priority: .background) { [engine, completed] in
                        try engine.saveContent(generation: generation, tasks: completed)
                    }.value
                }
            } catch is CancellationError {
            } catch {
                NSLog("LessFinder: content index update failed: %@", error.localizedDescription)
            }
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
