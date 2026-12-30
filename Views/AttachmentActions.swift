import SwiftUI

@MainActor
final class AttachmentSavePanel: NSObject, NSOpenSavePanelDelegate {
    private var requested = ""
    private var suggested = ""

    static func save(name: String, load: @escaping () async throws -> Data) {
        let panel = NSSavePanel()
        let delegate = AttachmentSavePanel()
        let filename = (name as NSString).lastPathComponent
        delegate.requested = ["", ".", "..", "/"].contains(filename) ? "Attachment" : filename
        panel.delegate = delegate
        panel.nameFieldStringValue = delegate.requested
        delegate.suggest(in: panel.directoryURL, panel: panel)
        panel.begin { [delegate] result in
            defer { panel.delegate = nil }
            guard result == .OK, let destination = panel.url else { return }
            _ = delegate // NSSavePanel holds its delegate weakly.
            Task {
                do {
                    let data = try await load()
                    _ = try await Task.detached(priority: .userInitiated) {
                        try AttachmentFile.write(data, to: destination)
                    }.value
                } catch {
                    NSApp.presentError(error)
                }
            }
        }
    }

    private func suggest(in directory: URL?, panel: NSSavePanel) {
        guard let directory else { return }
        let current = panel.nameFieldStringValue
        if current != suggested && !current.isEmpty { requested = current }
        suggested = AttachmentFile.available(directory.appendingPathComponent(requested, isDirectory: false)).lastPathComponent
        panel.nameFieldStringValue = suggested
    }

    func panel(_ sender: Any, didChangeToDirectoryURL url: URL?) {
        if let panel = sender as? NSSavePanel { suggest(in: url, panel: panel) }
    }

    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed okFlag: Bool) -> String? {
        guard okFlag, let directory = (sender as? NSSavePanel)?.directoryURL else { return filename }
        return AttachmentFile.available(directory.appendingPathComponent(filename, isDirectory: false)).lastPathComponent
    }
}

/// Keep each viewer alive independently of the lazy chat row that opened it.
@MainActor
private final class PictureWindows: NSObject, NSWindowDelegate {
    static let shared = PictureWindows()
    private var windows = Set<NSWindow>()

    func show(_ picture: AttachmentPicture) {
        let window = NSWindow(contentViewController: NSHostingController(rootView: picture))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = picture.name
        window.styleMask.insert(.resizable)
        window.setContentSize(NSSize(width: 820, height: 600))
        window.center()
        windows.insert(window)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow { windows.remove(window) }
    }
}

struct AttachmentMagnifier: View {
    let name: String
    let preview: NSImage
    let load: () async throws -> Data

    var body: some View {
        Button {
            PictureWindows.shared.show(AttachmentPicture(name: name, preview: preview, load: load))
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.65), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(L.str("image.open"))
        .accessibilityLabel(L.str("image.open"))
        .padding(6)
    }
}

private struct AttachmentPicture: View {
    let name: String
    let preview: NSImage
    let load: () async throws -> Data
    @State private var original: NSImage?
    @State private var bytes: Data?
    @State private var failed = false
    @State private var zoom: CGFloat = 1

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if failed { Text(L.str("image.previewOnly")).font(.caption) }
                else if original == nil { ProgressView().controlSize(.small) }
                Spacer()
                Button { zoom = max(1, zoom / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(zoom <= 1)
                Button(L.str("image.fit")) { zoom = 1 }
                Button { zoom = min(8, zoom * 1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                    .disabled(zoom >= 8)
                Spacer()
                Button(L.str("download")) {
                    if let bytes { AttachmentSavePanel.save(name: name) { bytes } }
                }.disabled(bytes == nil)
            }
            .padding(10)
            Divider()
            GeometryReader { area in
                let picture = original ?? preview
                let size = picture.size
                let scale = min(area.size.width / max(1, size.width), area.size.height / max(1, size.height)) * zoom
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: picture)
                        .resizable()
                        .frame(width: size.width * scale, height: size.height * scale)
                        .frame(minWidth: area.size.width, minHeight: area.size.height)
                }
                .defaultScrollAnchor(.center)
            }
        }
        .frame(minWidth: 460, minHeight: 300)
        .task {
            do {
                let data = try await load()
                guard let image = NSImage(data: data) else { throw URLError(.cannotDecodeContentData) }
                original = image
                bytes = data
            } catch { failed = true }
        }
    }
}
