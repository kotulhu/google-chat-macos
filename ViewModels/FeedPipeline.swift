import Foundation
import CoreGraphics

/// Stable ID preserves SwiftUI state. Identity preserves unchanged bubble bodies.
final class FeedRow: Identifiable, Sendable {
    let message: Message
    let quote: Message?
    var id: String { message.id }

    init(_ message: Message, quote: Message?) {
        self.message = message
        self.quote = quote
    }
}

struct FeedDiff {
    var inserted: [String] = []
    var updated: [String] = []
    var removed: [String] = []
    var orderChanged = false
}

struct FeedSnapshot {
    var geometry = FeedGeometry()
    var rows: [FeedRow] = [] // oldest first
    var replies: [String: [FeedRow]] = [:]
    var byID: [String: FeedRow] = [:]
    var orderRevision: UInt64 = 0
}

/// Main-actor owned. Batch multiple writes (such as author resolution) until
/// the next read, keeping the snapshot synchronous with the reading boundary.
final class FeedPipeline {
    private var dirty = true
    private var spaceID: String?
    private var snapshot = FeedSnapshot()
    private(set) var diff = FeedDiff()

    func invalidate() { dirty = true }

    func ingest(space: String?, messages: [Message], fetched: [String: [Message]]) -> FeedSnapshot {
        guard dirty || space != spaceID else { return snapshot }
        let previous = spaceID == space ? snapshot : FeedSnapshot()
        var next = FeedSnapshot(geometry: previous.geometry)
        var changes = FeedDiff()
        var sources = [String: Message]()
        var roots = Set<String>()
        var main = [Message]()
        for message in messages where sources[message.id] == nil {
            sources[message.id] = message
            main.append(message)
            if !message.isThreadReply, let name = message.threadName, !name.isEmpty {
                roots.insert(name)
            }
        }
        // Prefer the main feed over older copies from explicit thread requests.
        for replies in fetched.values {
            for reply in replies where sources[reply.id] == nil { sources[reply.id] = reply }
        }
        func row(_ message: Message) -> FeedRow {
            let quote = message.quotedMessage.flatMap { sources[$0.messageId] }
            if let old = previous.byID[message.id] {
                if old.message == message && old.quote?.text == quote?.text &&
                    old.quote?.authorName == quote?.authorName { return old }
                changes.updated.append(message.id)
            } else {
                changes.inserted.append(message.id)
            }
            return FeedRow(message, quote: quote)
        }
        for message in main.reversed() {
            let item = row(message)
            next.byID[item.id] = item
            if message.isThreadReply, let name = message.threadName, !name.isEmpty {
                next.replies[name, default: []].append(item)
                if roots.contains(name) { continue }
            }
            next.rows.append(item)
        }
        for (name, replies) in fetched {
            for reply in replies where next.byID[reply.id] == nil {
                let item = row(reply)
                next.byID[item.id] = item
                next.replies[name, default: []].append(item)
            }
        }
        for name in Array(next.replies.keys) {
            next.replies[name]?.sort { $0.message.timestamp < $1.message.timestamp }
        }
        changes.removed = previous.byID.keys.filter { next.byID[$0] == nil }
        changes.orderChanged = spaceID != space || !previous.rows.elementsEqual(next.rows, by: { $0.id == $1.id })
        next.orderRevision = snapshot.orderRevision &+ (changes.orderChanged ? 1 : 0)
        if changes.orderChanged || !changes.inserted.isEmpty || !changes.removed.isEmpty {
            next.geometry.reconcile(order: next.rows.map(\.id), ids: Set(next.byID.keys))
        }
        diff = changes
        spaceID = space
        snapshot = next
        dirty = false
        #if DEBUG
        if ReactionDiagnosticsLogger.shared.isEnabled {
            ReactionDiagnosticsLogger.shared.log(stage: "feed_pipeline", messageId: nil,
                spaceId: space, createdTime: nil, loadedVia: "live", fields: [
                    "inserted": changes.inserted.count, "updated": changes.updated.count,
                    "removed": changes.removed.count, "rowCount": next.rows.count,
                    "orderChanged": changes.orderChanged
                ])
        }
        #endif
        return snapshot
    }
}

/// Per-space layout, independent of the lifetime of LazyVStack children.
/// A root's height already includes its expanded replies. Never add them twice.
final class FeedGeometry {
    enum Correction: Equatable {
        case none
        case bottom
        case shift(CGFloat)
        case reveal(String)
    }

    private struct Anchor {
        let id: String
        let offset: CGFloat
    }

    static let spacing: CGFloat = 8
    private var order: [String] = []
    private var roots = Set<String>()
    private var ids = Set<String>()
    private(set) var heights: [String: CGFloat] = [:]
    private var previous: [String: CGRect] = [:]
    private var content = CGRect.zero
    private var viewport = CGRect.zero
    private var candidates: [Anchor] = []
    private var pending: Anchor?
    private var sought = false
    private var reordered = false
    private var following = false
    private(set) var pinned = false
    var anchorID: String? { pending?.id ?? candidates.first?.id }

    func reconcile(order: [String], ids: Set<String>) {
        reordered = reordered || order != self.order
        self.order = order
        roots = Set(order)
        self.ids = ids
        heights = heights.filter { ids.contains($0.key) }
    }

    /// Use a measured neighbour to reconstruct the missing row's coordinate.
    /// If part of the interval has never been measured, seek by ID instead
    /// of inventing heights for images or expanded threads.
    private func reconstructedY(for id: String, frames: [String: CGRect]) -> CGFloat? {
        guard let index = order.firstIndex(of: id) else { return nil }
        var distance: CGFloat = 0
        for key in order[..<index].reversed() {
            guard let h = heights[key] else { break }
            distance += h + Self.spacing
            if let frame = frames[key] { return frame.minY + distance }
        }
        distance = 0
        for key in order[index...] {
            if let frame = frames[key] { return frame.minY - distance }
            guard let h = heights[key] else { break }
            distance += h + Self.spacing
        }
        return nil
    }

    func releaseAnchor() {
        pending = nil
        sought = false
        candidates = []
        following = false
        pinned = false
        previous = [:]
        content = .zero
    }

    func update(frames: [String: CGRect], viewport vp: CGRect, content rect: CGRect,
                scrolling: Bool, slack: CGFloat) -> Correction {
        guard vp.height > 1, rect.height > 0, !frames.isEmpty else { return .none }
        let resized = abs(vp.width - viewport.width) > 0.5
        if resized { heights.removeAll(keepingCapacity: true) }
        var changed = reordered || resized || abs(content.height - rect.height) > 0.5
            || abs(viewport.height - vp.height) > 0.5
        for (id, frame) in frames where ids.contains(id) && frame.height > 0 {
            if let old = previous[id],
               abs(old.height - frame.height) > 0.5 ||
               abs((frame.minY - rect.minY) - (old.minY - content.minY)) > 0.5 {
                changed = true
            }
            heights[id] = frame.height
        }
        let wasPinned = pinned
        let initial = content == .zero
        let structureChanged = reordered
        reordered = false
        content = rect
        viewport = vp
        previous = frames
        let distance = rect.maxY - vp.maxY
        pinned = distance <= slack

        if scrolling || initial {
            pending = nil
            following = false
        } else if (changed && wasPinned) || following {
            pending = nil
            pinned = true
            following = distance > 0.5
            if following { return .bottom }
        } else if changed || pending != nil {
            // Use the actual residual on screen, not a sum of height changes.
            // SwiftUI may already have compensated some or all of the drift.
            let saved = pending.flatMap { ids.contains($0.id) ? $0 : nil }
            let target = saved ?? candidates.first { ids.contains($0.id) && frames[$0.id] != nil }
            if let target, let frame = frames[target.id] {
                let delta = frame.minY - vp.minY - target.offset
                let bounded = min(max(0, distance), max(min(0, rect.minY - vp.minY), delta))
                if abs(bounded) > 0.5 {
                    pending = target
                    pinned = false
                    return .shift(bounded)
                }
            } else if (structureChanged || saved != nil),
                      let lost = candidates.first(where: { roots.contains($0.id) }) {
                // A large prepend can push the old anchor out of the lazy stack.
                pending = lost
                pinned = false
                if !sought, let y = reconstructedY(for: lost.id, frames: frames) {
                    let delta = y - vp.minY - lost.offset
                    if abs(delta) > 0.5 && delta <= distance && delta >= rect.minY - vp.minY {
                        sought = true
                        return .shift(delta)
                    }
                }
                return .reveal(lost.id)
            }
            pending = nil
        }

        sought = false
        let visible = frames.filter { ids.contains($0.key) && $0.value.maxY > vp.minY + 1 && $0.value.minY < vp.maxY - 1 }
        candidates = visible.map { Anchor(id: $0.key, offset: $0.value.minY - vp.minY) }
            .sorted { a, b in
                // A tall root can surround several visible nested replies.
                if a.offset <= 0 && b.offset <= 0 { return a.offset > b.offset }
                return a.offset < b.offset
            }
        return .none
    }
}
