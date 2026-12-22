import Foundation

/// Shadow feed-diff pipeline (Step 3).
///
/// Runs in parallel with the current feed path: it ingests message batches,
/// compares them with the previous snapshot, computes a diff, rebuilds a flat
/// array of immutable rows with stable IDs (messageId), and logs a DEBUG
/// summary. It never mutates the live UI state.
struct FeedRow: Identifiable, Equatable {
    enum GroupPosition: String, Equatable {
        case alone
        case start
        case middle
        case end
    }

    /// Stable row identity = messageId (never content/index).
    let id: String
    let messageId: String
    let threadName: String?
    let isThreadReply: Bool
    let isFromMe: Bool
    let senderKey: String
    let timestamp: Date
    let text: String
    let lastUpdateTime: String?
    let reactionsDigest: String
    let attachmentCount: Int
    let groupPosition: GroupPosition
}

struct FeedDiff: Equatable {
    let hasChanges: Bool
    let inserted: [String]
    let updated: [String]
    let removed: [String]
    let textEdited: [String]
    let reactionsChanged: [String]
    let groupingChanged: [String]
    let rowCount: Int

    static let empty = FeedDiff(
        hasChanges: false,
        inserted: [],
        updated: [],
        removed: [],
        textEdited: [],
        reactionsChanged: [],
        groupingChanged: [],
        rowCount: 0
    )
}

struct FeedSnapshot {
    let spaceId: String
    let messagesById: [String: Message]
    let order: [String] // display order (oldest-first), stable ids
    let rows: [FeedRow]
    let fingerprint: Int
}

actor FeedPipeline {
    private var snapshotsBySpace: [String: FeedSnapshot] = [:]

    func ingest(spaceId: String, messages: [Message], source: String) {
        let previous = snapshotsBySpace[spaceId]
        let snapshot = Self.buildSnapshot(spaceId: spaceId, messages: messages)

        if let previous, previous.fingerprint == snapshot.fingerprint, previous.order == snapshot.order {
            #if DEBUG
            Self.log(spaceId: spaceId, source: source, diff: FeedDiff(
                hasChanges: false,
                inserted: [],
                updated: [],
                removed: [],
                textEdited: [],
                reactionsChanged: [],
                groupingChanged: [],
                rowCount: snapshot.rows.count
            ))
            #endif
            // No structural/content change; keep existing snapshot to avoid extra rebuild work.
            return
        }

        let diff = Self.diff(previous: previous, next: snapshot)
        if !diff.hasChanges, let previous {
            // Fingerprint/order guard missed nothing meaningful; keep previous.
            snapshotsBySpace[spaceId] = previous
            #if DEBUG
            Self.log(spaceId: spaceId, source: source, diff: diff)
            #endif
            return
        }

        snapshotsBySpace[spaceId] = snapshot
        #if DEBUG
        Self.log(spaceId: spaceId, source: source, diff: diff)
        #endif
    }

    func reset(spaceId: String? = nil) {
        if let spaceId {
            snapshotsBySpace.removeValue(forKey: spaceId)
        } else {
            snapshotsBySpace.removeAll()
        }
    }

    // MARK: - Build

    static func buildSnapshot(spaceId: String, messages: [Message]) -> FeedSnapshot {
        // Mirror visible conversation rows: replies hidden when their root is loaded.
        let loadedRootThreads = Set(messages.filter { !$0.isThreadReply }.compactMap { $0.threadName })
        let visible = messages.filter { message in
            guard message.isThreadReply, let name = message.threadName else { return true }
            return !loadedRootThreads.contains(name)
        }

        // messages are newest-first; feed renders oldest-first.
        let display = Array(visible.reversed())
        let order = display.map(\.id)
        var messagesById: [String: Message] = [:]
        messagesById.reserveCapacity(display.count)
        for message in display {
            messagesById[message.id] = message
        }

        let rows = buildRows(from: display)
        let fingerprint = makeFingerprint(messages: display, rows: rows)
        return FeedSnapshot(
            spaceId: spaceId,
            messagesById: messagesById,
            order: order,
            rows: rows,
            fingerprint: fingerprint
        )
    }

    private static func buildRows(from displayMessages: [Message]) -> [FeedRow] {
        var rows: [FeedRow] = []
        rows.reserveCapacity(displayMessages.count)

        for (index, message) in displayMessages.enumerated() {
            let previous = index > 0 ? displayMessages[index - 1] : nil
            let next = index + 1 < displayMessages.count ? displayMessages[index + 1] : nil
            let sameAsPrevious = previous.map { isSameGroup($0, message) } ?? false
            let sameAsNext = next.map { isSameGroup(message, $0) } ?? false

            let position: FeedRow.GroupPosition
            switch (sameAsPrevious, sameAsNext) {
            case (false, false): position = .alone
            case (false, true): position = .start
            case (true, true): position = .middle
            case (true, false): position = .end
            }

            rows.append(
                FeedRow(
                    id: message.id,
                    messageId: message.id,
                    threadName: message.threadName,
                    isThreadReply: message.isThreadReply,
                    isFromMe: message.isFromMe,
                    senderKey: senderKey(for: message),
                    timestamp: message.timestamp,
                    text: message.text,
                    lastUpdateTime: message.lastUpdateTime,
                    reactionsDigest: reactionsDigest(for: message.reactions),
                    attachmentCount: message.attachments.count + message.attachedGifs.count + (message.forwardedMessage?.attachments.count ?? 0),
                    groupPosition: position
                )
            )
        }
        return rows
    }

    private static func isSameGroup(_ lhs: Message, _ rhs: Message) -> Bool {
        guard senderKey(for: lhs) == senderKey(for: rhs) else { return false }
        guard lhs.isFromMe == rhs.isFromMe else { return false }
        guard (lhs.threadName ?? "") == (rhs.threadName ?? "") else { return false }
        guard lhs.isThreadReply == rhs.isThreadReply else { return false }
        let gap = abs(lhs.timestamp.timeIntervalSince(rhs.timestamp))
        return gap <= 300
    }

    private static func senderKey(for message: Message) -> String {
        if let senderId = message.senderId, !senderId.isEmpty {
            return senderId
        }
        if message.isFromMe { return "me" }
        let name = message.authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "unknown" : name
    }

    private static func reactionsDigest(for reactions: [MessageReaction]) -> String {
        guard !reactions.isEmpty else { return "" }
        return reactions.map { reaction in
            let users = reaction.userIds.joined(separator: ",")
            let mine = reaction.isMine ? "1" : "0"
            let mineName = reaction.myReactionName ?? ""
            return "\(reaction.emoji)|\(reaction.count)|\(mine)|\(mineName)|\(users)"
        }.joined(separator: ";")
    }

    private static func makeFingerprint(messages: [Message], rows: [FeedRow]) -> Int {
        var hasher = Hasher()
        hasher.combine(messages.count)
        for message in messages {
            hasher.combine(message.id)
            hasher.combine(message.text)
            hasher.combine(message.lastUpdateTime ?? "")
            hasher.combine(message.authorName)
            hasher.combine(message.isThreadReply)
            hasher.combine(message.threadName ?? "")
            hasher.combine(message.isFromMe)
            hasher.combine(message.mentionsMe)
            hasher.combine(message.timestamp.timeIntervalSinceReferenceDate.bitPattern)
            hasher.combine(reactionsDigest(for: message.reactions))
            hasher.combine(message.attachments.count)
            hasher.combine(message.attachedGifs.count)
        }
        for row in rows {
            hasher.combine(row.id)
            hasher.combine(row.groupPosition.rawValue)
        }
        return hasher.finalize()
    }

    // MARK: - Diff

    static func diff(previous: FeedSnapshot?, next: FeedSnapshot) -> FeedDiff {
        guard let previous else {
            return FeedDiff(
                hasChanges: !next.rows.isEmpty,
                inserted: next.order,
                updated: [],
                removed: [],
                textEdited: [],
                reactionsChanged: [],
                groupingChanged: [],
                rowCount: next.rows.count
            )
        }

        let previousIDs = Set(previous.order)
        let nextIDs = Set(next.order)

        let inserted = next.order.filter { !previousIDs.contains($0) }
        let removed = previous.order.filter { !nextIDs.contains($0) }

        var updated: [String] = []
        var textEdited: [String] = []
        var reactionsChanged: [String] = []
        var groupingChanged: [String] = []

        let previousRowsById = Dictionary(uniqueKeysWithValues: previous.rows.map { ($0.id, $0) })
        let nextRowsById = Dictionary(uniqueKeysWithValues: next.rows.map { ($0.id, $0) })

        for id in next.order where previousIDs.contains(id) {
            guard let oldRow = previousRowsById[id], let newRow = nextRowsById[id] else { continue }
            if oldRow != newRow {
                updated.append(id)
            }
            if oldRow.groupPosition != newRow.groupPosition {
                groupingChanged.append(id)
            }

            let oldMessage = previous.messagesById[id]
            let newMessage = next.messagesById[id]
            if let oldMessage, let newMessage {
                if oldMessage.text != newMessage.text || oldMessage.lastUpdateTime != newMessage.lastUpdateTime {
                    textEdited.append(id)
                }
                if reactionsDigest(for: oldMessage.reactions) != reactionsDigest(for: newMessage.reactions) {
                    reactionsChanged.append(id)
                }
            }
        }

        // A neighbor can change grouping when an adjacent row is inserted/removed,
        // even if the message itself did not change.
        let affectedBoundaryIds = Set(inserted + removed)
        if !affectedBoundaryIds.isEmpty {
            let changedGroupingSet = Set(groupingChanged)
            for (index, id) in next.order.enumerated() {
                if changedGroupingSet.contains(id) { continue }
                guard let oldRow = previousRowsById[id], let newRow = nextRowsById[id] else { continue }
                guard oldRow.groupPosition != newRow.groupPosition else { continue }
                let prevNeighbor = index > 0 ? next.order[index - 1] : nil
                let nextNeighbor = index + 1 < next.order.count ? next.order[index + 1] : nil
                if let prevNeighbor, affectedBoundaryIds.contains(prevNeighbor) {
                    groupingChanged.append(id)
                } else if let nextNeighbor, affectedBoundaryIds.contains(nextNeighbor) {
                    groupingChanged.append(id)
                } else {
                    groupingChanged.append(id)
                }
            }
        }

        let hasChanges = !inserted.isEmpty || !updated.isEmpty || !removed.isEmpty || !groupingChanged.isEmpty
        return FeedDiff(
            hasChanges: hasChanges,
            inserted: inserted,
            updated: updated,
            removed: removed,
            textEdited: textEdited,
            reactionsChanged: reactionsChanged,
            groupingChanged: groupingChanged,
            rowCount: next.rows.count
        )
    }

    // MARK: - Logging

    #if DEBUG
    private static func log(spaceId: String, source: String, diff: FeedDiff) {
        guard ReactionDiagnosticsLogger.shared.isEnabled else { return }
        ReactionDiagnosticsLogger.shared.log(
            stage: "feed_pipeline",
            messageId: nil,
            spaceId: spaceId,
            createdTime: nil,
            loadedVia: source,
            fields: [
                "event": "diff",
                "hasChanges": diff.hasChanges,
                "inserted": diff.inserted.count,
                "updated": diff.updated.count,
                "removed": diff.removed.count,
                "textEdited": diff.textEdited.count,
                "reactionsChanged": diff.reactionsChanged.count,
                "groupingChanged": diff.groupingChanged.count,
                "rowCount": diff.rowCount,
                "insertedIds": diff.inserted.suffix(6).map { String($0.suffix(6)) },
                "updatedIds": diff.updated.suffix(6).map { String($0.suffix(6)) },
                "removedIds": diff.removed.suffix(6).map { String($0.suffix(6)) }
            ]
        )
    }
    #endif
}
