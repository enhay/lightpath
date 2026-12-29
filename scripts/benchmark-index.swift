// Build the app once, then run from the repository root:
// mkdir -p .scratch
// swiftc -O -parse-as-library -I app/Sources/LightpathCoreFFI app/Sources/LightpathCore/LightpathCore.swift \
//   scripts/benchmark-index.swift core/target/aarch64-apple-darwin/release/liblightpath_core.a \
//   -larchive -lxml2 -o .scratch/benchmark-index && .scratch/benchmark-index
// Reads names under Xcode only. The test files and each fresh index live in separate scratch directories.
import CoreServices
import Foundation

struct MeasureError: Error, CustomStringConvertible {
    var description: String
    init(_ reason: String) { description = reason }
}

final class Changes {
    var events = [FolderIndexEvent]()
    var stream: FSEventStreamRef?
    func start(_ roots: [String], after event: UInt64) throws {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
        let callback: FSEventStreamCallback = { _, context, count, paths, flags, ids in
            guard let context else { return }
            let changes = Unmanaged<Changes>.fromOpaque(context).takeUnretainedValue()
            let received = unsafeBitCast(paths, to: NSArray.self) as! [String]
            for i in 0..<count {
                changes.events.append(FolderIndexEvent(path: received[i], eventId: ids[i], flags: flags[i]))
            }
        }
        guard let created = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, roots as CFArray, event, 0.3, flags) else { throw MeasureError("No FSEvents stream") }
        stream = created
        FSEventStreamSetDispatchQueue(created, .main)
        guard FSEventStreamStart(created) else { throw MeasureError("FSEvents did not start") }
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}

@main
struct IndexBenchmark {
    static func clock() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
    static func main() throws {
        let fm = FileManager.default
        let data = URL(fileURLWithPath: "/Applications/Xcode.app/Contents", isDirectory: true)
        let work = URL(fileURLWithPath: ".scratch", isDirectory: true).appendingPathComponent("index-\(UUID())")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let inbox = work.appendingPathComponent("file-events")
        try fm.createDirectory(at: inbox, withIntermediateDirectories: false)
        let roots = try [data, inbox].map { root in
            let attributes = try root.resourceValues(forKeys: [.volumeUUIDStringKey, .isDirectoryKey])
            guard attributes.isDirectory == true, let volume = attributes.volumeUUIDString else { throw MeasureError("Not a local folder") }
            return FolderIndexRoot(path: root.path, volumeId: volume)
        }
        let config = FolderIndexConfig(enabled: true, roots: roots, excludedDirectoryNames: ["node_modules"])
        var results: [String: [Double]] = [:]
        func rebuild(_ round: Int) throws -> (SearchEngine, UInt64) {
            let history = work.appendingPathComponent("run-\(round)")
            try fm.createDirectory(at: history, withIntermediateDirectories: false)
            let building = try SearchEngine(historyDir: history.path)
            let initial = try building.configureFolderIndex(config: config)
            guard initial.needsRebuild else { throw MeasureError("Expected a new index") }
            let checkpoint = FSEventsGetCurrentEventId()
            let start = clock()
            let index = try building.rebuildFolderIndex(generation: initial.generation, eventId: checkpoint)
            let elapsed = clock() - start
            guard index.ready, index.entryCount > 0 else { throw MeasureError("Unexpected corpus size \(index.entryCount)") }
            results["build-ms", default: []].append(elapsed)
            print("entries", index.entryCount, "build-ms", elapsed)
            let engine = try SearchEngine(historyDir: history.path)
            let reload = clock()
            let status = try engine.configureFolderIndex(config: config)
            results["load-ms", default: []].append(clock() - reload)
            guard status.ready, status.entryCount == index.entryCount else { throw MeasureError("Snapshot did not reopen correctly") }
            return (engine, status.generation)
        }
        for round in 0..<2 { _ = try rebuild(round) }
        let (engine, generation) = try rebuild(2)
        let session = engine.openSession()
        defer { engine.releaseSession(session: session) }
        var id: UInt64 = 0
        func search(_ query: String, includeUncommon: Bool = false) -> FileSearchResults {
            id += 1
            let options = FileSearchOptions(criteria: nil, filterKeyword: nil, modifiedWithinDays: nil,
                                            includeUncommon: includeUncommon, sort: .relevance, ascending: false)
            engine.searchFiles(session: session, queryId: id, query: query, options: options)
            _ = engine.searchIndex(session: session, queryId: id)
            return engine.getFileSearchResults(session: session, queryId: id, offset: 0, limit: 50)
        }
        // Warm each fixed query once before measuring the first 50 rows, without feeding in Spotlight.
        for round in 0...20 {
            for term in ["NSView.h", "AppKit", "SwiftUI", "libswift", "Info.plist"] {
                let started = clock()
                let batch = search(term)
                let elapsed = clock() - started
                guard batch.total > 0, !batch.rows.isEmpty else { throw MeasureError("No results for \(term)") }
                if round == 0 { print(term, batch.total) }
                else { results["queries-ms", default: []].append(elapsed) }
            }
        }
        let changes = Changes()
        try changes.start(roots.map(\.path), after: FSEventsGetCurrentEventId())
        defer { changes.stop() }
        for _ in 0..<10 {
            let term = "lfcheck" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12)
            let first = inbox.appendingPathComponent("\(term).txt")
            let next = inbox.appendingPathComponent("\(term)-renamed.txt")
            for action in ["create", "rename", "delete"] {
                let start = clock()
                var apply = 0.0
                let expected: [String]
                switch action {
                case "create": try Data("test".utf8).write(to: first); expected = [first.path]
                case "rename": try fm.moveItem(at: first, to: next); expected = [next.path]
                default: try fm.removeItem(at: next); expected = []
                }
                while true {
                    if clock() - start > 10_000 { throw MeasureError("Timed out: \(action)") }
                    _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
                    if changes.events.isEmpty { continue }
                    let events = changes.events
                    changes.events.removeAll()
                    let received = clock()
                    let status = try engine.applyFsEvents(generation: generation, events: events)
                    apply += clock() - received
                    guard !status.needsRebuild else { throw MeasureError("Unexpected full rebuild") }
                    // The scratch folder has a dot prefix and is classified as low priority.
                    let actual = search(String(term), includeUncommon: true).rows.map { $0.item.target }
                    if actual == expected {
                        let elapsed = clock() - start
                        results[action + "-ms", default: []].append(elapsed)
                        results["change-to-search-ms", default: []].append(elapsed)
                        results["apply-ms", default: []].append(apply)
                        break
                    }
                }
            }
        }
        for key in results.keys.sorted() {
            let values = results[key]!.sorted()
            let n = values.count
            print(key, "n", n, "median", (values[(n-1)/2]+values[n/2])/2, "p95", values[Int(ceil(Double(n)*0.95))-1], "max", values.last!)
        }
    }
}
