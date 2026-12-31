import Foundation
import CoreGraphics

/// Single main chat window. Correlation keys are randomized by Swift per process.
@MainActor
final class FeedDiagnostics {
    static let shared = FeedDiagnostics()
    nonisolated static let key = "feedMotionDiagnosticsV1"
    nonisolated static let directory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/GogolChat", isDirectory: true)
    private let output: MotionLogWriter
    private let session = UUID().uuidString
    private var sequence = 0
    private var space = ""
    private(set) var enabled: Bool
    private var recent: [(TimeInterval, String, Int)] = []
    private var phase = "idle"
    private var timer: DispatchWorkItem?
    private var episode = 0
    private var active = false
    private var target: String?
    private var expected: CGFloat = 0
    private var residual: CGFloat?
    private var peak: CGFloat = 0
    private var start: TimeInterval = 0
    private var awaitingLayout = false
    private var previous: (id: String?, offset: CGFloat?, distance: CGFloat, height: CGFloat, width: CGFloat)?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(directory: URL = FeedDiagnostics.directory, enabled: Bool? = nil) {
        output = MotionLogWriter(directory)
        self.enabled = enabled ?? (UserDefaults.standard.object(forKey: Self.key) as? Bool ?? true)
        record("start")
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        if enabled { finish("disabled"); record("stop") }
        enabled.toggle()
        UserDefaults.standard.set(enabled, forKey: Self.key)
        previous = nil
        recent.removeAll()
        if enabled { record("start") }
    }

    func select(_ id: String?) {
        finish("switch")
        space = id.map { String($0.hashValue, radix: 16) } ?? ""
        previous = nil
        recent.removeAll()
        phase = "idle"
        record("space")
    }

    func source(_ kind: String, row: String? = nil, changed: Bool = true, count: Int = 0) {
        guard enabled else { return }
        var info: [String: Any] = ["kind": kind, "changed": changed, "count": count]
        if let row { info["row"] = String(row.hashValue, radix: 16) }
        if changed {
            recent.removeAll { now - $0.0 > 0.8 }
            recent.append((now, kind, sequence + 1))
            if recent.count > 24 { recent.removeFirst() }
        }
        record("source", info)
    }

    func motion(_ value: String) {
        guard enabled, value != phase else { return }
        phase = value
        if value == "userScrolling" || value == "inertial" {
            finish("gesture")
        }
        record("phase", ["value": value])
    }

    func jump() {
        finish("jump")
        previous = nil
        record("jump")
    }

    func mark() { record("mark") }

    func layout(frames: [String: CGRect], viewport: CGRect, content: CGRect,
                anchor: String?, pinned: Bool, moving: Bool, action: String, requested: CGFloat,
                previousFrames: [String: CGRect] = [:]) {
        guard enabled else { return }
        let distance = max(0, content.maxY - viewport.maxY)
        let offset = anchor.flatMap { frames[$0].map { $0.minY - viewport.minY } }
        let old = previous
        previous = pinned ? (nil, nil, distance, content.height, viewport.width) :
            (offset == nil ? nil : (anchor, offset, distance, content.height, viewport.width))
        if moving {
            finish("moving")
            return
        }
        // A lazy-stack seek can temporarily drop the anchor. Keep measuring
        // the original target until this episode ends or the user intervenes.
        guard let old = old ?? (active ? (target, expected, distance, content.height, viewport.width) : nil) else { return }
        let current = old.id.flatMap { frames[$0].map { $0.minY - viewport.minY } }
        let drift = old.id == nil ? distance - old.distance : (current ?? 0) - (old.offset ?? 0)
        let missing = old.id != nil && current == nil
        guard active || action != "none" || missing || abs(drift) > 0.5 ||
                abs(content.height - old.height) > 0.5 || abs(viewport.width - old.width) > 0.5 else { return }

        if !active {
            active = true
            episode += 1
            start = now
            peak = 0
            target = old.id
            expected = old.id == nil ? 0 : old.offset ?? 0
        }
        awaitingLayout = false
        residual = target == nil ? distance : target.flatMap { frames[$0].map { $0.minY - viewport.minY - expected } }
        if let residual { peak = max(peak, abs(residual)) }
        let signals = recent.filter { now - $0.0 <= 0.8 }
        var data: [String: Any] = [
            "action": action, "requested": requested, "heightDelta": content.height - old.height,
            "widthDelta": viewport.width - old.width, "distance": distance, "expected": expected,
            "anchor": target.map { String($0.hashValue, radix: 16) } ?? "bottom",
            "sources": signals.map { $0.2 }, "phase": phase
        ]
        var resized: [String: CGFloat] = [:]
        for (id, frame) in frames {
            if let before = previousFrames[id], abs(before.height - frame.height) > 0.5 {
                resized[String(id.hashValue, radix: 16)] = frame.height - before.height
                if resized.count == 12 { break }
            }
        }
        if !resized.isEmpty { data["resized"] = resized }
        if let residual { data["drift"] = residual }
        record("layout", data)
        timer?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.finish("quiet") }
        timer = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: task)
    }

    func applied(_ delta: CGFloat?, proxy: Bool) {
        guard active else { return }
        awaitingLayout = proxy || abs(delta ?? 0) > 0.5
        var data: [String: Any] = ["proxy": proxy]
        if let delta { data["actual"] = delta }
        record("apply", data)
    }

    private func finish(_ reason: String) {
        guard active else { return }
        timer?.cancel()
        timer = nil
        var data: [String: Any] = ["reason": reason, "peak": peak,
            "elapsedMs": Int((now - start) * 1000), "awaitingLayout": awaitingLayout]
        if let residual, !awaitingLayout { data["residual"] = residual }
        record("end", data)
        active = false
        target = nil
    }

    private func record(_ event: String, _ fields: [String: Any] = [:]) {
        guard enabled else { return }
        sequence += 1
        var data = fields
        data["event"] = event
        data["session"] = session
        data["seq"] = sequence
        data["space"] = space
        data["ts"] = Date().timeIntervalSince1970
        data["uptime"] = now
        if active { data["episode"] = episode }
        output.append(data)
    }
}

/// Only numeric measurements, flags and diagnostic labels reach the serial writer.
private final class MotionLogWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "GoogleChat.feed.motion", qos: .utility)
    private let file: URL
    private var handle: FileHandle?
    private var bytes: UInt64 = 0
    init(_ directory: URL) { file = directory.appendingPathComponent("feed-motion.jsonl") }

    func append(_ record: [String: Any]) {
        queue.async { [self] in
            do {
                var line = try JSONSerialization.data(withJSONObject: record)
                line.append(10)
                let fm = FileManager.default
                if handle == nil {
                    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil) }
                    let opened = try FileHandle(forWritingTo: file)
                    bytes = try opened.seekToEnd()
                    handle = opened
                }
                if bytes >= 5 * 1024 * 1024 {
                    try handle?.close()
                    handle = nil
                    let backup = file.appendingPathExtension("1")
                    if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
                    try fm.moveItem(at: file, to: backup)
                    fm.createFile(atPath: file.path, contents: nil)
                    handle = try FileHandle(forWritingTo: file)
                    bytes = 0
                }
                try handle?.write(contentsOf: line)
                bytes += UInt64(line.count)
            } catch {
                handle = nil
                NSLog("Feed diagnostics write failed: %@", error.localizedDescription)
            }
        }
    }
}
