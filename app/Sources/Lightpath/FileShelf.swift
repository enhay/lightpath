import Combine
import Foundation
import LightpathCore

/// One in-memory list per application. Only the original files, never their search queries,
/// are carried over to the next search or window.
@MainActor
final class FileShelf: ObservableObject {
    struct Entry: Identifiable {
        let item: SearchItem
        var id: String { item.target }
        let identity: NSObject

        init(_ original: SearchItem) throws {
            let url = Self.url(for: original)
            guard original.isPathItem, let identity = Self.fileIdentity(at: url) else {
                throw ItemExecutionError(message: L10n.text("无法暂存此项目：%1$@", original.target))
            }
            var item = SearchItem.pathItem(url.path, isFolder: original.isActionFolder)
            if original.kind == .application { item.kind = .application }
            self.item = item
            self.identity = identity
        }

        static func url(for item: SearchItem) -> URL {
            URL(fileURLWithPath: item.target, isDirectory: item.isActionFolder).standardizedFileURL
        }

        private static func fileIdentity(at url: URL) -> NSObject? {
            (try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier) as? NSObject
        }

        func validate() throws {
            let url = URL(fileURLWithPath: id, isDirectory: item.isActionFolder)
            guard let current = Self.fileIdentity(at: url), current.isEqual(identity) else {
                throw ItemExecutionError(message: L10n.text("暂存的项目已移走或被替换，请移除后重新添加：%1$@", id))
            }
        }
    }

    @Published private(set) var entries: [Entry] = [] {
        didSet { revision = UUID() }
    }
    private(set) var revision = UUID()
    var items: [SearchItem] { entries.map(\.item) }

    func toggleAction(for items: [SearchItem]) -> CommandDefinition {
        guard !entries.isEmpty else { return .addToShelf }
        let paths = Set(entries.map(\.id))
        return items.allSatisfy { paths.contains(Entry.url(for: $0).path) } ? .removeFromShelf : .addToShelf
    }

    func add(_ items: [SearchItem]) throws {
        var paths = Set(entries.map(\.id))
        let additions = try items.map(Entry.init).filter { paths.insert($0.id).inserted }
        if !additions.isEmpty { entries += additions }
    }

    func remove(_ items: [SearchItem]) {
        let paths = Set(items.map { Entry.url(for: $0).path })
        entries.removeAll { paths.contains($0.id) }
    }

    func clear() { entries.removeAll() }

    func validate(revision expected: UUID) throws {
        guard revision == expected, !entries.isEmpty else {
            throw ItemExecutionError(message: L10n.text("暂存区已变化，请重新选择动作。"))
        }
        try entries.forEach { try $0.validate() }
    }
}
