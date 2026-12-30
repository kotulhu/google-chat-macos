import Foundation
import Combine
import SwiftUI
import UserNotifications
import AppKit

@MainActor
class ChatViewModel: NSObject,ObservableObject {
    /// Spaces shown in the sidebar, sorted by recent activity.
    @Published private(set) var pinCache: [String: PinCache] = [:]
    @Published var spaces: [ChatSpace] = []
    /// Messages of the currently selected space.
    @Published var messages: [Message] = []
    /// The currently open chat.
    @Published var selectedSpace: ChatSpace? {
        didSet {
            if oldValue?.id != selectedSpace?.id {
                readyFeedID = nil
                openingTime = Date()
                needsInitialPage = true
            }
        }
    }
    @Published private(set) var readyFeedID: String?
    @Published var isLoading = false
    /// True while a message upload/send is in progress; used to disable the
    /// input field so duplicate sends cannot occur.
    @Published var isSending = false
    /// Latest user-facing error message (localized by `L`).
    @Published var errorMessage: String?
    /// True while an archive → HTML export is running.
    @Published var isExporting = false
    /// Set on a successful export; the UI reveals the folder in Finder.
    @Published var exportResultURL: URL?
    /// Localized export failure message.
    @Published var exportError: String?
    /// Members of `selectedSpace`.
    @Published var currentSpaceMembers: [ChatUser] = []
    
    private var chatService: GoogleChatService?
    private weak var authManager: GoogleAuthManager?
    
    private var pollTimer: Timer?
    
    private var tokenRefreshTimer: Timer?
    private let defaults = UserDefaults.standard
    private let lastReadKeyPrefix = "lastRead_"
    private var backgroundTimer: Timer?
    private var sidebarChecked = [String: Date]()
    private var sidebarInFlight = Set<String>()
    private let threadLastReadKeyPrefix = "threadLastRead_"
    
    
    @Published private(set) var accessToken: String = ""
    
    /// Whether the API has a next (older) page of messages for the current space.
    @Published private(set) var hasMoreMessages = true
    /// True while an older-page request is in flight (drives the top-of-feed spinner).
    @Published private(set) var isLoadingPreviousMessages = false
    /// Cursor for continuing the current space's message history backwards.
    private var messagesPageToken: String?
    
    private var sentNotificationIds = Set<String>()
    @Published private var threadReadMarks: [String: Date] = [:]

    private struct ThreadUnreadKey: Hashable {
        let spaceId: String
        let threadName: String
    }

    /// Bumped whenever anything that affects a feed row's thread label can
    /// change (messages, fetched replies, expansion/loading flags, read marks).
    /// The per-thread index is rebuilt once for each new revision instead of
    /// being recomputed by every row during layout.
    private var threadInfoRevision = 0
    private var cachedThreadInfoRevision = -1
    private var threadRepliesByThread: [String: [Message]] = [:]
    private var unreadRepliesByThread: [ThreadUnreadKey: Int] = [:]

    private func invalidateThreadInfo() {
        threadInfoRevision &+= 1
    }

    /// Newest incoming message timestamp already observed per space this
    /// session. The first sighting only seeds the mark, so history that was
    /// already unread cannot spray popups; from then on a message newer than
    /// the mark is an arrival and pops exactly once.
    private var lastKnownIncoming: [String: Date] = [:]
    
    private var spacesRefreshTimer: Timer?
    
    private var userEmailCache: [String: String] = [:]
    private var memberCache: [String: [ChatUser]] = [:]
    private var knownPeopleCache: [String: ChatUser] = [:]
    private var peopleSearchPrepared = false
    private var reactionCache: [String: [MessageReaction]] = [:]
    private var loadingReactionMessageIds = Set<String>()
    /// Bumped whenever the current user's reaction is changed locally. A
    /// reaction GET that started before the change must not overwrite the
    /// newer local state when it finally returns.
    private var reactionMutationRevision: [String: Int] = [:]
    /// Messages with an in-flight add/remove request. While a toggle is in
    /// flight a background refresh could otherwise apply an older server
    /// snapshot over the optimistic state.
    private var togglingReactionMessageIds = Set<String>()
    /// Short window after a toggle during which reaction GETs are ignored.
    /// The API can serve a snapshot from before the write for a moment, and
    /// applying it would make the user's own reaction vanish again.
    private var reactionMutationGraceUntil: [String: Date] = [:]
    /// Per-space request counter for `loadMessages`. Only the newest request
    /// may assign the feed, so a slow poll cannot overwrite a newer one.
    private var messageLoadGeneration: [String: Int] = [:]
    /// Space the current `messages` array belongs to. Used to decide whether
    /// the disk cache may replace the in-memory feed.
    private var messagesSpaceId: String?

    let nameResolver = NameResolver()
    private var nameResolverSubscription: AnyCancellable?

    /// Tracks which space was last loaded so `loadMessages` can distinguish
    /// a genuine poll update (same space) from a space switch (different space)
    /// when deciding whether to fire a foreground notification.
    private var lastLoadedSpaceId: String?
    
    private let mappingKey = "directChatUserMapping"
    private var directChatUserMapping: [String: String] = [:]
    
    private var currentUserId: String = ""
    private var currentUserEmail: String = ""
    private var currentUserName: String = ""

    private lazy var reactionViewportController = ViewportRefreshController { [weak self] messageId in
        await self?.loadReactions(for: messageId, force: true)
    }

#if DEBUG
    /// Shadow feed diff pipeline (Step 3): computes diff/rows in background,
    /// logs #if DEBUG summary, never drives the live feed/scroll.
    private let feedPipeline = FeedPipeline()
#endif

    // MARK: - Reaction load state machine & queue

    /// Состояние загрузки Reaktion для одного сообщения.
    private enum ReactionLoadState: Equatable {
        case notLoaded
        case loading
        case loaded
        case failed(retryAfter: Date, attempts: Int)
    }

    /// Текущее состояние загрузки по messageId.
    private var reactionLoadState: [String: ReactionLoadState] = [:]
    /// Независимые задачи загрузки (не отменяются debounce/markHidden).
    private var reactionLoadTasks: [String: Task<Void, Never>] = [:]
    /// Очередь messageId, ожидающих свободного слота параллельности.
    private var reactionLoadQueue: [String] = []
    /// Количество в полёте API-запросов reactions.list.
    private var reactionInflightCount: Int = 0
    /// Максимальная параллельность одновременных запросов.
    private let reactionMaxInflight = 4
    /// Количество попыток для backoff (сбрасывается при успешной загрузке).
    private var reactionRetryAttempts: [String: Int] = [:]
    /// Счётчики для сессионной диагностики.
    private var reactionStatSuccess = 0
    private var reactionStatCancelled = 0
    private var reactionStatRetried = 0
    private var reactionStatBySpace: [String: (success: Int, cancelled: Int, retried: Int)] = [:]

    /// Watches the local queue and fires scheduled messages whose time arrived,
    /// reusing the regular send/upload path.
    private lazy var scheduledMessagesService = ScheduledMessageService(
        store: ScheduledMessageStore.shared
    ) { [weak self] message in
        guard let self else { return false }
        return await self.sendScheduledMessage(message)
    }

    // MARK: - Reaction diagnostics observability

    /// Per-message accumulated diagnostic state, used to build the report.
    /// Keyed by full message id.
    private var reactionDiag: [String: ReactionDiagEntry] = [:]

    /// Helper to look up (creating if needed) the diagnostic entry for a message.
    private func diagEntry(for messageId: String, spaceId: String?, createdTime: Date?,
                           loadedVia: String?, annotationTypes: [String: Int],
                           hasAttachments: Bool, isOwnMessage: Bool) -> ReactionDiagEntry {
        if let existing = reactionDiag[messageId] {
            return existing
        }
        let entry = ReactionDiagEntry(
            messageId: messageId,
            spaceId: spaceId,
            createdTime: createdTime,
            loadedVia: loadedVia ?? "other",
            annotationTypes: annotationTypes,
            hasAttachments: hasAttachments,
            isOwnMessage: isOwnMessage
        )
        if ReactionDiagnosticsLogger.shared.isEnabled {
            if reactionDiag.count >= 500 {
                reactionDiag.removeAll(keepingCapacity: true)
            }
            reactionDiag[messageId] = entry
        }
        return entry
    }

    private func updateDiagEntry(_ entry: ReactionDiagEntry) {
        guard ReactionDiagnosticsLogger.shared.isEnabled else { return }
        if reactionDiag.count >= 500, reactionDiag[entry.messageId] == nil {
            reactionDiag.removeAll(keepingCapacity: true)
        }
        reactionDiag[entry.messageId] = entry
    }

    /// Log a decision checkpoint (whether reactions should be loaded for a message).
    private func logDecision(entry: ReactionDiagEntry, decision: String, reason: String?,
                           messageAgeSeconds: Int?) {
        guard ReactionDiagnosticsLogger.shared.isEnabled else { return }
        ReactionDiagnosticsLogger.shared.log(
            stage: "decision",
            messageId: entry.messageId,
            spaceId: entry.spaceId,
            createdTime: entry.createdTime,
            loadedVia: entry.loadedVia,
            fields: [
                "decision": decision,
                "reason": reason as Any,
                "messageAgeSeconds": messageAgeSeconds as Any,
                "annotationTypes": entry.annotationTypes,
                "hasAttachments": entry.hasAttachments,
                "isOwnMessage": entry.isOwnMessage,
            ]
        )
        var mutable = entry
        mutable.decision = decision
        mutable.skipReason = reason
        mutable.messageAgeSeconds = messageAgeSeconds
        updateDiagEntry(mutable)
    }

    /// Log a summary checkpoint (emojiReactionSummaries from message payload).
    private func logSummary(entry: ReactionDiagEntry, summaryPresent: Bool,
                            summaries: [[String: Any]]?) {
        guard ReactionDiagnosticsLogger.shared.isEnabled else { return }
        ReactionDiagnosticsLogger.shared.log(
            stage: "summary",
            messageId: entry.messageId,
            spaceId: entry.spaceId,
            createdTime: entry.createdTime,
            loadedVia: entry.loadedVia,
            fields: [
                "summaryPresent": summaryPresent,
                "summaries": summaries as Any,
                "summary_absent": !summaryPresent,
            ]
        )
        var mutable = entry
        mutable.summaryPresent = summaryPresent
        mutable.summaryCount = summaries?.count ?? 0
        updateDiagEntry(mutable)
    }

    /// Log an API checkpoint (reactions.list request/response).
    private func logAPI(entry: ReactionDiagEntry, httpStatus: Int?, durationMs: Int,
                        elementCount: Int, hasNextPageToken: Bool,
                        errorCode: Int?, errorStatus: String?, retryAfter: Int?) {
        guard ReactionDiagnosticsLogger.shared.isEnabled else { return }
        ReactionDiagnosticsLogger.shared.log(
            stage: "api",
            messageId: entry.messageId,
            spaceId: entry.spaceId,
            createdTime: entry.createdTime,
            loadedVia: entry.loadedVia,
            fields: [
                "apiCall": "reactions.list",
                "httpStatus": httpStatus as Any,
                "durationMs": durationMs,
                "elementCount": elementCount,
                "hasNextPageToken": hasNextPageToken,
                "errorCode": errorCode as Any,
                "errorStatus": errorStatus as Any,
                "retryAfter": retryAfter as Any,
            ]
        )
        var mutable = entry
        mutable.apiCalls += 1
        mutable.apiLastElementCount = elementCount
        mutable.apiLastErrorCode = errorCode
        mutable.apiLastErrorStatus = errorStatus
        updateDiagEntry(mutable)
    }

    /// Log a parse checkpoint (individual reaction element parsing).
    private func logParse(entry: ReactionDiagEntry, itemIndex: Int, emojiType: String,
                          parseResult: String, failReason: String?, userIdShort: String?,
                          dropped: Bool, dropReason: String?) {
        guard ReactionDiagnosticsLogger.shared.isEnabled else { return }
        ReactionDiagnosticsLogger.shared.log(
            stage: "parse",
            messageId: entry.messageId,
            spaceId: entry.spaceId,
            createdTime: entry.createdTime,
            loadedVia: entry.loadedVia,
            fields: [
                "parseItemIndex": itemIndex,
                "emojiType": emojiType,
                "parseResult": parseResult,
                "failReason": failReason as Any,
                "userIdShort": userIdShort as Any,
                "dropped": dropped,
                "dropReason": dropReason as Any,
            ]
        )
        if dropped {
            var mutable = entry
            mutable.parseDroppedCount += 1
            updateDiagEntry(mutable)
        }
    }

    /// Log a merge checkpoint (reactions applied to message model).
    private func logMerge(entry: ReactionDiagEntry, action: String, countBefore: Int,
                          countAfter: Int, overwriteWithEmpty: Bool, source: String) {
        guard ReactionDiagnosticsLogger.shared.isEnabled else { return }
        ReactionDiagnosticsLogger.shared.log(
            stage: "merge",
            messageId: entry.messageId,
            spaceId: entry.spaceId,
            createdTime: entry.createdTime,
            loadedVia: entry.loadedVia,
            fields: [
                "mergeAction": action,
                "countBefore": countBefore,
                "countAfter": countAfter,
                "overwriteWithEmpty": overwriteWithEmpty,
                "source": source,
            ]
        )
        var mutable = entry
        mutable.fetchedCount = countAfter
        mutable.mergeOverwriteWithEmpty = overwriteWithEmpty
        updateDiagEntry(mutable)
    }

    /// Log a UI checkpoint (reactions shown in the bubble view).
    private func logUI(entry: ReactionDiagEntry, modelCount: Int, displayedCount: Int,
                       mismatch: Bool) {
        guard ReactionDiagnosticsLogger.shared.isEnabled else { return }
        ReactionDiagnosticsLogger.shared.log(
            stage: "ui",
            messageId: entry.messageId,
            spaceId: entry.spaceId,
            createdTime: entry.createdTime,
            loadedVia: entry.loadedVia,
            fields: [
                "modelReactionCount": modelCount,
                "displayedReactionCount": displayedCount,
                "uiMismatch": mismatch,
            ]
        )
        var mutable = entry
        mutable.displayedCount = displayedCount
        mutable.uiMismatch = mismatch
        updateDiagEntry(mutable)
    }

    #if DEBUG
    /// Дамп сырого JSON сообщения с GIF для отладки (только Debug-сборка).
    /// Текстовые поля заменяются на "<redacted len=N>", структура сохраняется,
    /// URL сокращаются до хоста и расширения.
    private func dumpGifIfNeeded(_ message: Message, spaceId: String?) {
        guard GifResolver.source(from: message) != nil else { return }

        let raw: [String: Any] = [
            "id": String(message.id.suffix(6)),
            "timestamp": message.timestamp.timeIntervalSince1970,
            "isFromMe": message.isFromMe,
            "authorName": redact(message.authorName),
            "senderId": message.senderId ?? NSNull(),
            "text": redact(message.text),
            "attachedGifs": message.attachedGifs.map { gif in
                ["uri": redactUri(gif.uri)]
            },
            "attachments": message.attachments.map { redactAttachment($0) },
            "threadName": message.threadId ?? NSNull(),
            "isThreadReply": message.isThreadReply,
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: raw,
                                                      options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }

        let shortId = String(message.id.suffix(6))
        let entry = "=== GIF raw message (\(shortId)) ===\n\(text)\n"
        ReactionDiagnosticsLogger.shared.log(
            stage: "gif_dump",
            messageId: message.id,
            spaceId: spaceId,
            createdTime: message.timestamp,
            loadedVia: "gif_dump",
            fields: [
                "raw": entry,
            ]
        )
    }

    /// Редактирование текстового поля: замена на "<redacted len=N>".
    private func redact(_ value: String?) -> Any {
        guard let s = value, !s.isEmpty else { return NSNull() }
        return "<redacted len=\(s.count)>"
    }

    /// URI → только host + расширение.
    private func redactUri(_ uri: String) -> String {
        guard let url = URL(string: uri) else { return "<redacted>" }
        let ext = (uri as NSString).pathExtension.lowercased()
        return "\(url.host ?? "?")<redacted>\(ext.isEmpty ? "" : ".\(ext)")"
    }

    /// Редактирование вложения: URL → хост + расширение, имена → redacted.
    private func redactAttachment(_ att: Attachment) -> [String: Any] {
        var result: [String: Any] = [
            "name": redact(att.name),
            "mimeType": att.mimeType,
            "size": att.size,
        ]
        if let url = att.url {
            let s = url.absoluteString.lowercased()
            let host = url.host ?? ""
            let ext = (s as NSString).pathExtension.lowercased()
            result["url"] = "\(host)/<redacted>\(ext.isEmpty ? "" : ".\(ext)")"
        } else {
            result["url"] = NSNull()
        }
        if let thumb = att.thumbnailURL {
            result["thumbnailURL"] = "\(thumb.host ?? "")/<redacted>\((thumb.pathExtension.isEmpty ? "" : ".\(thumb.pathExtension)"))"
        } else {
            result["thumbnailURL"] = NSNull()
        }
        result["resourceName"] = redact(att.resourceName)
        result["uploadToken"] = redact(att.uploadToken)
        return result
    }
    #endif

    /// Build a report line entry for a message.
    private func reportEntry(for messageId: String) -> (id: String, time: Date?,
        loadedVia: String?, annotationTypes: [String: Int], summaryCount: Int,
        fetchedCount: Int, displayedCount: Int, status: String, reason: String)? {
        guard let entry = reactionDiag[messageId] else { return nil }
        let status: String
        let reason: String
        if entry.apiLastErrorCode != nil || entry.apiLastErrorStatus != nil {
            status = "API_ERROR"
            reason = entry.apiLastErrorStatus ?? "api error"
        } else if entry.decision == "skip" {
            status = "NOT_FETCHED"
            reason = entry.skipReason ?? "skipped"
        } else if entry.uiMismatch {
            status = "MISMATCH"
            reason = "model=\(entry.fetchedCount) displayed=\(entry.displayedCount)"
        } else if entry.fetchedCount > 0 {
            status = "OK"
            reason = ""
        } else {
            status = "NOT_FETCHED"
            reason = "no reactions loaded"
        }
        return (id: entry.messageId, time: entry.createdTime, loadedVia: entry.loadedVia,
                annotationTypes: entry.annotationTypes, summaryCount: entry.summaryCount,
                fetchedCount: entry.fetchedCount, displayedCount: entry.displayedCount,
                status: status, reason: reason)
    }

    /// Dump the reactions report for all tracked messages.
    func dumpReactionsReport() -> URL? {
        let entries = reactionDiag.values.compactMap { reportEntry(for: $0.messageId) }
        return ReactionDiagnosticsLogger.shared.dumpReport(messages: entries)
    }

    /// Dump a redacted raw message JSON for debugging.
    func dumpRawMessageJSON(_ raw: [String: Any], messageId: String) -> URL? {
        ReactionDiagnosticsLogger.shared.dumpRawMessage(raw, for: messageId)
    }

    override init() {
        super.init()
        
        loadMapping()
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(localDisplayNameDidChange),
            name: ConfigManager.localDisplayNameDidChangeNotification,
            object: nil
        )
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Applies a changed local display name to the service and to any messages
    /// authored by the current user, then notifies observers.
    @objc private func localDisplayNameDidChange() {
        currentUserName = ConfigManager.shared.localDisplayName
        chatService?.updateCurrentUser(name: currentUserDisplayName)
        
        for index in messages.indices where messages[index].isFromMe {
            messages[index].authorName = currentUserDisplayName
        }
        invalidateThreadInfo()
        objectWillChange.send()
    }
    /// Resolves the current user's People API ID via the service, normalizes it
    /// to the `users/` form and stores it for ownership checks.
    func setCurrentUserId() async {
        do {
            let peopleId = try await chatService?.fetchCurrentUserId() ?? ""
            currentUserId = peopleId.replacingOccurrences(of: "people/", with: "users/")
            chatService?.updateCurrentUser(id: currentUserId)
            print("✅ Current user ID: \(currentUserId)")
            recomputeReactionOwnership()
        } catch {
            print("❌ Failed to get current user ID: \(error)")
        }
    }
    
    /// Restores the persisted direct-chat → user mapping from UserDefaults.
    private func loadMapping() {
        directChatUserMapping = defaults.dictionary(forKey: mappingKey) as? [String: String] ?? [:]
        print("DEBUG: mapping loaded from UserDefaults: \(directChatUserMapping)")
    }

    /// Persists the direct-chat → user mapping only when it actually changed.
    private func saveMapping() {
        let currentMapping = defaults.dictionary(forKey: mappingKey) as? [String: String] ?? [:]
        if currentMapping != directChatUserMapping {
            defaults.set(directChatUserMapping, forKey: mappingKey)
            print("DEBUG: mapping saved")
        }
    }
    
    /// Fetches and caches the current user ID, then refreshes direct-chat
    /// names now that the user identity is known.
    func fetchCurrentUserId() async {
        guard let service = chatService else { return }
        do {
            currentUserId = try await service.fetchCurrentUserId()
            currentUserId = currentUserId.replacingOccurrences(of: "people/", with: "users/")
            chatService?.updateCurrentUser(id: currentUserId)
            print("✅ Current user ID: \(currentUserId)")
            recomputeReactionOwnership()
        } catch {
            print("❌ Failed to get ID: \(error)")
        }
        await refreshDirectChatMappingsAndNames()
    }
    
    /// Schedules periodic access-token refresh (every 50 minutes) and pushes
    /// each refreshed token into the service.
    func startTokenRefreshTimer(authManager: GoogleAuthManager) {
        tokenRefreshTimer?.invalidate()
        print("⏰ Starting token refresh timer (every 50 minutes)")
        tokenRefreshTimer = Timer.scheduledTimer(withTimeInterval: 50 * 60, repeats: true) { _ in
            print("🔄 Timer fired, refreshing token...")
            Task {
                let success = await authManager.refreshAccessToken()
                if success {
                    await MainActor.run {
                        let token = authManager.accessToken
                        print("✅ Token refreshed, new token: \(token.prefix(50))...")
                        self.accessToken = token
                        self.chatService?.updateToken(token)
                    }
                } else {
                    print("❌ Failed to refresh token")
                }
            }
        }
    }

    /// Cancels the token refresh timer.
    func stopTokenRefreshTimer() {
        tokenRefreshTimer?.invalidate()
        tokenRefreshTimer = nil
    }
    @Published var syncWarning: String?
    private var eventWindow = EventWindow(start: Date())
    private var eventTask: Task<Void, Never>?
    private var pendingReactionIDs = Set<String>()
    private var openingTime = Date()
    private var needsInitialPage = true

    func changeSyncMode() {
        if ChatSyncMode.current == .spaceEvents { syncWarning = nil }
        guard chatService != nil else { return }
        startBackgroundRefresh()
        if let space = selectedSpace, pollTimer != nil {
            startPolling(for: space, since: Date().addingTimeInterval(-30))
        }
    }

    func startPolling(for space: ChatSpace, since: Date? = nil) {
        pollTimer?.invalidate()
        eventTask?.cancel()
        eventTask = nil
        pendingReactionIDs.removeAll()
        eventWindow = EventWindow(start: (since ?? openingTime).addingTimeInterval(-15))
        let mode = ChatSyncMode.current
        pollTimer = Timer.scheduledTimer(withTimeInterval: mode.activeInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.selectedSpace?.id == space.id, self.pollTimer != nil,
                      mode == ChatSyncMode.current else { return }
                if mode == .polling {
                    await self.loadMessages(for: space)
                } else if self.eventTask == nil {
                    self.eventTask = Task { [weak self] in
                        await self?.pollEvents(in: space)
                        if !Task.isCancelled { self?.eventTask = nil }
                    }
                }
            }
        }
        reactionViewportController.start()
    }

    private func pollEvents(in space: ChatSpace) async {
        guard let service = chatService, messagesSpaceId == space.id else { return }
        let until = eventWindow.end ?? Date()
        if needsInitialPage || until.timeIntervalSince(eventWindow.start) >= 27 * 86400 || until <= eventWindow.start {
            eventWindow = EventWindow(start: Date().addingTimeInterval(-15))
            await loadMessages(for: space)
            return
        }
        let generation = messageLoadGeneration[space.id]
        do {
            // Spend at most one events page per tick, including catch-up after sleep.
            let (events, page) = try await service.fetchSpaceEvents(space: space.id, window: eventWindow, until: until)
            guard !Task.isCancelled, selectedSpace?.id == space.id, service === chatService,
                  generation == messageLoadGeneration[space.id] else { return }
            if syncWarning != nil { syncWarning = nil }
            pendingReactionIDs.formUnion(events.reactionTargets)
            pendingReactionIDs.subtract(events.removed)
            if !page.history.isEmpty || !events.removed.isEmpty {
                let senders = Set(page.messages.compactMap(\.senderId))
                if !senders.isEmpty { await nameResolver.resolve(userIds: senders) }
                guard !Task.isCancelled, selectedSpace?.id == space.id, generation == messageLoadGeneration[space.id] else { return }
                await applyEventMessages(events, page: page, space: space)
            }
            guard !Task.isCancelled, selectedSpace?.id == space.id else { return }
            eventWindow.advance(events, until: until)
            // Coalesce bursts. Offscreen messages are refreshed when shown.
            pendingReactionIDs = pendingReactionIDs.filter { reactionViewportController.isVisible(id: $0) }
            if reactionInflightCount < reactionMaxInflight,
               let id = pendingReactionIDs.sorted().first(where: {
                   !togglingReactionMessageIds.contains($0) && reactionLoadState[$0] != .loading
               }) {
                pendingReactionIDs.remove(id)
                await loadReactions(for: id, force: true)
            }
        } catch {
            guard !Task.isCancelled, selectedSpace?.id == space.id else { return }
            let failure = error as NSError
            if failure.domain == "SpaceEvents" && [400, 403, 404].contains(failure.code) {
                syncWarning = L.str("sync.failure", String(failure.code))
                UserDefaults.standard.set(ChatSyncMode.polling.rawValue, forKey: ChatSyncMode.key)
            } else {
                // Keep the cursor intact. The next scheduled tick retries the same interval.
                syncWarning = L.str("sync.retry", String(failure.code))
            }
        }
    }

    private func applyEventMessages(_ events: SpaceEventPage, page: MessagePage, space: ChatSpace) async {
        let removed = events.removed
        MessageHistoryStore.shared.upsertMessages(page.history)
        var updates = [String: Message]()
        for var row in page.messages where !removed.contains(row.id) {
            if row.isFromMe { row.authorName = currentUserDisplayName }
            else if let sender = row.senderId { row.authorName = nameResolver.displayName(for: sender) }
            updates[row.id] = messageWithCurrentReactions(row)
        }
        for id in removed {
            pinCache[space.id]?.remove(id)
            reactionLoadTasks[id]?.cancel()
            reactionCache.removeValue(forKey: id)
            reactionLoadState.removeValue(forKey: id)
        }
        if let index = spaces.firstIndex(where: { $0.id == space.id }), !removed.isEmpty {
            let pending = spaces[index].unreadMentionIDs.subtracting(removed)
            spaces[index].unreadMentionIDs = pending
            defaults.set(Array(pending), forKey: mentionKey(space.id))
        }
        for name in Array(threadReplies.keys) {
            threadReplies[name] = threadReplies[name]?.compactMap { row in
                removed.contains(row.id) ? nil : updates[row.id] ?? row
            }
        }
        let merged = events.merging(updates, into: messages)
        if messages != merged { messages = merged }
        invalidateThreadInfo()
        MessageCache.shared.set(merged, forSpaceId: space.id)
        if let index = spaces.firstIndex(where: { $0.id == space.id }), merged.isEmpty {
            spaces[index].lastMessageTimestamp = nil
        }
        if lastKnownIncoming[space.id] == nil {
            lastKnownIncoming[space.id] = openingTime
        }
        await syncIncomingState(merged, for: space.id, notify: !events.created.isEmpty)
        sortSpaces()
        await ArchiveStore.shared.removeMessages(removed, spaceId: space.id)
        await ArchiveStore.shared.merge(spaceId: space.id, spaceName: space.name, messages: Array(updates.values))
    }

    /// Stops the current space poll and reaction viewport tracking.
    func stopPolling() {
        eventTask?.cancel()
        eventTask = nil
        pollTimer?.invalidate()
        pollTimer = nil
        reactionViewportController.stop()
        // Отменяем незавершённые задачи загрузки Reaktion для текущего пространства.
        let spaceId = selectedSpace?.id
        let cancelledIds = reactionLoadTasks.keys.filter { _ in true }
        for messageId in cancelledIds {
            reactionLoadTasks[messageId]?.cancel()
            reactionLoadTasks.removeValue(forKey: messageId)
            reactionLoadState[messageId] = .notLoaded
            reactionStatCancelled += 1
            if let spaceId {
                var stat = reactionStatBySpace[spaceId] ?? (0, 0, 0)
                stat.cancelled += 1
                reactionStatBySpace[spaceId] = stat
            }
            ReactionDiagnosticsLogger.shared.log(
                stage: "api",
                messageId: messageId,
                spaceId: spaceId,
                createdTime: nil,
                loadedVia: "poll",
                fields: [
                    "durationMs": 0,
                    "elementCount": 0,
                    "errorCode": -999,
                    "errorStatus": "cancelled",
                    "fullMessageId": messageId,
                    "cancellationReason": "polling_stopped",
                ]
            )
        }
        reactionLoadQueue.removeAll { _ in true }
        if reactionCache.count > 1000 {
            reactionCache.removeAll(keepingCapacity: true)
        }
        if reactionLoadState.count > 1000 {
            reactionLoadState.removeAll(keepingCapacity: true)
            reactionRetryAttempts.removeAll(keepingCapacity: true)
        }
        if sentNotificationIds.count > 1000 {
            sentNotificationIds.removeAll(keepingCapacity: true)
        }
        print("🛑 Polling stopped  reactions-viewport=stopped")
    }
    
    /// Binds the view model to an access token and auth manager, builds the
    /// chat service, resets transient caches and starts background refresh.
    func configure(with token: String, authManager: GoogleAuthManager) {
        self.accessToken = token
        self.authManager = authManager
        self.currentUserEmail = authManager.userEmail
        self.currentUserName = ConfigManager.shared.localDisplayName.isEmpty
            ? authManager.userName
            : ConfigManager.shared.localDisplayName
        pinCache.removeAll()
        sidebarChecked.removeAll()
        sidebarInFlight.removeAll()
        self.chatService = GoogleChatService(
            accessToken: token,
            authManager: authManager,
            currentUserEmail: authManager.userEmail,
            currentUserName: currentUserName
        )
        nameResolver.configure(service: chatService!)
        Task { await MediaDimensionSniffer.shared.serviceDidBecomeAvailable(chatService) }
        nameResolverSubscription?.cancel()
        nameResolverSubscription = nameResolver.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            for i in self.messages.indices {
                if let senderId = self.messages[i].senderId {
                    let resolved = self.nameResolver.displayName(for: senderId)
                    if self.messages[i].authorName != resolved {
                        self.messages[i].authorName = resolved
                        invalidateThreadInfo()
                    }
                }
            }
        }
        print("🔧 ChatViewModel configured")
        
        sentNotificationIds.removeAll()
        lastKnownIncoming.removeAll()
        threadReadMarks.removeAll()
        invalidateThreadInfo()
        print("🧹 sentNotificationIds cleared")
        Task {
            await setCurrentUserId()
        }
        
        // Mark scheduled messages whose time passed while the app was closed
        // as overdue (they are NOT re-sent on launch), then start watching the
        // queue for entries that become due now.
        ScheduledMessageStore.shared.markOverdueForPastDue()
        scheduledMessagesService.start()
        
        startBackgroundRefresh()
    }
    
    /// Loads all spaces from the API, sorts them, wires background checks,
    /// resolves direct-chat names, refreshes unread counts and selects the
    /// first space so its messages load immediately.
    func loadSpaces() async {
        print("📡 loadSpaces() started")
        guard let service = chatService else {
            print("❌ chatService = nil (no token passed)")
            return
        }
        isLoading = true
        defer { isLoading = false }
        
        do {
            let fetchedSpaces = try await service.fetchSpaces()
            
            print("✅ Fetched \(fetchedSpaces.count) chats")
            self.spaces = fetchedSpaces
            applyPinState()
            sortSpaces()
            startSpacesRefresh()

            if currentUserId.isEmpty {
                await fetchCurrentUserId()
            }
            
            await refreshDirectChatMappingsAndNames()
            
            self.objectWillChange.send()
            
            await refreshUnreadCounts()

            if let first = fetchedSpaces.first {
                self.selectedSpace = first
                await loadMessages(for: first)
            }
        } catch {
            errorMessage = L.str("err.load.chats", error.localizedDescription)
            print("❌ \(errorMessage!)")
        }
    }
    
    /// Initial load discovers activity for every space. Later ticks only fetch due rows.
    func refreshUnreadCounts(scheduled: Bool = false) async {
        guard let service = chatService else { return }
        let schedule = SidebarPolling(options: .read(), mode: .current, now: Date())
        let targets = spaces.enumerated().compactMap { offset, space -> ChatSpace? in
            guard !sidebarInFlight.contains(space.id) else { return nil }
            if scheduled {
                if space.id == selectedSpace?.id && pollTimer != nil { return nil }
                guard schedule.due(rank: offset + 1, lastMessage: space.lastMessageTimestamp,
                                   checked: sidebarChecked[space.id]) else { return nil }
            }
            return space
        }
        guard !targets.isEmpty else { return }
        PerfBeacon.start("Bg", phase: "refreshUnreadCounts")
        await withTaskGroup(of: (String, [Message]).self) { group in
            for space in targets {
                sidebarInFlight.insert(space.id)
                sidebarChecked[space.id] = schedule.now
                group.addTask {
                    do {
                        let page = try await service.fetchMessages(spaceId: space.id, pageSize: 20)
                        MessageHistoryStore.shared.upsertMessages(page.history)
                        return (space.id, page.messages)
                    } catch {
                        return (space.id, [])
                    }
                }
            }
            for await (spaceId, messages) in group {
                guard service === chatService else { continue }
                sidebarInFlight.remove(spaceId)
                guard !messages.isEmpty else { continue }
                if scheduled && spaceId == selectedSpace?.id && pollTimer != nil { continue }
                await syncIncomingState(messages, for: spaceId, notify: true)
            }
        }
        PerfBeacon.end("Bg", phase: "refreshUnreadCounts", detail: "spaces=\(spaces.count)")
        sortSpaces()
        updateDockBadge()
    }

    /// Counts the incoming messages that arrived after the persisted read mark.
    /// Without a read mark yet, a space with an incoming newest message shows 1.
    private func mentionKey(_ spaceId: String) -> String {
        "unreadMentions.\(currentUserId).\(spaceId)"
    }

    // A newer visible row can advance the space timestamp past a collapsed reply.
    // Keep those mentions until their own row is seen, even across short polls.
    private func reconcileMentions(_ batch: [Message], index: Int, seen: String? = nil) {
        let spaceId = spaces[index].id
        let key = mentionKey(spaceId)
        let stored = Set(defaults.stringArray(forKey: key) ?? [])
        var pending = stored
        let mark = loadLastReadTimestamp(for: spaceId) ?? .distantPast
        for row in batch {
            if !row.mentionsMe {
                pending.remove(row.id)
            } else if row.timestamp > mark {
                pending.insert(row.id)
            }
        }
        if let seen { pending.remove(seen) }
        if spaces[index].unreadMentionIDs != pending {
            spaces[index].unreadMentionIDs = pending
        }
        if pending != stored {
            defaults.set(Array(pending), forKey: key)
        }
    }

    private func unreadCount(from messages: [Message], index: Int) -> Int {
        let spaceId = spaces[index].id
        let pending = spaces[index].unreadMentionIDs
        let incoming = messages.filter { !$0.isFromMe }
        guard let lastRead = loadLastReadTimestamp(for: spaceId) else {
            return max(pending.count, incoming.isEmpty ? 0 : 1)
        }
        return pending.count + incoming.filter { $0.timestamp > lastRead && !pending.contains($0.id) }.count
    }

    private func threadReadKey(spaceId: String, threadName: String) -> String {
        threadLastReadKeyPrefix + spaceId + "_" + threadName
    }

    private func threadLastReadTimestamp(spaceId: String, threadName: String) -> Date? {
        let key = threadReadKey(spaceId: spaceId, threadName: threadName)
        return threadReadMarks[key] ?? defaults.object(forKey: key) as? Date
    }

    private func saveThreadLastReadTimestamp(_ date: Date, spaceId: String, threadName: String) {
        let key = threadReadKey(spaceId: spaceId, threadName: threadName)
        threadReadMarks[key] = date
        invalidateThreadInfo()
        defaults.set(date, forKey: key)
    }

    /// Seeds a thread's local read position without treating existing history
    /// as a new reply. A space read mark is the best existing baseline; when no
    /// space mark exists, the newest known incoming reply becomes the baseline.
    private func seedThreadReadBaselines(from messages: [Message], spaceId: String) {
        let repliesByThread = Dictionary(grouping: messages.filter {
            $0.isThreadReply && !$0.isFromMe && $0.threadName != nil && !$0.threadName!.isEmpty
        }) { $0.threadName! }

        for (threadName, replies) in repliesByThread {
            guard threadLastReadTimestamp(spaceId: spaceId, threadName: threadName) == nil,
                  let newestReply = replies.map(\.timestamp).max() else { continue }
            let baseline = loadLastReadTimestamp(for: spaceId) ?? newestReply
            saveThreadLastReadTimestamp(baseline, spaceId: spaceId, threadName: threadName)
        }
    }

    func unreadReplyCount(inThreadNamed threadName: String?, spaceId: String) -> Int {
        guard let threadName, !threadName.isEmpty else { return 0 }
        return unreadCount(forThread: threadName, spaceId: spaceId)
    }

    func hasUnreadReplies(for message: Message, in spaceId: String) -> Bool {
        guard !message.isThreadReply,
              let threadName = message.threadName,
              !threadName.isEmpty else { return false }
        return unreadCount(forThread: threadName, spaceId: spaceId) > 0
    }

    /// Advances the local read position for a reply once its row is visible.
    func markThreadReplyAsRead(_ message: Message, in spaceId: String) {
        guard message.isThreadReply,
              !message.isFromMe,
              let threadName = message.threadName,
              !threadName.isEmpty else { return }
        let current = threadLastReadTimestamp(spaceId: spaceId, threadName: threadName)
        guard current == nil || message.timestamp > current! else { return }
        saveThreadLastReadTimestamp(message.timestamp, spaceId: spaceId, threadName: threadName)
    }

    /// Reconciles one space's sidebar/dock badge and its popup from a single
    /// latest-message page.
    ///
    /// This is the only place that turns "an incoming message exists" into both
    /// a red dot and a notification, so the two can never drift apart. The dot
    /// is the authoritative `unreadCount(from:)`, except that an *arrival* (a
    /// message newer than the session high-water mark `lastKnownIncoming`) is
    /// forced to count as unread — otherwise a popup could appear while the
    /// badge computes zero, which is exactly how the dot went missing.
    ///
    /// `notify` is false while a space is being opened for the first time —
    /// messages that were already unread before the reader got there must not
    /// pop a banner, but the badge is still reconciled.
    private func syncIncomingState(_ messages: [Message], for spaceId: String, notify: Bool) async {
        guard let index = spaces.firstIndex(where: { $0.id == spaceId }) else { return }

        seedThreadReadBaselines(from: messages, spaceId: spaceId)

        if let newest = messages.first, spaces[index].lastMessageTimestamp != newest.timestamp {
            spaces[index].lastMessageTimestamp = newest.timestamp
        }

        let previous = lastKnownIncoming[spaceId]
        let newIncoming: [Message]
        if let previous {
            newIncoming = messages
                .filter { !$0.isFromMe && $0.timestamp > previous }
                .sorted { $0.timestamp < $1.timestamp }
        } else {
            newIncoming = []
        }
        let isArrival = !newIncoming.isEmpty

        // Arriving messages are unread by definition, so the dot can never be
        // zero while their popup is on screen.
        reconcileMentions(messages, index: index)
        // A short background poll must not truncate the open feed's unread count.
        var fullBatch = messages
        if messagesSpaceId == spaceId, let oldest = messages.last?.timestamp {
            fullBatch += self.messages.filter { $0.timestamp < oldest }
        }
        var count = unreadCount(from: fullBatch, index: index)
        if isArrival {
            count = max(count, 1)
        }
        if spaces[index].unreadCount != count {
            spaces[index].unreadCount = count
        }

        if let newestIncoming = messages.first(where: { !$0.isFromMe }) {
            lastKnownIncoming[spaceId] = max(previous ?? .distantPast, newestIncoming.timestamp)
        }

        updateDockBadge()

        guard notify, isArrival else { return }
        for incoming in newIncoming {
            let dedupId = "\(spaceId)_\(incoming.id)"
            guard !sentNotificationIds.contains(dedupId) else { continue }
            sentNotificationIds.insert(dedupId)

            let resolved = await messageWithResolvedAuthor(incoming)
            if let destination = spaces.first(where: { $0.id == spaceId }) {
                sendNotification(for: resolved, in: destination)
            }
        }
    }
    
    /// Local scheduler only. Idle ticks issue no network requests.
    func startBackgroundRefresh() {
        backgroundTimer?.invalidate()
        backgroundTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.backgroundTimer != nil, !self.isLoading else { return }
                await self.refreshUnreadCounts(scheduled: true)
            }
        }
    }

    /// Stops the unread-count background refresh.
    func stopBackgroundRefresh() {
        backgroundTimer?.invalidate()
        backgroundTimer = nil
    }
    
    /// Returns a cached user name synchronously; falls back to a short-ID label.
    func getUserNameSync(userId: String) -> String {
        nameResolver.displayName(for: userId)
    }
    
    /// Loads the messages of a space (cache first, then network), assigns
    /// resolved author names and reactions, updates the space timestamp, and
    /// re-sorts the list when a newer message arrived.
    ///
    /// The feed is merged by message id instead of being replaced with the
    /// newest page. Reactions live outside the `/messages` payload and are
    /// loaded lazily, so replacing the array from the API or the disk cache
    /// would silently drop every reaction that arrived since the last poll.
    func loadMessages(for space: ChatSpace) async {
        PerfBeacon.start("Lenta", phase: "loadMessages")
        guard let service = chatService, selectedSpace?.id == space.id else { return }

        let generation = (messageLoadGeneration[space.id] ?? 0) + 1
        messageLoadGeneration[space.id] = generation
        let isSameSpaceFeed = messagesSpaceId == space.id && !messages.isEmpty
        if !isSameSpaceFeed {
            isLoading = true
        }
#if DEBUG
        if ReactionDiagnosticsLogger.shared.isEnabled {
            ReactionDiagnosticsLogger.shared.log(
                stage: "scroll_anchor",
                messageId: "",
                spaceId: space.id,
                createdTime: nil,
                loadedVia: nil,
                fields: [
                    "event": "poll_start",
                    "source": "poll_timer_5s",
                    "generation": generation,
                    "messagesCount": self.messages.count,
                ]
            )
        }
#endif
        defer {
            if messageLoadGeneration[space.id] == generation, isLoading {
                isLoading = false
            }
        }
        var cachedMessages: [Message]?

        // The on-disk snapshot may already be older than reactions loaded
        // since the previous poll. It is only safe to hydrate the feed from it
        // when the live feed for this space is not loaded yet (app launch or a
        // space switch); a normal poll keeps the in-memory messages.
        if !isSameSpaceFeed {
            PerfBeacon.start("Lenta", phase: "cacheRead")
            cachedMessages = await MessageCache.shared.getAsync(spaceId: space.id)
            PerfBeacon.end("Lenta", phase: "cacheRead", detail: "count=\(cachedMessages?.count ?? 0)")
            guard messageLoadGeneration[space.id] == generation,
                  selectedSpace?.id == space.id else {
                return
            }
            if let cachedMessages, !cachedMessages.isEmpty {
                for message in cachedMessages where !message.reactions.isEmpty {
                    // Never let an older disk copy replace a newer in-memory
                    // reaction list (e.g. after an optimistic toggle).
                    if reactionCache[message.id] == nil {
                        reactionCache[message.id] = message.reactions
                    }
                }
                self.messages = normalizeMessagesForDisplay(
                    cachedMessages.map(messageWithCurrentReactions)
                )
            } else {
                self.messages = []
            }
            invalidateThreadInfo()
            messagesSpaceId = space.id

#if DEBUG
            // Shadow baseline for this space (cache snapshot).
            let cachePipelineMessages = self.messages
            let cachePipelineSpaceId = space.id
            Task.detached(priority: .utility) { [feedPipeline] in
                await feedPipeline.ingest(spaceId: cachePipelineSpaceId, messages: cachePipelineMessages, source: "cache")
            }
#endif
        }

        do {
            PerfBeacon.start("Lenta", phase: "fetch")
            var page = try await service.fetchMessages(spaceId: space.id)
            var fetchedMessages = page.messages
            MessageHistoryStore.shared.upsertMessages(page.history)
            // Follow the server cursor, since the disk snapshot can contain gaps.
            if readyFeedID != space.id, let mark = loadLastReadTimestamp(for: space.id) {
                var visited = Set<String>()
                while !page.messages.contains(where: { !$0.isThreadReply && $0.timestamp <= mark }),
                      let token = page.nextPageToken, !token.isEmpty, visited.insert(token).inserted {
                    guard selectedSpace?.id == space.id, messageLoadGeneration[space.id] == generation,
                          !Task.isCancelled else { return }
                    do {
                        page = try await service.fetchMessages(spaceId: space.id, pageToken: token)
                        MessageHistoryStore.shared.upsertMessages(page.history)
                        fetchedMessages.append(contentsOf: page.messages)
                    } catch {
                        errorMessage = L.str("err.load.previous", error.localizedDescription)
                        break
                    }
                }
            }
            guard messageLoadGeneration[space.id] == generation,
                  selectedSpace?.id == space.id else {
                return
            }
            if readyFeedID != space.id || self.messages.isEmpty {
                messagesPageToken = page.nextPageToken
            }
            let nextHasMore = messagesPageToken != nil
            if hasMoreMessages != nextHasMore {
                hasMoreMessages = nextHasMore
            }
            PerfBeacon.end("Lenta", phase: "fetch", detail: "count=\(fetchedMessages.count)")
            if accessToken != service.currentAccessToken {
                accessToken = service.currentAccessToken
            }

            #if DEBUG
            for msg in fetchedMessages {
                dumpGifIfNeeded(msg, spaceId: space.id)
            }
            #endif

            if space.type == .direct && (!isSameSpaceFeed || directChatUserMapping[space.id] == nil) {
                await refreshDirectChatMappingAndName(for: space)
            }

            let senderIds = Set(fetchedMessages.compactMap { $0.senderId }.filter { !$0.isEmpty })
            await nameResolver.resolve(userIds: senderIds)

            PerfBeacon.start("Lenta", phase: "buildNames")
            var messagesWithNames: [Message] = []
            for var msg in fetchedMessages {
                if let senderId = msg.senderId, !msg.isFromMe {
                    msg.authorName = nameResolver.displayName(for: senderId)
                } else {
                    msg.authorName = currentUserDisplayName
                }
                messagesWithNames.append(msg)
            }
            PerfBeacon.end("Lenta", phase: "buildNames", detail: "count=\(messagesWithNames.count)")

            // Merge now (only if we need notification status) and again right
            // before assigning: a reaction load may finish during `syncIncomingState`,
            // and that newer state must be the one that survives.
            let changed: Bool
            if lastLoadedSpaceId == space.id {
                let preview = mergeFetchedMessages(messagesWithNames, into: self.messages)
                changed = self.messages != preview
            } else {
                changed = false
            }

            // The open chat reacts to new arrivals immediately; the 30-second
            // background refresh covers everything else. Both go through the
            // same sink, so the popup and the badge always agree. A first load
            // reconciles the badge without popping (the messages were already
            // unread before the reader arrived).
            let previousTimestamp = spaces.first(where: { $0.id == space.id })?.lastMessageTimestamp
            await syncIncomingState(messagesWithNames, for: space.id,
                                    notify: changed && lastLoadedSpaceId == space.id)
            guard messageLoadGeneration[space.id] == generation,
                  selectedSpace?.id == space.id else {
                return
            }
            if let idx = spaces.firstIndex(where: { $0.id == space.id }),
               let now = spaces[idx].lastMessageTimestamp,
               now > (previousTimestamp ?? .distantPast) {
                sortSpaces()
            }
            needsInitialPage = false
            let previousSpaceId = lastLoadedSpaceId
            lastLoadedSpaceId = space.id
            if lastLoadedSpaceId != previousSpaceId {
                // Thread expansion and fetched replies belong to the space we
                // just left, so they must not leak into the newly opened chat.
                resetThreadState()
            }

            let merged = mergeFetchedMessages(messagesWithNames, into: self.messages)
            let mergedChanged = self.messages != merged
            PerfBeacon.start("Lenta", phase: "assign")
            if mergedChanged {
                self.messages = merged
                invalidateThreadInfo()
            }
            messagesSpaceId = space.id

#if DEBUG
            // Shadow Step 3 pipeline: diff + immutable rows in background only.
            let pipelineMessages = merged
            let pipelineSpaceId = space.id
            Task.detached(priority: .utility) { [feedPipeline] in
                await feedPipeline.ingest(spaceId: pipelineSpaceId, messages: pipelineMessages, source: "loadMessages")
            }
#endif
            PerfBeacon.end("Lenta", phase: "assign", detail: "changed=\(mergedChanged)")
#if DEBUG
            if ReactionDiagnosticsLogger.shared.isEnabled {
                ReactionDiagnosticsLogger.shared.log(
                    stage: "scroll_anchor",
                    messageId: "",
                    spaceId: space.id,
                    createdTime: nil,
                    loadedVia: nil,
                    fields: [
                        "event": "poll_assign",
                        "changed": mergedChanged,
                        "messagesCount": merged.count,
                        "source": "poll_timer_5s",
                    ]
                )
            }
#endif
            let sniffRequests = MediaDimensionSniff.requests(for: merged)
            if !sniffRequests.isEmpty {
                Task { await MediaDimensionSniffer.shared.enqueue(sniffRequests) }
            }
            // Skip expensive encode+write when poll produced no changes.
            if mergedChanged {
                let cachedCount = merged.count
                PerfBeacon.start("Lenta", phase: "cacheWrite")
                MessageCache.shared.set(merged, forSpaceId: space.id) {
                    PerfBeacon.end("Lenta", phase: "cacheWrite", detail: "count=\(cachedCount)")
                }
            }

        } catch {
            if messages.isEmpty {
                errorMessage = L.str("err.load.messages", error.localizedDescription)
                print("❌ \(errorMessage!)")
            } else {
                print("⚠️ Could not refresh messages from network, keeping the live feed: \(error)")
            }
        }
        guard messageLoadGeneration[space.id] == generation,
              selectedSpace?.id == space.id else { return }
        if readyFeedID != space.id { readyFeedID = space.id }
        await ArchiveStore.shared.merge(spaceId: space.id, spaceName: space.name, messages: messages)
        PerfBeacon.end("Lenta", phase: "loadMessages", detail: space.name)
    }

    /// Applies the newest known reaction list to a message. `reactionCache` is
    /// authoritative because `applyReactions` updates it alongside the UI.
    private func messageWithCurrentReactions(_ message: Message) -> Message {
        let shortId = message.id.suffix(12)
        if let reactions = reactionCache[message.id] {
            ReactionDiagnosticsLogger.shared.log(
                stage: "merge",
                messageId: message.id,
                spaceId: nil,
                createdTime: message.timestamp,
                loadedVia: nil,
                fields: [
                    "source": "cache",
                    "countBefore": message.reactions.count,
                    "countAfter": reactions.count,
                    "mergeAction": "apply",
                ]
            )
            var copy = message
            copy.reactions = reactions
            return copy
        }
        ReactionDiagnosticsLogger.shared.log(
            stage: "merge",
            messageId: message.id,
            spaceId: nil,
            createdTime: message.timestamp,
            loadedVia: nil,
            fields: [
                "source": "cache",
                "countBefore": message.reactions.count,
                "countAfter": message.reactions.count,
                "mergeAction": "miss",
            ]
        )
        return message
    }

    /// Combines a fresh newest page with the already loaded feed by message
    /// id. Older pages are kept, deleted messages are dropped when they fall
    /// inside the refreshed window, and the latest reaction cache is applied
    /// last so a poll cannot erase a reaction loaded a moment earlier.
    private func mergeFetchedMessages(_ fetched: [Message], into current: [Message]) -> [Message] {
        let fetchedIDs = Set(fetched.map(\.id))
        let oldestFetched = fetched.map(\.timestamp).min()

        var older: [Message] = []
        if let oldestFetched {
            older = current.filter { message in
                !fetchedIDs.contains(message.id) && message.timestamp < oldestFetched
            }
        }

        var seen = Set<String>()
        return (fetched + older)
            .filter { seen.insert($0.id).inserted }
            .map(messageWithCurrentReactions)
    }

    /// Loads one more page of older messages and appends it to the feed.
    /// Uses the page cursor captured when the current space was first loaded.
    func loadPreviousMessages() async {
        guard let service = chatService,
              let space = selectedSpace,
              !isLoadingPreviousMessages,
              hasMoreMessages,
              let pageToken = messagesPageToken, !pageToken.isEmpty else {
            return
        }
        isLoadingPreviousMessages = true
        defer { isLoadingPreviousMessages = false }

        do {
            let page = try await service.fetchMessages(spaceId: space.id, pageToken: pageToken)
            guard selectedSpace?.id == space.id, messagesSpaceId == space.id else { return }
            MessageHistoryStore.shared.upsertMessages(page.history)
            let existingIds = Set(messages.map(\.id))
            var older = page.messages.filter { !existingIds.contains($0.id) }
            guard !older.isEmpty else {
                hasMoreMessages = false
                return
            }
            
            let senderIds = Set(older.compactMap { $0.senderId }.filter { !$0.isEmpty })
            await nameResolver.resolve(userIds: senderIds)
            for var msg in older {
                if let senderId = msg.senderId, !msg.isFromMe {
                    msg.authorName = nameResolver.displayName(for: senderId)
                } else {
                    msg.authorName = currentUserDisplayName
                }
                if let cached = reactionCache[msg.id] {
                    msg.reactions = cached
                }
            }
            
            // A poll may have merged some of these messages while names were
            // resolving, so de-duplicate against the current feed again.
            guard selectedSpace?.id == space.id, messagesSpaceId == space.id else { return }
            var seen = Set(messages.map(\.id))
            let unique = older
                .filter { seen.insert($0.id).inserted }
                .map(messageWithCurrentReactions)
            messages.append(contentsOf: unique)
            invalidateThreadInfo()
            messagesPageToken = page.nextPageToken
            hasMoreMessages = page.nextPageToken != nil

#if DEBUG
            let pipelineMessages = messages
            let pipelineSpaceId = space.id
            Task.detached(priority: .utility) { [feedPipeline] in
                await feedPipeline.ingest(spaceId: pipelineSpaceId, messages: pipelineMessages, source: "loadPrevious")
            }
#endif

            await ArchiveStore.shared.merge(spaceId: space.id, spaceName: space.name, messages: messages)
            PerfBeacon.mark("Lenta", phase: "loadPrevious", detail: "added=\(unique.count), total=\(messages.count)")
        } catch {
            guard !isCancellation(error) else { return }
            print("❌ Failed to load previous messages: \(error)")
            errorMessage = L.str("err.load.previous", error.localizedDescription)
        }
    }

    /// Rewrites messages authored by the legacy "Native Mac Client" marker so
    /// they read as coming from the current user.
    private func normalizeMessagesForDisplay(_ messages: [Message]) -> [Message] {
        messages.map { message in
            guard message.authorName.trimmingCharacters(in: .whitespacesAndNewlines) == "Native Mac Client" else {
                return message
            }
            
            return Message(
                id: message.id,
                text: message.text,
                authorName: currentUserDisplayName,
                isFromMe: true,
                timestamp: message.timestamp,
                attachments: message.attachments,
                senderId: nil,
                reactions: message.reactions,
                quotedMessage: message.quotedMessage,
                forwardedMessage: message.forwardedMessage,
                lastUpdateTime: message.lastUpdateTime,
                threadName: message.threadName,
                threadKey: message.threadKey,
                isThreadReply: message.isThreadReply
            )
        }
    }
    
    /// Sends a plain text message to the selected space and reloads messages.
    @discardableResult
    func sendMessage(_ text: String) async -> Bool {
        guard let service = chatService, let space = selectedSpace else { return false }
        do {
            try await service.sendMessage(spaceId: space.id, text: text)
            await loadMessages(for: space)
            return true
        } catch {
            errorMessage = L.str("err.send", error.localizedDescription)
            print("❌ \(errorMessage!)")
            return false
        }
    }
    
    /// Resets all caches and stops every background task (used on sign-out).
    func clearData() {
        pinCache.removeAll()
        spaces = []
        messages = []
        invalidateThreadInfo()
        selectedSpace = nil
        chatService = nil
        errorMessage = nil
        isLoading = false
        sentNotificationIds.removeAll()
        lastKnownIncoming.removeAll()
        threadReadMarks.removeAll()
        invalidateThreadInfo()
        stopPolling()
        syncWarning = nil
        stopTokenRefreshTimer()
        stopBackgroundRefresh()
        stopSpacesRefresh()
        scheduledMessagesService.stop()
        directChatUserMapping.removeAll()
        reactionCache.removeAll()
        loadingReactionMessageIds.removeAll()
        reactionMutationRevision.removeAll()
        togglingReactionMessageIds.removeAll()
        reactionMutationGraceUntil.removeAll()
        messageLoadGeneration.removeAll()
        messagesSpaceId = nil
        nameResolver.clearCache()
        nameResolverSubscription?.cancel()
        updateDockBadge()
        print("🧹 Data cleared")
    }
    

    /// Returns the cached display name for a user, or a short-ID fallback while
    /// the real name is being resolved asynchronously in the background.
    func getUserName(userId: String) -> String {
        let fallback = nameResolver.displayName(for: userId)
        Task { await nameResolver.resolve(userIds: [userId]) }
        return fallback
    }

    /// Best-effort display name for the current user: local override, Google
    /// account name, e-mail, user ID, and finally the legacy marker.
    private var currentUserDisplayName: String {
        let localDisplayName = ConfigManager.shared.localDisplayName
        if isUsablePersonName(localDisplayName) {
            return localDisplayName
        }
        if isUsablePersonName(currentUserName) {
            return currentUserName
        }
        if !currentUserEmail.isEmpty {
            return currentUserEmail
        }
        if !currentUserId.isEmpty {
            return currentUserId
        }
        return "Native Mac Client"
    }

    /// Returns whether a name is meaningful enough to display (not empty, not a
    /// known placeholder like "Native Mac Client" or the localized unknown-user
    /// fallback).
    private func isUsablePersonName(_ name: String?) -> Bool {
        guard let name else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed != "Native Mac Client" && trimmed != L.str("user.unknown")
    }
    
    /// Uploads a file attachment to the service for the given space.
    func uploadFile(fileURL: URL, to spaceId: String) async throws -> String {
        guard let service = chatService else { throw NSError(domain: "Chat", code: 0, userInfo: [NSLocalizedDescriptionKey: "Service not configured"]) }
        return try await service.uploadFile(fileURL: fileURL, to: spaceId)
    }

    /// Creates a new space, inserts it at the top of the list and opens it.
    func createSpace(name: String, type: ChatSpace.SpaceType) async -> Bool {
        guard let service = chatService else { return false }
        do {
            let created = try await service.createSpace(name: name, type: type)
            spaces.insert(created, at: 0)
            selectedSpace = created
            await loadMessages(for: created)
            return true
        } catch {
            errorMessage = L.str("err.create.chat", error.localizedDescription)
            print("❌ \(errorMessage!)")
            return false
        }
    }

    /// Opens (or creates) a direct chat with a user, selecting it for display.
    func openDirectChat(with userId: String) async {
        guard let service = chatService else { return }
        
        for space in spaces where space.type == .direct {
            if directChatUserMapping[space.id] == userId {
                selectedSpace = space
                await loadMessages(for: space)
                return
            }
            
            if let members = try? await service.fetchSpaceMembers(spaceId: space.id),
               members.contains(userId) {
                directChatUserMapping[space.id] = userId
                saveMapping()
                selectedSpace = space
                await loadMessages(for: space)
                return
            }
        }
        
        do {
            let created = try await service.createDirectChat(with: userId)
            spaces.insert(created, at: 0)
            directChatUserMapping[created.id] = userId
            saveMapping()
            selectedSpace = created
            await loadMessages(for: created)
        } catch {
            errorMessage = L.str("err.open.chat", error.localizedDescription)
            print("❌ \(errorMessage!)")
        }
    }

    /// Loads the members of a space (cached after the first call) and populates
    /// Cache of DM message-request state per space (current user INVITED / JOINED / etc).
    private var messageRequestStateCache: [String: MessageRequestState] = [:]
    /// Own membership resource name per space (used by Debug API-accept experiment).
    private var myMembershipNameBySpace: [String: String] = [:]

    enum MessageRequestState: String {
        case unknown
        case invited      // current user is INVITED (incoming message request)
        case joined       // current user is JOINED
        case notInvited   // explicit state other than INVITED/JOINED
    }

    /// the shared known-people cache for search.
    func loadMembers(for spaceId: String) async {
        let members: [ChatUser]
        let isDM = spaces.first(where: { $0.id == spaceId })?.type == .direct
        if let cached = memberCache[spaceId], !isDM {
            members = cached
        } else {
            guard let service = chatService else { return }
            do {
                // DM message-request detection requires showInvited=true.
                let fetched = try await service.fetchSpaceMemberUsers(spaceId: spaceId, showInvited: isDM)
                await nameResolver.resolve(userIds: Set(fetched.map { $0.id }))
                let enriched = await enrichUsersWithEmails(fetched)
                let enrichedMembers = applyResolvedProfiles(enriched)
                memberCache[spaceId] = enrichedMembers
                for member in enrichedMembers {
                    rememberKnownPerson(member)
                }
                members = enrichedMembers
            } catch {
                print("❌ Failed to load members: \(error)")
                if selectedSpace?.id == spaceId {
                    currentSpaceMembers = []
                }
                return
            }
        }

        // A direct chat whose counterpart is still `INVITED` is a chat request
        // that hasn't been accepted yet — sending messages will be blocked.
        if let idx = spaces.firstIndex(where: { $0.id == spaceId && $0.type == .direct }) {
            let other = members.first(where: { $0.id != currentUserId })
            spaces[idx].isRequestPending = (other?.membershipState == "INVITED")
        }
        if isDM {
            applyMessageRequestState(from: members, spaceId: spaceId, reason: "loadMembers")
        }
        if selectedSpace?.id == spaceId {
            currentSpaceMembers = members
        }
    }

    /// Whether the currently selected chat is a DM request that the other user has
    /// not accepted yet (sending is blocked until they do).
    var selectedSpaceIsRequestPending: Bool {
        guard let id = selectedSpace?.id else { return false }
        return spaces.first(where: { $0.id == id })?.isRequestPending ?? false
    }

    /// Incoming message request: current user is INVITED in selected DM.
    var selectedSpaceIsIncomingMessageRequest: Bool {
        guard let id = selectedSpace?.id else { return false }
        return messageRequestStateCache[id] == .invited
    }

    /// Display name for the other person in a DM request banner.
    func messageRequestDisplayName(for space: ChatSpace) -> String {
        let spaceId = space.id
        if let members = memberCache[spaceId],
           let other = members.first(where: { $0.id != currentUserId }) {
            if let name = other.displayName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name
            }
            if let email = other.email, !email.isEmpty { return email }
        }
        let trimmed = space.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return L.str("message.request.unknown_user")
    }

    /// Re-checks DM membership state from API (showInvited=true). Caches result per space.
    func refreshMessageRequestState(for spaceId: String, reason: String) async {
        guard let space = spaces.first(where: { $0.id == spaceId }), space.type == .direct else { return }
        guard let service = chatService else { return }
        do {
            let members = try await service.fetchSpaceMemberUsers(spaceId: spaceId, showInvited: true)
            memberCache[spaceId] = applyResolvedProfiles(await enrichUsersWithEmails(members))
            // Keep raw members for state detection (state is on raw member objects).
            applyMessageRequestState(from: members, spaceId: spaceId, reason: reason)
            if selectedSpace?.id == spaceId {
                currentSpaceMembers = memberCache[spaceId] ?? []
            }
        } catch {
            print("⚠️ [MessageRequest] state check failed space=\(spaceId) reason=\(reason) error=\(error.localizedDescription)")
        }
    }

    private func applyMessageRequestState(from members: [ChatUser], spaceId: String, reason: String) {
        guard let me = members.first(where: { $0.id == currentUserId }) else {
            // Do not guess: if our own membership is not present, keep unknown.
            print("ℹ️ [MessageRequest] no self membership found space=\(spaceId) reason=\(reason) currentUserKnown=\(!currentUserId.isEmpty)")
            return
        }
        if let membershipName = me.membershipName {
            myMembershipNameBySpace[spaceId] = membershipName
        }
        let rawState = (me.membershipState ?? "UNKNOWN").uppercased()
        let state: MessageRequestState
        switch rawState {
        case "INVITED": state = .invited
        case "JOINED": state = .joined
        default: state = .notInvited
        }
        let previous = messageRequestStateCache[spaceId]
        messageRequestStateCache[spaceId] = state
        if let idx = spaces.firstIndex(where: { $0.id == spaceId }) {
            spaces[idx].isIncomingMessageRequest = (state == .invited)
        }
        print("ℹ️ [MessageRequest] state=\(rawState) mapped=\(state.rawValue) previous=\(previous?.rawValue ?? "nil") reason=\(reason) space=\(spaceId)")
    }

    /// Recheck selected DM request state (used on foreground return / web-accept return).
    func refreshSelectedMessageRequestState(reason: String) async {
        guard let space = selectedSpace, space.type == .direct else { return }
        await refreshMessageRequestState(for: space.id, reason: reason)
    }

    /// URL for opening this DM in official Google Chat web.
    func webChatURL(for spaceId: String) -> URL? {
        let shortId = spaceId.replacingOccurrences(of: "spaces/", with: "")
        guard !shortId.isEmpty else { return nil }
        // Format requested by task: https://chat.google.com/dm/<space id>
        // (uses short space id without "spaces/" prefix; verify in practice).
        return URL(string: "https://chat.google.com/dm/\(shortId)")
    }

    /// Opens the DM in web browser for manual accept/block.
    func openMessageRequestInWeb(spaceId: String) {
        guard let url = webChatURL(for: spaceId) else { return }
        print("ℹ️ [MessageRequest] open_web url=\(url.absoluteString) space=\(spaceId)")
        NSWorkspace.shared.open(url)
    }

#if DEBUG
    /// Debug-only explicit experiment. Never called automatically.
    func runDebugAcceptMessageRequestExperiment() async {
        guard let space = selectedSpace, space.type == .direct else {
            showDebugAlert(title: "Message request experiment", message: "Open a DM chat first.")
            return
        }
        let state = messageRequestStateCache[space.id]?.rawValue ?? "unknown"
        let confirmed = confirmDebugAction(
            title: "Try accept message request via API?",
            message: "This will send real API request(s) for the selected DM.\nSpace: \(space.id)\nCached state: \(state)\nNo automatic retry.\n\nProceed only if you intend to test this space.",
            confirmTitle: "Run experiment"
        )
        guard confirmed else {
            print("🧪 [MessageRequest][Experiment] cancelled by user space=\(space.id)")
            return
        }
        let result = await debugTryAcceptMessageRequestViaAPI(spaceId: space.id)
        writeMessageRequestExperimentResult(spaceId: space.id, state: state, result: result)
        showDebugAlert(title: "Message request experiment result", message: result)
    }

    /// Debug-only explicit experiment. Never called automatically.
    func debugTryAcceptMessageRequestViaAPI(spaceId: String) async -> String {
        guard let service = chatService else { return "No chat service" }
        guard !currentUserId.isEmpty else { return "No current user id" }
        var lines: [String] = []
        let startedAt = ISO8601DateFormatter().string(from: Date())
        print("🧪 [MessageRequest][Experiment] start space=\(spaceId) at=\(startedAt)")

        let createResult = await service.tryAcceptMessageRequestViaCreate(spaceId: spaceId, userId: currentUserId)
        logExperimentResult(createResult, spaceId: spaceId)
        lines.append(formatExperimentResult(createResult))

        if let membershipName = myMembershipNameBySpace[spaceId] {
            let patchResult = await service.tryAcceptMessageRequestViaPatch(membershipName: membershipName)
            logExperimentResult(patchResult, spaceId: spaceId)
            lines.append(formatExperimentResult(patchResult))
        } else {
            lines.append("patch: skipped (no own membership name cached)")
            print("🧪 [MessageRequest][Experiment] patch skipped: no own membership name")
        }

        await refreshMessageRequestState(for: spaceId, reason: "after_api_experiment")
        return lines.joined(separator: "\n---\n")
    }

    private func logExperimentResult(_ r: GoogleChatService.MembershipAcceptExperimentResult, spaceId: String) {
        print("🧪 [MessageRequest][Experiment] space=\(spaceId) method=\(r.method) httpStatus=\(r.httpStatus) error.status=\(r.errorStatus ?? "nil") error.message=\(r.errorMessage ?? "nil") body=\(r.rawBody)")
    }

    private func formatExperimentResult(_ r: GoogleChatService.MembershipAcceptExperimentResult) -> String {
        "method=\(r.method)\nhttpStatus=\(r.httpStatus)\nerror.status=\(r.errorStatus ?? "nil")\nerror.message=\(r.errorMessage ?? "nil")\nbody=\(r.rawBody)"
    }

    private func confirmDebugAction(title: String, message: String, confirmTitle: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showDebugAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func writeMessageRequestExperimentResult(spaceId: String, state: String, result: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let entry = """

        ## Experiment run \(ts)
        - space: \(spaceId)
        - cached_state_before: \(state)
        - result:
        ```
        \(result)
        ```
        """
        let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/GogolChat")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("message_request_experiment.md")
        if let existing = try? String(contentsOf: file, encoding: .utf8) {
            try? (existing + entry).write(to: file, atomically: true, encoding: .utf8)
        } else {
            let header = "# Message Request API Experiment Log\n"
            try? (header + entry).write(to: file, atomically: true, encoding: .utf8)
        }
        print("🧪 [MessageRequest][Experiment] saved to \(file.path)")
    }
#endif

    /// Merges People-API-resolved names, photos and e-mails into member cards.
    private func applyResolvedProfiles(_ users: [ChatUser]) -> [ChatUser] {
        users.map { user in
            guard let profile = nameResolver.profiles[user.id] else { return user }
            let resolvedName = profile.displayName
            let resolvedURL = profile.photoURL.flatMap(URL.init(string:))
            let resolvedEmail = profile.email
            if user.displayName == resolvedName && user.avatarURL == resolvedURL && (user.email == resolvedEmail || resolvedEmail == nil) {
                return user
            }
            return ChatUser(
                id: user.id,
                email: user.email ?? resolvedEmail,
                displayName: resolvedName ?? user.displayName,
                avatarURL: resolvedURL ?? user.avatarURL,
                membershipName: user.membershipName,
                membershipState: user.membershipState
            )
        }
    }

    /// Indexes a user into the local searchable cache (skipping the current user).
    private func rememberKnownPerson(_ user: ChatUser) {
        guard !user.id.isEmpty, user.id != currentUserId else { return }
        knownPeopleCache[user.id] = user
    }

    /// One-time warm-up of the search index: loads the full contact list plus the
    /// members of every space (in parallel), enriching each user with e-mails.
    private func preparePeopleSearch() async {
        guard !peopleSearchPrepared else { return }
        peopleSearchPrepared = true
        
        if let service = chatService,
           let contacts = try? await service.fetchAllContacts() {
            for contact in contacts {
                rememberKnownPerson(contact)
            }
        }
        
        guard let service = chatService else { return }
        let spaceIds = spaces.map { $0.id }
        let loaded: [String: [ChatUser]] = await withTaskGroup(of: (String, [ChatUser])?.self) { group in
            for spaceId in spaceIds where memberCache[spaceId] == nil {
                group.addTask {
                    guard let members = try? await service.fetchSpaceMemberUsers(spaceId: spaceId) else {
                        return nil
                    }
                    return (spaceId, members)
                }
            }
            var result: [String: [ChatUser]] = [:]
            for await item in group {
                if let item {
                    result[item.0] = item.1
                }
            }
            return result
        }
        
        for (spaceId, members) in loaded {
            let enriched = await enrichUsersWithEmails(members)
            await nameResolver.resolve(userIds: Set(enriched.map { $0.id }))
            let resolved = applyResolvedProfiles(enriched)
            memberCache[spaceId] = resolved
            for member in resolved {
                rememberKnownPerson(member)
            }
        }
    }

    /// Searches the local index of known people by e-mail, name or user ID.
    func searchUsers(query: String) async -> [ChatUser] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let q = trimmed.lowercased()
        
        await preparePeopleSearch()
        
        let results = knownPeopleCache.values.filter { user in
            guard user.id != currentUserId else { return false }
            let email = (user.email ?? "").lowercased()
            let name = (user.displayName ?? "").lowercased()
            let id = user.id.lowercased()
            return email.contains(q) || name.contains(q) || id.contains(q)
        }
        
        return results.sorted {
            let lhs = $0.email ?? $0.displayTitle
            let rhs = $1.email ?? $1.displayTitle
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }
    }

    /// Fills missing e-mails for a list of users using the cached values or the
    /// People API, so display and search can rely on e-mail addresses.
    private func enrichUsersWithEmails(_ users: [ChatUser]) async -> [ChatUser] {
        var result: [ChatUser] = []
        for user in users {
            if let email = user.email, !email.isEmpty {
                userEmailCache[user.id] = email
                result.append(user)
                continue
            }
            
            if let cachedEmail = userEmailCache[user.id], !cachedEmail.isEmpty {
                result.append(ChatUser(id: user.id, email: cachedEmail, displayName: user.displayName, avatarURL: user.avatarURL, membershipName: user.membershipName))
                continue
            }
            
            if let resolverEmail = nameResolver.profiles[user.id]?.email, !resolverEmail.isEmpty {
                userEmailCache[user.id] = resolverEmail
                result.append(ChatUser(id: user.id, email: resolverEmail, displayName: user.displayName, avatarURL: user.avatarURL, membershipName: user.membershipName))
                continue
            }
            
            do {
                let email = try await chatService?.fetchUserEmail(userId: user.id) ?? ""
                if !email.isEmpty {
                    userEmailCache[user.id] = email
                    result.append(ChatUser(id: user.id, email: email, displayName: user.displayName, avatarURL: user.avatarURL, membershipName: user.membershipName))
                    continue
                }
            } catch {
                print("⚠️ Could not get email for \(user.id): \(error)")
            }
            
            result.append(user)
        }
        return result
    }

    /// The resolved API ID of the current user (`users/...`).
    var myUserId: String {
        currentUserId
    }

    /// Adds a user as a member of a space and refreshes the member list.
    func addMember(_ user: ChatUser, to spaceId: String) async {
        guard let service = chatService else { return }
        do {
            _ = try await service.createMembership(spaceId: spaceId, userId: user.id)
            memberCache.removeValue(forKey: spaceId)
            await loadMembers(for: spaceId)
        } catch {
            errorMessage = L.str("err.add.member", error.localizedDescription)
            print("❌ \(errorMessage!)")
        }
    }

    /// Removes a user from a space and updates the local member list.
    func removeMember(_ user: ChatUser, from spaceId: String) async {
        guard let service = chatService else { return }
        guard let membershipName = user.membershipName else {
            errorMessage = L.str("err.remove.member.noData")
            return
        }
        do {
            try await service.deleteMembership(membershipName: membershipName)
            memberCache.removeValue(forKey: spaceId)
            currentSpaceMembers.removeAll { $0.id == user.id }
        } catch {
            errorMessage = L.str("err.remove.member", error.localizedDescription)
            print("❌ \(errorMessage!)")
        }
    }

    /// Makes the current user leave a space and clears it from the UI.
    func leaveSpace(_ spaceId: String) async {
        guard let service = chatService else { return }
        let myMembership = currentSpaceMembers.first { $0.id == currentUserId }?.membershipName
        do {
            if let myMembership {
                try await service.deleteMembership(membershipName: myMembership)
            } else {
                try await service.deleteMembershipByUserId(spaceId: spaceId, userId: currentUserId)
            }
            spaces.removeAll { $0.id == spaceId }
            ConfigManager.shared.removePin(spaceId)
            memberCache.removeValue(forKey: spaceId)
            if selectedSpace?.id == spaceId {
                selectedSpace = nil
                messages = []
                invalidateThreadInfo()
                currentSpaceMembers = []
            }
        } catch {
            errorMessage = L.str("err.leave.chat", error.localizedDescription)
            print("❌ \(errorMessage!)")
        }
    }

    /// Sends a message, optionally with uploaded attachments and/or a quoted
    /// message, then reloads the space so the new message appears immediately.
    /// When `threadTarget` is set the message is posted as a thread reply and
    /// the composer's target is consumed.
    @discardableResult
    func sendMessage(_ text: String, attachments: [String] = [], quotedMessageId: String? = nil, quotedLastUpdateTime: String? = nil, threadTarget: ThreadReplyTarget? = nil) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let service = chatService, let space = selectedSpace else { return false }
        let thread = threadTarget?.serviceTarget
        do {
            if attachments.isEmpty {
                try await service.sendMessage(spaceId: space.id, text: trimmed, quotedMessageId: quotedMessageId, quotedLastUpdateTime: quotedLastUpdateTime, thread: thread)
            } else {
                try await service.sendMessageWithAttachments(spaceId: space.id, text: trimmed, attachmentUploadTokens: attachments, quotedMessageId: quotedMessageId, quotedLastUpdateTime: quotedLastUpdateTime, thread: thread)
            }
            await loadMessages(for: space)
            if let threadTarget {
                // The reply only becomes visible once its thread is expanded:
                // `conversationMessages` hides replies whose root is loaded.
                // A target addressed by `threadKey` does not carry the final
                // thread name, so reconstruct it from the space and the key —
                // that is the name Google Chat derives for a new thread.
                threadReplyTarget = nil
                if let name = effectiveThreadName(for: threadTarget, spaceId: space.id), !name.isEmpty {
                    expandedThreadNames.insert(name)
                    invalidateThreadInfo()
                    await loadThreadReplies(named: name)
                }
            }
            return true
        } catch {
            if let nsError = error as NSError?, nsError.domain == "GoogleChatSend", nsError.code == 403 {
                errorMessage = L.str("err.send.permission")
            } else {
                errorMessage = L.str("err.send", error.localizedDescription)
            }
            print("❌ \(errorMessage!)")
            return false
        }
    }

    /// Sends a scheduled message whose time has arrived, reusing the existing
    /// upload + send path. Attachment files are re-uploaded at fire time
    /// (upload tokens are short-lived); missing files are skipped. Returns
    /// whether the queue entry can be removed.
    func sendScheduledMessage(_ message: ScheduledMessage) async -> Bool {
        guard let service = chatService,
              let space = spaces.first(where: { $0.id == message.spaceId }) else {
            return false
        }
        var tokens: [String] = []
        for path in message.attachmentFileURLs {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            do {
                tokens.append(try await uploadFile(fileURL: URL(fileURLWithPath: path), to: space.id))
            } catch {
                print("⚠️ Failed to upload scheduled attachment \(path): \(error)")
            }
        }
        let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if tokens.isEmpty {
                try await service.sendMessage(
                    spaceId: space.id,
                    text: trimmed,
                    quotedMessageId: message.quotedMessageId,
                    quotedLastUpdateTime: message.quotedLastUpdateTime
                )
            } else {
                try await service.sendMessageWithAttachments(
                    spaceId: space.id,
                    text: trimmed,
                    attachmentUploadTokens: tokens,
                    quotedMessageId: message.quotedMessageId,
                    quotedLastUpdateTime: message.quotedLastUpdateTime
                )
            }
            await loadMessages(for: space)
            return true
        } catch {
            print("❌ Failed to send scheduled message: \(error)")
            return false
        }
    }

    /// Queues a message to be sent later (max one per space; date must be in
    /// the future). Returns whether the message was scheduled.
    func scheduleMessage(spaceId: String, text: String, attachments: [URL], quotedMessageId: String?, quotedLastUpdateTime: String?, at date: Date) -> Bool {
        guard date > Date(),
              ScheduledMessageStore.shared.message(forSpaceId: spaceId) == nil else {
            return false
        }
        ScheduledMessageStore.shared.schedule(ScheduledMessage(
            id: UUID().uuidString,
            spaceId: spaceId,
            text: text,
            attachmentFileURLs: attachments.map(\.path),
            quotedMessageId: quotedMessageId,
            quotedLastUpdateTime: quotedLastUpdateTime,
            scheduledAt: date,
            status: .pending
        ))
        print("⏰ Scheduled message for \(spaceId) at \(date)")
        return true
    }

    /// Cancels the scheduled (or overdue) message of a space, freeing the slot.
    func cancelScheduledMessage(in spaceId: String) {
        ScheduledMessageStore.shared.remove(spaceId: spaceId)
    }

    /// Called when a chat containing an overdue scheduled message is opened:
    /// the entry blinks and then removes itself after ~10 seconds without
    /// sending and without user interaction.
    func handleScheduledForOpenedSpace(_ spaceId: String) {
        guard ScheduledMessageStore.shared.message(forSpaceId: spaceId)?.status == .overdue else { return }
        Task {
            try? await Task.sleep(for: .seconds(10))
            ScheduledMessageStore.shared.remove(spaceId: spaceId)
        }
    }

    /// Updates the text of an existing message and reloads the thread.
    @discardableResult
    func updateMessage(_ message: Message, text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != message.text else { return false }
        guard let service = chatService, let space = selectedSpace else { return false }
        do {
            try await service.updateMessage(messageName: message.id, newText: trimmed)
            await loadMessages(for: space)
            return true
        } catch {
            errorMessage = L.str("err.send", error.localizedDescription)
            print("❌ \(errorMessage!)")
            return false
        }
    }

    /// Deletes an existing message and reloads the thread.
    @discardableResult
    func deleteMessage(_ message: Message) async -> Bool {
        guard let service = chatService, let space = selectedSpace else { return false }
        do {
            try await service.deleteMessage(messageName: message.id)
            pinCache[space.id]?.remove(message.id)
            await loadMessages(for: space)
            return true
        } catch {
            errorMessage = L.str("err.send", error.localizedDescription)
            print("❌ \(errorMessage!)")
            return false
        }
    }

    /// Notifies the reaction viewport controller that a message became visible
    /// (so lazy reaction loading can trigger).
    func markReactionViewportVisible(id: String) {
        let spaceId = selectedSpace?.id
        ReactionDiagnosticsLogger.shared.log(
            stage: "decision",
            messageId: id,
            spaceId: spaceId,
            createdTime: nil,
            loadedVia: "viewport",
            fields: [
                "decision": "load",
                "reason": "viewport_visible",
            ]
        )
        reactionViewportController.markVisible(id: id)
        Task { await processReactionLoadQueue() }
    }

    /// Notifies the reaction viewport controller that a message left the viewport.
    func markReactionViewportHidden(id: String) {
        let spaceId = selectedSpace?.id
        ReactionDiagnosticsLogger.shared.log(
            stage: "decision",
            messageId: id,
            spaceId: spaceId,
            createdTime: nil,
            loadedVia: "viewport",
            fields: [
                "decision": "skip",
                "reason": "viewport_hidden",
            ]
        )
        reactionViewportController.markHidden(id: id)
    }

    /// Loads reactions for a message (unless cached, or unless `force` is set),
    /// then applies them to the display list.
    ///
    /// Загрузка выполняется в независимой Task и не отменяется при
    /// markHidden / повторном markVisible. Отменяется только при смене
    /// пространства или остановке polling.
    func loadReactions(for messageId: String, force: Bool = false) async {
        let shortId = messageId.suffix(12)
        let startTime = Date()
        let spaceId = selectedSpace?.id

        // --- Состояние загрузки ---
        let currentState = reactionLoadState[messageId] ?? .notLoaded

        if !force {
            switch currentState {
            case .loaded:
                if let cached = reactionCache[messageId] {
                    applyReactions(cached, to: messageId)
                }
                return
            case .loading:
                // Уже в полёте — дедупликация
                ReactionDiagnosticsLogger.shared.log(
                    stage: "decision",
                    messageId: messageId,
                    spaceId: spaceId,
                    createdTime: nil,
                    loadedVia: force ? "poll" : "viewport",
                    fields: [
                        "decision": "skip",
                        "reason": "already_loading",
                    ]
                )
                return
            case .failed(let retryAfter, let attempts):
                if attempts >= 3 {
                    return // Максимум попыток исчерпан
                }
                if Date() < retryAfter {
                    return // Ещё не время для повтора
                }
                // Повтор после истечения паузы
            case .notLoaded:
                break
            }
        }

        // --- Очередь и параллельность ---
        if reactionInflightCount >= reactionMaxInflight {
            if !reactionLoadQueue.contains(messageId) {
                reactionLoadQueue.append(messageId)
            }
            ReactionDiagnosticsLogger.shared.log(
                stage: "decision",
                messageId: messageId,
                spaceId: spaceId,
                createdTime: nil,
                loadedVia: force ? "poll" : "viewport",
                fields: [
                    "decision": "skip",
                    "reason": "queue_full",
                    "inflight": reactionInflightCount,
                ]
            )
            return
        }

        reactionLoadState[messageId] = .loading
        reactionInflightCount += 1

        let task = Task { [weak self] in
            guard let self, let service = self.chatService else { return }
            do {
                let reactions = try await service.fetchReactions(messageId: messageId)
                try Task.checkCancellation()
                let durationMs = Int(Date().timeIntervalSince(startTime) * 1000)

                // --- Успешный ответ ---
                self.reactionInflightCount -= 1
                self.reactionLoadState[messageId] = .loaded
                self.reactionRetryAttempts[messageId] = 0
                self.reactionStatSuccess += 1
                if let spaceId {
                    var stat = self.reactionStatBySpace[spaceId] ?? (0, 0, 0)
                    stat.success += 1
                    self.reactionStatBySpace[spaceId] = stat
                }

                ReactionDiagnosticsLogger.shared.log(
                    stage: "api",
                    messageId: messageId,
                    spaceId: spaceId,
                    createdTime: nil,
                    loadedVia: force ? "poll" : "viewport",
                    fields: [
                        "httpStatus": 200 as Any,
                        "durationMs": durationMs,
                        "elementCount": reactions.count,
                        "hasNextPageToken": false as Any,
                        "errorCode": NSNull(),
                        "errorStatus": NSNull(),
                        "retryAfter": NSNull(),
                        "fullMessageId": messageId,
                    ]
                )
                ReactionDiagnosticsLogger.shared.log(
                    stage: "api",
                    messageId: messageId,
                    spaceId: spaceId,
                    createdTime: nil,
                    loadedVia: force ? "poll" : "viewport",
                    fields: [
                        "fetchedCount": reactions.count,
                        "fullMessageId": messageId,
                    ]
                )

                // Пустой список только после успешного ответа.
                applyReactions(reactions, to: messageId, allowEmpty: ChatSyncMode.current == .spaceEvents)

                // Обрабатываем очередь
                await self.processReactionLoadQueue()
            } catch {
                self.reactionInflightCount -= 1
                let nsError = error as NSError
                let durationMs = Int(Date().timeIntervalSince(startTime) * 1000)

                if nsError.code == NSURLErrorCancelled {
                    // Отмена — не ошибка, не лечим повтором.
                    // Состояние возвращаем в notLoaded, чтобы можно было повторить позже.
                    self.reactionLoadState[messageId] = .notLoaded
                    self.reactionStatCancelled += 1
                    if let spaceId {
                        var stat = self.reactionStatBySpace[spaceId] ?? (0, 0, 0)
                        stat.cancelled += 1
                        self.reactionStatBySpace[spaceId] = stat
                    }

                    ReactionDiagnosticsLogger.shared.log(
                        stage: "api",
                        messageId: messageId,
                        spaceId: spaceId,
                        createdTime: nil,
                        loadedVia: force ? "poll" : "viewport",
                        fields: [
                            "durationMs": durationMs,
                            "elementCount": 0,
                            "errorCode": nsError.code,
                            "errorStatus": "cancelled",
                            "fullMessageId": messageId,
                            "cancellationReason": "task_cancelled",
                        ]
                    )
                    await self.processReactionLoadQueue()
                    return
                }

                // Сетевая ошибка / 429 / 5xx — повтор с backoff.
                let attempts = (self.reactionRetryAttempts[messageId] ?? 0) + 1
                self.reactionRetryAttempts[messageId] = attempts

                if attempts >= 3 {
                    self.reactionLoadState[messageId] = .failed(retryAfter: .distantPast, attempts: attempts)
                    ReactionDiagnosticsLogger.shared.log(
                        stage: "api",
                        messageId: messageId,
                        spaceId: spaceId,
                        createdTime: nil,
                        loadedVia: force ? "poll" : "viewport",
                        fields: [
                            "durationMs": durationMs,
                            "elementCount": 0,
                            "errorCode": nsError.code,
                            "errorStatus": nsError.localizedDescription,
                            "fullMessageId": messageId,
                            "maxAttemptsReached": true,
                        ]
                    )
                    await self.processReactionLoadQueue()
                    return
                }

                // Backoff: 2, 4, 8 сек
                let backoffSeconds = pow(2.0, Double(attempts))
                let retryAfter = Date().addingTimeInterval(backoffSeconds)
                self.reactionLoadState[messageId] = .failed(retryAfter: retryAfter, attempts: attempts)
                self.reactionStatRetried += 1
                if let spaceId {
                    var stat = self.reactionStatBySpace[spaceId] ?? (0, 0, 0)
                    stat.retried += 1
                    self.reactionStatBySpace[spaceId] = stat
                }

                ReactionDiagnosticsLogger.shared.log(
                    stage: "api",
                    messageId: messageId,
                    spaceId: spaceId,
                    createdTime: nil,
                    loadedVia: force ? "poll" : "viewport",
                    fields: [
                        "durationMs": durationMs,
                        "elementCount": 0,
                        "errorCode": nsError.code,
                        "errorStatus": nsError.localizedDescription,
                        "fullMessageId": messageId,
                        "retryAfter": backoffSeconds,
                        "attempt": attempts,
                    ]
                )

                // Планируем повторить через backoff
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(backoffSeconds))
                    await self?.processReactionLoadQueue()
                }

                await self.processReactionLoadQueue()
            }
        }

        reactionLoadTasks[messageId] = task
    }

    /// Обрабатывает очередь загрузки Reaktion — запускает до
    /// reactionMaxInflight одновременных запросов для видимых сообщений.
    private func processReactionLoadQueue() async {
        while reactionInflightCount < reactionMaxInflight,
              !reactionLoadQueue.isEmpty {
            let messageId = reactionLoadQueue.removeFirst()
            // Сообщение могло стать невидимым — пропускаем
            if !reactionViewportController.isVisible(id: messageId) {
                continue
            }
            // Уже загружается или загружено — пропускаем
            let state = reactionLoadState[messageId] ?? .notLoaded
            if state == .loading || state == .loaded {
                continue
            }
            await loadReactions(for: messageId, force: true)
        }
    }

    /// Сброс состояния загрузки для сообщения (например, при отмене).
    private func resetReactionLoadState(for messageId: String) {
        reactionLoadState[messageId] = .notLoaded
        reactionRetryAttempts[messageId] = nil
        reactionLoadTasks.removeValue(forKey: messageId)
    }

    /// Invalidates reaction GETs that started before a local mutation.
    private func beginReactionMutation(for messageId: String) -> Int {
        let next = (reactionMutationRevision[messageId] ?? 0) + 1
        reactionMutationRevision[messageId] = next
        return next
    }

    /// Ends a mutation, invalidating any GET that overlapped it even when that
    /// GET returns after this method.
    private func finishReactionMutation(for messageId: String, revision: Int) {
        if reactionMutationRevision[messageId] == revision {
            reactionMutationRevision[messageId] = revision + 1
        }
        reactionMutationGraceUntil[messageId] = Date().addingTimeInterval(2)
        togglingReactionMessageIds.remove(messageId)
    }

    /// Optimistically toggles the current user's reaction on a message, then
    /// reconciles with the operation response, restoring the old state on
    /// failure.
    ///
    /// No follow-up GET is made: the Chat API is eventually consistent, so an
    /// immediate read can legitimately return the state from before the write
    /// and make the user's own reaction disappear.
    func toggleReaction(messageId: String, emoji: String) async {
        let shortId = messageId.suffix(12)
        ReactionDiagnosticsLogger.shared.log(
            stage: "merge",
            messageId: messageId,
            spaceId: nil,
            createdTime: nil,
            loadedVia: "edit",
            fields: [
                "action": "toggle",
                "emoji": emoji,
                "service": chatService != nil,
            ]
        )
        guard let service = chatService else {
            ReactionDiagnosticsLogger.shared.log(
                stage: "merge",
                messageId: messageId,
                spaceId: nil,
                createdTime: nil,
                loadedVia: "edit",
                fields: [
                    "action": "toggle_abort",
                    "reason": "no_service",
                ]
            )
            return
        }
        let messageExists = messages.contains(where: { $0.id == messageId })
            || threadReplies.values.contains(where: { replies in
                replies.contains(where: { $0.id == messageId })
            })
        guard messageExists else {
            ReactionDiagnosticsLogger.shared.log(
                stage: "merge",
                messageId: messageId,
                spaceId: nil,
                createdTime: nil,
                loadedVia: "edit",
                fields: [
                    "action": "toggle_abort",
                    "reason": "message_not_in_feed",
                ]
            )
            return
        }
        // A second tap while the first request is in flight would race the
        // server and the revision guard, so it is ignored.
        guard !togglingReactionMessageIds.contains(messageId) else {
            ReactionDiagnosticsLogger.shared.log(
                stage: "merge",
                messageId: messageId,
                spaceId: nil,
                createdTime: nil,
                loadedVia: "edit",
                fields: [
                    "action": "toggle_abort",
                    "reason": "already_toggling",
                ]
            )
            return
        }

        let oldReactions = currentReactions(for: messageId)
        let hasMyReaction = oldReactions.first { $0.emoji == emoji && $0.isMine }
        let revision = beginReactionMutation(for: messageId)
        togglingReactionMessageIds.insert(messageId)
        defer { finishReactionMutation(for: messageId, revision: revision) }
        ReactionDiagnosticsLogger.shared.log(
            stage: "merge",
            messageId: messageId,
            spaceId: nil,
            createdTime: nil,
            loadedVia: "edit",
            fields: [
                "action": "toggle_optimistic",
                "emoji": emoji,
                "oldCount": oldReactions.count,
                "hasMine": hasMyReaction != nil,
            ]
        )
        applyReactions(toggledReactions(oldReactions, emoji: emoji), to: messageId)

        do {
            let updated: [MessageReaction]
            if let reactionName = hasMyReaction?.myReactionName {
                try await service.removeReaction(reactionId: reactionName)
                updated = reactionsByRemovingMyReaction(currentReactions(for: messageId), emoji: emoji)
            } else if hasMyReaction != nil {
                // Own reaction is known but its resource name is missing (an
                // optimistic add from an earlier session). Resolve the name
                // once, then delete it.
                let freshReactions = try await service.fetchReactions(messageId: messageId)
                guard reactionMutationRevision[messageId] == revision else { return }
                guard let reactionName = freshReactions.first(where: { $0.emoji == emoji && $0.isMine })?.myReactionName else {
                    applyReactions(freshReactions, to: messageId)
                    return
                }
                try await service.removeReaction(reactionId: reactionName)
                updated = reactionsByRemovingMyReaction(currentReactions(for: messageId), emoji: emoji)
            } else {
                let added = try await service.addReaction(messageId: messageId, emoji: emoji)
                updated = reactionsByAddingMyReaction(currentReactions(for: messageId), added: added, emoji: emoji)
                ReactionHistoryStore.shared.record(emoji)
            }

            guard reactionMutationRevision[messageId] == revision else { return }
            ReactionDiagnosticsLogger.shared.log(
                stage: "merge",
                messageId: messageId,
                spaceId: nil,
                createdTime: nil,
                loadedVia: "edit",
                fields: [
                    "action": "toggle_server_ok",
                    "emoji": emoji,
                    "newCount": updated.count,
                ]
            )
            applyReactions(updated, to: messageId)
        } catch {
            guard reactionMutationRevision[messageId] == revision else { return }
            if !isCancellation(error) {
                ReactionDiagnosticsLogger.shared.log(
                    stage: "merge",
                    messageId: messageId,
                    spaceId: nil,
                    createdTime: nil,
                    loadedVia: "edit",
                    fields: [
                        "action": "toggle_error",
                        "emoji": emoji,
                        "error": error.localizedDescription,
                    ]
                )
            }
            ReactionDiagnosticsLogger.shared.log(
                stage: "merge",
                messageId: messageId,
                spaceId: nil,
                createdTime: nil,
                loadedVia: "edit",
                fields: [
                    "action": "toggle_restore_old",
                    "emoji": emoji,
                ]
            )
            applyReactions(oldReactions, to: messageId)
        }
    }

    /// Ensures the `chat.customemojis` scope is granted (presents the consent
    /// dialog when missing). Returns `true` when available for upload.
    func ensureCustomEmojiScope() async -> Bool {
        guard let authManager else { return false }
        return await authManager.ensureCustomEmojiScopeIfNeeded()
    }

    /// Presents a folder chooser and exports the local message + media archive
    /// as a set of standalone HTML files (current chat or every archived chat).
    func exportArchive(allChats: Bool) {
        guard !isExporting, !isSending else { return }
        guard selectedSpace != nil else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.title = L.str("export.panel.title")
        panel.prompt = L.str("export.choose")
        panel.begin { [weak self] response in
            guard let self, response == .OK, let folder = panel.url else { return }
            Task {
                await self.startArchiveExport(allChats: allChats, folder: folder)
            }
        }
    }

    private func startArchiveExport(allChats: Bool, folder: URL) async {
        isExporting = true
        exportResultURL = nil
        exportError = nil

        // Fold the live feed (incl. pages loaded so far) into the archive even
        // if nothing has flushed to disk yet, then make every pending write
        // durable so the exported files match the store exactly.
        if !allChats, let space = selectedSpace {
            await ArchiveStore.shared.merge(spaceId: space.id, spaceName: space.name, messages: messages)
        }
        await ArchiveStore.shared.flushNow()
        let batches = await buildExportBatches(allChats: allChats)

        Task.detached(priority: .userInitiated) {
            do {
                let result = try await ArchiveExporter.export(spaces: batches, to: folder)
                await MainActor.run {
                    self.exportResultURL = result
                    self.isExporting = false
                    print("✅ Archive exported to \(result.path)")
                }
            } catch {
                await MainActor.run {
                    self.exportError = error.localizedDescription
                    self.isExporting = false
                    print("❌ Archive export failed: \(error)")
                }
            }
        }
    }

    private func buildExportBatches(allChats: Bool) async -> [ArchiveBatchSpace] {
        if allChats {
            var batches: [ArchiveBatchSpace] = []
            for summary in await ArchiveStore.shared.summaries() {
                guard let messages = await ArchiveStore.shared.messages(forSpaceId: summary.spaceId) else { continue }
                batches.append(ArchiveBatchSpace(
                    spaceId: summary.spaceId,
                    spaceName: summary.spaceName,
                    updatedAt: summary.updatedAt,
                    messages: messages
                ))
            }
            return batches
        }
        guard let space = selectedSpace, let messages = await ArchiveStore.shared.messages(forSpaceId: space.id) else {
            return []
        }
        return [ArchiveBatchSpace(
            spaceId: space.id,
            spaceName: space.name,
            updatedAt: Date(),
            messages: messages
        )]
    }

    /// Clears the result so the UI is ready for the next export (called after
    /// the folder was revealed in Finder).
    func clearExportResult() {
        exportResultURL = nil
    }

    /// Dismisses the in-window export error banner.
    func clearExportError() {
        exportError = nil
    }

    /// Uploads a new custom emoji to the organization (Developer Preview).
    func createCustomEmoji(emojiName: String, data: Data, filename: String) async throws -> GoogleChatService.UploadedCustomEmoji? {
        guard let service = chatService else {
            throw NSError(domain: "CustomEmoji", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "Service not configured"])
        }
        return try await service.createCustomEmoji(emojiName: emojiName, data: data, filename: filename)
    }

    /// Mutates the in-memory reactions of a message and notifies observers.
    ///
    /// A message may exist twice: in the top-level feed and in an expanded
    /// thread's reply list. Both copies must be updated, otherwise a reaction
    /// loaded for an older reply is cached but never rendered.
    private func applyReactions(_ reactions: [MessageReaction], to messageId: String, allowEmpty: Bool = false) {
        let shortId = messageId.suffix(12)
        let normalized = normalizedReactionOwnership(reactions)
        let wasEmpty = reactionCache[messageId]?.isEmpty ?? true
        let countBefore = reactionCache[messageId]?.count ?? 0

        // Не заменяем непустые реакции пустыми (например, после отменённого запроса).
        if !wasEmpty && normalized.isEmpty && !allowEmpty {
            ReactionDiagnosticsLogger.shared.log(
                stage: "merge",
                messageId: messageId,
                spaceId: nil,
                createdTime: nil,
                loadedVia: nil,
                fields: [
                    "mergeAction": "overwrite_empty_blocked",
                    "countBefore": countBefore,
                    "countAfter": countBefore,
                    "overwriteWithEmpty": true,
                    "blocked": true,
                ]
            )
            return
        }

        reactionCache[messageId] = normalized

        var updatedMessage: Message?
        let foundInFeed = messages.contains(where: { $0.id == messageId })
        if let index = messages.firstIndex(where: { $0.id == messageId }) {
            PerfBeacon.measure("React", phase: "applyReactions", minMs: 1, detail: "count=\(normalized.count)") {
                messages[index].reactions = normalized
            }
            updatedMessage = messages[index]
        }

        var foundInThreads = 0
        for name in Array(threadReplies.keys) {
            guard var replies = threadReplies[name],
                  let index = replies.firstIndex(where: { $0.id == messageId }) else { continue }
            replies[index].reactions = normalized
            threadReplies[name] = replies
            updatedMessage = replies[index]
            foundInThreads += 1
        }
        if foundInFeed || foundInThreads > 0 {
            invalidateThreadInfo()
        }

#if DEBUG
        // Shadow pipeline: reaction changes must be reflected in diff.
        if foundInFeed, let spaceId = selectedSpace?.id ?? messagesSpaceId {
            let pipelineMessages = messages
            Task.detached(priority: .utility) { [feedPipeline] in
                await feedPipeline.ingest(spaceId: spaceId, messages: pipelineMessages, source: "reaction")
            }
        }
#endif

        let overwriteWithEmpty = !wasEmpty && normalized.isEmpty
        ReactionDiagnosticsLogger.shared.log(
            stage: "merge",
            messageId: messageId,
            spaceId: nil,
            createdTime: nil,
            loadedVia: nil,
            fields: [
                "mergeAction": overwriteWithEmpty ? "overwrite_empty" : "replace",
                "countBefore": countBefore,
                "countAfter": normalized.count,
                "overwriteWithEmpty": overwriteWithEmpty,
                "feed": foundInFeed,
                "threads": foundInThreads,
                "notify": updatedMessage != nil,
            ]
        )

        if updatedMessage != nil {
            objectWillChange.send()
        }

        if let space = selectedSpace, let message = updatedMessage {
            Task {
                await ArchiveStore.shared.mergeMessage(spaceId: space.id, message: message)
            }
        }
    }

    /// Re-evaluates `isMine` / `myReactionName` once the current user id is
    /// known. Reactions are aggregated asynchronously and may be fetched before
    /// `setCurrentUserId` finishes, which would leave the user's own chips
    /// unhighlighted and make `toggleReaction` treat them as foreign.
    private func recomputeReactionOwnership() {
        guard !currentUserId.isEmpty else { return }
        var changed = 0
        for (messageId, reactions) in reactionCache {
            let normalized = normalizedReactionOwnership(reactions)
            if normalized != reactions {
                applyReactions(normalized, to: messageId)
                changed += 1
            }
        }
        if changed > 0 {
            ReactionDiagnosticsLogger.shared.log(
                stage: "merge",
                messageId: nil,
                spaceId: nil,
                createdTime: nil,
                loadedVia: nil,
                fields: [
                    "action": "ownership_recompute",
                    "updated": changed,
                    "cached": reactionCache.count,
                ]
            )
        }
    }

    /// Marks reactions that belong to the current user and migrates the
    /// optimistic `users/me` sentinel to the real user id.
    private func normalizedReactionOwnership(_ reactions: [MessageReaction]) -> [MessageReaction] {
        let userId = currentUserId
        guard !userId.isEmpty else { return reactions }

        var changed = false
        let result: [MessageReaction] = reactions.map { reaction in
            var copy = reaction
            let serverName = reaction.reactionNamesByUserId[userId]
                ?? reaction.reactionNamesByUserId["users/me"]
            let isMine = reaction.isMine
                || serverName != nil
                || reaction.userIds.contains(userId)
                || reaction.userIds.contains("users/me")

            if copy.isMine != isMine {
                copy.isMine = isMine
                changed = true
            }

            if isMine {
                if copy.myReactionName == nil, let serverName {
                    copy.myReactionName = serverName
                    changed = true
                }
                if copy.userIds.contains("users/me") {
                    copy.userIds.removeAll { $0 == "users/me" }
                    if !copy.userIds.contains(userId) {
                        copy.userIds.append(userId)
                        copy.userIds.sort()
                    }
                    changed = true
                }
                if let sentinelName = copy.reactionNamesByUserId.removeValue(forKey: "users/me") {
                    copy.reactionNamesByUserId[userId] = sentinelName
                    changed = true
                }
            } else if copy.myReactionName != nil {
                copy.myReactionName = nil
                changed = true
            }

            return copy
        }
        return changed ? result : reactions
    }

    /// Computes the resulting reaction list after the current user toggles an
    /// emoji, keeping counts and user sets consistent.
    private func toggledReactions(_ reactions: [MessageReaction], emoji: String) -> [MessageReaction] {
        let myId = currentUserId.isEmpty ? "users/me" : currentUserId
        var result = reactions
        if let index = result.firstIndex(where: { $0.emoji == emoji }) {
            if result[index].isMine {
                result[index].isMine = false
                result[index].myReactionName = nil
                result[index].userIds.removeAll { $0 == myId || $0 == "users/me" }
                result[index].reactionNamesByUserId.removeValue(forKey: myId)
                result[index].reactionNamesByUserId.removeValue(forKey: "users/me")
                if result[index].userIds.isEmpty {
                    result.remove(at: index)
                }
            } else {
                result[index].isMine = true
                if !result[index].userIds.contains(myId) {
                    result[index].userIds.append(myId)
                    result[index].userIds.sort()
                }
            }
        } else {
            result.append(MessageReaction(
                emoji: emoji,
                userIds: [myId],
                reactionNamesByUserId: [:],
                isMine: true,
                myReactionName: nil
            ))
        }
        return sortedReactions(result)
    }

    /// Applies a successful `addReaction` response to the locally known list.
    /// Only the current user's entry is merged, so reactions added by others
    /// since the last refresh are preserved.
    private func reactionsByAddingMyReaction(
        _ reactions: [MessageReaction],
        added: MessageReaction,
        emoji: String
    ) -> [MessageReaction] {
        let myId = currentUserId.isEmpty ? "users/me" : currentUserId
        var result = reactions
        if let index = result.firstIndex(where: { $0.emoji == emoji }) {
            result[index].isMine = true
            if let name = added.myReactionName {
                result[index].myReactionName = name
                result[index].reactionNamesByUserId[myId] = name
            }
            if !result[index].userIds.contains(myId) {
                result[index].userIds.append(myId)
                result[index].userIds.sort()
            }
        } else {
            var userIds = added.userIds
            if userIds.isEmpty { userIds = [myId] }
            var names = added.reactionNamesByUserId
            if let name = added.myReactionName { names[myId] = name }
            result.append(MessageReaction(
                emoji: emoji,
                userIds: userIds,
                reactionNamesByUserId: names,
                isMine: true,
                myReactionName: added.myReactionName
            ))
        }
        return sortedReactions(result)
    }

    /// Applies a successful `removeReaction` to the locally known list without
    /// asking the server again (a fresh GET can still return the pre-delete
    /// snapshot because of eventual consistency).
    private func reactionsByRemovingMyReaction(
        _ reactions: [MessageReaction],
        emoji: String
    ) -> [MessageReaction] {
        let myId = currentUserId
        var result = reactions
        guard let index = result.firstIndex(where: { $0.emoji == emoji }) else {
            return reactions
        }
        result[index].isMine = false
        result[index].myReactionName = nil
        result[index].userIds.removeAll { $0 == "users/me" || (!myId.isEmpty && $0 == myId) }
        if !myId.isEmpty {
            result[index].reactionNamesByUserId.removeValue(forKey: myId)
        }
        result[index].reactionNamesByUserId.removeValue(forKey: "users/me")
        if result[index].userIds.isEmpty {
            result.remove(at: index)
        }
        return sortedReactions(result)
    }

    private func sortedReactions(_ reactions: [MessageReaction]) -> [MessageReaction] {
        reactions.sorted { lhs, rhs in
            if lhs.count == rhs.count {
                return lhs.emoji < rhs.emoji
            }
            return lhs.count > rhs.count
        }
    }

    /// The newest locally known reactions for a message, whether it lives in
    /// the feed, in an expanded thread, or only in the reaction cache.
    private func currentReactions(for messageId: String) -> [MessageReaction] {
        if let cached = reactionCache[messageId] { return cached }
        if let message = messages.first(where: { $0.id == messageId }) {
            return message.reactions
        }
        for replies in threadReplies.values {
            if let reply = replies.first(where: { $0.id == messageId }) {
                return reply.reactions
            }
        }
        return []
    }

    /// Whether an error represents a cancelled task or URL request.
    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
    
    // MARK: - Threads

    /// A thread the composer is currently replying into. `threadName` addresses
    /// an existing thread; `threadKey` asks the API for a new thread we own.
    struct ThreadReplyTarget: Equatable {
        let threadName: String?
        let threadKey: String?
        let rootMessageId: String

        /// Starts a reply inside an existing thread.
        static func reply(threadName: String, rootMessageId: String) -> ThreadReplyTarget {
            ThreadReplyTarget(threadName: threadName, threadKey: nil, rootMessageId: rootMessageId)
        }

        /// Starts a brand new thread; the message we send becomes its root.
        ///
        /// Google Chat derives a thread id from the root message id
        /// (`…/messages/ABC.ABC` → `…/threads/ABC`), so passing that id as the
        /// key reproduces exactly what the official client would produce. Only
        /// when the message carries no id of its own do we fall back to a key we
        /// generate.
        static func newThread(rootMessageId: String, threadKey: String? = nil) -> ThreadReplyTarget {
            ThreadReplyTarget(
                threadName: nil,
                threadKey: threadKey ?? "gk-\(UUID().uuidString)",
                rootMessageId: rootMessageId
            )
        }

        /// Service-level payload. Falls back to creating a thread when the one
        /// we addressed disappeared, so a send never fails on a stale thread.
        var serviceTarget: GoogleChatService.MessageThreadTarget {
            GoogleChatService.MessageThreadTarget(
                name: threadName,
                key: threadKey,
                replyOption: .replyFallbackToNewThread
            )
        }
    }

    /// Thread the composer replies into, or nil when sending to the conversation.
    @Published var threadReplyTarget: ThreadReplyTarget?
    /// Thread names whose replies are currently shown under their root.
    @Published private(set) var expandedThreadNames: Set<String> = []
    /// Replies fetched on demand, keyed by thread name and ordered oldest first.
    @Published private(set) var threadReplies: [String: [Message]] = [:]
    /// Thread names with a request in flight.
    @Published private(set) var loadingThreadNames: Set<String> = []

    /// The top-level conversation, newest first. Replies are removed only when
    /// their root is also loaded, because then they are rendered nested under it.
    /// A reply whose root is older than the loaded window stays as a top-level
    /// row: hiding it would make a loaded message disappear entirely.
    var conversationMessages: [Message] {
        let loadedRootThreads = Set(messages.filter { !$0.isThreadReply }.compactMap { $0.threadName })
        return messages.filter { message in
            guard message.isThreadReply, let name = message.threadName else { return true }
            return !loadedRootThreads.contains(name)
        }
    }

    /// Rebuilds the thread → replies index once per `threadInfoRevision`.
    ///
    /// Previously every feed row called `replies(inThreadNamed:)`, which
    /// filtered the whole `messages` array, deduplicated it and sorted the
    /// result. With ~280 rows on screen and a ~280-message feed that made a
    /// single layout pass do ~80 000 comparisons plus allocations, so every
    /// 5-second poll stalled the main thread. The same work is now done once
    /// per feed/thread change and then served from this index.
    private func ensureThreadRepliesIndex() {
        guard cachedThreadInfoRevision != threadInfoRevision else { return }
        cachedThreadInfoRevision = threadInfoRevision
        unreadRepliesByThread.removeAll()

        var grouped: [String: [Message]] = [:]
        for message in messages where message.isThreadReply {
            guard let name = message.threadName, !name.isEmpty else { continue }
            grouped[name, default: []].append(message)
        }
        for (name, fetched) in threadReplies where !fetched.isEmpty {
            grouped[name, default: []].append(contentsOf: fetched)
        }

        var index: [String: [Message]] = [:]
        index.reserveCapacity(grouped.count)
        for (name, merged) in grouped {
            var seen = Set<String>()
            index[name] = merged
                .filter { seen.insert($0.id).inserted }
                .sorted { $0.timestamp < $1.timestamp }
        }
        threadRepliesByThread = index
    }

    /// Replies of one thread, oldest first, served from the shared index.
    private func repliesFromIndex(named name: String?) -> [Message] {
        guard let name, !name.isEmpty else { return [] }
        ensureThreadRepliesIndex()
        return threadRepliesByThread[name] ?? []
    }

    /// Counts unread replies of one thread for a space. The result is cached
    /// until the feed, thread state or read marks change, so a row does not hit
    /// UserDefaults on every layout pass.
    private func unreadCount(forThread name: String, spaceId: String) -> Int {
        ensureThreadRepliesIndex()
        let key = ThreadUnreadKey(spaceId: spaceId, threadName: name)
        if let cached = unreadRepliesByThread[key] { return cached }

        var count = 0
        if let lastRead = threadLastReadTimestamp(spaceId: spaceId, threadName: name) {
            for reply in (threadRepliesByThread[name] ?? [])
            where !reply.isFromMe && reply.timestamp > lastRead {
                count += 1
            }
        }
        unreadRepliesByThread[key] = count
        return count
    }

    /// Replies of one thread, oldest first, merged from the main feed (they
    /// arrive there through ordinary polling) and from an explicit thread fetch.
    func replies(inThreadNamed name: String) -> [Message] {
        repliesFromIndex(named: name)
    }

    /// Number of replies already known for a thread; drives the "N replies" row.
    func replyCount(inThreadNamed name: String?) -> Int {
        repliesFromIndex(named: name).count
    }

    /// Whether the thread behind a message is currently expanded.
    func isThreadExpanded(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        return expandedThreadNames.contains(name)
    }

    /// Whether a thread page is currently being fetched.
    func isThreadLoading(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        return loadingThreadNames.contains(name)
    }

    /// Whether an expandable reply row belongs under this message.
    ///
    /// The API hands every message a `threadName`, so carrying one proves
    /// nothing: an expander is only useful once a reply actually exists (or is
    /// being fetched). Without this guard every row would grow a phantom
    /// "0 replies" link and change the feed height for all 5 500 messages.
    func canExpandThread(_ message: Message) -> Bool {
        guard !message.isThreadReply,
              let name = message.threadName, !name.isEmpty else { return false }
        return replyCount(inThreadNamed: name) > 0
            || expandedThreadNames.contains(name)
            || loadingThreadNames.contains(name)
    }

    /// Label for the thread item of a message's context menu. Google Chat offers
    /// the same action for every message; only the wording changes once the
    /// thread exists.
    func threadActionTitle(for message: Message) -> String {
        if message.isThreadReply { return L.str("thread.reply") }
        let name = message.threadName
        if isThreadExpanded(name) || replyCount(inThreadNamed: name) > 0 {
            return L.str("thread.reply")
        }
        return L.str("thread.new")
    }

    /// Expands or collapses the thread behind a root message, fetching its
    /// replies the first time it is opened.
    func toggleThread(rootMessageId: String) async {
        guard let root = messages.first(where: { $0.id == rootMessageId }),
              let name = root.threadName, !name.isEmpty else {
            return
        }
        if expandedThreadNames.contains(name) {
            expandedThreadNames.remove(name)
            invalidateThreadInfo()
            return
        }
        expandedThreadNames.insert(name)
        invalidateThreadInfo()
        await loadThreadReplies(named: name)
    }

    /// Fetches a thread's replies through `filter=thread.name = …`, which is the
    /// only way the API exposes them (there is no replies sub-resource). Pages
    /// are followed until the thread is exhausted, capped so one huge thread
    /// cannot stall the feed.
    func loadThreadReplies(named name: String, maxPages: Int = 5) async {
        guard !name.isEmpty,
              !loadingThreadNames.contains(name),
              let service = chatService,
              let space = selectedSpace else { return }
        loadingThreadNames.insert(name)
        invalidateThreadInfo()
        defer {
            loadingThreadNames.remove(name)
            invalidateThreadInfo()
        }

        var collected: [Message] = []
        var pageToken: String?
        var pages = 0
        do {
            while pages < maxPages {
                pages += 1
                let page = try await service.fetchMessages(
                    spaceId: space.id,
                    pageSize: 100,
                    pageToken: pageToken,
                    threadName: name
                )
                MessageHistoryStore.shared.upsertMessages(page.history)
                collected.append(contentsOf: page.messages.filter { $0.isThreadReply })
                guard let next = page.nextPageToken, !next.isEmpty else { break }
                pageToken = next
            }
        } catch {
            guard !isCancellation(error) else { return }
            print("❌ Failed to load thread \(name): \(error)")
            errorMessage = L.str("err.thread.load", error.localizedDescription)
        }

        guard !collected.isEmpty else { return }
        seedThreadReadBaselines(from: collected, spaceId: space.id)
        await nameResolver.resolve(userIds: Set(collected.compactMap { $0.senderId }))
        let resolved = collected.map { msg -> Message in
            var copy = msg
            if let senderId = msg.senderId, !msg.isFromMe {
                copy.authorName = nameResolver.displayName(for: senderId)
            } else if msg.isFromMe {
                copy.authorName = currentUserDisplayName
            }
            if let cached = reactionCache[msg.id] {
                copy.reactions = cached
            }
            return copy
        }

        var merged = (threadReplies[name] ?? []) + resolved
        var seen = Set<String>()
        merged = merged.filter { seen.insert($0.id).inserted }
        threadReplies[name] = merged.sorted { $0.timestamp < $1.timestamp }
        invalidateThreadInfo()
        PerfBeacon.mark("Lenta", phase: "threadLoaded", detail: "replies=\(merged.count), pages=\(pages)")
    }

    /// Points the composer at the thread of `message`.
    ///
    /// A reply is always addressed by the message's `threadName`. The API hands
    /// every message a thread resource name — a message that was never replied
    /// to still carries one equal to its own id — and replying into a thread a
    /// person created **requires** `thread.name`: a `threadKey` addresses a
    /// thread private to this app, so the reply would land as its own top-level
    /// thread root instead of nesting under the original message.
    func beginThreadReply(to message: Message) {
        if let name = message.threadName, !name.isEmpty {
            threadReplyTarget = .reply(threadName: name, rootMessageId: message.id)
            expandedThreadNames.insert(name)
            invalidateThreadInfo()
        } else {
            // Only reachable for a message with no thread info at all (e.g. an
            // optimistic local echo), where a key is the best we can do.
            threadReplyTarget = .newThread(rootMessageId: message.id, threadKey: message.threadId)
        }
    }

    /// Name of the thread a target resolves to, or nil when nothing to expand.
    /// `threadKey` targets name the thread `spaces/{space}/threads/{key}`.
    private func effectiveThreadName(for target: ThreadReplyTarget, spaceId: String) -> String? {
        if let name = target.threadName, !name.isEmpty { return name }
        if let key = target.threadKey, !key.isEmpty { return "\(spaceId)/threads/\(key)" }
        return nil
    }

    /// Drops the composer's thread target without sending anything.
    func cancelThreadReply() {
        threadReplyTarget = nil
    }

    /// Clears all thread state when the open space changes.
    func resetThreadState() {
        threadReplyTarget = nil
        expandedThreadNames.removeAll()
        threadReplies.removeAll()
        loadingThreadNames.removeAll()
        invalidateThreadInfo()
    }

    /// The current unread badge count for a space (drives the jump-to-unread button).
    func unreadCount(for spaceId: String) -> Int {
        spaces.first(where: { $0.id == spaceId })?.unreadCount ?? 0
    }
    
    /// Persists the last-read timestamp for a space and updates the unread badge.
    func markMessageAsRead(_ message: Message, in spaceId: String) {
        guard selectedSpace?.id == spaceId, readyFeedID == spaceId, !message.isFromMe else { return }

        markThreadReplyAsRead(message, in: spaceId)
        
        let currentLastRead = loadLastReadTimestamp(for: spaceId)
        if let currentLastRead, message.timestamp <= currentLastRead, !message.mentionsMe {
            return
        }
        
        let mark = max(currentLastRead ?? .distantPast, message.timestamp)
        saveLastReadTimestamp(for: spaceId, date: mark)
        
        if let index = spaces.firstIndex(where: { $0.id == spaceId }) {
            spaces[index].lastReadTimestamp = mark
            reconcileMentions([], index: index, seen: message.id)
            spaces[index].unreadCount = unreadCount(from: messages, index: index)
        }
        updateDockBadge()
    }
    
    /// Stores a space's last-read timestamp in UserDefaults.
    func saveLastReadTimestamp(for spaceId: String, date: Date) {
        defaults.set(date, forKey: lastReadKeyPrefix + spaceId)
    }

    /// Loads a space's persisted last-read timestamp.
    func loadLastReadTimestamp(for spaceId: String) -> Date? {
        return defaults.object(forKey: lastReadKeyPrefix + spaceId) as? Date
    }

    /// Marks a space as read: the read mark moves past every message, the badge
    /// clears, and the same position is pushed to Google Chat so the official
    /// clients agree.
    ///
    /// The local half runs first and unconditionally, so the badge clears even
    /// when the read-state API is unavailable or the scope is refused.
    func markSpaceAsRead(_ spaceId: String) async {
        let now = Date()
        saveLastReadTimestamp(for: spaceId, date: now)
        if let index = spaces.firstIndex(where: { $0.id == spaceId }) {
            spaces[index].lastReadTimestamp = now
            spaces[index].unreadMentionIDs = []
            defaults.removeObject(forKey: mentionKey(spaceId))
            spaces[index].unreadCount = 0
        }
        updateDockBadge()
        await pushSpaceReadState(spaceId: spaceId, lastRead: now)
    }

    /// Marks a space as unread: the read mark slides just before its newest
    /// incoming message, which brings the sidebar badge back showing 1.
    ///
    /// The newest page is fetched rather than read from the currently open
    /// chat, because the sidebar action has to work for spaces that were never
    /// opened this session.
    func markSpaceAsUnread(_ spaceId: String) async {
        guard let service = chatService else { return }

        let page: MessagePage
        do {
            page = try await service.fetchMessages(spaceId: spaceId, pageSize: 20)
        } catch {
            print("❌ markSpaceAsUnread: cannot read \(spaceId): \(error)")
            return
        }

        guard let newestIncoming = page.messages.first(where: { !$0.isFromMe }) else { return }
        let mark = newestIncoming.timestamp.addingTimeInterval(-1)

        saveLastReadTimestamp(for: spaceId, date: mark)
        if let index = spaces.firstIndex(where: { $0.id == spaceId }) {
            spaces[index].lastReadTimestamp = mark
            reconcileMentions(page.messages, index: index)
            spaces[index].unreadCount = unreadCount(from: page.messages, index: index)
        }
        updateDockBadge()
        await pushSpaceReadState(spaceId: spaceId, lastRead: mark)
    }

    /// Best-effort copy of a read position to Google Chat. The scope consent
    /// dialog may appear the first time; a refusal only means the official
    /// clients will not mirror us, so it is never surfaced as an error.
    private func pushSpaceReadState(spaceId: String, lastRead: Date) async {
        guard let service = chatService, let authManager else { return }

        guard await authManager.ensureReadStateScopeIfNeeded() else {
            print("⚠️ chat.users.readstate unavailable — read state kept local only for \(spaceId)")
            return
        }

        do {
            try await service.updateSpaceReadState(spaceId: spaceId, lastReadTime: lastRead)
            print("✅ read state pushed: \(spaceId) @ \(lastRead)")
        } catch {
            print("❌ updateSpaceReadState failed for \(spaceId): \(error)")
        }
    }
    
    /// Sends the current message and forces a final UI refresh for the scroll view.
    func sendMessageAndScroll(_ text: String) async {
        await sendMessage(text)
        await MainActor.run {
            objectWillChange.send()
        }
    }
    /// Shows a macOS notification for an incoming message in a space.
    private func sendNotification(for message: Message, in space: ChatSpace) {
        guard !message.isFromMe else { return }

        NSSound.beep()
        let author = message.authorName
        let preview: String
        if !message.text.isEmpty {
            preview = message.text
        } else if let forwarded = message.forwardedMessage {
            preview = forwarded.text ?? L.str("forward.title")
        } else {
            preview = ""
        }
        let body = preview.isEmpty ? author : "\(author): \(preview)"
        let title = message.mentionsMe ? "@ " + L.str("mention.you") + " · " + space.name : space.name
        Task { await LocalNotifier.post(title: title, body: body, spaceId: space.id) }
    }
    
    /// Opens the chat of a space; used when the user clicks a notification.
    /// No-op when the space is not part of the loaded chat list.
    func openSpace(withID spaceID: String) {
        guard let space = spaces.first(where: { $0.id == spaceID }) else {
            print("🔔 [Notify] openSpace: no space with id \(spaceID)")
            return
        }
        let previousSpaceId = selectedSpace?.id
        // Отменяем незавершённые задачи загрузки Reaktion для предыдущего пространства.
        if let previousSpaceId, previousSpaceId != spaceID {
            let cancelledIds = reactionLoadTasks.keys
            for messageId in cancelledIds {
                reactionLoadTasks[messageId]?.cancel()
                reactionLoadTasks.removeValue(forKey: messageId)
                reactionLoadState[messageId] = .notLoaded
                reactionStatCancelled += 1
                var stat = reactionStatBySpace[previousSpaceId] ?? (0, 0, 0)
                stat.cancelled += 1
                reactionStatBySpace[previousSpaceId] = stat
                ReactionDiagnosticsLogger.shared.log(
                    stage: "api",
                    messageId: messageId,
                    spaceId: previousSpaceId,
                    createdTime: nil,
                    loadedVia: "poll",
                    fields: [
                        "durationMs": 0,
                        "elementCount": 0,
                        "errorCode": -999,
                        "errorStatus": "cancelled",
                        "fullMessageId": messageId,
                        "cancellationReason": "space_changed",
                    ]
                )
            }
            reactionLoadQueue.removeAll { _ in true }
            // GIF-загрузки отменяем только при смене пространства.
            Task { await GifLoader.shared.cancelAll() }
        }
        selectedSpace = space
        print("🔔 [Notify] openSpace: \(space.name)")
    }

    /// Resolves a message's author name before it is used in a notification.
    private func messageWithResolvedAuthor(_ message: Message) async -> Message {
        guard let senderId = message.senderId, !message.isFromMe else {
            return message
        }
        
        var resolvedMessage = message
        resolvedMessage.authorName = await resolvedAuthorName(for: senderId, fallback: message.authorName)
        return resolvedMessage
    }

    /// Best-effort name for a sender, preferring the name resolver cache and
    /// falling back to the value already stored on the message.
    private func resolvedAuthorName(for senderId: String, fallback: String) async -> String {
        await nameResolver.resolve(userIds: [senderId])
        let resolved = nameResolver.displayName(for: senderId)
        if isUsablePersonName(resolved) {
            return resolved
        }
        return fallback
    }
    
    /// Starts the 15-minute refresh of the space list so chats the user is
    /// added to appear without restarting the app.
    func startSpacesRefresh() {
        spacesRefreshTimer?.invalidate()
        spacesRefreshTimer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            print("⏰ [SpacesRefresh] tick")
            Task { await self.refreshSpacesList() }
        }
        print("⏰ startSpacesRefresh: timer started (15 min)")
    }

    /// Stops the space-list refresh.
    func stopSpacesRefresh() {
        spacesRefreshTimer?.invalidate()
        spacesRefreshTimer = nil
    }

    /// Re-fetches the space list from the API, merges the already-known
    /// timestamps/unread counters (so the sidebar does not reshuffle), keeps
    /// the currently selected chat and drops pins of chats that no longer exist.
    func refreshSpacesList() async {
        PerfBeacon.mark("Bg", phase: "refreshSpacesList")
        guard let service = chatService else { return }
        do {
            let fetchedSpaces = try await service.fetchSpaces()
            let existing = Dictionary(uniqueKeysWithValues: spaces.map { ($0.id, $0) })
            let selectedId = selectedSpace?.id
            self.spaces = fetchedSpaces.map { space in
                var updated = space
                if let old = existing[space.id] {
                    updated.lastReadTimestamp = old.lastReadTimestamp
                    updated.lastMessageTimestamp = old.lastMessageTimestamp
                    updated.unreadCount = old.unreadCount
                    updated.unreadMentionIDs = old.unreadMentionIDs
                }
                return updated
            }
            applyPinState()
            // The API returns an empty display name for direct chats; re-resolve
            // their titles (names with an e-mail fallback), exactly like the
            // initial load does, so titles don't vanish on this periodic refresh.
            await refreshDirectChatMappingsAndNames()

            let currentIds = Set(fetchedSpaces.map { $0.id })
            for pinnedId in ConfigManager.shared.pinnedSpaceIds where !currentIds.contains(pinnedId) {
                ConfigManager.shared.removePin(pinnedId)
            }

            sortSpaces()
            if let selectedId {
                selectedSpace = spaces.first(where: { $0.id == selectedId }) ?? spaces.first
            }
            PerfBeacon.end("Bg", phase: "refreshSpacesList", detail: "count=\(spaces.count)")
        } catch {
            print("⚠️ refreshSpacesList failed: \(error.localizedDescription)")
        }
    }

    /// Refreshes the dock tile badge with the total unread count across spaces.
    private func updateDockBadge() {
        let total = spaces.reduce(0) { $0 + $1.unreadCount }
        NSApp.dockTile.badgeLabel = total > 0 ? "\(total)" : ""
    }
    
    /// Sorts spaces: pinned chats stay on top in their stable pin order
    /// (order of pinning); the rest is ordered by newest activity (message
    /// timestamp), with direct chats before groups/channels and names as the
    /// final tiebreaker.
    private func sortSpaces() {
        let pinnedIds = ConfigManager.shared.pinnedSpaceIds
        spaces = spaces.sorted { a, b in
            if a.isPinned != b.isPinned {
                return a.isPinned
            }
            if a.isPinned {
                return (pinnedIds.firstIndex(of: a.id) ?? .max) < (pinnedIds.firstIndex(of: b.id) ?? .max)
            }
            let aTime = a.lastMessageTimestamp ?? .distantPast
            let bTime = b.lastMessageTimestamp ?? .distantPast
            if aTime != bTime {
                return aTime > bTime
            }
            if a.type != b.type {
                if a.type == .direct { return true }
                if b.type == .direct { return false }
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Stamps `isPinned` on every space from the persisted pinned-ID list.
    /// Called right after `spaces` is replaced by a fresh fetch, because the
    /// API never knows about pins.
    private func applyPinState() {
        let pinned = Set(ConfigManager.shared.pinnedSpaceIds)
        for index in spaces.indices {
            spaces[index].isPinned = pinned.contains(spaces[index].id)
        }
    }

    /// Pins/unpins a chat and immediately re-sorts the sidebar, leaving the
    /// pinned order untouched by the time-based sorting.
    func togglePinned(for spaceId: String) {
        let config = ConfigManager.shared
        config.togglePin(spaceId)
        if let index = spaces.firstIndex(where: { $0.id == spaceId }) {
            spaces[index].isPinned = config.isPinned(spaceId)
        }
        sortSpaces()
    }
    
    /// Re-resolves names for every direct chat in the sidebar (needs the current
    /// user ID to know which member is the conversation partner).
    private func refreshDirectChatMappingsAndNames() async {
        guard chatService != nil else { return }
        guard !currentUserId.isEmpty else {
            print("⚠️ currentUserId not loaded, skipping")
            return
        }
        
        print("🔄 refreshDirectChatMappingsAndNames: started, currentUserId = \(currentUserId)")
        
        for space in spaces where space.type == .direct {
            await refreshDirectChatMappingAndName(for: space)
        }
        objectWillChange.send()
    }

    /// Resolves the display name of one direct chat: finds the non-current member
    /// and shows their human-readable name as the chat title.
    private func refreshDirectChatMappingAndName(for space: ChatSpace) async {
        guard let service = chatService else { return }
        guard !currentUserId.isEmpty else { return }
        
        do {
            let members = try await service.fetchSpaceMembers(spaceId: space.id)
            print("📋 Members of chat \(space.id): \(members)")
            
            let otherUserId = members.first { $0 != currentUserId && $0.hasPrefix("users/") }
            guard let userId = otherUserId else {
                print("⚠️ No interlocutor found for chat \(space.id), members: \(members)")
                return
            }
            
            if directChatUserMapping[space.id] != userId {
                directChatUserMapping[space.id] = userId
                saveMapping()
            }
            
            let name = await getDirectChatDisplayName(userId: userId)
            if let index = spaces.firstIndex(where: { $0.id == space.id }), spaces[index].name != name {
                spaces[index].name = name
                print("✅ Updated chat name: \(name)")
            }
        } catch {
            print("❌ Error for \(space.id): \(error)")
        }
    }

    /// Human-readable title for a direct chat, resolved from the partner user.
    private func getDirectChatDisplayName(userId: String) async -> String {
        await nameResolver.resolve(userIds: [userId])
        let resolved = nameResolver.displayName(for: userId)
        if isUsablePersonName(resolved) {
            return resolved
        }
        return resolved
    }
    
    /// Shows the startup notification. Delegates to `LocalNotifier`, which
    /// latches it for the session so the launch path cannot post a duplicate.
    func sendWelcomeNotification() {
        Task { await LocalNotifier.sendWelcomeIfNeeded() }
    }

    /// Per-message diagnostic state accumulated across the reaction lifecycle.
    /// Used both for structured JSONL logging and for the report dump.
    private struct ReactionDiagEntry {
        let messageId: String
        let spaceId: String?
        let createdTime: Date?
        let loadedVia: String
        let annotationTypes: [String: Int]
        let hasAttachments: Bool
        let isOwnMessage: Bool

        var decision: String = ""
        var skipReason: String?
        var messageAgeSeconds: Int?
        var summaryPresent: Bool = false
        var summaryCount: Int = 0
        var apiCalls: Int = 0
        var apiLastElementCount: Int = 0
        var apiLastErrorCode: Int?
        var apiLastErrorStatus: String?
        var parseDroppedCount: Int = 0
        var fetchedCount: Int = 0
        var mergeOverwriteWithEmpty: Bool = false
        var displayedCount: Int = 0
        var uiMismatch: Bool = false
    }
}

/// Posted by the app delegate when the user clicks a delivered notification;
/// the `spaceId` of the chat to open is carried in the `userInfo` dictionary.
extension Notification.Name {
    static let openSpaceFromNotification = Notification.Name("openSpaceFromNotification")
}

extension ChatViewModel {
    func refreshPins(_ space: String, minutes: Int, force: Bool = false) async {
        guard let service = chatService, selectedSpace?.id == space else { return }
        var entry = pinCache[space] ?? PinCache()
        guard !entry.busy, force || entry.remaining(minutes: minutes) == 0 else { return }
        entry.busy = true
        pinCache[space] = entry
        defer { if service === chatService { pinCache[space]?.busy = false } }
        do {
            let list = try await service.listMessagePins(in: space)
            guard service === chatService else { return }
            pinCache[space]?.replace(list)
        } catch {
            guard service === chatService, !Task.isCancelled else { return }
            pinCache[space]?.error = L.str("pins.loadError", String((error as NSError).code))
        }
    }

    func changePin(_ id: String, in space: String, remove: MessagePin?) async {
        guard let service = chatService, selectedSpace?.id == space,
              id.hasPrefix(space + "/messages/"), pinCache[space]?.busy != true else { return }
        pinCache[space, default: PinCache()].busy = true
        defer { if service === chatService { pinCache[space]?.busy = false } }
        do {
            if let remove {
                try await service.deleteMessagePin(remove)
                guard service === chatService else { return }
                pinCache[space]?.remove(id)
            } else {
                let pin = try await service.createMessagePin(in: space, message: id)
                guard service === chatService else { return }
                pinCache[space]?.remove(id)
                pinCache[space]?.items.insert(pin, at: 0)
            }
            pinCache[space]?.error = nil
        } catch {
            guard service === chatService else { return }
            let code = (error as NSError).code
            if code == 409 || code == 404 {
                pinCache[space]?.busy = false
                await refreshPins(space, minutes: 1, force: true)
            } else {
                pinCache[space]?.error = code == 403 ? L.str("pins.denied") : L.str("pins.changeError", String(code))
            }
        }
    }

    func pinDetail(_ pin: MessagePin, space: String) async throws {
        guard let service = chatService else { return }
        var row = try await service.pinnedMessage(pin, in: space)
        guard service === chatService, pinCache[space]?.items.contains(pin) == true else { return }
        if row.isFromMe { row.authorName = currentUserDisplayName }
        else if let sender = row.senderId { row.authorName = nameResolver.displayName(for: sender) }
        pinCache[space]?.details[pin.message] = row
    }
}
