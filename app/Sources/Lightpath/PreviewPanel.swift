import AppKit
import SwiftUI
import QuickLookThumbnailing
import LightpathCore

final class PreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PreviewModel: ObservableObject {
    @Published private(set) var item: SearchItem?
    @Published private(set) var image: NSImage?
    @Published private(set) var fileSize: String?
    @Published private(set) var created: Date?
    @Published private(set) var modified: Date?
    @Published private(set) var errorMessage: String?
    @Published var featureDetails: AnyView?
    private var generation = 0
    private var request: QLThumbnailGenerator.Request?
    private var metadataTask: Task<Void, Never>?
    /// The file search column renders file content itself, so it only needs icons.
    private let generatesThumbnails: Bool

    init(generatesThumbnails: Bool = true) { self.generatesThumbnails = generatesThumbnails }

    func load(_ next: SearchItem?) {
        if item?.id == next?.id, item?.kind == next?.kind, item?.target == next?.target { return }
        clear()
        item = next
        guard let next else { return }
        guard next.isPathItem else {
            image = NSImage(systemSymbolName: next.kind == .command ? "terminal" : "globe", accessibilityDescription: nil)
            return
        }
        let path = next.target
        image = FileIconStore.shared.cachedImage(for: path)
        let current = generation
        metadataTask = Task { [weak self] in
            do {
                let icon = await FileIconStore.shared.image(for: path)
                guard !Task.isCancelled, self?.generation == current else { return }
                if self?.image == nil { self?.image = icon }
                let metadata = try await Task.detached(priority: .utility) {
                    let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey, .isDirectoryKey])
                    return FilePreviewMetadata(size: values.isDirectory == true ? nil : values.fileSize,
                                               created: values.creationDate, modified: values.contentModificationDate)
                }.value
                guard let self, !Task.isCancelled, self.generation == current else { return }
                self.fileSize = metadata.size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
                self.created = metadata.created
                self.modified = metadata.modified
            } catch {
                guard let self, !Task.isCancelled, self.generation == current else { return }
                self.errorMessage = L10n.text("无法读取文件属性：%1$@", String(describing: error.localizedDescription))
            }
        }
        guard generatesThumbnails else { return }
        let request = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path),
            size: CGSize(width: 252, height: 180), scale: NSScreen.main?.backingScaleFactor ?? 2, representationTypes: .all)
        self.request = request
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] representation, _ in
            // Data crosses the callback boundary; AppKit images stay on the main actor.
            let data = representation?.nsImage.tiffRepresentation
            Task { @MainActor in
                guard let self, self.generation == current, let data, let image = NSImage(data: data) else { return }
                self.image = image
            }
        }
    }

    func clear() {
        guard item != nil || request != nil || metadataTask != nil || featureDetails != nil else { return }
        generation += 1
        if let request { QLThumbnailGenerator.shared.cancel(request) }
        request = nil
        metadataTask?.cancel()
        metadataTask = nil
        item = nil
        featureDetails = nil
        image = nil
        fileSize = nil
        created = nil
        modified = nil
        errorMessage = nil
    }
}

private struct FilePreviewMetadata: Sendable {
    let size: Int?
    let created: Date?
    let modified: Date?
}

struct PreviewContent: View {
    @ObservedObject var model: PreviewModel

    var body: some View {
        GeometryReader { geometry in
            if let item = model.item {
                if item.isPathItem {
                    VStack(alignment: .leading, spacing: 0) {
                        if let image = model.image {
                            Image(nsImage: image).resizable().scaledToFit()
                                .frame(maxWidth: .infinity).frame(height: max(80, min(180, geometry.size.height - 280)))
                        }
                        Text(item.title).font(.system(size: 16, weight: .medium)).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(item.title)
                            .foregroundColor(ThemeToken.previewPrimary.color).padding(.top, 10)
                        Text(item.target).font(.system(size: 12)).lineLimit(3).truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading).help(item.target)
                            .foregroundColor(ThemeToken.previewSecondary.color).padding(.top, 6)
                        Rectangle().fill(ThemeToken.previewDivider.color).frame(height: 1).padding(.vertical, 16)
                        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
                            attribute(L10n.fileSize, model.fileSize ?? "—")
                            attribute(L10n.created, model.created.map(Self.dateText) ?? "—")
                            attribute(L10n.modified, model.modified.map(Self.dateText) ?? "—")
                        }.font(.system(size: 12))
                        if let details = model.featureDetails { details.foregroundStyle(ThemeToken.previewSecondary.color).padding(.top, 8) }
                        if let error = model.errorMessage {
                            Text(error).font(.system(size: 12)).foregroundColor(ThemeToken.previewSecondary.color)
                                .padding(.top, 8)
                        }
                        Spacer(minLength: 0)
                    }.frame(width: max(0, geometry.size.width - 48), alignment: .leading).padding(24)
                } else {
                    VStack(spacing: 12) {
                        if let image = model.image { Image(nsImage: image).resizable().scaledToFit().frame(width: 32, height: 32) }
                        Text(item.title).font(.system(size: 16, weight: .medium)).multilineTextAlignment(.center)
                            .foregroundColor(ThemeToken.previewPrimary.color)
                        Text(item.subtitle).font(.system(size: 12)).multilineTextAlignment(.center)
                            .foregroundColor(ThemeToken.previewSecondary.color)
                    }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let details = model.featureDetails {
                ScrollView { details.foregroundStyle(ThemeToken.previewSecondary.color).padding(24) }
            }
        }
        .frame(width: 300)
        .background(ThemeToken.previewBackground.color)
    }

    private func attribute(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundColor(ThemeToken.previewSecondary.color)
            Text(value).foregroundColor(ThemeToken.previewPrimary.color).lineLimit(1)
        }
    }

    private static func dateText(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day().hour().minute())
    }
}

extension SearchItem {
    var isPathItem: Bool { [.application, .file, .folder, .filterFolder].contains(kind) && target.hasPrefix("/") }
}
