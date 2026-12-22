import SwiftUI
import AppKit
import ImageIO

/// Обёртка для переноса NSImage между потоками (NSImage не Sendable).
private struct SendableImage: @unchecked Sendable { let image: NSImage }

private enum GifDecode {
    /// Rough decoded-size estimate: frames * width * height * 4.
    static func estimatedDecodedBytes(data: Data) -> Int {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return 0 }
        let count = max(CGImageSourceGetCount(src), 1)
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return 0 }
        let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        return count * max(w, 0) * max(h, 0) * 4
    }

    static func firstFrameImage(data: Data, maxPixel: Int) -> NSImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel)
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        let img = NSImage(size: NSSize(width: cg.width, height: cg.height))
        img.addRepresentation(rep)
        return img
    }
}

/// NSImageView с включённой анимацией GIF. `animates = false` показывает
/// первый кадр — используется, когда сообщение ушло из viewport.
///
/// `sizeThatFits` возвращает вычисленный кадр контейнера в points (а не
/// intrinsicContentSize картинки), а hugging/compression выставлены в
/// `.defaultLow`, чтобы NSImageView не «распирал» раскладку LazyVStack.
struct AnimatedGifImage: NSViewRepresentable {
    let image: NSImage
    let animates: Bool
    /// Кадр в points, рассчитанный по единому правилу `MediaLayout`.
    let displaySize: CGSize

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.image = image
        view.animates = animates
        configurePriorities(view)
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        if view.image !== image { view.image = image }
        if view.animates != animates { view.animates = animates }
        view.imageScaling = .scaleProportionallyUpOrDown
        configurePriorities(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSImageView, context: Context) -> CGSize? {
        CGSize(width: max(displaySize.width, 1), height: max(displaySize.height, 1))
    }

    private func configurePriorities(_ view: NSImageView) {
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }
}

/// Отображение GIF: данные берутся из GifLoader (кэш + дедупликация),
/// декодирование — вне главного потока, анимация — только у видимых строк.
///
/// - Размер: максимум 320×240 pt, пропорции сохраняются.
/// - Место резервируется ДО загрузки (кэш размеров или 4:3).
/// - Состояния: загрузка (заглушка с индикатором), ошибка ("GIF недоступен" + ссылка).
struct GifView: View {
    let source: GifSource
    let accessToken: String
    /// Анимация включена только когда строка находится в viewport.
    var isVisible: Bool = true
    /// Feed row id (message id) for Step 4 viewport deferral.
    var rowID: String = ""
    @ObservedObject var viewportVisibility: FeedViewportVisibility = .dummy
    let onOpenLink: () -> Void

    @State private var image: NSImage?
    @State private var loadError = false
    /// Pixel size of the first GIF frame. Starts from a remembered measurement
    /// (or 4:3) so the first layout already matches the loaded GIF whenever
    /// possible.
    @State private var resolvedPixelSize: CGSize?
    /// Real size discovered while row intersects viewport; applied after exit.
    @State private var pendingPixelSize: CGSize?

    var body: some View {
        Group {
            if loadError {
                errorView
            } else if let image {
                AnimatedGifImage(image: image, animates: isVisible, displaySize: displaySize)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { onOpenLink() }
            } else {
                loadingView
            }
        }
        // Обёртка вписывает GIF в доступное место: картинка уменьшается по
        // ширине/высоте с сохранением пропорций и не выходит за видимый край.
        // Без `.cornerRadius` / `clipShape`, поэтому углы не обрезаются.
        .aspectRatio(displaySize.width / max(displaySize.height, 1), contentMode: .fit)
        .frame(maxWidth: displaySize.width, maxHeight: displaySize.height)
        .onChange(of: viewportVisibility.intersectingIDs) { _ in
            flushPendingPixelSizeIfAllowed()
        }
        .onChange(of: viewportVisibility.mode) { _ in
            flushPendingPixelSizeIfAllowed()
        }
        // Загрузка НЕ привязана к жизненному циклу строки: GifLoader создаёт
        // detached-задачу, уход из viewport её не отменяет. При уходе из
        // viewport освобождаем декодированный NSImage, чтобы не держать кадры в памяти.
        .task(id: isVisible) {
            guard isVisible else {
                image = nil
                return
            }
            guard image == nil else { return }
            loadError = false
            let data = await GifLoader.shared.load(
                messageId: source.messageId,
                url: source.url,
                accessToken: accessToken
            )
            guard let data else {
                loadError = true
                return
            }
            // Decode off-main. Large GIFs (>~40MB decoded) get static first frame to
            // avoid holding all frames in memory. Small GIFs keep animated NSImage.
            let estimatedBytes = GifDecode.estimatedDecodedBytes(data: data)
            let maxPixel = 960
            let box: SendableImage? = await Task.detached(priority: .utility) {
                autoreleasepool {
                    if estimatedBytes > 40 * 1024 * 1024 {
                        return GifDecode.firstFrameImage(data: data, maxPixel: maxPixel).map { SendableImage(image: $0) }
                    }
                    // Small GIF: keep animated playback (AppKit decodes frames).
                    return NSImage(data: data).map { SendableImage(image: $0) }
                }
            }.value
            guard let decoded = box?.image else {
                loadError = true
                return
            }
            if let pixel = ImageDimensionProbe.size(fromPartial: data) ?? MediaLayout.pixelSize(of: decoded),
               pixel.width > 0, pixel.height > 0 {
                ImageDimensions.shared.store(pixel, forKey: source.url.absoluteString, kind: "gif")
                if viewportVisibility.shouldDeferMediaResize(for: rowID) {
                    pendingPixelSize = pixel
#if DEBUG
                    if ReactionDiagnosticsLogger.shared.isEnabled {
                        ReactionDiagnosticsLogger.shared.log(
                            stage: "scroll_anchor",
                            messageId: String(rowID.suffix(6)),
                            spaceId: nil,
                            createdTime: nil,
                            loadedVia: "GifView",
                            fields: [
                                "event": "defer_media_size",
                                "reason": "intersects_viewport",
                                "kind": "gif",
                                "pixelWidth": Int(pixel.width.rounded()),
                                "pixelHeight": Int(pixel.height.rounded())
                            ]
                        )
                    }
#endif
                } else {
                    resolvedPixelSize = pixel
                    pendingPixelSize = nil
                }
#if DEBUG
                MediaLayout.logSlotOnce(
                    key: source.url.absoluteString,
                    pixel: pixel,
                    slot: Self.slotSize(forPixelSize: pixel)
                )
#endif
            }
            image = decoded
        }
    }

    /// Slot size used for layout in points: decoded first-frame pixels, else a
    /// cached measurement, else the API size, else the 4:3 fallback.
    private var displaySize: CGSize {
        if let pixel = resolvedPixelSize { return Self.slotSize(forPixelSize: pixel) }
        if let cached = ImageDimensions.shared.cachedSize(forKey: source.url.absoluteString) {
            return Self.slotSize(forPixelSize: cached)
        }
        if let width = source.width, let height = source.height, width > 0, height > 0 {
            return Self.slotSize(forPixelSize: CGSize(width: width, height: height))
        }
        return MediaLayout.isUnifiedEnabled ? MediaLayout.fallbackSize : CGSize(width: 320, height: 240)
    }

    private static func slotSize(forPixelSize pixel: CGSize) -> CGSize {
        if MediaLayout.isUnifiedEnabled {
            return MediaLayout.displaySize(forPixelSize: pixel)
        }
        // Старый контур — для сравнения через mediaUnifiedSizing.
        let scale = min(320 / pixel.width, 240 / pixel.height, 1)
        return CGSize(width: pixel.width * scale, height: pixel.height * scale)
    }

    private func flushPendingPixelSizeIfAllowed() {
        guard let pending = pendingPixelSize else { return }
        guard !viewportVisibility.shouldDeferMediaResize(for: rowID) else { return }
        resolvedPixelSize = pending
        pendingPixelSize = nil
#if DEBUG
        if ReactionDiagnosticsLogger.shared.isEnabled {
            ReactionDiagnosticsLogger.shared.log(
                stage: "scroll_anchor",
                messageId: String(rowID.suffix(6)),
                spaceId: nil,
                createdTime: nil,
                loadedVia: "GifView",
                fields: [
                    "event": "apply_deferred_media_size",
                    "kind": "gif",
                    "pixelWidth": Int(pending.width.rounded()),
                    "pixelHeight": Int(pending.height.rounded())
                ]
            )
        }
#endif
    }

    private var loadingView: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color.gray.opacity(0.15))
            .overlay {
                ProgressView()
                    .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var errorView: some View {
        VStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.red.opacity(0.1))
                .overlay {
                    Text("GIF недоступен")
                        .font(.caption2)
                        .foregroundColor(.red)
                }
            Button("Открыть ссылку") {
                onOpenLink()
            }
            .font(.caption2)
            .buttonStyle(.borderless)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
