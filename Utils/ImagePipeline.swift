import AppKit
import ImageIO
import CryptoKit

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
///   at 2x display size, so decode work happens off the main thread.
/// - Memory cache is costed by decoded pixels (width*height*4), not compressed bytes.
final class ImagePipeline: @unchecked Sendable {
    static let shared = ImagePipeline()

    private let memory = NSCache<NSString, ImagePreviewBox>()
    private let diskDirectory: URL
    private let previewDiskDirectory: URL
    private let fileManager = FileManager.default
    private let ioQueue = DispatchQueue(label: "GogolChat.ImagePipeline.io", qos: .utility)
    private let decodeSemaphore = AsyncSemaphore(value: 2)
    private let maxDiskBytes: UInt64 = 200 * 1024 * 1024
    private let maxPreviewDiskBytes: UInt64 = 120 * 1024 * 1024

    private init() {
        memory.totalCostLimit = 150 * 1024 * 1024
        memory.countLimit = 400
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let base = caches.appendingPathComponent("GoogleChat", isDirectory: true)
        diskDirectory = base.appendingPathComponent("OriginalMedia", isDirectory: true)
        previewDiskDirectory = base.appendingPathComponent("PreviewMedia", isDirectory: true)
        try? fileManager.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: previewDiskDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Public

    func cachedPreview(for key: String, maxPixelSize: Int) -> ImagePreview? {
        memory.object(forKey: memoryKey(key, maxPixelSize: maxPixelSize) as NSString)?.value
    }

    /// Returns original file URL (downloads/caches if needed). Does not decode.
    func originalFileURL(for key: String, download: @Sendable () async throws -> Data) async throws -> URL {
        let fileURL = originalDiskURL(for: key)
        if fileManager.fileExists(atPath: fileURL.path) {
            touch(fileURL)
            return fileURL
        }
        let data = try await download()
        try await write(data: data, to: fileURL)
        let dir = diskDirectory
        let limit = maxDiskBytes
        ioQueue.async {
            Self.enforceDiskLimit(directory: dir, maxBytes: limit)
        }
        return fileURL
    }

    /// Returns a decoded thumbnail. Decodes off-main via ImageIO, limited concurrency.
    func thumbnail(for key: String, maxPixelSize: Int, download: @escaping @Sendable () async throws -> Data) async throws -> ImagePreview? {
        let memKey = memoryKey(key, maxPixelSize: maxPixelSize)
        if let cached = memory.object(forKey: memKey as NSString)?.value {
            return cached
        }

        let originalURL = try await originalFileURL(for: key, download: download)
        // Check disk preview cache (JPEG) before decoding original.
        let previewURL = previewDiskURL(for: key, maxPixelSize: maxPixelSize)
        if fileManager.fileExists(atPath: previewURL.path),
           let preview = decodeThumbnail(from: previewURL, maxPixelSize: maxPixelSize, sourceLabel: "disk-preview") {
            memory.setObject(ImagePreviewBox(preview), forKey: memKey as NSString, cost: preview.costBytes)
            return preview
        }

        await decodeSemaphore.acquire()
        defer { Task { await decodeSemaphore.release() } }

        // Double-check after waiting for semaphore.
        if let cached = memory.object(forKey: memKey as NSString)?.value {
            return cached
        }

        let decoded: ImagePreview? = autoreleasepool {
            decodeThumbnail(from: originalURL, maxPixelSize: maxPixelSize, sourceLabel: "original")
        }
        guard let decoded else { return nil }
        memory.setObject(ImagePreviewBox(decoded), forKey: memKey as NSString, cost: decoded.costBytes)

        // Write preview JPEG to disk asynchronously.
        let cg = decoded.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        if let cg {
            let dir = previewDiskDirectory
            let limit = maxPreviewDiskBytes
            ioQueue.async {
                Self.writeJPEG(cgImage: cg, to: previewURL)
                Self.enforceDiskLimit(directory: dir, maxBytes: limit)
            }
        }
        return decoded
    }

    /// Legacy helper: raw data access (for existing callers / GIF bytes).
    func originalData(for key: String) -> Data? {
        let url = originalDiskURL(for: key)
        return try? Data(contentsOf: url)
    }

    func storeOriginalData(_ data: Data, for key: String) {
        let url = originalDiskURL(for: key)
        try? data.write(to: url, options: [.atomic])
    }

    /// Decode thumbnail from already-stored original (or from provided data saved first).
    func thumbnail(for key: String, maxPixelSize: Int, originalData: Data? = nil) async -> ImagePreview? {
        let memKey = memoryKey(key, maxPixelSize: maxPixelSize)
        if let cached = memory.object(forKey: memKey as NSString)?.value { return cached }

        if let originalData {
            let fileURL = originalDiskURL(for: key)
            if !fileManager.fileExists(atPath: fileURL.path) {
                try? originalData.write(to: fileURL, options: [.atomic])
            }
        }

        let originalURL = originalDiskURL(for: key)
        guard fileManager.fileExists(atPath: originalURL.path) else { return nil }

        let previewURL = previewDiskURL(for: key, maxPixelSize: maxPixelSize)
        if fileManager.fileExists(atPath: previewURL.path),
           let preview = decodeThumbnail(from: previewURL, maxPixelSize: maxPixelSize, sourceLabel: "disk-preview") {
            memory.setObject(ImagePreviewBox(preview), forKey: memKey as NSString, cost: preview.costBytes)
            return preview
        }

        await decodeSemaphore.acquire()
        defer { Task { await decodeSemaphore.release() } }
        if let cached = memory.object(forKey: memKey as NSString)?.value { return cached }

        let decoded: ImagePreview? = autoreleasepool {
            decodeThumbnail(from: originalURL, maxPixelSize: maxPixelSize, sourceLabel: "original")
        }
        guard let decoded else { return nil }
        memory.setObject(ImagePreviewBox(decoded), forKey: memKey as NSString, cost: decoded.costBytes)
        let cg = decoded.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        if let cg {
            let dir = previewDiskDirectory
            let limit = maxPreviewDiskBytes
            ioQueue.async {
                Self.writeJPEG(cgImage: cg, to: previewURL)
                Self.enforceDiskLimit(directory: dir, maxBytes: limit)
            }
        }
        return decoded
    }

    // MARK: - Decode

    private func decodeThumbnail(from url: URL, maxPixelSize: Int, sourceLabel: String) -> ImagePreview? {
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

    private func originalDiskURL(for key: String) -> URL {
        diskDirectory.appendingPathComponent(Self.fileName(for: key, ext: "bin"))
    }

    private func previewDiskURL(for key: String, maxPixelSize: Int) -> URL {
        previewDiskDirectory.appendingPathComponent(Self.fileName(for: "\(key)|\(maxPixelSize)", ext: "jpg"))
    }

    private func memoryKey(_ key: String, maxPixelSize: Int) -> String {
        "\(key)|\(maxPixelSize)"
    }

    private func touch(_ url: URL) {
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private func write(data: Data, to url: URL) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            ioQueue.async {
                do {
                    try data.write(to: url, options: [.atomic])
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private static func writeJPEG(cgImage: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.8]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    private static func enforceDiskLimit(directory: URL, maxBytes: UInt64) {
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
        for item in items {
            guard total > maxBytes else { break }
            try? fileManager.removeItem(at: item.url)
            total -= item.size
        }
    }

    static func fileName(for key: String, ext: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex).\(ext)"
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
