import Foundation
import ImageIO

/// A single download per attachment. Only file URLs cross the cache boundary.
actor AttachmentStore {
    static let shared = AttachmentStore()
    private var pending: [String: Task<URL, Error>] = [:]
    private let directory: URL

    init(base: URL = CachePaths.baseDirectory) {
        directory = base.appendingPathComponent("Attachments", isDirectory: true)
    }

    func file(_ attachment: Attachment, token: String, previewOnly: Bool = false) async throws -> URL {
        let key = previewOnly ? "preview|\(attachment.id)" : attachment.id
        if let task = pending[key] { return try await task.value }
        let fm = FileManager.default
        let url = directory.appendingPathComponent(CachePaths.fileName(forKey: key))
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = directory.deletingLastPathComponent().appendingPathComponent("OriginalMedia").appendingPathComponent(url.lastPathComponent)
        if !fm.fileExists(atPath: url.path), fm.fileExists(atPath: legacy.path) {
            try? fm.moveItem(at: legacy, to: url)
        }
        if fm.fileExists(atPath: url.path) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return url
        }
        let task = Task {
            let temp = try await AttachmentSource(attachment: attachment).download(token: token, previewOnly: previewOnly)
            defer { try? fm.removeItem(at: temp) }
            try fm.moveItem(at: temp, to: url)
            ImagePipeline.enforceDiskLimit(directory: directory, maxBytes: 1024 * 1024 * 1024, keeping: url)
            return url
        }
        pending[key] = task
        defer { pending[key] = nil }
        return try await task.value
    }
}

struct AttachmentSource {
    let attachment: Attachment

    static func authorize(_ request: inout URLRequest, token: String) {
        guard let url = request.url, url.scheme == "https", let host = url.host,
              host == "chat.google.com" || host.hasSuffix(".googleapis.com") || host.hasSuffix(".googleusercontent.com"),
              !token.isEmpty else { return }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    func download(token: String, previewOnly: Bool) async throws -> URL {
        var failure: Error = URLError(.badURL)
        for candidate in imageCandidates(previewOnly: previewOnly) {
            var request = URLRequest(url: candidate.url)
            if candidate.authorization == .bearer {
                Self.authorize(&request, token: token)
                guard request.value(forHTTPHeaderField: "Authorization") != nil else { continue }
            }
            do { return try await download(request, token: token, resolve: true) }
            catch { failure = error }
        }
        throw failure
    }

    private func download(_ request: URLRequest, token: String, resolve: Bool) async throws -> URL {
        let (file, response) = try await URLSession.shared.download(for: request)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: file) } }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              response.mimeType != "text/html" || attachment.mimeType == "text/html" else { throw URLError(.badServerResponse) }
        if attachment.isImage, CGImageSourceCreateWithURL(file as CFURL, nil) == nil {
            guard resolve, let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 65536
            else { throw URLError(.cannotDecodeContentData) }
            let data = try Data(contentsOf: file)
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let text = (json?["url"] ?? json?["downloadUrl"] ?? json?["download_url"]) as? String
                ?? String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: text), url.scheme == "https" else { throw URLError(.badURL) }
            var next = URLRequest(url: url)
            Self.authorize(&next, token: token)
            return try await download(next, token: token, resolve: false)
        }
        keep = true
        return file
    }

    /// Builds the list of candidate URLs (resource name, upload token, thumbnail,
    /// download URL — each with and without bearer auth) used to fetch the image.
    /// Shared by the full download and by the cheap dimension probe.
    func imageCandidates(previewOnly: Bool = false) -> [ImageLoadCandidate] {
        var candidates: [ImageLoadCandidate] = []
        if !previewOnly {
            if let resourceName = attachment.resourceName,
               let mediaURL = mediaURL(forResourceName: resourceName) {
                candidates.append(ImageLoadCandidate(url: mediaURL, authorization: .bearer))
            }
            if let uploadToken = attachment.uploadToken,
               let mediaURL = mediaURL(forResourceName: uploadToken) {
                candidates.append(ImageLoadCandidate(url: mediaURL, authorization: .bearer))
            }
            if let uploadToken = attachment.uploadToken,
               let downloadURL = attachmentURL(forToken: uploadToken, urlType: "DOWNLOAD_URL") {
                candidates.append(ImageLoadCandidate(url: downloadURL, authorization: .none))
                candidates.append(ImageLoadCandidate(url: downloadURL, authorization: .bearer))
            }
            if let downloadURL = attachment.url {
                candidates.append(ImageLoadCandidate(url: downloadURL, authorization: .none))
                candidates.append(ImageLoadCandidate(url: downloadURL, authorization: .bearer))
            }
            return deduplicated(candidates)
        }
        if let uploadToken = attachment.uploadToken,
           let thumbnailURL = attachmentURL(forToken: uploadToken, urlType: "THUMBNAIL_URL") {
            candidates.append(ImageLoadCandidate(url: thumbnailURL, authorization: .none))
            candidates.append(ImageLoadCandidate(url: thumbnailURL, authorization: .bearer))
        }
        if let thumbnailURL = attachment.thumbnailURL {
            candidates.append(ImageLoadCandidate(url: thumbnailURL, authorization: .none))
            candidates.append(ImageLoadCandidate(url: thumbnailURL, authorization: .bearer))
        }
        return deduplicated(candidates)
    }

    struct ImageLoadCandidate {
        let url: URL
        let authorization: AuthorizationMode
    }

    enum AuthorizationMode: String {
        case none
        case bearer
    }

    /// Removes candidate entries that appear more than once (same auth + URL).
    private func deduplicated(_ candidates: [ImageLoadCandidate]) -> [ImageLoadCandidate] {
        var seen = Set<String>()
        var result: [ImageLoadCandidate] = []
        for candidate in candidates {
            let key = "\(candidate.authorization.rawValue)|\(candidate.url.absoluteString)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(candidate)
        }
        return result
    }

    /// Builds a `chat.googleapis.com/v1/media/*` download URL for a resource name.
    private func mediaURL(forResourceName resourceName: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "chat.googleapis.com"
        components.path = "/v1/media/" + resourceName
        components.queryItems = [URLQueryItem(name: "alt", value: "media")]
        return components.url
    }

    /// Builds a `chat.google.com/api/get_attachment_url` URL for an attachment token.
    private func attachmentURL(forToken token: String, urlType: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "chat.google.com"
        components.path = "/api/get_attachment_url"
        components.queryItems = [
            URLQueryItem(name: "url_type", value: urlType),
            URLQueryItem(name: "content_type", value: attachment.mimeType),
            URLQueryItem(name: "attachment_token", value: token),
            URLQueryItem(name: "auto", value: "true")
        ]
        return components.url
    }

}
