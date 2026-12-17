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

    /// Loads the preview image from cache or its thumbnail (or full) URL,
    /// decoding off the main thread.
    private func loadImage() async {
        guard let loadURL = attachment.thumbnailURL ?? attachment.url else {
            print("No URL to load")
            return
        }
        let cacheKey = attachment.resourceName ?? loadURL.absoluteString
        let data: Data
        if let cached = AttachmentCache.shared.get(forKey: cacheKey) {
            data = cached
        } else {
            do {
                let (fetched, _) = try await URLSession.shared.data(from: loadURL)
                data = fetched
                AttachmentCache.shared.set(data, forKey: cacheKey)
                await archiveMedia(data)
            } catch {
                print("Failed to load image: \(error)")
                return
            }
        }
        let box = await Task.detached(priority: .utility) {
            NSImage(data: data).map { SendableAttachmentImage(image: $0) }
        }.value
        if let image = box?.image {
            decodedImage = image
        }
    }

    /// Presents a save panel and writes the downloaded file to disk, also
    /// capturing the bytes into the local archive for future HTML exports.
    private func downloadFile(_ url: URL) {
        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = attachment.name
        savePanel.begin { response in
            if response == .OK, let saveURL = savePanel.url {
                Task {
                    do {
                        let (data, _) = try await URLSession.shared.data(from: url)
                        try data.write(to: saveURL)
                        await self.archiveMedia(data)
                    } catch {
                        print("Failed to save: \(error)")
                    }
                }
            }
        }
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
