import AppKit
import SwiftUI

@MainActor
final class FileIconStore {
    static let shared = FileIconStore()
    private let cache = NSCache<NSString, NSImage>()
    private var pending: [String: Task<Data?, Never>] = [:]

    private init() { cache.countLimit = 256 }

    func cachedImage(for path: String) -> NSImage? { cache.object(forKey: path as NSString) }

    func image(for path: String) async -> NSImage? {
        if let image = cachedImage(for: path) { return image }
        let task: Task<Data?, Never>
        if let existing = pending[path] { task = existing }
        else {
            task = Task.detached(priority: .utility) {
                autoreleasepool {
                    let image = NSWorkspace.shared.icon(forFile: path)
                    var rect = NSRect(x: 0, y: 0, width: 64, height: 64)
                    guard let bitmap = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
                    return NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:])
                }
            }
            pending[path] = task
        }
        let data = await task.value
        pending[path] = nil
        if let image = cachedImage(for: path) { return image }
        guard let data, let image = NSImage(data: data) else { return nil }
        cache.setObject(image, forKey: path as NSString)
        return image
    }
}

struct FileIconView: View {
    let path: String
    let isFolder: Bool
    @State private var loadedPath: String?
    @State private var loadedImage: NSImage?

    var body: some View {
        Group {
            if let image = FileIconStore.shared.cachedImage(for: path) ?? (loadedPath == path ? loadedImage : nil) {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: isFolder ? "folder" : "doc").resizable().scaledToFit()
                    .foregroundColor(ThemeToken.iconSecondary.color)
            }
        }
        .task(id: path) {
            let image = await FileIconStore.shared.image(for: path)
            guard !Task.isCancelled else { return }
            loadedPath = path
            loadedImage = image
        }
    }
}
