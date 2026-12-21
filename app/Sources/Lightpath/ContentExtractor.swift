import AppKit
import Darwin
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

public enum ContentExtractor {
    public static func isResident(path: String) -> Bool {
        withResidentFile(path: path) { _ in true } ?? false
    }

    public static func extract(path: String) -> String? {
        withResidentFile(path: path) { readNative in readNative() } ?? nil
    }

    // Native parsing and Rust text extraction share one residency check and one thread policy.
    static func withResidentFile<T>(path: String, _ body: (_ readNative: () -> String?) -> T) -> T? {
        withoutDownloads { () -> T? in
            var info = stat()
            var volume = statfs()
            guard fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0, eligible(info),
                  statfs(path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
            return body { readNative(path) }
        } ?? nil
    }

    private static func readNative(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, eligible(info),
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              let data = try? handle.read(upToCount: Int(info.st_size)), data.count == info.st_size else { return nil }
        return autoreleasepool {
            let ext = (path as NSString).pathExtension.lowercased()
            let text: String?
            switch ext {
            case "pdf": text = pdfText(data)
            case "jpg", "jpeg", "png", "heic", "webp", "tiff", "bmp":
                text = thumbnail(data).flatMap(recognize)
            case "rtf", "doc", "xls", "ppt", "pages", "numbers", "key":
                text = documentText(data, extension: ext)
            default: return nil
            }
            guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return String(value.prefix(1000))
        }
    }

    // A file provider can evict a file after stat. Keep the policy on this thread through the last read.
    public static func withoutDownloads<T>(_ body: () -> T) -> T? {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(type, scope)
        guard previous >= 0, setiopolicy_np(type, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { return nil }
        defer { setiopolicy_np(type, scope, previous) }
        return body()
    }

    private static func eligible(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_flags & UInt32(SF_DATALESS) == 0
            && info.st_size > 0 && info.st_size <= 50_000_000
    }

    private static func documentText(_ data: Data, extension ext: String) -> String? {
        // Unknown file types may fall back to HTML import, which can fetch external resources.
        switch ext {
        case "rtf":
            guard data.starts(with: "{\\rtf".utf8) else { return nil }
        case "doc", "xls", "ppt":
            guard data.starts(with: [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]) else { return nil }
        default:
            guard data.starts(with: [0x50, 0x4b, 0x03, 0x04]) else { return nil }
        }
        guard let type = UTType(filenameExtension: ext) else { return nil }
        return try? NSAttributedString(data: data, options: [.fileType: type.identifier], documentAttributes: nil).string
    }

    private static func thumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func pdfText(_ data: Data) -> String? {
        guard let document = PDFDocument(data: data), !document.isEncrypted, document.allowsCopying else { return nil }
        var result = [String]()
        for index in 0..<min(2, document.pageCount) {
            guard let page = document.page(at: index) else { continue }
            let text = page.string ?? ""
            if text.lazy.filter({ !$0.isWhitespace }).prefix(20).count < 20,
               let image = render(page), let recognized = recognize(image) {
                result.append(recognized)
            } else {
                result.append(text)
            }
        }
        return result.joined(separator: "\n")
    }

    private static func render(_ page: PDFPage) -> CGImage? {
        guard let ref = page.pageRef else { return nil }
        let bounds = ref.getBoxRect(.cropBox)
        guard bounds.width.isFinite, bounds.height.isFinite, !bounds.isEmpty else { return nil }
        let scale = 1600 / max(bounds.width, bounds.height)
        guard scale.isFinite else { return nil }
        let rotated = ref.rotationAngle % 180 != 0
        let width = max(1, Int((rotated ? bounds.height : bounds.width) * scale))
        let height = max(1, Int((rotated ? bounds.width : bounds.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.concatenate(ref.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(ref)
        return context.makeImage()
    }

    private static func recognize(_ image: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.preferBackgroundProcessing = Task.currentPriority == .background
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        do { try VNImageRequestHandler(cgImage: image).perform([request]) }
        catch { return nil }
        let lines = request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}
