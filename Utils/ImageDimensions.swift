import Foundation
import AppKit
import CoreGraphics
import ImageIO

/// Pixel size of an image, remembered per attachment so a preview can be laid
/// out at its final height *before* the bytes are downloaded. Reserving the
/// space keeps the feed from reflowing — and therefore from jumping — while
/// pictures stream in.
///
/// Sizes survive relaunches (SQLite `media_dimensions` table, warmed into
/// memory at app start) and are refreshed for free whenever the full image
/// data is decoded. The legacy UserDefaults dictionary is imported once as a
/// best-effort migration.
final class ImageDimensions {
    static let shared = ImageDimensions()

    /// Fallback used when the real ratio is still unknown, so the placeholder
    /// is never a 35pt sliver.
    static let fallbackAspectRatio: CGFloat = 16.0 / 9.0

    private static let defaultsKey = "imageDimensions"
    private let defaults: UserDefaults
    private var sizes: [String: CGSize]
    private let lock = NSLock()

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        sizes = [:]
        // One-time best-effort migration from legacy UserDefaults cache.
        if let stored = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: CGSize].self, from: stored) {
            sizes = decoded
        }
    }

    /// Known size for a cache key, if we have seen this image before.
    func cachedSize(forKey key: String) -> CGSize? {
        if let size = MessageHistoryStore.shared.cachedMediaPixelSize(forKey: key) {
            return size
        }
        lock.lock()
        let legacy = sizes[key]
        lock.unlock()
        if let legacy, legacy.width > 0, legacy.height > 0 {
            // Migrate legacy value into SQLite for future launches.
            MessageHistoryStore.shared.storeMediaPixelSize(
                widthPx: Int(legacy.width.rounded()),
                heightPx: Int(legacy.height.rounded()),
                forKey: key,
                kind: "image"
            )
            return legacy
        }
        return nil
    }

    /// Remembers a measured size and persists it.
    func store(_ size: CGSize, forKey key: String, kind: String = "image") {
        guard size.width > 0, size.height > 0 else { return }
        let normalized = Self.exifNormalized(size: size, orientation: nil)
        let w = Int(normalized.width.rounded())
        let h = Int(normalized.height.rounded())
        guard w > 0, h > 0 else { return }

        lock.lock()
        let existing = sizes[key]
        sizes[key] = CGSize(width: w, height: h)
        lock.unlock()

        MessageHistoryStore.shared.storeMediaPixelSize(widthPx: w, heightPx: h, forKey: key, kind: kind)

        // Keep legacy defaults in sync only when it changes (cheap, small dict).
        if existing != CGSize(width: w, height: h) {
            persistLegacy()
        }
    }

    /// Width divided by height, or the fallback when the size is unknown.
    func aspectRatio(forKey key: String) -> CGFloat {
        guard let size = cachedSize(forKey: key), size.height > 0 else { return Self.fallbackAspectRatio }
        return size.width / size.height
    }

    /// Runs `probe` at most once per key while callers await the same key.
    func resolveSize(forKey key: String, probe: () async -> CGSize?) async -> CGSize? {
        if let cached = cachedSize(forKey: key) { return cached }
        let measured = await probe()
        if let measured {
            store(measured, forKey: key)
        }
        return measured
    }

    /// Normalizes a pixel size for EXIF orientation.
    /// Values 5,6,7,8 rotate the image by 90/270 degrees and swap width/height.
    static func exifNormalized(size: CGSize, orientation: Int?) -> CGSize {
        guard let orientation, [5, 6, 7, 8].contains(orientation) else { return size }
        return CGSize(width: size.height, height: size.width)
    }

    private func persistLegacy() {
        lock.lock()
        let snapshot = sizes
        lock.unlock()
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// Reads the pixel dimensions out of the first bytes of an image stream.
/// `CGImageSource` copes with truncated data, so a small ranged response is
/// often enough to learn the aspect ratio. For GIFs we can also parse the
/// logical screen size from the header (bytes 6-9, little-endian).
enum ImageDimensionProbe {
    static func size(fromPartial data: Data) -> CGSize? {
        if let size = gifLogicalSize(from: data) {
            return size
        }
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? CGFloat,
              rawWidth > 0, rawHeight > 0
        else {
            return nil
        }

        let orientation = properties[kCGImagePropertyOrientation] as? Int
        return ImageDimensions.exifNormalized(
            size: CGSize(width: rawWidth, height: rawHeight),
            orientation: orientation
        )
    }

    /// GIF logical screen size from header bytes 6-9 (little-endian width/height).
    /// This is the first-frame canvas size and is available in the first 10 bytes.
    static func gifLogicalSize(from data: Data) -> CGSize? {
        guard data.count >= 10 else { return nil }
        let header = [UInt8](data.prefix(6))
        let isGif = header.starts(with: [0x47, 0x49, 0x46, 0x38]) // "GIF8"
            && (header[4] == 0x37 || header[4] == 0x39)            // "7" or "9"
            && header[5] == 0x61                                   // "a"
        guard isGif else { return nil }

        let bytes = [UInt8](data)
        let width = Int(bytes[6]) | (Int(bytes[7]) << 8)
        let height = Int(bytes[8]) | (Int(bytes[9]) << 8)
        guard width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }
}

/// Единое правило расчёта кадра медиа в ленте (в points).
///
/// - размер берётся из пикселей (1 px = 1 pt), маленькие картинки не
///   увеличиваются (scale <= 1);
/// - максимальный кадр 320×240 pt;
/// - короткая сторона у сильно вытянутых кадров не меньше 48 pt, чтобы
///   кадр вроде 1957×119 оставался кликабельным;
/// - пока точный размер неизвестен, резервируется кадр 4:3 (320×240 pt).
///
/// Переключатель `mediaUnifiedSizing` (UserDefaults, по умолчанию `true`)
/// позволяет сравнить новый и старый рендер пропорций.
enum MediaLayout {
    static let maxSize = CGSize(width: 320, height: 240)
    static let minSide: CGFloat = 48
    static let fallbackSize = CGSize(width: 320, height: 240)

    /// Читается один раз за запуск; чтобы сравнить со старым рендером,
    /// выполните `defaults write khtulhu.GoogleChat mediaUnifiedSizing -bool NO`
    /// и перезапустите приложение.
    static let isUnifiedEnabled: Bool = {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "mediaUnifiedSizing") == nil { return true }
        return defaults.bool(forKey: "mediaUnifiedSizing")
    }()

    /// Кадр в points для известного пиксельного размера.
    static func displaySize(forPixelSize pixel: CGSize) -> CGSize {
        guard pixel.width > 0, pixel.height > 0 else { return fallbackSize }
        let scale = min(maxSize.width / pixel.width,
                        maxSize.height / pixel.height,
                        1.0)
        var width = pixel.width * scale
        var height = pixel.height * scale

        // Сильно вытянутые кадры после вписывания в лимит превращаются в
        // тонкую полоску. Расширяем короткую сторону до 48 pt, не выходя за
        // максимальный кадр. Сама картинка при этом рисуется proportionally
        // (fit) и не растягивается.
        if scale < 1 {
            if width < minSide { width = min(minSide, maxSize.width) }
            if height < minSide { height = min(minSide, maxSize.height) }
        }

        return CGSize(width: max(width, 1), height: max(height, 1))
    }

    /// Пиксельный размер NSImage (bitmap representation / CGImage), без
    /// использования `NSImage.size` в пунктах.
    static func pixelSize(of image: NSImage) -> CGSize? {
        if let rep = image.representations.first {
            if rep.pixelsWide > 0, rep.pixelsHigh > 0 {
                return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
            }
        }
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           cg.width > 0, cg.height > 0 {
            return CGSize(width: cg.width, height: cg.height)
        }
        return nil
    }

#if DEBUG
    private static var loggedKeys = Set<String>()
    private static let logLock = NSLock()

    /// Один DEBUG-лог на ключ: пиксельный размер → кадр в points. Нужен для
    /// проверки единого правила (лимит 320×240, min side 48, scale <= 1).
    static func logSlotOnce(key: String, pixel: CGSize, slot: CGSize) {
        logLock.lock()
        let inserted = loggedKeys.insert(key).inserted
        logLock.unlock()
        guard inserted else { return }
        let scale = pixel.width > 0 ? slot.width / pixel.width : 0
        ReactionDiagnosticsLogger.shared.log(
            stage: "media_layout",
            messageId: String(key.suffix(6)),
            spaceId: nil,
            createdTime: nil,
            loadedVia: "MediaLayout",
            fields: [
                "event": "slot",
                "unified": isUnifiedEnabled,
                "pixelWidth": Int(pixel.width.rounded()),
                "pixelHeight": Int(pixel.height.rounded()),
                "slotWidth": Int(slot.width.rounded()),
                "slotHeight": Int(slot.height.rounded()),
                "scale": Double(scale),
            ]
        )
    }
#endif
}

struct MediaDimensionSniffCandidate {
    let url: URL
    let useBearer: Bool
}

struct MediaDimensionSniffRequest {
    let cacheKey: String
    let kind: String
    let candidates: [MediaDimensionSniffCandidate]
}

enum MediaDimensionSniff {
    /// Builds sniff requests for image/GIF attachments that do not yet have a
    /// cached pixel size. Does not touch render state.
    static func requests(for messages: [Message]) -> [MediaDimensionSniffRequest] {
        var result: [MediaDimensionSniffRequest] = []
        var seen = Set<String>()

        for message in messages {
            for attachment in message.attachments {
                guard attachment.isImage else { continue }
                let key = attachment.resourceName ?? attachment.name
                guard !key.isEmpty, !seen.contains(key) else { continue }
                if ImageDimensions.shared.cachedSize(forKey: key) != nil { continue }
                seen.insert(key)
                let candidates = imageCandidates(for: attachment)
                guard !candidates.isEmpty else { continue }
                result.append(MediaDimensionSniffRequest(
                    cacheKey: key,
                    kind: attachment.isGif ? "gif" : "image",
                    candidates: candidates
                ))
            }

            // Forwarded message attachments
            if let forwarded = message.forwardedMessage {
                for attachment in forwarded.attachments {
                    guard attachment.isImage else { continue }
                    let key = attachment.resourceName ?? attachment.name
                    guard !key.isEmpty, !seen.contains(key) else { continue }
                    if ImageDimensions.shared.cachedSize(forKey: key) != nil { continue }
                    seen.insert(key)
                    let candidates = imageCandidates(for: attachment)
                    guard !candidates.isEmpty else { continue }
                    result.append(MediaDimensionSniffRequest(
                        cacheKey: key,
                        kind: attachment.isGif ? "gif" : "image",
                        candidates: candidates
                    ))
                }
            }

            // Attached GIFs (Tenor etc.)
            for gif in message.attachedGifs {
                guard let url = gif.url else { continue }
                let key = "gif|\(url.absoluteString)"
                guard !seen.contains(key) else { continue }
                if ImageDimensions.shared.cachedSize(forKey: key) != nil { continue }
                seen.insert(key)
                result.append(MediaDimensionSniffRequest(
                    cacheKey: key,
                    kind: "gif",
                    candidates: [MediaDimensionSniffCandidate(url: url, useBearer: false)]
                ))
            }
        }

        return result
    }

    private static func imageCandidates(for attachment: Attachment) -> [MediaDimensionSniffCandidate] {
        var candidates: [MediaDimensionSniffCandidate] = []
        if let resourceName = attachment.resourceName,
           let mediaURL = mediaURL(forResourceName: resourceName) {
            candidates.append(MediaDimensionSniffCandidate(url: mediaURL, useBearer: true))
        }
        if let uploadToken = attachment.uploadToken,
           let mediaURL = mediaURL(forResourceName: uploadToken) {
            candidates.append(MediaDimensionSniffCandidate(url: mediaURL, useBearer: true))
        }
        if let uploadToken = attachment.uploadToken,
           let downloadURL = attachmentURL(forToken: uploadToken, urlType: "DOWNLOAD_URL", mimeType: attachment.mimeType) {
            candidates.append(MediaDimensionSniffCandidate(url: downloadURL, useBearer: false))
            candidates.append(MediaDimensionSniffCandidate(url: downloadURL, useBearer: true))
        }
        if let uploadToken = attachment.uploadToken,
           let thumbnailURL = attachmentURL(forToken: uploadToken, urlType: "THUMBNAIL_URL", mimeType: attachment.mimeType) {
            candidates.append(MediaDimensionSniffCandidate(url: thumbnailURL, useBearer: false))
            candidates.append(MediaDimensionSniffCandidate(url: thumbnailURL, useBearer: true))
        }
        if let thumbnailURL = attachment.thumbnailURL {
            candidates.append(MediaDimensionSniffCandidate(url: thumbnailURL, useBearer: false))
            candidates.append(MediaDimensionSniffCandidate(url: thumbnailURL, useBearer: true))
        }
        if let downloadURL = attachment.url {
            candidates.append(MediaDimensionSniffCandidate(url: downloadURL, useBearer: false))
            candidates.append(MediaDimensionSniffCandidate(url: downloadURL, useBearer: true))
        }
        return deduplicated(candidates)
    }

    private static func deduplicated(_ candidates: [MediaDimensionSniffCandidate]) -> [MediaDimensionSniffCandidate] {
        var seen = Set<String>()
        var result: [MediaDimensionSniffCandidate] = []
        for candidate in candidates {
            let key = "\(candidate.useBearer)|\(candidate.url.absoluteString)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(candidate)
        }
        return result
    }

    private static func mediaURL(forResourceName resourceName: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "chat.googleapis.com"
        components.path = "/v1/media/" + resourceName
        components.queryItems = [URLQueryItem(name: "alt", value: "media")]
        return components.url
    }

    private static func attachmentURL(forToken token: String, urlType: String, mimeType: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "chat.google.com"
        components.path = "/api/get_attachment_url"
        components.queryItems = [
            URLQueryItem(name: "url_type", value: urlType),
            URLQueryItem(name: "content_type", value: mimeType),
            URLQueryItem(name: "attachment_token", value: token),
            URLQueryItem(name: "auto", value: "true")
        ]
        return components.url
    }
}

/// Background sniffer that resolves unknown media pixel sizes without being
/// tied to row/cell lifecycle. Uses GoogleChatService's authorized network
/// layer so bearer refresh works.
actor MediaDimensionSniffer {
    static let shared = MediaDimensionSniffer()

    private weak var service: GoogleChatService?
    private var activeKeys: Set<String> = []
    private var pending: [MediaDimensionSniffRequest] = []

    func configure(service: GoogleChatService?) {
        self.service = service
    }

    /// Enqueues unknown keys for background sniffing. Dedupes active requests.
    func enqueue(_ requests: [MediaDimensionSniffRequest]) {
        guard service != nil else {
            // Keep requests around; they'll be drained after configure.
            for request in requests where !activeKeys.contains(request.cacheKey) {
                if ImageDimensions.shared.cachedSize(forKey: request.cacheKey) != nil { continue }
                if !pending.contains(where: { $0.cacheKey == request.cacheKey }) {
                    pending.append(request)
                }
            }
            return
        }
        for request in requests {
            enqueueOne(request)
        }
        drainPending()
    }

    private func enqueueOne(_ request: MediaDimensionSniffRequest) {
        let key = request.cacheKey
        guard !key.isEmpty else { return }
        guard ImageDimensions.shared.cachedSize(forKey: key) == nil else { return }
        guard !activeKeys.contains(key) else { return }
        activeKeys.insert(key)

#if DEBUG
        ReactionDiagnosticsLogger.shared.log(
            stage: "media_sniff",
            messageId: String(key.suffix(6)),
            spaceId: nil,
            createdTime: nil,
            loadedVia: "MediaDimensionSniffer",
            fields: ["event": "enqueue", "kind": request.kind, "candidates": request.candidates.count]
        )
#endif

        Task.detached(priority: .utility) { [weak self] in
            await self?.run(request: request)
        }
    }

    private func drainPending() {
        guard service != nil, !pending.isEmpty else { return }
        let queued = pending
        pending.removeAll()
        for request in queued {
            enqueueOne(request)
        }
    }

    func serviceDidBecomeAvailable(_ service: GoogleChatService?) {
        self.service = service
        drainPending()
    }

    private func run(request: MediaDimensionSniffRequest) async {
        defer { activeKeys.remove(request.cacheKey) }

        if let cached = ImageDimensions.shared.cachedSize(forKey: request.cacheKey) {
#if DEBUG
            ReactionDiagnosticsLogger.shared.log(
                stage: "media_sniff",
                messageId: String(request.cacheKey.suffix(6)),
                spaceId: nil,
                createdTime: nil,
                loadedVia: "MediaDimensionSniffer",
                fields: ["event": "already_cached", "widthPx": Int(cached.width), "heightPx": Int(cached.height)]
            )
#endif
            return
        }

        guard let service = self.service else {
            pending.append(request)
            return
        }

        for candidate in request.candidates {
            if Task.isCancelled { return }
            if let size = await service.sniffMediaPixelSize(url: candidate.url, useBearer: candidate.useBearer) {
                let w = Int(size.width.rounded())
                let h = Int(size.height.rounded())
                guard w > 0, h > 0 else { continue }
                ImageDimensions.shared.store(CGSize(width: w, height: h), forKey: request.cacheKey, kind: request.kind)
#if DEBUG
                ReactionDiagnosticsLogger.shared.log(
                    stage: "media_sniff",
                    messageId: String(request.cacheKey.suffix(6)),
                    spaceId: nil,
                    createdTime: nil,
                    loadedVia: "MediaDimensionSniffer",
                    fields: [
                        "event": "resolved",
                        "kind": request.kind,
                        "widthPx": w,
                        "heightPx": h,
                        "host": candidate.url.host ?? "unknown",
                        "useBearer": candidate.useBearer,
                    ]
                )
#endif
                return
            }
        }

#if DEBUG
        ReactionDiagnosticsLogger.shared.log(
            stage: "media_sniff",
            messageId: String(request.cacheKey.suffix(6)),
            spaceId: nil,
            createdTime: nil,
            loadedVia: "MediaDimensionSniffer",
            fields: ["event": "miss", "kind": request.kind, "candidates": request.candidates.count]
        )
#endif
    }
}