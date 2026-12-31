import Foundation
import CryptoKit


/// Disk-only JSON cache for the message lists of each space.
class MessageCache {
    static let shared = MessageCache()
    private let diskDirectory: URL
    private struct Snapshot: Decodable {
        var rows: [Message] = []
        init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            while !values.isAtEnd && rows.count < FeedWindow.limit {
                rows.append(try values.decode(Message.self))
            }
        }
    }
    /// Serialises encodes/writes so a slow poll snapshot cannot land after a
    /// newer one for the same space. Encoding happens on this queue, never on
    /// the main thread.
    private let writeQueue = DispatchQueue(label: "GogolChat.MessageCache.write", qos: .utility)
    
    private init() {
        diskDirectory = CachePaths.baseDirectory.appendingPathComponent("Messages", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }
    
    /// Loads and decodes the cached messages of a space off the main thread.
    func getAsync(spaceId: String) async -> [Message]? {
        let fileURL = diskURL(forKey: spaceId)
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else {
                return nil
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(Snapshot.self, from: data).rows
        }.value
    }
    
    /// Encodes and stores the messages of a space off the main thread.
    ///
    /// The encode + atomic write of a full message list used to run on the
    /// MainActor inside every poll. It now runs on a private serial queue; the
    /// optional completion reports back on the same queue (callers only use it
    /// for perf beacons).
    func set(_ messages: [Message], forSpaceId spaceId: String, completion: (() -> Void)? = nil) {
        let messages = FeedWindow.latest(messages)
        writeQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(messages) {
                try? data.write(to: self.diskURL(forKey: spaceId), options: [.atomic])
            }
            completion?()
        }
    }
    
    /// Deletes every cached message file.
    func removeAll() {
        try? FileManager.default.removeItem(at: diskDirectory)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }
    
    /// Resolves the on-disk JSON file for a space.
    private func diskURL(forKey key: String) -> URL {
        diskDirectory.appendingPathComponent(CachePaths.fileName(forKey: key, extension: "json"))
    }
}

/// Shared location + hashed file-name helpers for the attachment and message
/// caches.
enum CachePaths {
    static let baseDirectory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("GoogleChat", isDirectory: true)
    }()
    
    static func fileName(forKey key: String, extension fileExtension: String = "bin") -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex).\(fileExtension)"
    }
}
