import SwiftUI

private struct SendableAttachmentImage: @unchecked Sendable {
    let image: NSImage
}

/// A compact attachment card: an inline image preview with lazy loading,
/// or a file row with icon, name, size and a download button.
struct AttachmentView: View {
    let attachment: Attachment
    @State private var decodedImage: NSImage?
    @State private var downloadProgress: Double?

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()
    
    var body: some View {
        Group {
            if attachment.isImage {
                if let decodedImage {
                    Image(nsImage: decodedImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 200)
                        .cornerRadius(8)
                        .overlay(alignment: .topTrailing) {
                            AttachmentMagnifier(name: attachment.name, preview: decodedImage) {
                                guard let url = attachment.url ?? attachment.thumbnailURL else { throw URLError(.badURL) }
                                return try await fetchFile(url)
                            }
                        }
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.gray.opacity(0.2))
                        .frame(height: 150)
                        .overlay {
                            ProgressView()
                                .controlSize(.small)
                        }
                        .task {
                            await loadImage()
                        }
                }
            } else {
                HStack {
                    Image(systemName: "doc")
                        .font(.title2)
                    VStack(alignment: .leading) {
                        Text(attachment.name)
                            .font(.caption)
                        if attachment.size > 0 {
                            Text(formatBytes(attachment.size))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    Button(L.str("download")) {
                        if let url = attachment.url {
                            downloadFile(url)
                        }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                .padding(8)
                .background(Color.gray.opacity(0.1))
                .cornerRadius(8)
            }
        }
    }

    /// Loads the preview image via unified ImagePipeline (ImageIO thumbnail, decoded
    /// off-main, pixel-cost memory cache). Original bytes stored on disk for reuse.
    private func loadImage() async {
        guard let loadURL = attachment.thumbnailURL ?? attachment.url else {
            return
        }
        let cacheKey = attachment.resourceName ?? loadURL.absoluteString
        let maxPixel = 960
        if let preview = await ImagePipeline.shared.thumbnail(for: cacheKey, maxPixelSize: maxPixel) {
            decodedImage = preview.image
            return
        }
        do {
            let (fetched, _) = try await URLSession.shared.data(from: loadURL)
            if Task.isCancelled { return }
            await archiveMedia(fetched)
            if let preview = await ImagePipeline.shared.thumbnail(for: cacheKey, maxPixelSize: maxPixel, originalData: fetched) {
                decodedImage = preview.image
            }
        } catch {
            if !Task.isCancelled {
                print("Failed to load image: \(error)")
            }
        }
    }

    /// Presents a save panel and writes the downloaded file to disk, also
    /// capturing the bytes into the local archive for future HTML exports.
    private func downloadFile(_ url: URL) {
        AttachmentSavePanel.save(name: attachment.name) { try await fetchFile(url) }
    }

    private func fetchFile(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { throw URLError(.badServerResponse) }
        await archiveMedia(data)
        return data
    }

    /// Stores attachment bytes (deduplicated by attachment id) into the local
    /// archive; skipped for empty payloads.
    private func archiveMedia(_ data: Data) async {
        _ = await ArchiveStore.shared.storeMedia(
            data: data,
            attachmentId: attachment.id,
            mimeType: attachment.mimeType,
            originalName: attachment.name
        )
    }

    /// Formats a byte count using the system file-size formatter.
    private func formatBytes(_ bytes: Int64) -> String {
        Self.byteFormatter.string(fromByteCount: bytes)
    }
}
