import Foundation

enum AttachmentFile {
    /// Preserve the extension and continue an existing " (n)" sequence.
    static func available(_ url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let folder = url.deletingLastPathComponent()
        let ext = url.pathExtension
        var stem = url.deletingPathExtension().lastPathComponent
        var number = 1
        if let suffix = stem.range(of: #" \([0-9]{1,9}\)$"#, options: .regularExpression),
           let previous = Int(stem[suffix].dropFirst(2).dropLast()) {
            stem.removeSubrange(suffix)
            number = previous + 1
        }
        while true {
            let name = "\(stem) (\(number))" + (ext.isEmpty ? "" : "." + ext)
            let candidate = folder.appendingPathComponent(name, isDirectory: false)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            number += 1
        }
    }

    @discardableResult
    static func write(_ data: Data, to url: URL) throws -> URL {
        var candidate = available(url)
        while true {
            do {
                try data.write(to: candidate, options: .withoutOverwriting)
                return candidate
            } catch CocoaError.fileWriteFileExists {
                // Another download may have claimed the same name after the panel closed.
                let next = available(candidate)
                guard next != candidate else { throw CocoaError(.fileWriteFileExists) }
                candidate = next
            }
        }
    }
}
