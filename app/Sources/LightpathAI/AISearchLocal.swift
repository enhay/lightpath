import LightpathKit
import Foundation
import LightpathCore

struct AILocalSearchResult: Sendable {
    let rows: [FileSearchRow]
    let sourceTruncated: Bool
    let sourceTotalCount: Int?
    var sources: [String] = []
}

// Index and Spotlight can finish together. Apply each cursor delta in order, off the UI thread.
private actor AIFileRows {
    private let cursor = FileSearchCursor()
    private var rows = [FileSearchRow]()

    func read(_ engine: SearchEngine, session: UInt64, query: UInt64,
              publish: (@MainActor ([FileSearchRow]) -> Void)? = nil) async -> [FileSearchRow] {
        if let change = cursor.read(engine: engine, session: session, queryId: query) {
            let previous = rows.count
            rows = change.order.map { offset in
                let index = Int(offset)
                return index < previous ? rows[index] : change.rows[index - previous]
            }
            await publish?(rows)
        }
        return rows
    }
}

@MainActor
final class AILocalFileSearch {
    private let engine: SearchEngine
    private let session: UInt64
    private let contentMatching: Bool
    private let spotlight = SpotlightProvider()
    private var generation: UInt64 = 0
    private var includeSources = false
    private var extracted: [String: ContentTask] = [:]

    func beginSubmission() { extracted.removeAll() }
    private var continuation: CheckedContinuation<[Candidate], Error>?

    init(engine: SearchEngine, contentMatching: Bool) {
        self.engine = engine
        self.contentMatching = contentMatching
        session = engine.openSession()
    }
    deinit { engine.releaseSession(session: session) }
    func cancel() {
        spotlight.cancel()
        continuation?.resume(throwing: CancellationError()); continuation = nil
        let engine = engine, session = session, previous = generation
        Task.detached { engine.cancelRequest(session: session, queryId: previous) }
        generation += 1
    }

    func search(_ criteria: FileSearchCriteria, onResults: @escaping @MainActor ([FileSearchRow]) -> Void) async throws -> AILocalSearchResult {
        cancel()
        ContentIndexController.beginSearch()
        defer { ContentIndexController.endSearch() }
        includeSources = !criteria.sourceTerms.isEmpty || !criteria.preferredSourceTerms.isEmpty
        let current = generation, engine = engine, session = session, contentMatching = contentMatching
        return try await withTaskCancellationHandler {
            do {
                try await Task.detached(priority: .userInitiated) {
                    if contentMatching {
                        try engine.searchFilesWithCriteria(session: session, queryId: current, criteria: criteria)
                    } else {
                        try engine.searchFilesWithoutContent(session: session, queryId: current, criteria: criteria)
                    }
                }.value
            } catch is SearchError { throw AISearchError.conditions }
            try check(current)
            let snapshot = AIFileRows()
            let refresh: @MainActor () async throws -> Void = {
                try self.check(current)
                _ = await snapshot.read(engine, session: session, query: current) { rows in
                    if self.generation == current { onResults(rows) }
                }
            }
            try await refresh()
            async let index: Bool = collectIndex(current, refresh: refresh)
            async let metadata: Void = collectSpotlight(current, refresh: refresh)
            async let content: Bool = collectContent(current, criteria: criteria)
            let (indexSearched, _, extracted) = try await (index, metadata, content)
            let rows = await snapshot.read(engine, session: session, query: current)
            try check(current)
            return AILocalSearchResult(rows: rows, sourceTruncated: false, sourceTotalCount: rows.count, sources: ["spotlight"] + (indexSearched ? ["folderIndex"] : []) + (extracted ? ["onDemandContent"] : []))
        } onCancel: { Task { @MainActor [weak self] in
            guard let self, self.generation == current else { return }
            self.cancel()
        } }
    }
    private func collectContent(_ current: UInt64, criteria: FileSearchCriteria) async throws -> Bool {
        guard contentMatching else { return false }
        let engine = engine, session = session
        let description = (criteria.queryText ?? "").lowercased()
        let compact = description.filter { !$0.isWhitespace }
        let terms = (criteria.pathFragments + criteria.concepts.filter { $0.scope != .name }.flatMap(\.terms))
            .map { $0.lowercased() }.filter { term in
                guard !term.isEmpty, !term.contains("/") else { return false }
                let name = term.filter { !$0.isWhitespace }
                return ["下", "目录", "文件夹", "里", "目錄", "資料夾", "裡", "folder", "directory"].contains { compact.contains(name + $0) }
                    || ["目录", "文件夹", "目錄", "資料夾", "folder ", "directory ", "under ", "in "].contains { description.contains($0 + term) }
            }
        let tasks = await Task.detached(priority: .userInitiated) {
            ContentExtractor.withoutDownloads {
                engine.directoryContentTasks(session: session, queryId: current, home: FileManager.default.homeDirectoryForCurrentUser.path, terms: terms)
            } ?? []
        }.value
        try check(current)
        var selected = [ContentTask]()
        var pending = [Int]()
        var seen = Set<String>()
        for var task in tasks where seen.insert(task.path).inserted {
            if let previous = extracted[task.path], previous.modifiedNs == task.modifiedNs, previous.size == task.size {
                task.excerpt = previous.excerpt
            } else {
                guard extracted.count + pending.count < 30 else { continue }
                pending.append(selected.count)
            }
            selected.append(task)
        }
        // Reserve the budget in rank order. Only one worker may run native document parsing or OCR.
        let native = pending.filter { selected[$0].native }
        let plain = pending.filter { !selected[$0].native }
        let lanes = native.isEmpty ? [Array(plain.prefix(plain.count / 2)), Array(plain.dropFirst(plain.count / 2))] : [native, plain]
        try await withThrowingTaskGroup(of: [(Int, ContentTask)].self) { group in
            for lane in lanes where !lane.isEmpty {
                group.addTask(priority: .userInitiated) { [selected] in
                    var completed = [(Int, ContentTask)]()
                    for index in lane {
                        try Task.checkCancellation()
                        var task = selected[index]
                        task.excerpt = ContentIndexController.extract(task, engine: engine)?.excerpt
                        completed.append((index, task))
                    }
                    return completed
                }
            }
            for try await completed in group {
                try check(current)
                for (index, task) in completed {
                    extracted[task.path] = task
                    selected[index] = task
                }
            }
        }
        try check(current)
        let results = selected.filter { $0.excerpt != nil }
        guard !results.isEmpty else { return false }
        await Task.detached(priority: .userInitiated) { [results] in
            engine.ingestContent(session: session, queryId: current, tasks: results)
        }.value
        return true
    }

    private func check(_ current: UInt64) throws {
        try Task.checkCancellation()
        guard current == generation else { throw CancellationError() }
    }
    private func collectIndex(_ current: UInt64, refresh: @MainActor () async throws -> Void) async throws -> Bool {
        let engine = engine, session = session
        let searched = engine.folderIndexStatus().ready
        _ = await Task.detached(priority: .userInitiated) { engine.searchIndex(session: session, queryId: current) }.value
        try await refresh()
        return searched
    }
    // The engine decides every query and scope; this adapter only runs them on the platform's Spotlight.
    private func collectSpotlight(_ current: UInt64, refresh: @MainActor () async throws -> Void) async throws {
        guard let expression = engine.getSpotlightQuery(session: session, queryId: current) else { return }
        let directories = engine.getSpotlightDirectories(session: session, queryId: current)
        if !expression.isEmpty {
            try await ingest(try await spotlightResults(current, expression: expression, directories: directories), current: current, refresh: refresh)
        }
        guard let directoryQuery = engine.getSpotlightDirectoryQuery(session: session, queryId: current) else { return }
        let folders = try await spotlightResults(current, expression: directoryQuery, directories: directories)
        for branch in engine.spotlightBranches(session: session, queryId: current, folders: folders) {
            try await ingest(try await spotlightResults(current, expression: branch.expression, directories: branch.directories), current: current, refresh: refresh)
        }
    }
    private func spotlightResults(_ current: UInt64, expression: String, directories: [String]) async throws -> [Candidate] {
        try check(current)
        let result: [Candidate] = try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            spotlight.search(expression: expression, directories: directories, includeSources: includeSources) { [weak self] result in
                guard let self, current == self.generation, let continuation = self.continuation else { return }
                self.continuation = nil
                continuation.resume(with: result)
            }
        }
        try check(current)
        return result
    }
    private func ingest(_ candidates: [Candidate], current: UInt64, refresh: @MainActor () async throws -> Void) async throws {
        try check(current)
        let engine = engine, session = session
        await Task.detached(priority: .userInitiated) { engine.ingestCandidates(session: session, queryId: current, items: candidates) }.value
        try await refresh()
    }
}

extension AISearchConditions {
    static let empty = AISearchConditions(exactFilename: nil, filenameGroups: [], roots: [], pathFragments: [], extensions: [], itemType: .any, modifiedAfter: nil, modifiedBefore: nil)
}

/// Places the model may name by token. Paths resolve on this Mac only and never reach the model; a location whose
/// folders do not exist here is not offered.
enum AISearchLocations {
    private struct Entry: Decodable { let token: String; let description: String; let paths: [String] }
    private static let standard: [(String, String, FileManager.SearchPathDirectory?)] = [
        ("home", "the home folder", nil), ("desktop", "Desktop (桌面)", .desktopDirectory),
        ("documents", "Documents (文稿)", .documentDirectory), ("downloads", "Downloads (下载)", .downloadsDirectory)]
    typealias Location = (token: String, description: String, paths: [String])
    // Prompt, response validation and local search must agree on which folders exist for a submission.
    @TaskLocal static var snapshot: [Location]?
    private static var resolved: [Location] { snapshot ?? resolve() }
    static func resolve() -> [Location] {
        var result = standard.compactMap { token, description, directory -> (String, String, [String])? in
            let url = directory.map { FileManager.default.urls(for: $0, in: .userDomainMask).first } ?? FileManager.default.homeDirectoryForCurrentUser
            return url.map { (token, description, [AISearchCriteria.canonicalPath($0.path)]) }
        }
        guard let url = Bundle.module.url(forResource: "AISearchLocations", withExtension: "json"),
              let data = try? Data(contentsOf: url), let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return result }
        for entry in entries {
            let paths = (ChatFileLocations.applicationIDs.contains(entry.token) ? ChatFileLocations.directories(application: entry.token) : entry.paths.flatMap(expand)).map(AISearchCriteria.canonicalPath)
            if !paths.isEmpty { result.append((entry.token, entry.description, Array(Set(paths)).sorted())) }
        }
        return result
    }

    /// Expands ~ and * path segments (such as an account folder) into existing directories.
    private static func expand(_ pattern: String) -> [String] {
        var current = [pattern.hasPrefix("~/") ? FileManager.default.homeDirectoryForCurrentUser.path : "/"]
        for segment in (pattern.hasPrefix("~/") ? String(pattern.dropFirst(2)) : pattern).split(separator: "/").map(String.init) {
            current = current.flatMap { base -> [String] in
                guard segment.contains("*") else { return [(base as NSString).appendingPathComponent(segment)] }
                let names = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
                return names.filter { NSPredicate(format: "SELF LIKE %@", segment).evaluate(with: $0) }.map { (base as NSString).appendingPathComponent($0) }
            }
        }
        var isDirectory: ObjCBool = false
        return current.filter { FileManager.default.fileExists(atPath: $0, isDirectory: &isDirectory) && isDirectory.boolValue }
    }

    static var available: [(token: String, description: String)] { resolved.map { ($0.token, $0.description) } }
    static func paths(_ token: String) -> [String] { resolved.first { $0.token == token }?.paths ?? [] }
}

enum AISearchCriteria {
    static func canonicalPath(_ raw: String) -> String {
        let expanded = (raw as NSString).expandingTildeInPath
        let prefix = "/System/Volumes/Data"
        let path = expanded.hasPrefix(prefix + "/") ? String(expanded.dropFirst(prefix.count)) : expanded
        let result = URL(fileURLWithPath: path).standardizedFileURL.path.precomposedStringWithCanonicalMapping
        return result == "/tmp" || result.hasPrefix("/tmp/") ? "/private" + result : result
    }

    // Foundation shortens /private/var to /var. Expand the system alias for
    // no-symlink reads only. Keep the original UI identity across window handoff.
    private static func physicalDirectory(_ path: String) -> String {
        path == "/var" || path.hasPrefix("/var/") ? "/private" + path : path
    }
    static func contained(_ path: String, in root: String) -> Bool { path == root || path.hasPrefix(root == "/" ? "/" : root + "/") }

    static func make(_ arguments: AISearchArguments, description: String, folders: [String: String], timeZone: TimeZone) throws -> FileSearchCriteria {
        let hard = arguments.hardConstraints, clues = arguments.clues
        try hard.validate(timeZone: timeZone); try clues.validate(timeZone: timeZone)
        func roots(_ values: [AISearchRoot]) throws -> [String] {
            try values.flatMap { root -> [String] in
                switch root.kind {
                case .location:
                    let paths = AISearchLocations.paths(root.value)
                    guard !paths.isEmpty else { throw AISearchError.invalidPlan }
                    return paths
                case .userPath:
                    guard description.contains(root.value) else { throw AISearchError.invalidPlan }
                    return [canonicalPath(root.value)]
                case .candidateID:
                    guard let path = folders[root.value] else { throw AISearchError.invalidPlan }
                    return [canonicalPath(path)]
                }
            }
        }
        // Explicit locations filter; a remembered location only ranks files inside it first.
        let directories = try roots(hard.roots).map(physicalDirectory), preferredDirectories = try roots(clues.roots)
        // Explicit formats filter; extensions guessed from the description only rank, like a remembered time.
        let extensions = hard.extensions.map { $0.lowercased() }
        let preferredExtensions = clues.extensions.map { $0.lowercased() }
        guard hard.itemType == .any || clues.itemType == .any || hard.itemType == clues.itemType,
              hard.exactFilename == nil || clues.exactFilename == nil || hard.exactFilename == clues.exactFilename else { throw AISearchError.invalidPlan }
        let kind = hard.itemType == .any ? clues.itemType : hard.itemType
        let groups: [[String]]
        if hard.filenameGroups.isEmpty { groups = clues.filenameGroups }
        else if clues.filenameGroups.isEmpty { groups = hard.filenameGroups }
        else { groups = hard.filenameGroups.flatMap { a in clues.filenameGroups.map { a + $0 } } }
        let exact = hard.exactFilename ?? clues.exactFilename
        // A clue's name or directory placement is part of what the user remembers vaguely, so only hard constraints restrict placement.
        // Clue concepts are recollections: the engine recalls files matching any of them and ranks fuller matches first.
        let concepts = hard.concepts.map { FileSearchConcept(terms: $0.terms, scope: $0.scope == .name ? .name : $0.scope == .directory ? .directory : .nameOrDirectory, required: true) }
            + clues.concepts.map { FileSearchConcept(terms: $0.terms, scope: .nameOrDirectory, required: false) }
        // Explicit limits filter; a remembered time is a ranking preference the engine applies.
        func seconds(_ value: String?) throws -> Int64? { try AISearchConditions.date(value, timeZone: timeZone).map { Int64($0.timeIntervalSince1970) } }
        let criteria = FileSearchCriteria(concepts: concepts, exactFilename: exact, filenameGroups: groups, directories: Array(Set(directories)).sorted(),
                                  pathFragments: Array(Set(hard.pathFragments + clues.pathFragments)).sorted(), extensions: extensions,
                                  itemType: kind == .file ? .file : kind == .folder ? .folder : .any,
                                  modifiedAfter: try seconds(hard.modifiedAfter), modifiedBefore: try seconds(hard.modifiedBefore),
                                  preferredAfter: try seconds(clues.modifiedAfter), preferredBefore: try seconds(clues.modifiedBefore), queryText: description,
                                  preferredExtensions: preferredExtensions, preferredDirectories: Array(Set(preferredDirectories)).sorted(),
                                  addedAfter: try seconds(hard.addedAfter), addedBefore: try seconds(hard.addedBefore),
                                  createdAfter: try seconds(hard.createdAfter), createdBefore: try seconds(hard.createdBefore),
                                  sizeMin: hard.sizeMin, sizeMax: hard.sizeMax, sourceTerms: hard.sourceTerms,
                                  preferredAddedAfter: try seconds(clues.addedAfter), preferredAddedBefore: try seconds(clues.addedBefore),
                                  preferredCreatedAfter: try seconds(clues.createdAfter), preferredCreatedBefore: try seconds(clues.createdBefore),
                                  preferredSizeMin: clues.sizeMin, preferredSizeMax: clues.sizeMax, preferredSourceTerms: clues.sourceTerms)
        // A file type or path fragment alone gives the engine nothing to recall from.
        let lists = [criteria.concepts.isEmpty, criteria.filenameGroups.isEmpty, criteria.directories.isEmpty, criteria.extensions.isEmpty,
                     criteria.preferredExtensions.isEmpty, criteria.preferredDirectories.isEmpty, criteria.sourceTerms.isEmpty, criteria.preferredSourceTerms.isEmpty]
        let values: [Any?] = [criteria.exactFilename, criteria.modifiedAfter, criteria.modifiedBefore, criteria.preferredAfter, criteria.preferredBefore,
                              criteria.addedAfter, criteria.addedBefore, criteria.createdAfter, criteria.createdBefore,
                              criteria.preferredAddedAfter, criteria.preferredAddedBefore, criteria.preferredCreatedAfter, criteria.preferredCreatedBefore,
                              criteria.sizeMin, criteria.sizeMax, criteria.preferredSizeMin, criteria.preferredSizeMax]
        guard lists.contains(false) || values.contains(where: { $0 != nil }) else { throw AISearchError.conditions }
        return criteria
    }

    /// The same search regardless of term order, case, Unicode form or repeated terms; used to skip a repeated query.
    static func normalized(_ criteria: FileSearchCriteria) -> FileSearchCriteria {
        func fold(_ values: [String]) -> [String] { Array(Set(values.map { $0.precomposedStringWithCanonicalMapping.lowercased() })).sorted() }
        var result = criteria
        result.concepts = criteria.concepts.map { concept in var folded = concept; folded.terms = fold(concept.terms); return folded }
            .sorted { String(describing: $0) < String(describing: $1) }
        result.exactFilename = criteria.exactFilename.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
        result.filenameGroups = Array(Set(criteria.filenameGroups.map(fold))).sorted { $0.lexicographicallyPrecedes($1) }
        result.directories = Array(Set(criteria.directories.map(canonicalPath))).sorted()
        result.preferredDirectories = Array(Set(criteria.preferredDirectories.map(canonicalPath))).sorted()
        result.pathFragments = fold(criteria.pathFragments)
        result.extensions = fold(criteria.extensions)
        result.preferredExtensions = fold(criteria.preferredExtensions)
        result.sourceTerms = fold(criteria.sourceTerms)
        result.preferredSourceTerms = fold(criteria.preferredSourceTerms)
        return result
    }
}
