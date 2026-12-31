import AppKit
import ImageIO

/// Decoded preview image ready for display.
struct ImagePreview: @unchecked Sendable {
    let image: NSImage
    let pixelSize: CGSize
    let costBytes: Int
}

/// Unified image pipeline: original bytes on disk, decoded thumbnails in memory.
///
/// - Originals are stored on disk (LRU) and reused (Quick Look / re-decode).
/// - Thumbnails are decoded via ImageIO with immediate cache (`ShouldCacheImmediately`)
///   at display scale, so decode work happens off the main thread.
/// - Memory cache is costed by decoded pixels (width*height*4), not compressed bytes.
final class ImagePipeline: @unchecked Sendable {
    static let shared = ImagePipeline()

    private let memory = NSCache<NSString, ImagePreviewBox>()
    private let previewDiskDirectory: URL
    private let fileManager = FileManager.default
    private let decodeSemaphore = AsyncSemaphore(value: 2)
    private let maxPreviewDiskBytes: UInt64 = 120 * 1024 * 1024

    private let store: AttachmentStore

    init(base: URL = CachePaths.baseDirectory, store: AttachmentStore = .shared) {
        self.store = store
        memory.totalCostLimit = 48 * 1024 * 1024
        memory.countLimit = 160
        previewDiskDirectory = base.appendingPathComponent("PreviewMedia", isDirectory: true)
        try? fileManager.createDirectory(at: previewDiskDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Public

    func cachedPreview(for key: String, maxPixelSize: Int) -> ImagePreview? {
        memory.object(forKey: memoryKey(key, maxPixelSize: maxPixelSize) as NSString)?.value
    }

    func thumbnail(for attachment: Attachment, token: String, maxPixelSize: Int) async throws -> ImagePreview? {
        let key = attachment.id
        let memKey = memoryKey(key, maxPixelSize: maxPixelSize) as NSString
        if let cached = memory.object(forKey: memKey)?.value { return cached }
        await decodeSemaphore.acquire()
        defer { Task { await decodeSemaphore.release() } }
        try Task.checkCancellation()
        if let cached = memory.object(forKey: memKey)?.value { return cached }
        let url = previewDiskURL(for: key, maxPixelSize: maxPixelSize)
        if fileManager.fileExists(atPath: url.path),
           let preview = decodeThumbnail(from: url, maxPixelSize: maxPixelSize) {
            touch(url)
            memory.setObject(ImagePreviewBox(preview), forKey: memKey, cost: preview.costBytes)
            return preview
        }
        let file: URL
        do {
            file = try await store.file(attachment, token: token)
        } catch {
            try Task.checkCancellation()
            file = try await store.file(attachment, token: token, previewOnly: true)
        }
        try Task.checkCancellation()
        guard let preview = decodeThumbnail(from: file, maxPixelSize: maxPixelSize) else { return nil }
        memory.setObject(ImagePreviewBox(preview), forKey: memKey, cost: preview.costBytes)
        if let cg = preview.image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            Self.writeJPEG(cgImage: cg, to: url)
            Self.enforceDiskLimit(directory: previewDiskDirectory, maxBytes: maxPreviewDiskBytes)
        }
        return preview
    }

    // MARK: - Decode

    private func decodeThumbnail(from url: URL, maxPixelSize: Int) -> ImagePreview? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else { return nil }
        let type = CGImageSourceGetType(source) as String?
        // Skip GIF animation here; GIF handled separately.
        if type == "com.compuserve.gif" {
            let count = CGImageSourceGetCount(source)
            if count > 1 { return nil }
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize)
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else { return nil }
        let w = cg.width
        let h = cg.height
        guard w > 0, h > 0 else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        let image = NSImage(size: NSSize(width: w, height: h))
        image.addRepresentation(rep)
        return ImagePreview(image: image, pixelSize: CGSize(width: w, height: h), costBytes: w * h * 4)
    }

    // MARK: - Disk

    private func previewDiskURL(for key: String, maxPixelSize: Int) -> URL {
        previewDiskDirectory.appendingPathComponent(CachePaths.fileName(forKey: "\(key)|\(maxPixelSize)", extension: "jpg"))
    }

    private func memoryKey(_ key: String, maxPixelSize: Int) -> String {
        "\(key)|\(maxPixelSize)"
    }

    private func touch(_ url: URL) {
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private static func writeJPEG(cgImage: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.8]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    static func enforceDiskLimit(directory: URL, maxBytes: UInt64, keeping: URL? = nil) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var items: [(url: URL, date: Date, size: UInt64)] = []
        var total: UInt64 = 0
        for f in files {
            let vals = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey])
            guard vals?.isRegularFile == true else { continue }
            let size = UInt64(vals?.fileSize ?? 0)
            let date = vals?.contentModificationDate ?? .distantPast
            total += size
            items.append((f, date, size))
        }
        guard total > maxBytes else { return }
        items.sort { $0.date < $1.date } // oldest first
        for item in items where item.url.path != keeping?.path {
            guard total > maxBytes else { break }
            try? fileManager.removeItem(at: item.url)
            total -= item.size
        }
    }


}

private final class ImagePreviewBox: NSObject {
    let value: ImagePreview
    init(_ value: ImagePreview) { self.value = value }
}

/// Small async semaphore to cap concurrent decodes.
actor AsyncSemaphore {
    private var value: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(value: Int) { self.value = value }

    func acquire() async {
        if value > 0 {
            value -= 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
        } else {
            value += 1
        }
    }
}
