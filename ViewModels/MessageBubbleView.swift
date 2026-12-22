import SwiftUI
import AppKit

/// A single message row: sender name, attributed text, reactions, attachment
/// rows and the timestamp. Messages from the current user are right-aligned.
struct MessageBubbleView: View {
    let message: Message
    let accessToken: String
    var onSenderTap: ((String) -> Void)? = nil
    var mentionDisplayNames: [String: String] = [:]
    var onViewportVisible: ((String) -> Void)? = nil
    var onViewportHidden: ((String) -> Void)? = nil
    var onToggleReaction: ((String, String) async -> Void)? = nil
    var onEdit: ((Message) -> Void)? = nil
    var onDelete: ((Message) -> Void)? = nil
    var onQuote: ((Message) -> Void)? = nil
    /// Starts a thread reply for this message (or a new thread when it has none).
    var onReplyInThread: ((Message) -> Void)? = nil
    /// Label for the thread action, supplied by the view model so it can tell
    /// whether the thread already exists. Falls back to "start thread".
    var threadActionTitle: String? = nil
    /// Highlights a thread root while it has unread incoming replies.
    var hasUnreadThreadReplies: Bool = false
    /// Opens the "add custom icon" upload sheet.
    var onAddCustomIcon: (() -> Void)? = nil
    /// Looks up the live message for a quoted id in the current feed.
    var resolveQuotedMessage: ((String) -> Message?)? = nil
    /// Scrolls the feed to the original message of a quote.
    var onQuoteTap: ((String) -> Void)? = nil
    /// Step 4: visibility store for deferring media size changes in intersecting rows.
    var viewportVisibility: FeedViewportVisibility = .dummy
    
    @ObservedObject private var reactionHistory = ReactionHistoryStore.shared
    @ObservedObject private var config = ConfigManager.shared
    @ObservedObject var nameResolver: NameResolver
    /// Fallback avatar URLs from the space's membership list, used when the
    /// People API has no photo for a sender.
    var memberAvatarURLs: [String: URL] = [:]
    @State private var showReactionPicker = false
    /// Видимость строки управляет анимацией GIF (первый кадр вне viewport).
    @State private var isInViewport = false

    /// GIF-источники, которые нужно показать отдельным блоком. attachedGifs —
    /// основной источник; запасные (ссылка в тексте / GIF-вложение) добавляем
    /// только если вложений нет (иначе они уже рисуются в AttachmentRow).
    private var inlineGifSources: [GifSource] {
        if !message.attachedGifs.isEmpty {
            return GifResolver.sources(from: message)
        }
        if message.attachments.isEmpty {
            return GifResolver.sources(from: message)
        }
        return []
    }

    var body: some View {
        PerfBeacon.markRareView("Render", phase: "bubbleBody", detail: "id=\(message.id.suffix(12)), len=\(message.text.count)")
        HStack {
            if message.isFromMe { Spacer() }
            
            VStack(alignment: message.isFromMe ? .trailing : .leading, spacing: 4) {
                if !message.isFromMe {
                    if let senderId = message.senderId {
                        let avatarURL = nameResolver.avatarURL(for: senderId) ?? memberAvatarURLs[senderId]
                        HStack(spacing: 6) {
                            AvatarImage(url: avatarURL,
                                        name: message.authorName,
                                        accessToken: accessToken)
                                .frame(width: 20, height: 20)
                            Button(message.authorName) {
                                onSenderTap?(senderId)
                            }
                            .font(feedSenderFont)
                            .foregroundColor(feedSenderColor)
                            .buttonStyle(.plain)
                        }
                    } else {
                        Text(message.authorName)
                            .font(feedSenderFont)
                            .foregroundColor(feedSenderColor)
                    }
                }
                

                if message.mentionsMe {
                    Label(L.str("mention.you"), systemImage: "at")
                        .font(.caption.bold())
                        .foregroundStyle(.purple)
                }

                if let forwarded = message.forwardedMessage {
                    forwardedBlock(forwarded)
                } else if let quoted = message.quotedMessage {
                    quotedBlock(quoted)
                }

                // Сообщение с GIF может иметь пустой text — пузырь не рисуем.
                // Если текст состоит только из ссылки на этот GIF, ссылку тоже
                // скрываем (она продублирована самим GIF).
                if !message.text.isEmpty && !GifResolver.isTextOnlyGifLink(message) {
                    let attributedText = PerfBeacon.measureReturn("Render", phase: "attributed", minMs: 3, detail: "len=\(message.text.count)") {
                        message.text.attributedStringWithLinks(
                            mentionDisplayNames: mentionDisplayNames,
                            linkFont: feedLinkFont,
                            linkColor: mainBubbleLinkColor,
                            formattedText: message.formattedText
                        )
                    }
                    Text(attributedText)
                        .font(feedMessageFont)
                        .foregroundColor(feedTextColor)
                        // Selection must be enabled on the Text itself: putting
                        // it after the bubble decorations can stop macOS from
                        // making the text selectable.
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(message.isFromMe ? Color.blue.opacity(0.6) : message.mentionsMe ? Color.purple.opacity(0.19) : Color(NSColor.controlBackgroundColor))
                        .cornerRadius(16)
                        // Re-measure the wrapped height whenever the bubble's
                        // width changes. Without this, after the window narrows
                        // the text keeps the one-line height measured at the
                        // previous, wider width, so the second line is clipped.
                        // Applied to the whole bubble, not the Text, so text
                        // selection keeps working.
                        .fixedSize(horizontal: false, vertical: true)
                }
                
                if !message.attachments.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(message.attachments) { attachment in
                            AttachmentRow(
                                attachment: attachment,
                                message: message,
                                accessToken: accessToken,
                                rowID: message.id,
                                viewportVisibility: viewportVisibility
                            )
                        }
                    }
                }

                // attachedGifs (и запасная ссылка в тексте) — отдельный блок:
                // у сообщения может не быть ни text, ни attachment, поэтому
                // раньше такой пузырь оставался пустым и не отображался.
                if !inlineGifSources.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(inlineGifSources, id: \.url) { source in
                            GifView(
                                source: source,
                                accessToken: accessToken,
                                isVisible: isInViewport,
                                rowID: message.id,
                                viewportVisibility: viewportVisibility
                            ) {
                                NSWorkspace.shared.open(source.url)
                            }
                        }
                    }
                }

                if !message.reactions.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(message.reactions) { reaction in
                                Button {
                                    toggleReaction(reaction.emoji)
                                } label: {
                                    Text("\(reaction.emoji) \(reaction.count)")
                                        .font(.caption)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(reaction.isMine ? Color.accentColor.opacity(0.25) : Color(NSColor.controlBackgroundColor))
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                // Всплывающая подсказка с логами поставивших реакцию.
                                .help(reactionUsersText(reaction))
                                .onAppear {
                                    // Подтягиваем имена пользователей, которые ещё не разрешены,
                                    // чтобы подсказка обновлялась по мере готовности данных.
                                    Task { await nameResolver.resolve(userIds: Set(reaction.userIds)) }
                                    if ReactionDiagnosticsLogger.shared.isEnabled {
                                        ReactionDiagnosticsLogger.shared.log(
                                            stage: "ui",
                                            messageId: message.id,
                                            spaceId: nil,
                                            createdTime: message.timestamp,
                                            loadedVia: nil,
                                            fields: [
                                                "modelReactionCount": message.reactions.count,
                                                "displayedReactionCount": message.reactions.count,
                                                "uiMismatch": false,
                                                "chipEmoji": reaction.emoji,
                                                "chipCount": reaction.count,
                                                "chipIsMine": reaction.isMine,
                                                "chipEvent": "render",
                                            ]
                                        )
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 260, alignment: message.isFromMe ? .trailing : .leading)
                    .onAppear {
                        if ReactionDiagnosticsLogger.shared.isEnabled {
                            ReactionDiagnosticsLogger.shared.log(
                                stage: "ui",
                                messageId: message.id,
                                spaceId: nil,
                                createdTime: message.timestamp,
                                loadedVia: nil,
                                fields: [
                                    "modelReactionCount": message.reactions.count,
                                    "displayedReactionCount": message.reactions.count,
                                    "uiMismatch": false,
                                    "chipEvent": "sectionAppear",
                                ]
                            )
                        }
                    }
                    .onChange(of: message.reactions.count) { oldCount, newCount in
                        if ReactionDiagnosticsLogger.shared.isEnabled {
                            ReactionDiagnosticsLogger.shared.log(
                                stage: "ui",
                                messageId: message.id,
                                spaceId: nil,
                                createdTime: message.timestamp,
                                loadedVia: nil,
                                fields: [
                                    "modelReactionCount": newCount,
                                    "displayedReactionCount": newCount,
                                    "uiMismatch": false,
                                    "oldCount": oldCount,
                                    "chipEvent": "countChanged",
                                ]
                            )
                        }
                    }
                }
                
                Text(formatFullDate(message.timestamp))
                    .font(feedTimeFont)
                    .foregroundColor(feedTimeColor)
            }
            
            if !message.isFromMe { Spacer() }
        }
        .padding(.horizontal)
        .contextMenu {
            if !message.text.isEmpty || !message.attachments.isEmpty || message.forwardedMessage != nil {
                Button(L.str("copy.text")) {
                    copyToClipboard()
                }
            }
            Button(L.str("quote")) {
                onQuote?(message)
            }
            Button(threadActionTitle ?? L.str("thread.new")) {
                onReplyInThread?(message)
            }
            if message.isFromMe {
                Button(L.str("edit")) {
                    onEdit?(message)
                }
                Button(L.str("delete"), role: .destructive) {
                    onDelete?(message)
                }
                Divider()
            }
            ForEach(reactionHistory.menuEmojis, id: \.self) { emoji in
                Button(emoji) {
                    toggleReaction(emoji)
                }
            }
            Divider()
            Button(L.str("more.reactions")) {
                showReactionPicker = true
            }
            Divider()
            Button(L.str("add.custom.icon")) {
                onAddCustomIcon?()
            }
        }
        .sheet(isPresented: $showReactionPicker) {
            ReactionPickerView { emoji in
                toggleReaction(emoji)
                showReactionPicker = false
            }
        }
        .onAppear {
            isInViewport = true
            onViewportVisible?(message.id)
        }
        .onDisappear {
            isInViewport = false
            onViewportHidden?(message.id)
        }
    }

    private var feedMessageFont: Font {
        let settings = config.fontSettings(for: "text")
        return configuredFont(settings: settings, emphasized: hasUnreadThreadReplies)
    }

    private var feedTextColor: Color {
        configuredColor(for: "text", defaultColor: message.isFromMe ? .white : .primary)
    }

    private var feedSenderFont: Font {
        let settings = config.fontSettings(for: "sender")
        return configuredFont(settings: settings, emphasized: hasUnreadThreadReplies)
    }

    private var feedSenderColor: Color {
        configuredColor(for: "sender", defaultColor: .secondary)
    }

    private var feedTimeFont: Font {
        configuredFont(settings: config.fontSettings(for: "time"), emphasized: false)
    }

    private var feedTimeColor: Color {
        configuredColor(for: "time", defaultColor: .secondary)
    }

    private var feedLinkFont: Font {
        configuredFont(settings: config.fontSettings(for: "link"), emphasized: hasUnreadThreadReplies)
    }

    private var feedLinkColor: Color {
        configuredColor(for: "link", defaultColor: .blue)
    }

    /// Link colour for the main bubble. On the outgoing blue bubble the default
    /// system-blue link is almost indistinguishable from the background, so use
    /// the bubble text colour there; the underline still marks it as a link.
    private var mainBubbleLinkColor: Color {
        message.isFromMe ? .white : feedLinkColor
    }

    private var feedQuoteFont: Font {
        configuredFont(settings: config.fontSettings(for: "quote"), emphasized: false)
    }

    private var feedQuoteAuthorFont: Font {
        let settings = config.fontSettings(for: "quote")
        var compact = settings
        compact.size = max(10, settings.size * 0.75)
        return configuredFont(settings: compact, emphasized: false)
    }

    private var feedQuoteColor: Color {
        configuredColor(for: "quote", defaultColor: .secondary)
    }

    private func configuredColor(for element: String, defaultColor: Color) -> Color {
        let colorHex = config.fontSettings(for: element).colorHex
        return colorHex == "default" ? defaultColor : Color(feedHex: colorHex)
    }

    private func configuredFont(settings: FeedFontSettings, emphasized: Bool) -> Font {
        var font: Font
        if settings.family == "system" {
            font = .system(size: CGFloat(settings.size))
        } else {
            font = .custom(settings.family, size: CGFloat(settings.size))
        }

        switch settings.style {
        case "semibold":
            font = font.weight(.semibold)
        case "bold":
            font = font.weight(.bold)
        case "italic":
            font = font.italic()
        case "boldItalic":
            font = font.weight(.bold).italic()
        default:
            break
        }

        if emphasized && settings.style != "bold" && settings.style != "boldItalic" {
            font = font.weight(.semibold)
        }
        return font
    }

    /// Toggles a reaction on this message through the parent view model.
    private func toggleReaction(_ emoji: String) {
        Task {
            await onToggleReaction?(message.id, emoji)
        }
    }

    /// Собирает строку с логами пользователей, поставивших реакцию, для всплывающей
    /// подсказки. Имена разрешаются через NameResolver (имя → email → краткий ID).
    private func reactionUsersText(_ reaction: MessageReaction) -> String {
        let names = reaction.userIds.map { nameResolver.displayName(for: $0) }
        return names.joined(separator: ", ")
    }

    /// Renders the snapshot embedded in a forwarded message. Unlike a quote,
    /// this is the whole message: the destination row often has no text and no
    /// attachments of its own. There is deliberately no tap target — the source
    /// message usually belongs to a space the reader cannot open.
    @ViewBuilder
    private func forwardedBlock(_ forwarded: ForwardedMessage) -> some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.accentColor.opacity(0.6))
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "arrowshape.turn.up.right.fill")
                        .font(.caption2)
                    Text(L.str("forward.title"))
                        .font(feedQuoteAuthorFont)
                }
                .foregroundColor(feedQuoteColor)

                if let source = forwarded.sourceSpaceName, !source.isEmpty {
                    Text(L.str("forward.from", source))
                        .font(feedQuoteAuthorFont)
                        .foregroundColor(feedQuoteColor)
                }

                if let author = forwarded.authorName, !author.isEmpty {
                    Text(author)
                        .font(feedSenderFont)
                        .foregroundColor(feedSenderColor)
                }

                if let text = forwarded.text, !text.isEmpty {
                    let attributedText = text.attributedStringWithLinks(
                        mentionDisplayNames: mentionDisplayNames,
                        linkFont: feedLinkFont,
                        linkColor: feedLinkColor,
                        formattedText: forwarded.formattedText
                    )
                    Text(attributedText)
                        .font(feedMessageFont)
                        .foregroundColor(configuredColor(for: "text", defaultColor: .primary))
                        .textSelection(.enabled)
                }

                if !forwarded.attachments.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(forwarded.attachments) { attachment in
                            AttachmentRow(
                                attachment: attachment,
                                message: message,
                                accessToken: accessToken,
                                rowID: message.id,
                                viewportVisibility: viewportVisibility
                            )
                        }
                    }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
        .cornerRadius(8)
    }

    /// The quoted-message block rendered above the main bubble: a thin accent
    /// border, a light backdrop, the author and a snippet in italics, and the
    /// whole block is clickable to jump to the original message.
    @ViewBuilder
    private func quotedBlock(_ quoted: QuotedMessage) -> some View {
        let live = resolveQuotedMessage?(quoted.messageId)
        let quoteAuthor = live?.authorName ?? quoted.authorName
        let quoteText = live?.text ?? quoted.text
        Button {
            onQuoteTap?(quoted.messageId)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.accentColor.opacity(0.6))
                        .frame(width: 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(quoteAuthor?.isEmpty == false ? quoteAuthor! : L.str("quote.original"))
                        .font(feedQuoteAuthorFont)
                        .foregroundColor(feedQuoteColor)
                    if let quoteText, !quoteText.isEmpty {
                        Text(quoteText)
                            .font(feedQuoteFont)
                            .foregroundColor(feedQuoteColor)
                            .lineLimit(4)
                            .multilineTextAlignment(.leading)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
            .cornerRadius(8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(L.str("quote.jump"))
    }

    /// Copies the raw message text into the system pasteboard.
    private func copyToClipboard() {
        let parts = [message.text, message.forwardedMessage?.text ?? ""]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let text = parts.isEmpty ? message.forwardedMessage?.formattedText ?? "" : parts.joined(separator: "\n\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        print("📋 Text copied")
    }

    @MainActor
    private static var dateFormatters: [String: DateFormatter] = [:]

    @MainActor
    private static func cachedDateFormatter(key: String, configure: (DateFormatter) -> Void) -> DateFormatter {
        if let existing = dateFormatters[key] {
            return existing
        }
        let formatter = DateFormatter()
        configure(formatter)
        dateFormatters[key] = formatter
        return formatter
    }

    /// Formats the message timestamp: time for today, "Yesterday"-style for
    /// yesterday, weekday + time within the week, else a short date.
    private func formatFullDate(_ date: Date) -> String {
        let now = Date()
        let calendar = Calendar.current
        let localeID = L.isRussian ? "ru_RU" : "en_US"
        
        if calendar.isDateInToday(date) {
            let formatter = Self.cachedDateFormatter(key: "today") {
                $0.timeStyle = .short
            }
            return formatter.string(from: date)
        } else if calendar.isDateInYesterday(date) {
            let format = L.str("date.yesterday")
            let formatter = Self.cachedDateFormatter(key: "yesterday_\(localeID)_\(format)") {
                $0.dateFormat = format
            }
            return formatter.string(from: date)
        } else if let daysAgo = calendar.dateComponents([.day], from: date, to: now).day, daysAgo < 7 {
            let formatter = Self.cachedDateFormatter(key: "weekday_\(localeID)") {
                $0.dateFormat = "EEEE, HH:mm"
                $0.locale = Locale(identifier: localeID)
            }
            return formatter.string(from: date)
        } else {
            let formatter = Self.cachedDateFormatter(key: "short_\(localeID)") {
                $0.dateStyle = .short
                $0.timeStyle = .short
                $0.locale = Locale(identifier: localeID)
            }
            return formatter.string(from: date)
        }
    }
}

private struct SendableDecodedImage: @unchecked Sendable {
    let image: NSImage
}


/// Renders one attachment: an inline preview for images plus a download
/// button, or a file card with icon, name and size for other files.
struct AttachmentRow: View {
    let attachment: Attachment
    let message: Message
    let accessToken: String
    var rowID: String = ""
    @ObservedObject var viewportVisibility: FeedViewportVisibility = .dummy
    @State private var decodedImage: NSImage?
    @State private var isLoading = true
    /// Set while the row is inside the viewport. Nothing is downloaded before
    /// that, so a fast scroll through a long feed does not start fetches for
    /// pictures the reader never stopped on.
    @State private var isInViewport = false
    /// Whether `reservedAspectRatio` came from the header probe. When it did it
    /// is authoritative, and the decoded image must not be allowed to change
    /// the row height a second time.
    @State private var wasReservedFromProbe = false
    @State private var fileSize: Int64 = 0
    /// Aspect ratio the image slot is laid out with. Reserved from the known or
    /// probed pixel size *before* the bytes arrive, so the row occupies the same
    /// height in the loading and the loaded state and the feed never reflows.
    @State private var reservedAspectRatio: CGFloat = ImageDimensions.fallbackAspectRatio
    /// Кадр в points по единому правилу `MediaLayout` (пока точный размер не
    /// известен — резервный 4:3 320×240 pt). Фиксируется в `init`, чтобы
    /// строка не меняла высоту после загрузки картинки.
    @State private var reservedDisplaySize: CGSize = MediaLayout.fallbackSize
    /// Deferred size discovered while intersecting viewport (Step 4).
    @State private var pendingReservedPixelSize: CGSize?

    /// GIF-состояние (запасной источник — GIF-вложение).
    @State private var gifSource: GifSource?

    init(attachment: Attachment, message: Message, accessToken: String, rowID: String = "", viewportVisibility: FeedViewportVisibility = .dummy) {
        self.attachment = attachment
        self.message = message
        self.accessToken = accessToken
        self.rowID = rowID
        self._viewportVisibility = ObservedObject(wrappedValue: viewportVisibility)
        // Берём запомненное соотношение сторон ещё до первой разметки, иначе
        // строка сначала встанет с фолбэком 16:9, а после срабатывания пробы
        // разрастётся (для высокой картинки — с ~339 до 500 пт). FeedViewportAnchor
        // воспринимает это как изменение контента и тянет скролл обратно на
        // изображение, мешая пролистывать ленту вверх.
        let key = attachment.resourceName ?? attachment.name
        if let size = ImageDimensions.shared.cachedSize(forKey: key), size.height > 0 {
            let slot = MediaLayout.displaySize(forPixelSize: size)
            _reservedAspectRatio = State(initialValue: size.width / size.height)
            _wasReservedFromProbe = State(initialValue: true)
            _reservedDisplaySize = State(initialValue: slot)
#if DEBUG
            MediaLayout.logSlotOnce(key: key, pixel: size, slot: slot)
#endif
        } else {
            _reservedAspectRatio = State(initialValue: ImageDimensions.fallbackAspectRatio)
            _wasReservedFromProbe = State(initialValue: false)
            _reservedDisplaySize = State(initialValue: MediaLayout.fallbackSize)
        }
        _decodedImage = State(initialValue: nil)
        _isLoading = State(initialValue: true)
        _isInViewport = State(initialValue: false)
        _fileSize = State(initialValue: 0)
        _gifSource = State(initialValue: nil)
    }

    private static let maxImageHeight: CGFloat = 500
    /// Grace period between a row becoming visible and its download starting.
    private static let imageLoadDelay: TimeInterval = 0.25
    /// Height of the download button, reserved while the image is still loading
    /// so the row does not grow when the real content replaces the spinner.
    private static let downloadButtonHeight: CGFloat = 16

    /// In-memory cache of resolved attachment sizes keyed by download URL, so
    /// reloads of the same message do not re-probe the server.
    private static var sizeCache: [String: Int64] = [:]
    
    var body: some View {
        content
            // Nothing is fetched before the row is actually on screen, and then
            // only after a short beat: rows are built a little before they
            // scroll into view, and flicking through a long feed should not
            // start downloads for pictures the reader never stopped on. Leaving
            // the viewport cancels the pending work through `task(id:)`.
            .onAppear {
                isInViewport = true
                applyCachedAspectRatio()
            }
            .onDisappear { isInViewport = false }
            .onChange(of: viewportVisibility.intersectingIDs) { _ in
                flushPendingReservedSizeIfAllowed()
            }
            .onChange(of: viewportVisibility.mode) { _ in
                flushPendingReservedSizeIfAllowed()
            }
            .task(id: isInViewport) {
                guard isInViewport else { return }
                if attachment.isGif {
                    // GIF: через GifLoader, не привязан к жизненному циклу строки
                    return
                }
                guard attachment.isImage else { return }
                // Settle the slot height before any delay or download, using the
                // remembered ratio when we have one so the first layout is already
                // the final height.
                applyCachedAspectRatio()
                await resolveDimensions()
                guard !Task.isCancelled else { return }
                // Cached bytes cost nothing to show, so they skip the delay.
                if ImageCache.shared.get(forKey: imageCacheKey) == nil {
                    try? await Task.sleep(for: .seconds(Self.imageLoadDelay))
                    guard !Task.isCancelled else { return }
                }
                await loadImage()
            }
            // Разрешение GIF-источника происходит один раз при создании строки.
            .task {
                if attachment.isGif, let url = attachment.url {
                    gifSource = GifSource(url: url, width: nil, height: nil,
                                          messageId: message.id)
                }
            }
    }

    private var content: some View {
        Group {
            if attachment.isGif {
                gifContent
            } else if attachment.isImage {
                if let decodedImage {
                    VStack(alignment: .leading, spacing: 4) {
                        imageSlot {
                            Image(nsImage: decodedImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                        }
                        Button(L.str("download")) {
                            downloadFile(from: attachment.url)
                        }
                        .font(.caption)
                        .frame(height: Self.downloadButtonHeight)
                    }
                    .padding(8)
                    .background(Color.gray.opacity(0.1))
                    .cornerRadius(8)
                } else if isLoading {
                    VStack(alignment: .leading, spacing: 4) {
                        imageSlot {
                            HStack {
                                ProgressView()
                                    .controlSize(.small)
                                Text(L.str("loading"))
                                    .font(.caption)
                            }
                        }
                        Color.clear.frame(height: Self.downloadButtonHeight)
                    }
                    .padding(8)
                    .background(Color.gray.opacity(0.1))
                    .cornerRadius(8)
                } else {
                    // Keeps the reserved slot height: a failed download must not
                    // collapse the row, otherwise an offline burst of failures
                    // would reflow the whole feed at once.
                    VStack(alignment: .leading, spacing: 4) {
                        imageSlot {
                            HStack {
                                Image(systemName: "exclamationmark.triangle")
                                Text(L.str("load.failed"))
                                    .font(.caption)
                            }
                        }
                        Button(L.str("download")) {
                            downloadFile(from: attachment.url)
                        }
                        .font(.caption)
                        .frame(height: Self.downloadButtonHeight)
                    }
                    .padding(8)
                    .background(Color.gray.opacity(0.1))
                    .cornerRadius(8)
                }
            } else {
                HStack {
                    Image(systemName: fileIcon(for: attachment.mimeType))
                        .font(.title2)
                    VStack(alignment: .leading) {
                        Text(attachment.name)
                            .font(.caption)
                            .lineLimit(1)
                        if fileSize > 0 {
                            Text(formatBytes(fileSize))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    Button(L.str("download")) {
                        downloadFile(from: attachment.url)
                    }
                    .font(.caption)
                }
                .padding(8)
                .background(Color.gray.opacity(0.1))
                .cornerRadius(8)
                .task { await determineSize() }
            }
        }
    }
    
    /// Lays the image out at a fixed size so the placeholder and the decoded
    /// picture occupy exactly the same space and the row height does not change
    /// when the download finishes.
    ///
    /// Новый контур (`MediaLayout.isUnifiedEnabled`): кадр в points по единому
    /// правилу (максимум 320×240, без апскейла, короткая сторона >= 48 pt),
    /// картинка вписывается пропорционально через `.aspectRatio(.fit)`.
    /// Старый контур оставлен переключателем для сравнения.
    @ViewBuilder
    private func imageSlot<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if MediaLayout.isUnifiedEnabled {
            content()
                .frame(width: reservedDisplaySize.width, height: reservedDisplaySize.height)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            content()
                .aspectRatio(reservedAspectRatio, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: Self.maxImageHeight)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    /// GIF-контент: через GifLoader + GifView. Место резервируется до загрузки
    /// (запасное соотношение 4:3), после загрузки высота не сдвигает прокрутку.
    /// GifView сам загружает данные и включает анимацию только в viewport.
    private var gifContent: some View {
        Group {
            if let source = gifSource {
                GifView(
                    source: source,
                    accessToken: accessToken,
                    isVisible: isInViewport,
                    rowID: rowID,
                    viewportVisibility: viewportVisibility
                ) {
                    NSWorkspace.shared.open(source.url)
                }
            } else {
                // Заглушка на время разрешения источника
                loadingView
            }
        }
    }

    private var loadingView: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color.gray.opacity(0.15))
            .overlay {
                ProgressView()
                    .controlSize(.small)
            }
            .frame(maxWidth: 320, maxHeight: 240)
    }

    /// Remembers the decoded image's **pixel** size (ImageIO/bitmap, with EXIF
    /// orientation) so the next launch can reserve the exact slot without a
    /// network round trip. Never reads `NSImage.size` in points and never
    /// changes the current slot size, so the feed does not reflow.
    private func rememberDimensions(from data: Data, decodedImage: NSImage? = nil, forKey key: String) {
        let size = ImageDimensionProbe.size(fromPartial: data)
            ?? (decodedImage ?? NSImage(data: data)).flatMap { MediaLayout.pixelSize(of: $0) }
        guard let size, size.width > 0, size.height > 0 else { return }
        ImageDimensions.shared.store(size, forKey: key,
                                     kind: attachment.isGif ? "gif" : "image")
    }

    /// Applies a previously measured ratio at first appearance, so a picture
    /// whose size the background sniffer resolved before this row was created
    /// does not have to sit on the 4:3 fallback.
    ///
    /// No-op when `init` already took the size from cache. In Step 4 newRules
    /// mode, applying a newly discovered size is deferred while the row
    /// intersects the viewport to avoid visible jumps.
    private func applyCachedAspectRatio() {
        guard !wasReservedFromProbe else { return }
        guard let cached = ImageDimensions.shared.cachedSize(forKey: imageCacheKey),
              cached.height > 0 else { return }
        if viewportVisibility.shouldDeferMediaResize(for: rowID) {
            pendingReservedPixelSize = cached
#if DEBUG
            if ReactionDiagnosticsLogger.shared.isEnabled {
                ReactionDiagnosticsLogger.shared.log(
                    stage: "scroll_anchor",
                    messageId: String(rowID.suffix(6)),
                    spaceId: nil,
                    createdTime: nil,
                    loadedVia: "AttachmentRow",
                    fields: [
                        "event": "defer_media_size",
                        "reason": "intersects_viewport",
                        "kind": "image",
                        "pixelWidth": Int(cached.width.rounded()),
                        "pixelHeight": Int(cached.height.rounded())
                    ]
                )
            }
#endif
            return
        }
        reservedAspectRatio = cached.width / cached.height
        reservedDisplaySize = MediaLayout.displaySize(forPixelSize: cached)
        wasReservedFromProbe = true
    }

    private func flushPendingReservedSizeIfAllowed() {
        guard let cached = pendingReservedPixelSize else { return }
        guard !viewportVisibility.shouldDeferMediaResize(for: rowID) else { return }
        guard cached.height > 0 else { return }
        reservedAspectRatio = cached.width / cached.height
        reservedDisplaySize = MediaLayout.displaySize(forPixelSize: cached)
        wasReservedFromProbe = true
        pendingReservedPixelSize = nil
#if DEBUG
        if ReactionDiagnosticsLogger.shared.isEnabled {
            ReactionDiagnosticsLogger.shared.log(
                stage: "scroll_anchor",
                messageId: String(rowID.suffix(6)),
                spaceId: nil,
                createdTime: nil,
                loadedVia: "AttachmentRow",
                fields: [
                    "event": "apply_deferred_media_size",
                    "kind": "image",
                    "pixelWidth": Int(cached.width.rounded()),
                    "pixelHeight": Int(cached.height.rounded())
                ]
            )
        }
#endif
    }

    /// Asks the server for just the first bytes of the image so the slot can be
    /// laid out at its final height before the full download completes. Falls
    /// back to a remembered size from a previous run, and finally to 4:3.
    ///
    /// `reservedDisplaySize` is set once in `init` (from cache or the 4:3
    /// fallback) and must not be overwritten here — otherwise the row height
    /// changes after the first layout and `FeedViewportAnchor` yanks the scroll
    /// back onto the image (feed jerking). We still probe and store the size in
    /// the cache so the next launch lays out correctly from the start.
    private func resolveDimensions() async {
        let key = imageCacheKey
        if let cached = ImageDimensions.shared.cachedSize(forKey: key) {
            // init already applied this value; nothing to do.
            return
        }

        let measured = await ImageDimensions.shared.resolveSize(forKey: key) {
            await self.probeImageDimensions()
        }
        guard !Task.isCancelled, let measured else { return }
        // Store for future launches; keep the slot height fixed so the feed
        // doesn't reflow while this image is still landing.
        ImageDimensions.shared.store(measured, forKey: key)
    }

    /// Fetches a small byte range and reads the pixel size out of the image
    /// header. Returns nil when no candidate URL yields a parsable header.
    private func probeImageDimensions() async -> CGSize? {
        for candidate in imageCandidates() {
            if Task.isCancelled { return nil }
            var request = URLRequest(url: candidate.url)
            request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
            if candidate.authorization == .bearer {
                request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            }
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let size = ImageDimensionProbe.size(fromPartial: data) else {
                continue
            }
            return size
        }
        return nil
    }

    /// Decodes image bytes off the main thread so `body` never parses raw data.
    private func decodeImage(_ data: Data) async -> NSImage? {
        let box = await Task.detached(priority: .utility) {
            NSImage(data: data).map { SendableDecodedImage(image: $0) }
        }.value
        return box?.image
    }

    /// Loads an image preview via unified ImagePipeline (ImageIO thumbnail, decoded
    /// in background, cached by pixel cost). Falls back to legacy full decode only
    /// when thumbnail creation fails.
    private func loadImage() async {
        let cacheKey = imageCacheKey
        let maxPixel = max(960, Int(max(reservedDisplaySize.width, reservedDisplaySize.height) * 2))

        // Fast path: memory/disk preview cache.
        if let preview = await ImagePipeline.shared.thumbnail(for: cacheKey, maxPixelSize: maxPixel) {
            if Task.isCancelled { return }
            let pixel = preview.pixelSize
            if pixel.width > 0, pixel.height > 0 {
                ImageDimensions.shared.store(pixel, forKey: cacheKey, kind: attachment.isGif ? "gif" : "image")
            }
            await MainActor.run {
                self.decodedImage = preview.image
                self.isLoading = false
            }
            return
        }

        PerfBeacon.start("Image", phase: "loadImageData")
        do {
            let data = try await loadImageData()
            PerfBeacon.end("Image", phase: "loadImageData", detail: "bytes=\(data.count)")
            if Task.isCancelled { return }

            // Keep original on disk for Quick Look / re-decode; decode thumbnail via ImageIO.
            let preview = await ImagePipeline.shared.thumbnail(for: cacheKey, maxPixelSize: maxPixel, originalData: data)
            if let preview {
                let pixel = preview.pixelSize
                if pixel.width > 0, pixel.height > 0 {
                    ImageDimensions.shared.store(pixel, forKey: cacheKey, kind: attachment.isGif ? "gif" : "image")
                }
                await MainActor.run {
                    self.decodedImage = preview.image
                    self.isLoading = false
                }
                return
            }

            // Fallback for formats ImageIO thumbnail can't handle.
            ImageCache.shared.set(data, forKey: cacheKey)
            PerfBeacon.start("Image", phase: "nsImageDecode")
            let decoded = await decodeImage(data)
            PerfBeacon.end("Image", phase: "nsImageDecode", detail: "fallback bytes=\(data.count)")
            if let decoded {
                rememberDimensions(from: data, decodedImage: decoded, forKey: cacheKey)
                await MainActor.run {
                    self.decodedImage = decoded
                    self.isLoading = false
                }
            } else {
                await MainActor.run { self.isLoading = false }
            }
        } catch {
            PerfBeacon.end("Image", phase: "loadImageData", detail: "ERROR \(error.localizedDescription)")
            if Task.isCancelled { return }
            print("❌ Failed to load image: \(error)")
            await MainActor.run { self.isLoading = false }
        }
    }

    private var imageCacheKey: String {
        attachmentCacheKey
    }

    private var attachmentCacheKey: String {
        attachment.resourceName ?? attachment.name
    }

    /// Builds the list of candidate URLs (resource name, upload token, thumbnail,
    /// download URL — each with and without bearer auth) used to fetch the image.
    /// Shared by the full download and by the cheap dimension probe.
    private func imageCandidates() -> [ImageLoadCandidate] {
        var candidates: [ImageLoadCandidate] = []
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
        if let uploadToken = attachment.uploadToken,
           let thumbnailURL = attachmentURL(forToken: uploadToken, urlType: "THUMBNAIL_URL") {
            candidates.append(ImageLoadCandidate(url: thumbnailURL, authorization: .none))
            candidates.append(ImageLoadCandidate(url: thumbnailURL, authorization: .bearer))
        }
        if let thumbnailURL = attachment.thumbnailURL {
            candidates.append(ImageLoadCandidate(url: thumbnailURL, authorization: .none))
            candidates.append(ImageLoadCandidate(url: thumbnailURL, authorization: .bearer))
        }
        if let downloadURL = attachment.url {
            candidates.append(ImageLoadCandidate(url: downloadURL, authorization: .none))
            candidates.append(ImageLoadCandidate(url: downloadURL, authorization: .bearer))
        }
        return deduplicated(candidates)
    }

    /// Downloads the image bytes, returning the first candidate that yields
    /// something `NSImage` can decode.
    private func loadImageData() async throws -> Data {
        var lastError: Error?
        for candidate in imageCandidates() {
            do {
                var request = URLRequest(url: candidate.url)
                if candidate.authorization == .bearer {
                    request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
                }
                let (data, response) = try await URLSession.shared.data(for: request)
                if Task.isCancelled { throw CancellationError() }
                
                guard let httpResponse = response as? HTTPURLResponse,
                      (200..<300).contains(httpResponse.statusCode) else {
                    print("❌ HTTP error for image: \((response as? HTTPURLResponse)?.statusCode ?? -1), auth: \(candidate.authorization.rawValue), url: \(candidate.url)")
                    continue
                }
                
                if NSImage(data: data) != nil {
                    return data
                }
                if let redirectedData = try await loadImageDataFromAttachmentURLResponse(data) {
                    return redirectedData
                }
                print("❌ Response is not an image, auth: \(candidate.authorization.rawValue), url: \(candidate.url)")
            } catch {
                lastError = error
                print("❌ Failed to load image auth=\(candidate.authorization.rawValue), url=\(candidate.url): \(error)")
            }
        }
        
        throw lastError ?? URLError(.badServerResponse)
    }

    private struct ImageLoadCandidate {
        let url: URL
        let authorization: AuthorizationMode
    }

    private enum AuthorizationMode: String {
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

    /// Tries to interpret a non-image response as a JSON/URL wrapper that points
    /// at the real attachment URL, then loads the data from there.
    private func loadImageDataFromAttachmentURLResponse(_ data: Data) async throws -> Data? {
        if let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let urlString = payload["url"] as? String
                ?? payload["downloadUrl"] as? String
                ?? payload["download_url"] as? String
            if let urlString, let url = URL(string: urlString) {
                return try await loadImageData(fromResolvedURL: url)
            }
        }
        
        guard let text = String(data: data, encoding: .utf8),
              let url = firstURL(in: text) else {
            return nil
        }
        
        return try await loadImageData(fromResolvedURL: url)
    }

    /// Downloads image data from a resolved URL, trying bearer auth and anonymous
    /// requests depending on whether the host is a Google API domain.
    private func loadImageData(fromResolvedURL url: URL) async throws -> Data? {
        let authorizationModes: [AuthorizationMode] = url.host?.contains("googleapis.com") == true
            ? [.bearer, .none]
            : [.none, .bearer]
        
        for authorization in authorizationModes {
            var request = URLRequest(url: url)
            if authorization == .bearer {
                request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            }
            
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode),
                  NSImage(data: data) != nil else {
                continue
            }
            return data
        }
        return nil
    }

    /// Extracts the first HTTP(S) link found inside a text payload.
    private func firstURL(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(location: 0, length: text.utf16.count)
        return detector.firstMatch(in: text, range: range)?.url
    }

    /// Resolves the real file size of an attachment: uses the caller-provided
    /// value when present, then a cached probe, then a live HEAD/range request.
    /// Leaves the label hidden when the size cannot be determined.
    private func determineSize() async {
        guard fileSize <= 0 else { return }
        if attachment.size > 0 {
            fileSize = attachment.size
            return
        }
        guard let url = attachment.url else { return }
        let cacheKey = url.absoluteString
        if let cached = Self.sizeCache[cacheKey] {
            fileSize = cached
            return
        }
        let length = await fetchContentLength(from: url)
        if length > 0 {
            fileSize = length
            Self.sizeCache[cacheKey] = length
        }
    }

    /// Asks the server for the attachment size: a HEAD request first, then a
    /// 1-byte ranged GET that reports the total via Content-Range.
    private func fetchContentLength(from url: URL) async -> Int64 {
        var headRequest = URLRequest(url: url)
        headRequest.httpMethod = "HEAD"
        headRequest.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        headRequest.timeoutInterval = 10
        if let (_, response) = try? await URLSession.shared.data(for: headRequest),
           let http = response as? HTTPURLResponse,
           (200..<300).contains(http.statusCode) {
            let length = Int64(http.expectedContentLength)
            if length > 0 {
                return length
            }
        }

        var rangeRequest = URLRequest(url: url)
        rangeRequest.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        rangeRequest.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        rangeRequest.timeoutInterval = 10
        guard let (_, response) = try? await URLSession.shared.data(for: rangeRequest),
              let http = response as? HTTPURLResponse,
              let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              let total = totalSize(from: contentRange) else {
            return 0
        }
        return total
    }

    /// Parses the total size out of a "bytes 0-0/TOTAL" Content-Range header.
    private func totalSize(from contentRange: String) -> Int64? {
        guard let slash = contentRange.lastIndex(of: "/") else { return nil }
        let total = contentRange[contentRange.index(after: slash)...]
        guard let value = Int64(total), value > 0 else { return nil }
        return value
    }

    /// Presents a save panel and downloads the attachment, preferring the cache
    /// and the resource-name media API where available.
    private func downloadFile(from url: URL?) {
        let cacheKey = attachmentCacheKey
        if let cachedData = AttachmentCache.shared.get(forKey: cacheKey) {
            saveData(cachedData)
            return
        }
        
        if attachment.isImage {
            let savePanel = NSSavePanel()
            savePanel.nameFieldStringValue = attachment.name
            savePanel.begin { response in
                if response == .OK, let saveURL = savePanel.url {
                    Task {
                        do {
                            let data = try await loadImageData()
                            AttachmentCache.shared.set(data, forKey: cacheKey)
                            try data.write(to: saveURL)
                            print("✅ Image saved: \(saveURL.lastPathComponent)")
                        } catch {
                            print("❌ Failed to save image: \(error)")
                        }
                    }
                }
            }
            return
        }
        
        if let resourceName = attachment.resourceName {
            downloadUsingResourceName(resourceName, cacheKey: cacheKey)
            return
        }
        
        guard let url = url else { return }
        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = attachment.name
        savePanel.begin { response in
            if response == .OK, let saveURL = savePanel.url {
                Task {
                    do {
                        var request = URLRequest(url: url)
                        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
                        let (data, _) = try await URLSession.shared.data(for: request)
                        AttachmentCache.shared.set(data, forKey: cacheKey)
                        try data.write(to: saveURL)
                        print("✅ File saved (fallback): \(saveURL.lastPathComponent)")
                    } catch {
                        print("❌ Failed to save: \(error)")
                    }
                }
            }
        }
    }

    /// Writes already-downloaded data to a user-chosen location on disk.
    private func saveData(_ data: Data) {
        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = attachment.name
        savePanel.begin { response in
            if response == .OK, let saveURL = savePanel.url {
                do {
                    try data.write(to: saveURL)
                    print("✅ File saved from cache: \(saveURL.lastPathComponent)")
                } catch {
                    print("❌ Failed to save from cache: \(error)")
                }
            }
        }
    }

    /// Downloads a non-image attachment through the Google Chat media API.
    private func downloadUsingResourceName(_ resourceName: String, cacheKey: String) {
        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = attachment.name
        savePanel.begin { response in
            if response == .OK, let saveURL = savePanel.url {
                Task {
                    let urlString = "https://chat.googleapis.com/v1/media/\(resourceName)?alt=media"
                    guard let url = URL(string: urlString) else { return }
                    
                    var request = URLRequest(url: url)
                    request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
                    
                    do {
                        let (data, response) = try await URLSession.shared.data(for: request)
                        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                            AttachmentCache.shared.set(data, forKey: cacheKey)
                            try data.write(to: saveURL)
                            print("✅ File saved via media API: \(saveURL.lastPathComponent), size: \(data.count) bytes")
                        } else {
                            print("❌ HTTP error while downloading: \((response as? HTTPURLResponse)?.statusCode ?? -1)")
                        }
                    } catch {
                        print("❌ Failed to download via media API: \(error)")
                    }
                }
            }
        }
    }
    
    /// Picks an SF Symbol icon name based on the attachment MIME type.
    private func fileIcon(for mimeType: String) -> String {
        if mimeType.hasPrefix("image/") {
            return "photo"
        } else if mimeType.hasPrefix("video/") {
            return "video"
        } else if mimeType.hasPrefix("audio/") {
            return "audio"
        } else if mimeType == "application/pdf" {
            return "doc.text"
        } else if mimeType.contains("word") || mimeType.contains("document") {
            return "doc"
        } else if mimeType.contains("excel") || mimeType.contains("spreadsheet") {
            return "tablecells"
        } else {
            return "doc"
        }
    }
    
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    /// Formats a byte count using the system file-size formatter.
    private func formatBytes(_ bytes: Int64) -> String {
        Self.byteFormatter.string(fromByteCount: bytes)
    }
}
