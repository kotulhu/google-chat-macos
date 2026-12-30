import Foundation

/// One page of fetched messages: the display-ready feed plus the raw records
/// that call sites persist into the local SQLite history.
struct MessagePage {
    let messages: [Message]
    let nextPageToken: String?
    let history: [MessageHistoryRecord]
}

/// Wraps the Google Chat REST API and the related People API calls.
///
/// All network work pulls the current bearer token from `authManager`
/// (refreshing it once on a 401), and the playback is instrumented with
/// `PerfBeacon` so slow phases show up in the console.
class GoogleChatService {
    private var accessToken: String
    private let baseURL = "https://chat.googleapis.com/v1/"
    private weak var authManager: GoogleAuthManager?
    private var currentUserId: String?
    private var currentUserEmail: String?
    private var currentUserName: String?
    
    init(accessToken: String, authManager: GoogleAuthManager? = nil, currentUserEmail: String? = nil, currentUserName: String? = nil) {
        self.accessToken = accessToken
        self.authManager = authManager
        self.currentUserEmail = currentUserEmail
        self.currentUserName = currentUserName
    }
    
    /// The token currently in use (may be updated after background refresh).
    var currentAccessToken: String {
        accessToken
    }

    /// Parses a Google Chat `createTime` RFC-3339 timestamp. Google returns it
    /// with *or* without fractional seconds depending on the message, but
    /// `ISO8601DateFormatter` with `.withFractionalSeconds` fails on whole-second
    /// timestamps — so both variants are tried. Missing/unparseable times fall
    /// back to `.distantPast` (never "now"), otherwise an old message would be
    /// stamped with the current moment, jump to the top of the feed and get
    /// (repeatedly) delivered as a notification.
    static func parseGoogleTimestamp(_ string: String?) -> Date {
        guard let string, !string.isEmpty else { return .distantPast }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string) ?? .distantPast
    }

    /// Sends a request with a Bearer header; on a 401 it refreshes the token
    /// once and retries, then returns the raw data and response.
    private func authorizedData(for request: URLRequest, retryOnUnauthorized: Bool = true) async throws -> (Data, URLResponse) {
        var request = request
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        
        if retryOnUnauthorized,
           let httpResponse = response as? HTTPURLResponse,
           httpResponse.statusCode == 401 {
            print("🔄 401 Unauthorized, refreshing token...")
            let refreshed = await authManager?.refreshAccessToken() ?? false
            guard refreshed, let newToken = authManager?.accessToken else {
                throw NSError(domain: "Auth", code: 401, userInfo: [NSLocalizedDescriptionKey: "Token expired and refresh failed"])
            }
            self.accessToken = newToken
            return try await authorizedData(for: request, retryOnUnauthorized: false)
        }
        
        return (data, response)
    }
    
    /// Fetches all spaces for the connected user and maps them to `ChatSpace`,
    /// translating the API spaceType into the internal enum.
    func fetchSpaces() async throws -> [ChatSpace] {
        let url = URL(string: baseURL + "spaces")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        
        PerfBeacon.start("Net", phase: "fetchSpaces:network")
        let (data, _) = try await URLSession.shared.data(for: request)
        PerfBeacon.end("Net", phase: "fetchSpaces:network", detail: "bytes=\(data.count)")
        
        struct SpacesResponse: Decodable {
            let spaces: [SpaceItem]
        }
        struct SpaceItem: Decodable {
            let name: String
            let displayName: String?
            let spaceType: String
        }
        
        PerfBeacon.start("Net", phase: "fetchSpaces:decode")
        let response = try JSONDecoder().decode(SpacesResponse.self, from: data)
        
        let result = response.spaces.map { space in
            let type: ChatSpace.SpaceType
            switch space.spaceType {
            case "DM", "DIRECT_MESSAGE": type = .direct
            case "GROUP_CHAT": type = .group
            default: type = .channel
            }
            return ChatSpace(
                id: space.name,
                name: space.displayName ?? L.str("space.unnamed"),
                type: type,
                lastMessage: nil
            )
        }
        PerfBeacon.end("Net", phase: "fetchSpaces:decode", detail: "count=\(result.count)")
        return result
    }
    
    /// Creates a 1:1 direct chat with the given user.
    func createDirectChat(with userId: String) async throws -> ChatSpace {
        let body: [String: Any] = [
            "spaceType": "DM",
            "singleUser": ["name": userId]
        ]
        return try await createSpaceRequest(body: body)
    }
    
    /// Creates a channel or group chat from a display name and internal type.
    func createSpace(name: String, type: ChatSpace.SpaceType) async throws -> ChatSpace {
        let apiType: String
        switch type {
        case .channel:
            apiType = "SPACE"
        case .group:
            apiType = "GROUP_CHAT"
        case .direct:
            apiType = "DM"
        }
        
        let body: [String: Any] = [
            "displayName": name,
            "spaceType": apiType
        ]
        return try await createSpaceRequest(body: body)
    }
    
    /// Shared POST /spaces machinery used by both creation paths.
    private func createSpaceRequest(body: [String: Any]) async throws -> ChatSpace {
        let url = URL(string: baseURL + "spaces")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        
        let (data, response) = try await URLSession.shared.data(for: request)
        try validateHTTPResponse(response, data: data, domain: "GoogleChatCreateSpace")
        
        struct SpaceResponse: Decodable {
            let name: String
            let displayName: String?
            let spaceType: String?
        }
        let created = try JSONDecoder().decode(SpaceResponse.self, from: data)
        let type: ChatSpace.SpaceType
        switch created.spaceType {
        case "DM", "DIRECT_MESSAGE":
            type = .direct
        case "GROUP_CHAT":
            type = .group
        default:
            type = .channel
        }
        return ChatSpace(id: created.name, name: created.displayName ?? L.str("space.unnamed"), type: type, lastMessage: nil)
    }

    /// RFC3339 formatter for the read-state API, which takes `lastReadTime` as
    /// a string rather than a Google timestamp.
    private static let readStateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Moves the caller's read position inside a space, which is how the
    /// official clients decide whether it counts as read.
    ///
    /// `PATCH users/me/spaces/{space}/spaceReadState?updateMask=lastReadTime`.
    /// Passing a time at or past the newest message marks the space read;
    /// passing one before it marks it unread. Replies in threads are governed by
    /// the separate thread read state and are not affected.
    ///
    /// Requires the `chat.users.readstate` scope — see
    /// `GoogleAuthManager.ensureReadStateScopeIfNeeded()`.
    func updateSpaceReadState(spaceId: String, lastReadTime: Date) async throws {
        var components = URLComponents(string: baseURL + "users/me/" + spaceId + "/spaceReadState")!
        components.queryItems = [URLQueryItem(name: "updateMask", value: "lastReadTime")]

        var request = URLRequest(url: components.url!)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["lastReadTime": Self.readStateFormatter.string(from: lastReadTime)]
        )

        PerfBeacon.start("Net", phase: "updateSpaceReadState:network")
        let (data, response) = try await authorizedData(for: request)
        PerfBeacon.end("Net", phase: "updateSpaceReadState:network", detail: "bytes=\(data.count)")
        try validateHTTPResponse(response, data: data, domain: "GoogleChatSpaceReadState")
    }

    /// Fetches a page of messages (newest first).  Passing the `pageToken` returned
    /// by the previous call continues to older messages, so a feed can be
    /// progressively loaded backwards.
    ///
    /// Passing `threadName` narrows the page to the replies of one thread; the
    /// API accepts exactly one `thread.name` per query and rejects anything else
    /// with `INVALID_ARGUMENT`.
    ///
    /// Alongside the display-ready `Message` list, every page also carries the
    /// per-message record for the local SQLite history (raw JSON + deletion
    /// flag), so each call site can persist what it already received.
    func fetchMessages(spaceId: String, pageSize: Int = 100, pageToken: String? = nil, threadName: String? = nil) async throws -> MessagePage {
        var components = URLComponents(string: "\(baseURL)\(spaceId)/messages")
        var queryItems = [
            URLQueryItem(name: "pageSize", value: "\(pageSize)"),
            URLQueryItem(name: "orderBy", value: "createTime desc")
        ]
        if let pageToken, !pageToken.isEmpty {
            queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
        }
        if let threadName, !threadName.isEmpty {
            queryItems.append(URLQueryItem(name: "filter", value: "thread.name = \(threadName)"))
        }
        components?.queryItems = queryItems
        
        guard let url = components?.url else { throw URLError(.badURL) }
        
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        PerfBeacon.start("Net", phase: "fetchMessages:network")
        let (data, _) = try await authorizedData(for: request)
        PerfBeacon.end("Net", phase: "fetchMessages:network", detail: "bytes=\(data.count)")
        
        return try decodeMessages(data, spaceId: spaceId)
    }

    func fetchSpaceEvents(space: String, window: EventWindow, until: Date) async throws -> (SpaceEventPage, MessagePage) {
        let request = try window.request(base: baseURL, space: space, until: until)
        let (data, response) = try await authorizedData(for: request)
        try validateHTTPResponse(response, data: data, domain: "SpaceEvents")
        let page = try SpaceEventPage(data: data, space: space, ignoring: window.recent.union(window.current))
        return (page, try decodeMessages(page.messageData, spaceId: space))
    }

    private func decodeMessages(_ data: Data, spaceId: String) throws -> MessagePage {
        struct MessagesResponse: Decodable {
            let messages: [MessageItem]?
            let nextPageToken: String?
        }
        
        struct Annotation: Decodable {
            struct Mention: Decodable {
                struct User: Decodable { let name: String? }
                let user: User?
            }
            let userMention: Mention?
        }

        struct MessageItem: Decodable {
            let annotations: [Annotation]?
            let formattedText: String?
            let name: String
            let text: String?
            let sender: Sender?
            let createTime: String?
            let lastUpdateTime: String?
            let attachment: [AttachmentItem]?
            /// Встроенные GIF из выбора官方 клиента (output-only поле API).
            let attachedGifs: [AttachedGifItem]?
            let quotedMessageMetadata: QuotedMessageMetadataItem?
            let deletionMetadata: DeletionMetadataItem?
            let thread: ThreadItem?
            let threadReply: Bool?
        }

        /// API-объект `AttachedGif`: единственное поле `uri`.
        struct AttachedGifItem: Decodable {
            let uri: String?
        }

        struct ThreadItem: Decodable {
            let name: String?
            let threadKey: String?
        }

        struct DeletionMetadataItem: Decodable {
            let deletionType: String?
        }

        struct QuotedMessageMetadataItem: Decodable {
            let name: String?
            let lastUpdateTime: String?
            let quoteType: String?
            let quotedMessageSnapshot: QuotedMessageSnapshotItem?
            let forwardedMetadata: ForwardedMetadataItem?
        }

        struct QuotedMessageSnapshotItem: Decodable {
            let sender: String?
            let text: String?
            let formattedText: String?
            let attachments: [AttachmentItem]?
        }

        struct ForwardedMetadataItem: Decodable {
            let space: String?
            let spaceDisplayName: String?
        }

        struct AttachmentItem: Decodable {
            let name: String?
            let contentName: String?
            let contentType: String?
            let attachmentDataRef: AttachmentDataRef?
            let thumbnailUri: String?
            let downloadUri: String?
        }

        struct AttachmentDataRef: Decodable {
            let resourceName: String?
            let attachmentUploadToken: String?
        }
        
        struct Sender: Decodable {
            let name: String
            let displayName: String?
        }

        /// Returns a value suitable for a display name (trimmed, non-empty).
        func trimmedName(_ value: String?) -> String? {
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        /// Keeps message content verbatim but treats an empty string as absent.
        func nonEmptyText(_ value: String?) -> String? {
            guard let value, !value.isEmpty else { return nil }
            return value
        }

        /// Maps an API attachment into the app model. Shared by top-level
        /// attachments and by the copies embedded in a forwarded snapshot.
        func makeAttachment(_ attach: AttachmentItem) -> Attachment {
            let contentName = trimmedName(attach.contentName)
                ?? attach.name?.components(separatedBy: "/").last
                ?? "attachment"
            let contentType = attach.contentType ?? "application/octet-stream"
            let token = attach.attachmentDataRef?.attachmentUploadToken
                ?? attachmentToken(from: attach.downloadUri)
                ?? attachmentToken(from: attach.thumbnailUri)
            return Attachment(
                name: contentName,
                url: attach.downloadUri.flatMap { URL(string: $0) },
                mimeType: contentType,
                size: 0,
                thumbnailURL: attach.thumbnailUri.flatMap { URL(string: $0) },
                resourceName: attach.attachmentDataRef?.resourceName ?? attach.name,
                uploadToken: token
            )
        }
        
        PerfBeacon.start("Net", phase: "fetchMessages:decode")
        let decodedResponse = try JSONDecoder().decode(MessagesResponse.self, from: data)
        
        // Second pass keeps the original per-message JSON objects intact. Only
        // the messages the app renders are typed-decoded; the raw objects are
        // preserved verbatim for the local history store.
        let rawItems: [[String: Any]] = {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = object["messages"] as? [[String: Any]] else {
                return []
            }
            return items
        }()

        #if DEBUG
        // Сырой JSON ответа spaces.messages.list для сообщений с GIF и
        // кандидатов в стикеры (пустой text без вложений). Только Debug.
        dumpRawGifAndStickerMessages(rawItems, spaceId: spaceId)
        #endif

        let typedMessages = decodedResponse.messages ?? []
        var history: [MessageHistoryRecord] = []
        history.reserveCapacity(typedMessages.count)

        let messages = typedMessages.compactMap { msg -> Message? in
            let text = msg.text ?? ""
            let senderId = msg.sender?.name
            let isFromMe = isCurrentUser(senderId) || isCurrentClientDisplayName(msg.sender?.displayName)
            
            let senderName: String
            if isFromMe {
                senderName = displayNameForCurrentUser
            } else if let displayName = msg.sender?.displayName, isUsablePersonName(displayName) {
                senderName = displayName
            } else {
                let rawId = senderId?.replacingOccurrences(of: "users/", with: "") ?? "unknown"
                senderName = "User \(rawId.prefix(8))"
            }
            
            let timestamp = GoogleChatService.parseGoogleTimestamp(msg.createTime)
            
            let attachments: [Attachment] = msg.attachment?.map(makeAttachment) ?? []

            // attachedGifs — основной источник GIF из встроенного выбора.
            let attachedGifs: [AttachedGif] = (msg.attachedGifs ?? []).compactMap {
                guard let uri = $0.uri, !uri.isEmpty else { return nil }
                return AttachedGif(uri: uri)
            }

            // A forwarded message keeps its payload in `quotedMessageMetadata`
            // instead of the top-level `text`/`attachment` fields. Parse that
            // snapshot before deciding whether the row has anything to show.
            var quotedMessage: QuotedMessage?
            var forwardedMessage: ForwardedMessage?
            if let metadata = msg.quotedMessageMetadata {
                let snapshot = metadata.quotedMessageSnapshot
                let snapshotAuthor = trimmedName(snapshot?.sender)
                let snapshotText = nonEmptyText(snapshot?.text)
                let snapshotAttachments = snapshot?.attachments?.map(makeAttachment) ?? []

                let quoteType = metadata.quoteType?.uppercased()
                let isForward = quoteType == "FORWARD"
                    || (quoteType == nil && metadata.forwardedMetadata != nil)

                if isForward {
                    forwardedMessage = ForwardedMessage(
                        sourceMessageId: trimmedName(metadata.name),
                        authorName: snapshotAuthor,
                        text: snapshotText,
                        formattedText: nonEmptyText(snapshot?.formattedText),
                        attachments: snapshotAttachments,
                        sourceSpaceId: trimmedName(metadata.forwardedMetadata?.space),
                        sourceSpaceName: trimmedName(metadata.forwardedMetadata?.spaceDisplayName),
                        lastUpdateTime: metadata.lastUpdateTime
                    )
                } else if let name = trimmedName(metadata.name) {
                    // `quotedMessageSnapshot` is also populated for ordinary
                    // replies. Keep it as a fallback so a quote still renders
                    // after the original scrolls out of the loaded window.
                    quotedMessage = QuotedMessage(
                        messageId: name,
                        authorName: snapshotAuthor,
                        text: snapshotText
                    )
                }
            }

            // Сообщение с GIF может иметь пустой text и пустые attachment —
            // раньше такое сообщение отбрасывалось и пузырь не рисовался.
            guard !text.isEmpty || !attachments.isEmpty || !attachedGifs.isEmpty || forwardedMessage != nil else { return nil }

            let mentionsMe = currentUserId.map { id in
                !id.isEmpty && (msg.annotations?.contains { $0.userMention?.user?.name == id } == true
                    || text.contains("<\(id)>") || msg.formattedText?.contains("<\(id)>") == true)
            } ?? false
            return Message(
                id: msg.name,
                text: text,
                authorName: senderName,
                isFromMe: isFromMe,
                mentionsMe: mentionsMe,
                timestamp: timestamp,
                attachments: attachments,
                attachedGifs: attachedGifs,
                senderId: isFromMe ? nil : senderId,
                quotedMessage: quotedMessage,
                forwardedMessage: forwardedMessage,
                lastUpdateTime: msg.lastUpdateTime ?? msg.createTime,
                threadName: msg.thread?.name,
                threadKey: msg.thread?.threadKey,
                isThreadReply: msg.threadReply ?? false
            )
        }

        // History rows are built from the raw objects aligned with the typed
        // items (same source order). They intentionally include messages the
        // feed drops (e.g. empty deleted ones), so deletions get recorded too.
        for (index, typed) in typedMessages.enumerated() where index < rawItems.count {
            guard let rawData = try? JSONSerialization.data(withJSONObject: rawItems[index]) else {
                continue
            }
            history.append(
                MessageHistoryRecord(
                    id: typed.name,
                    spaceId: spaceId,
                    senderId: typed.sender?.name,
                    text: typed.text ?? "",
                    createdTime: typed.createTime,
                    isDeleted: typed.deletionMetadata != nil,
                    rawJson: String(decoding: rawData, as: UTF8.self)
                )
            )
        }

        PerfBeacon.end("Net", phase: "fetchMessages:decode", detail: "count=\(messages.count)")
        return MessagePage(
            messages: messages,
            nextPageToken: decodedResponse.nextPageToken,
            history: history
        )
    }

    private var displayNameForCurrentUser: String {
        let localDisplayName = ConfigManager.shared.localDisplayName
        if isUsablePersonName(localDisplayName) {
            return localDisplayName
        }
        if let currentUserName, isUsablePersonName(currentUserName) {
            return currentUserName
        }
        if let currentUserEmail, !currentUserEmail.isEmpty {
            return currentUserEmail
        }
        if let currentUserId, !currentUserId.isEmpty {
            return currentUserId
        }
        return "Native Mac Client"
    }

    /// Whether a name is meaningful enough to display (not empty and not a known
    /// placeholder value).
    private func isUsablePersonName(_ name: String?) -> Bool {
        guard let name else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed != "Native Mac Client" && trimmed != L.str("user.unknown")
    }

    private func isCurrentClientDisplayName(_ name: String?) -> Bool {
        name?.trimmingCharacters(in: .whitespacesAndNewlines) == "Native Mac Client"
    }

    private func isCurrentUser(_ senderId: String?) -> Bool {
        guard let senderId = normalizedUserId(senderId) else { return false }
        if senderId.hasSuffix("users/me") { return true }
        guard let currentUserId, !currentUserId.isEmpty else { return false }
        return senderId == currentUserId
    }

    private func normalizedUserId(_ userId: String?) -> String? {
        guard let userId, !userId.isEmpty else { return nil }
        return userId.replacingOccurrences(of: "people/", with: "users/")
    }

    private func attachmentToken(from uri: String?) -> String? {
        guard let uri, let components = URLComponents(string: uri) else {
            return nil
        }
        return components.queryItems?.first { $0.name == "attachment_token" }?.value
    }

    #if DEBUG
    /// Редактирование сырого JSON сообщения: тексты и имена → "<redacted len=N>",
    /// у uri/url оставляем только host и расширение. Структуру сохраняем.
    private func redactRawValue(_ value: Any, key: String) -> Any {
        let lower = key.lowercased()
        let isUriKey = lower == "uri" || lower.contains("uri") || lower == "url" || lower.contains("url")
        if isUriKey, let string = value as? String {
            if let url = URL(string: string) {
                let ext = (string as NSString).pathExtension.lowercased()
                return "\(url.host ?? "?")<redacted>\(ext.isEmpty ? "" : ".\(ext)")"
            }
            return "<redacted len=\(string.count)>"
        }
        if let string = value as? String {
            return "<redacted len=\(string.count)>"
        }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict { out[k] = redactRawValue(v, key: k) }
            return out
        }
        if let array = value as? [Any] {
            return array.map { redactRawValue($0, key: key) }
        }
        if value is NSNull { return NSNull() }
        return value
    }

    /// Пишем в debug-лог сырой JSON для сообщений с attachedGifs и для
    /// стикер-кандидатов (пустой text, нет вложений) — чтобы увидеть реальные поля.
    private func dumpRawGifAndStickerMessages(_ items: [[String: Any]], spaceId: String) {
        for item in items {
            let text = (item["text"] as? String) ?? ""
            let hasGif = item["attachedGifs"] != nil
            let attachments = item["attachment"] as? [[String: Any]] ?? []
            let isStickerCandidate = text.isEmpty && attachments.isEmpty
                && item["quotedMessageMetadata"] == nil && !hasGif
            guard hasGif || isStickerCandidate else { continue }

            var redacted: [String: Any] = [:]
            for (key, value) in item {
                redacted[key] = redactRawValue(value, key: key)
            }
            guard let data = try? JSONSerialization.data(withJSONObject: redacted,
                                                          options: [.prettyPrinted, .sortedKeys]),
                  let json = String(data: data, encoding: .utf8) else { continue }

            let messageId = (item["name"] as? String) ?? ""
            ReactionDiagnosticsLogger.shared.log(
                stage: hasGif ? "gif_raw" : "sticker_raw",
                messageId: messageId,
                spaceId: spaceId,
                createdTime: GoogleChatService.parseGoogleTimestamp(item["createTime"] as? String),
                loadedVia: hasGif ? "attachedGifs" : "sticker_candidate",
                fields: ["raw": json]
            )
        }
    }
    #endif
    
    /// How a created message relates to a thread. Mirrors the API's
    /// `messageReplyOption` enum; the raw strings are sent verbatim.
    enum MessageReplyOption: String {
        /// Default API behaviour: start a new thread, ignoring any thread id.
        case startNewThread = "MESSAGE_REPLY_OPTION_UNSPECIFIED"
        /// Reply to the addressed thread, starting a new one if it is gone.
        case replyFallbackToNewThread = "REPLY_MESSAGE_FALLBACK_TO_NEW_THREAD"
        /// Reply to the addressed thread, failing with `NOT_FOUND` if it is gone.
        case replyOrFail = "REPLY_MESSAGE_OR_FAIL"
    }

    /// Thread addressing for an outgoing message. `name` targets an existing
    /// thread; `key` asks the API to mint a thread we control. The two are
    /// mutually exclusive — the API prefers `name` when both are present.
    struct MessageThreadTarget {
        let name: String?
        let key: String?
        let replyOption: MessageReplyOption?

        init(name: String? = nil, key: String? = nil, replyOption: MessageReplyOption? = nil) {
            self.name = name
            self.key = key
            self.replyOption = replyOption
        }

        /// Adds the `thread` object to a create-message body.
        func apply(to body: inout [String: Any]) {
            var thread: [String: Any] = [:]
            if let name, !name.isEmpty { thread["name"] = name }
            if let key, !key.isEmpty { thread["threadKey"] = key }
            guard !thread.isEmpty else { return }
            body["thread"] = thread
        }

        /// Adds the `messageReplyOption` query parameter to a create URL.
        func apply(to components: inout URLComponents) {
            guard let replyOption, let raw = replyOption.rawValue.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return }
            var items = components.queryItems ?? []
            items.append(URLQueryItem(name: "messageReplyOption", value: raw))
            components.queryItems = items
        }

        var isEmpty: Bool {
            (name?.isEmpty ?? true) && (key?.isEmpty ?? true)
        }
    }

    /// Builds the `quotedMessageMetadata` payload.  Google Chat expects the
    /// `lastUpdateTime` of the quoted message (createTime when never edited).
    private func quoteMetadata(name: String, lastUpdateTime: String?) -> [String: Any] {
        var meta: [String: Any] = ["name": name]
        if let lastUpdateTime, !lastUpdateTime.isEmpty {
            meta["lastUpdateTime"] = lastUpdateTime
        }
        return meta
    }

    func sendMessage(spaceId: String, text: String, quotedMessageId: String? = nil, quotedLastUpdateTime: String? = nil, thread: MessageThreadTarget? = nil) async throws {
        var components = URLComponents(string: "\(baseURL)\(spaceId)/messages")!
        thread?.apply(to: &components)
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["text": text]
        if let quotedMessageId, !quotedMessageId.isEmpty {
            body["quotedMessageMetadata"] = quoteMetadata(name: quotedMessageId, lastUpdateTime: quotedLastUpdateTime)
        }
        thread?.apply(to: &body)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        print("📥 [Diag] create body: \(String(data: request.httpBody!, encoding: .utf8) ?? "?")")
        let (data, response) = try await authorizedData(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            let body = String(decoding: data, as: UTF8.self)
            throw NSError(
                domain: "GoogleChatSend",
                code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                userInfo: [NSLocalizedDescriptionKey: "Message send failed: \(body)"]
            )
        }
        print("📤 Message sent")
    }
    
    /// Looks up a user's display name through the People API.
    func fetchUserName(userId: String) async throws -> String {
        print("📡 Requesting name for userId: \(userId)")
        let url = URL(string: "https://people.googleapis.com/v1/\(userId)?personFields=names")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        
        let (data, response) = try await URLSession.shared.data(for: request)
        
        if let httpResponse = response as? HTTPURLResponse {
            print("📡 HTTP status: \(httpResponse.statusCode)")
        }
        
        let rawResponse = String(data: data, encoding: .utf8) ?? "no data"
        print("📡 Raw People API response: \(rawResponse)")
        
        struct ProfileResponse: Decodable {
            let names: [Name]?
            struct Name: Decodable {
                let displayName: String?
            }
        }
        
        do {
            let response = try JSONDecoder().decode(ProfileResponse.self, from: data)
            let displayName = response.names?.first?.displayName ?? L.str("user.unknown")
            print("✅ Name received: \(displayName)")
            return displayName
        } catch {
            print("❌ Decoding error: \(error)")
            return L.str("user.unknown")
        }
    }
    
    /// Uploads a local file as an attachment and returns the upload token.
    func uploadFile(fileURL: URL, to spaceId: String) async throws -> String {
        let fileData = try Data(contentsOf: fileURL)
        let fileName = fileURL.lastPathComponent
        let mimeType = guessMimeType(from: fileName)
        
        var uploadComponents = URLComponents(string: "https://chat.googleapis.com/upload/v1/\(spaceId)/attachments:upload")!
        uploadComponents.queryItems = [
            URLQueryItem(name: "uploadType", value: "media"),
            URLQueryItem(name: "filename", value: fileName)
        ]
        guard let uploadURL = uploadComponents.url else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: uploadURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        request.httpBody = fileData
        
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(
                domain: "GoogleChatUpload",
                code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                userInfo: [NSLocalizedDescriptionKey: "Attachment upload failed: \(body)"]
            )
        }
        
        struct UploadResponse: Decodable {
            let attachmentDataRef: AttachmentDataRef?
            struct AttachmentDataRef: Decodable {
                let attachmentUploadToken: String?
            }
        }
        let uploadResponse = try JSONDecoder().decode(UploadResponse.self, from: data)
        guard let uploadToken = uploadResponse.attachmentDataRef?.attachmentUploadToken, !uploadToken.isEmpty else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(
                domain: "GoogleChatUpload",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Attachment upload response has no attachmentUploadToken: \(body)"]
            )
        }
        return uploadToken
    }

    /// Guesses a MIME type from a file name's extension.
    private func guessMimeType(from fileName: String) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }
    
    /// Posts a message with attachment data refs built from upload tokens.
    func sendMessageWithAttachments(spaceId: String, text: String, attachmentUploadTokens: [String], quotedMessageId: String? = nil, quotedLastUpdateTime: String? = nil, thread: MessageThreadTarget? = nil) async throws {
        var components = URLComponents(string: "\(baseURL)\(spaceId)/messages")!
        thread?.apply(to: &components)
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        
        var body: [String: Any] = [
            "attachment": attachmentUploadTokens.map {
                ["attachmentDataRef": ["attachmentUploadToken": $0]]
            }
        ]
        if !text.isEmpty {
            body["text"] = text
        }
        if let quotedMessageId, !quotedMessageId.isEmpty {
            body["quotedMessageMetadata"] = quoteMetadata(name: quotedMessageId, lastUpdateTime: quotedLastUpdateTime)
        }
        thread?.apply(to: &body)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(
                domain: "GoogleChatSend",
                code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                userInfo: [NSLocalizedDescriptionKey: "Message with attachment failed: \(body)"]
            )
        }
    }

    /// Updates the text of an existing message via the Chat API.
    /// Requires the `chat.messages` scope.
    func updateMessage(messageName: String, newText: String) async throws {
        var components = URLComponents(string: "\(baseURL)\(messageName)")
        components?.queryItems = [URLQueryItem(name: "updateMask", value: "text")]
        guard let url = components?.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["text": newText]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await authorizedData(for: request)
        try validateHTTPResponse(response, data: data, domain: "GoogleChatUpdateMessage")
        print("📝 Message updated: \(messageName)")
    }

    /// Deletes an existing message via the Chat API (including threaded
    /// replies). Requires the `chat.messages` scope.
    func deleteMessage(messageName: String) async throws {
        var components = URLComponents(string: "\(baseURL)\(messageName)")
        components?.queryItems = [URLQueryItem(name: "force", value: "true")]
        guard let url = components?.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        let (data, response) = try await authorizedData(for: request)
        try validateHTTPResponse(response, data: data, domain: "GoogleChatDeleteMessage")
        print("🗑 Message deleted: \(messageName)")
    }

    /// Fetches all reactions of a message across pages, aggregated by emoji.
    func fetchReactions(messageId: String) async throws -> [MessageReaction] {
        var allReactions: [ReactionItem] = []
        var pageToken: String?
        
        repeat {
            var components = URLComponents(string: "\(baseURL)\(messageId)/reactions")
            var queryItems = [URLQueryItem(name: "pageSize", value: "200")]
            if let pageToken, !pageToken.isEmpty {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            components?.queryItems = queryItems
            guard let url = components?.url else { throw URLError(.badURL) }
            
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            let (data, response) = try await authorizedData(for: request)
            try validateHTTPResponse(response, data: data, domain: "GoogleChatReactionsList")
            
            let decoded = try JSONDecoder().decode(ReactionsListResponse.self, from: data)
            allReactions.append(contentsOf: decoded.reactions ?? [])
            pageToken = decoded.nextPageToken
        } while pageToken?.isEmpty == false
        
        return aggregateReactions(allReactions)
    }

    /// Adds the current user's reaction (emoji) to a message.
    func addReaction(messageId: String, emoji: String) async throws -> MessageReaction {
        let trimmedEmoji = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmoji.isEmpty else { throw URLError(.badURL) }
        guard let url = URL(string: "\(baseURL)\(messageId)/reactions") else { throw URLError(.badURL) }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["emoji": ["unicode": trimmedEmoji]])
        
        let (data, response) = try await authorizedData(for: request)
        try validateHTTPResponse(response, data: data, domain: "GoogleChatReactionsCreate")
        let reaction = try JSONDecoder().decode(ReactionItem.self, from: data)
        return aggregateReactions([reaction]).first ?? MessageReaction(
            emoji: trimmedEmoji,
            userIds: [],
            reactionNamesByUserId: [:],
            isMine: true,
            myReactionName: nil
        )
    }

    /// Removes a reaction by its reaction resource name.
    func removeReaction(reactionId: String) async throws {
        guard let url = URL(string: "\(baseURL)\(reactionId)") else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        
        let (data, response) = try await authorizedData(for: request)
        try validateHTTPResponse(response, data: data, domain: "GoogleChatReactionsDelete")
    }

    private struct ReactionsListResponse: Decodable {
        let reactions: [ReactionItem]?
        let nextPageToken: String?
    }

    private struct ReactionItem: Decodable {
        let name: String
        let user: ReactionUser?
        let emoji: ReactionEmoji?
    }

    private struct ReactionUser: Decodable {
        let name: String?
    }

    private struct ReactionEmoji: Decodable {
        let unicode: String?
    }

    /// Groups raw reaction items by emoji into aggregated `MessageReaction`
    /// values, marking the current user's participation.
    private func aggregateReactions(_ reactions: [ReactionItem]) -> [MessageReaction] {
        var grouped: [String: [ReactionItem]] = [:]
        for reaction in reactions {
            guard let emoji = reaction.emoji?.unicode, !emoji.isEmpty else { continue }
            grouped[emoji, default: []].append(reaction)
        }
        
        return grouped.map { emoji, reactions in
            var userIds: [String] = []
            var reactionNamesByUserId: [String: String] = [:]
            var isMine = false
            var myReactionName: String?
            
            for reaction in reactions {
                guard let userId = normalizedUserId(reaction.user?.name), !userId.isEmpty else { continue }
                userIds.append(userId)
                reactionNamesByUserId[userId] = reaction.name
                if isCurrentUser(userId) {
                    isMine = true
                    myReactionName = reaction.name
                }
            }
            
            return MessageReaction(
                emoji: emoji,
                userIds: Array(Set(userIds)).sorted(),
                reactionNamesByUserId: reactionNamesByUserId,
                isMine: isMine,
                myReactionName: myReactionName
            )
        }
        .sorted { lhs, rhs in
            if lhs.count == rhs.count {
                return lhs.emoji < rhs.emoji
            }
            return lhs.count > rhs.count
        }
    }
    
    /// Looks up a user's display name through the Chat API's user resource.
    func fetchUserNameViaChatAPI(userId: String) async throws -> String {
        let url = URL(string: "https://chat.googleapis.com/v1/\(userId)")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        
        let (data, _) = try await URLSession.shared.data(for: request)
        
        struct UserResponse: Decodable {
            let name: String
            let displayName: String?
        }
        
        do {
            let response = try JSONDecoder().decode(UserResponse.self, from: data)
            return response.displayName ?? L.str("user.unknown")
        } catch {
            print("❌ Chat API did not return a name: \(error)")
            return L.str("user.unknown")
        }
    }
    
    /// Downloads attachment bytes by resource name through the media API.
    func downloadAttachment(resourceName: String) async throws -> Data {
        let urlString = "https://chat.googleapis.com/v1/media/\(resourceName)?alt=media"
        guard let url = URL(string: urlString) else {
            throw URLError(.badURL)
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        
        let (data, response) = try await URLSession.shared.data(for: request)
        
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    /// Sniffs image pixel size (EXIF-normalized) by reading only the beginning
    /// of the resource. Uses Range request first; if the server ignores Range /
    /// returns 200 or redirects, reads the stream incrementally and stops as
    /// soon as dimensions are known.
    func sniffMediaPixelSize(url: URL, useBearer: Bool) async -> CGSize? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        if useBearer {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }

        do {
            let size = try await sniffSizeByStreaming(request: request)
            if size != nil { return size }

            // If bearer was used and we got nothing useful, try one token refresh
            // path by making a lightweight authorized probe when unauthorized.
            // (The streaming path already consumed response; 401 is handled below
            // by a retry with refreshed token.)
            return nil
        } catch {
            // Retry once on 401 with refreshed token.
            if useBearer, (error as NSError).code == 401 || isUnauthorized(error) {
                let refreshed = await authManager?.refreshAccessToken() ?? false
                guard refreshed, let newToken = authManager?.accessToken else { return nil }
                self.accessToken = newToken
                var retry = URLRequest(url: url)
                retry.httpMethod = "GET"
                retry.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
                retry.setValue("Bearer \(newToken)", forHTTPHeaderField: "Authorization")
                return try? await sniffSizeByStreaming(request: retry)
            }
            return nil
        }
    }

    private func isUnauthorized(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == "MediaSniff" && ns.code == 401
    }

    /// Streams response bytes incrementally and returns as soon as image size is
    /// detected. Cancels the underlying transfer early to avoid full download.
    private func sniffSizeByStreaming(request: URLRequest) async throws -> CGSize? {
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 {
                throw NSError(domain: "MediaSniff", code: 401)
            }
            guard (200..<300).contains(http.statusCode) else {
                return nil
            }
            // 200 OK (Range ignored) or 206 Partial Content are both acceptable:
            // we read incrementally and stop when size is known.
        }

        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        var chunks = 0
        for try await byte in bytes {
            buffer.append(byte)
            // Probe periodically to keep overhead low.
            if buffer.count == 10 || buffer.count == 512 || buffer.count == 2048 || buffer.count == 8192 || buffer.count % 16384 == 0 {
                if let size = ImageDimensionProbe.size(fromPartial: buffer) {
                    return size
                }
            }
            // Safety cap: do not read forever if format is unknown.
            if buffer.count >= 2_000_000 {
                return ImageDimensionProbe.size(fromPartial: buffer)
            }
            chunks += 1
            _ = chunks
        }
        return ImageDimensionProbe.size(fromPartial: buffer)
    }
    
    /// Updates the token used for subsequent API calls.
    func updateToken(_ newToken: String) {
        self.accessToken = newToken
        print("🔧 Token updated in GoogleChatService")
    }

    /// Updates the service's view of the current user (id/email/name).
    func updateCurrentUser(id: String? = nil, email: String? = nil, name: String? = nil) {
        if let id, !id.isEmpty {
            self.currentUserId = id.replacingOccurrences(of: "people/", with: "users/")
        }
        if let email, !email.isEmpty {
            self.currentUserEmail = email
        }
        if let name, !name.isEmpty {
            self.currentUserName = name
        }
    }
    
    /// Looks up a user's primary e-mail address through the People API.
    func fetchUserEmail(userId: String) async throws -> String {
        let cleanId = userId.replacingOccurrences(of: "users/", with: "")
        let url = URL(string: "https://people.googleapis.com/v1/people/\(cleanId)?personFields=emailAddresses")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        
        let (data, _) = try await URLSession.shared.data(for: request)
        
        struct PeopleResponse: Decodable {
            let emailAddresses: [EmailAddress]?
            struct EmailAddress: Decodable {
                let value: String?
            }
        }
        
        let response = try JSONDecoder().decode(PeopleResponse.self, from: data)
        let email = response.emailAddresses?.first?.value ?? ""
        return email
    }
    
    /// Returns the raw `users/...` member IDs of a space.
    func fetchSpaceMembers(spaceId: String) async throws -> [String] {
        print("📡 fetchSpaceMembers for spaceId: \(spaceId)")
        let url = URL(string: baseURL + "\(spaceId)/members")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        
        let (data, response) = try await URLSession.shared.data(for: request)
        if let httpResponse = response as? HTTPURLResponse {
            print("📡 HTTP status fetchSpaceMembers: \(httpResponse.statusCode)")
        }
        let raw = String(data: data, encoding: .utf8) ?? "no data"
        print("📡 fetchSpaceMembers response: \(raw.prefix(500))")
        
        struct MembersResponse: Decodable {
            let memberships: [Membership]
        }
        struct Membership: Decodable {
            let member: Member
        }
        struct Member: Decodable {
            let name: String
        }
        
        let responses = try JSONDecoder().decode(MembersResponse.self, from: data)
        let userIds = responses.memberships.map { $0.member.name }
        print("📡 Members: \(userIds)")
        return userIds
    }

    /// Returns the `ChatUser` objects of a space, including membership names.
    /// - Parameter showInvited: when true, includes INVITED memberships (needed for DM message-request detection).
    func fetchSpaceMemberUsers(spaceId: String, showInvited: Bool = false) async throws -> [ChatUser] {
        print("📡 fetchSpaceMemberUsers for spaceId: \(spaceId) showInvited=\(showInvited)")
        var components = URLComponents(string: baseURL + "\(spaceId)/members")!
        if showInvited {
            components.queryItems = [URLQueryItem(name: "showInvited", value: "true")]
        }
        guard let url = components.url else {
            throw NSError(domain: "GoogleChatMembers", code: -2, userInfo: [NSLocalizedDescriptionKey: "Bad members URL"])
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        
        let (data, response) = try await authorizedData(for: request)
        try validateHTTPResponse(response, data: data, domain: "GoogleChatMembers")
        
        struct MembersResponse: Decodable {
            let memberships: [Membership]?
        }
        struct Membership: Decodable {
            let name: String?
            let member: Member?
            let state: String?
        }
        struct Member: Decodable {
            let name: String
            let displayName: String?
            let type: String?
            let avatarUrl: String?
            let email: String?
        }
        
        let decoded = try JSONDecoder().decode(MembersResponse.self, from: data)
        return decoded.memberships?.compactMap { membership in
            guard let member = membership.member, member.name.hasPrefix("users/") else {
                return nil
            }
            return ChatUser(
                id: member.name,
                email: member.email,
                displayName: member.displayName,
                avatarURL: member.avatarUrl.flatMap(URL.init(string:)),
                membershipName: membership.name,
                membershipState: membership.state
            )
        } ?? []
    }

    /// Adds a user as a member of a space and returns the created membership name.
    func createMembership(spaceId: String, userId: String) async throws -> String {
        let url = URL(string: baseURL + "\(spaceId)/members")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["member": ["name": userId, "type": "HUMAN"]])
        
        let (data, response) = try await authorizedData(for: request)
        try validateHTTPResponse(response, data: data, domain: "GoogleChatMembershipCreate")
        
        struct MembershipResponse: Decodable {
            let name: String
        }
        let decoded = try JSONDecoder().decode(MembershipResponse.self, from: data)
        return decoded.name
    }

    // MARK: - Message request (DM INVITED) experiment

    struct MembershipAcceptExperimentResult {
        let method: String
        let httpStatus: Int
        let errorStatus: String?
        let errorMessage: String?
        let rawBody: String
    }

    /// DEBUG-only experiment: tries to accept a DM message request via API.
    /// Never called automatically. Returns full API response for logging.
    func tryAcceptMessageRequestViaCreate(spaceId: String, userId: String) async -> MembershipAcceptExperimentResult {
        let url = URL(string: baseURL + "\(spaceId)/members")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["member": ["name": userId, "type": "HUMAN"]]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, response) = try await authorizedData(for: request)
            return Self.parseExperimentResult(method: "spaces.members.create(self)", data: data, response: response)
        } catch {
            return MembershipAcceptExperimentResult(
                method: "spaces.members.create(self)",
                httpStatus: -1,
                errorStatus: "CLIENT_ERROR",
                errorMessage: error.localizedDescription,
                rawBody: ""
            )
        }
    }

    /// DEBUG-only experiment: tries to patch own membership state to JOINED.
    /// Never called automatically.
    func tryAcceptMessageRequestViaPatch(membershipName: String) async -> MembershipAcceptExperimentResult {
        guard var components = URLComponents(string: baseURL + membershipName) else {
            return MembershipAcceptExperimentResult(method: "spaces.members.patch(state=JOINED)", httpStatus: -1, errorStatus: "CLIENT_ERROR", errorMessage: "Bad membership name", rawBody: "")
        }
        components.queryItems = [URLQueryItem(name: "updateMask", value: "state")]
        guard let url = components.url else {
            return MembershipAcceptExperimentResult(method: "spaces.members.patch(state=JOINED)", httpStatus: -1, errorStatus: "CLIENT_ERROR", errorMessage: "Bad URL", rawBody: "")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["state": "JOINED"])

        do {
            let (data, response) = try await authorizedData(for: request)
            return Self.parseExperimentResult(method: "spaces.members.patch(state=JOINED)", data: data, response: response)
        } catch {
            return MembershipAcceptExperimentResult(
                method: "spaces.members.patch(state=JOINED)",
                httpStatus: -1,
                errorStatus: "CLIENT_ERROR",
                errorMessage: error.localizedDescription,
                rawBody: ""
            )
        }
    }

    private static func parseExperimentResult(method: String, data: Data, response: URLResponse) -> MembershipAcceptExperimentResult {
        let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? -1
        let rawBody = String(data: data, encoding: .utf8) ?? "<non-utf8 \(data.count) bytes>"
        var errorStatus: String?
        var errorMessage: String?
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any] {
            errorStatus = err["status"] as? String
            errorMessage = err["message"] as? String
        }
        return MembershipAcceptExperimentResult(
            method: method,
            httpStatus: httpStatus,
            errorStatus: errorStatus,
            errorMessage: errorMessage,
            rawBody: String(rawBody.prefix(4000))
        )
    }

    /// Deletes a membership by its resource name.
    func deleteMembership(membershipName: String) async throws {
        let url = URL(string: baseURL + membershipName)!
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        
        let (data, response) = try await authorizedData(for: request)
        try validateHTTPResponse(response, data: data, domain: "GoogleChatMembershipDelete")
    }

    /// Deletes a membership by looking up the user's membership name in the space.
    func deleteMembershipByUserId(spaceId: String, userId: String) async throws {
        let members = try await fetchSpaceMemberUsers(spaceId: spaceId)
        guard let membershipName = members.first(where: { $0.id == userId })?.membershipName else {
            throw NSError(domain: "GoogleChatMembershipDelete", code: 404,
                          userInfo: [NSLocalizedDescriptionKey: L.str("membership.notFound")])
        }
        try await deleteMembership(membershipName: membershipName)
    }

    /// Searches the user's contacts through the People searchContacts endpoint.
    ///
    /// Note: the current UI performs local substring search over `fetchAllContacts`
    /// and space members instead; this method is kept for completeness.
    func searchUsers(query: String) async throws -> [ChatUser] {
        var components = URLComponents(string: "https://people.googleapis.com/v1/people:searchContacts")
        components?.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "readMask", value: "names,emailAddresses,photos"),
            URLQueryItem(name: "pageSize", value: "20")
        ]
        guard let url = components?.url else { return [] }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        
        let (data, response) = try await URLSession.shared.data(for: request)
        try validateHTTPResponse(response, data: data, domain: "PeopleSearchContacts")
        
        struct SearchResponse: Decodable {
            let results: [Result]?
        }
        struct Result: Decodable {
            let person: Person?
        }
        struct Person: Decodable {
            let resourceName: String?
            let names: [Name]?
            let emailAddresses: [Email]?
            let photos: [Photo]?
        }
        struct Name: Decodable {
            let displayName: String?
        }
        struct Email: Decodable {
            let value: String?
        }
        struct Photo: Decodable {
            let url: String?
        }
        
        let decoded = try JSONDecoder().decode(SearchResponse.self, from: data)
        return decoded.results?.compactMap { result in
            guard let person = result.person,
                  let resourceName = person.resourceName,
                  resourceName.hasPrefix("people/") else {
                return nil
            }
            let userId = resourceName.replacingOccurrences(of: "people/", with: "users/")
            return ChatUser(
                id: userId,
                email: person.emailAddresses?.first?.value,
                displayName: person.names?.first?.displayName,
                avatarURL: person.photos?.first?.url.flatMap(URL.init(string:))
            )
        } ?? []
    }

    /// Loads the full contact list (paginated) with e-mails, names and photos.
    func fetchAllContacts() async throws -> [ChatUser] {
        var result: [ChatUser] = []
        var pageToken: String?
        
        struct ConnectionsResponse: Decodable {
            let connections: [Person]?
            let nextPageToken: String?
        }
        struct Person: Decodable {
            let resourceName: String?
            let names: [Name]?
            let emailAddresses: [Email]?
            let photos: [Photo]?
        }
        struct Name: Decodable {
            let displayName: String?
        }
        struct Email: Decodable {
            let value: String?
        }
        struct Photo: Decodable {
            let url: String?
        }
        
        repeat {
            var components = URLComponents(string: "https://people.googleapis.com/v1/people/me/connections")
            var items = [
                URLQueryItem(name: "pageSize", value: "1000"),
                URLQueryItem(name: "personFields", value: "names,emailAddresses,photos")
            ]
            if let pageToken {
                items.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            components?.queryItems = items
            guard let url = components?.url else { break }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            
            let (data, response) = try await URLSession.shared.data(for: request)
            try validateHTTPResponse(response, data: data, domain: "PeopleConnections")
            
            let decoded = try JSONDecoder().decode(ConnectionsResponse.self, from: data)
            for person in decoded.connections ?? [] {
                guard let resourceName = person.resourceName,
                      resourceName.hasPrefix("people/"),
                      let email = person.emailAddresses?.first?.value, !email.isEmpty else {
                    continue
                }
                let userId = resourceName.replacingOccurrences(of: "people/", with: "users/")
                result.append(ChatUser(
                    id: userId,
                    email: email,
                    displayName: person.names?.first?.displayName,
                    avatarURL: person.photos?.first?.url.flatMap(URL.init(string:))
                ))
            }
            pageToken = decoded.nextPageToken
        } while pageToken != nil
        
        return result
    }

    /// Resolves the current user's People resource name (`people/...`).
    func fetchCurrentUserId() async throws -> String {
        let url = URL(string: "https://people.googleapis.com/v1/people/me?personFields=metadata")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: request)
        struct Response: Decodable {
            let resourceName: String
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        return response.resourceName
    }

    /// Batch-resolves display names and photo URLs for up to 200 user IDs via
    /// the People API.  Returns a dictionary keyed by the `users/XXX` form.
    func fetchPeopleBatch(userIds: [String]) async throws -> [String: ResolvedProfile] {
        guard !userIds.isEmpty else { return [:] }
        let maxBatch = 200
        let chunks = stride(from: 0, to: userIds.count, by: maxBatch).map {
            Array(userIds[$0..<Swift.min($0 + maxBatch, userIds.count)])
        }

        var merged: [String: ResolvedProfile] = [:]
        for chunk in chunks {
            let chunkResult = try await fetchPeopleBatchChunk(chunk)
            merged.merge(chunkResult) { _, new in new }
        }
        return merged
    }

    private func fetchPeopleBatchChunk(_ userIds: [String]) async throws -> [String: ResolvedProfile] {
        var components = URLComponents(string: "https://people.googleapis.com/v1/people:batchGet")!
        let resourceNames = userIds.map {
            URLQueryItem(name: "resourceNames", value: $0.replacingOccurrences(of: "users/", with: "people/"))
        }
        components.queryItems = resourceNames + [
            URLQueryItem(name: "personFields", value: "names,photos,emailAddresses")
        ]
        guard let url = components.url else { throw URLError(.badURL) }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        PerfBeacon.start("Net", phase: "fetchPeopleBatch:network")
        let (data, response) = try await authorizedData(for: request)
        PerfBeacon.end("Net", phase: "fetchPeopleBatch:network", detail: "bytes=\(data.count), ids=\(userIds.count)")
        try validateHTTPResponse(response, data: data, domain: "PeopleBatchGet")

        struct BatchResponse: Decodable {
            let responses: [PersonResponse]?
        }
        struct PersonResponse: Decodable {
            let resourceName: String?
            let names: [NameItem]?
            let photos: [PhotoItem]?
            let emailAddresses: [EmailItem]?
        }
        struct NameItem: Decodable {
            let displayName: String?
        }
        struct PhotoItem: Decodable {
            let url: String?
        }
        struct EmailItem: Decodable {
            let value: String?
        }

        let decoded = try JSONDecoder().decode(BatchResponse.self, from: data)
        var result: [String: ResolvedProfile] = [:]
        for item in decoded.responses ?? [] {
            guard let resourceName = item.resourceName else { continue }
            let userId = resourceName.replacingOccurrences(of: "people/", with: "users/")
            let displayName = item.names?.first?.displayName
            let photoURL = item.photos?.first?.url
            let email = item.emailAddresses?.first?.value
            result[userId] = ResolvedProfile(displayName: displayName, photoURL: photoURL, email: email)
        }
        return result
    }
    
    /// A successfully-created org custom emoji (Developer Preview).
    struct UploadedCustomEmoji: Decodable {
        let name: String?
        let uid: String?
        let emojiName: String?
    }

    /// Uploads a new custom emoji to the organization via the
    /// `customEmojis.create` endpoint (Developer Preview, Workspace-only).
    /// `data` must already be png/jpg/gif; the server whitelists those formats.
    func createCustomEmoji(emojiName: String, data: Data, filename: String) async throws -> UploadedCustomEmoji {
        guard let url = URL(string: baseURL + "customEmojis") else { throw URLError(.badURL) }

        let resource: [String: Any] = [
            "emojiName": emojiName,
            "payload": [
                "filename": filename,
                "fileContent": data.base64EncodedString()
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: resource)
        print("[Diag] create custom emoji: emojiName=\(emojiName), filename=\(filename), bytes=\(data.count)")

        let (data, response) = try await authorizedData(for: request)
        try validateHTTPResponse(response, data: data, domain: "CustomEmojiCreate")
        let decoded = try JSONDecoder().decode(UploadedCustomEmoji.self, from: data)
        print("✅ Custom emoji created: \(decoded.emojiName ?? "?") / \(decoded.name ?? "?") / uid=\(decoded.uid ?? "?")")
        return decoded
    }
    
    /// Throws a descriptive error when the HTTP response is not a 2xx status.
    private func validateHTTPResponse(_ response: URLResponse, data: Data, domain: String) throws {
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(
                domain: domain,
                code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                userInfo: [NSLocalizedDescriptionKey: body]
            )
        }
    }
}

extension GoogleChatService {
    private func pinRequest(_ path: String, method: String = "GET", message: String? = nil,
                            token: String? = nil) async throws -> Data {
        var parts = URLComponents(string: baseURL + path)
        if let token { parts?.queryItems = [URLQueryItem(name: "pageToken", value: token)] }
        guard let url = parts?.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        if let message {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["message": message])
        }
        let (data, response) = try await authorizedData(for: request)
        try validateHTTPResponse(response, data: data, domain: "MessagePins")
        return data
    }

    func listMessagePins(in space: String) async throws -> [MessagePin] {
        var result = [MessagePin]()
        var token: String?
        repeat {
            let data = try await pinRequest(space + "/messagePins", token: token)
            let page = try JSONDecoder().decode(MessagePinPage.self, from: data)
            result += page.messagePins ?? []
            token = page.nextPageToken
        } while token?.isEmpty == false
        return result
    }

    func createMessagePin(in space: String, message: String) async throws -> MessagePin {
        let data = try await pinRequest(space + "/messagePins", method: "POST", message: message)
        return try JSONDecoder().decode(MessagePin.self, from: data)
    }

    func deleteMessagePin(_ pin: MessagePin) async throws {
        _ = try await pinRequest(pin.name, method: "DELETE")
    }

    func pinnedMessage(_ pin: MessagePin, in space: String) async throws -> Message {
        let data = try await pinRequest(pin.message)
        let object = try JSONSerialization.jsonObject(with: data)
        let wrapped = try JSONSerialization.data(withJSONObject: ["messages": [object]])
        guard let row = try decodeMessages(wrapped, spaceId: space).messages.first else {
            throw URLError(.cannotDecodeContentData)
        }
        return row
    }
}
