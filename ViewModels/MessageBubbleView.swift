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
                            linkColor: feedLinkColor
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
                        .background(message.isFromMe ? Color.blue.opacity(0.6) : Color(NSColor.controlBackgroundColor))
                        .cornerRadius(16)
                        // Re-measure the wrapped height whenever the bubble's
                        // width changes. Without this, after the window narrows
                        // the text keeps the one-line height measured at the
                        // previous, wider width, so the second line is clipped.
                        // Applied to the whole bubble, not the Text, so text
                        // selection keeps working.
                        .fixedSize(horizontal: false, vertical: true)
                        .environment(\.openURL, OpenURLAction { url in
                            NSWorkspace.shared.open(url)
                            return .handled
                        })
                }
                
                if !message.attachments.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(message.attachments) { attachment in
                            AttachmentRow(
                                attachment: attachment,
                                message: message,
                                accessToken: accessToken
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
                                isVisible: isInViewport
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
                    .frame(maxWidth: 260, alignment: message.isFromMe ? .trailing : .leading)
                    .onAppear {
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
                    .onChange(of: message.reactions.count) { oldCount, newCount in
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
                        linkColor: feedLinkColor
                    )
                    Text(attributedText)
                        .font(feedMessageFont)
                        .foregroundColor(configuredColor(for: "text", defaultColor: .primary))
                        .textSelection(.enabled)
                        .environment(\.openURL, OpenURLAction { url in
                            NSWorkspace.shared.open(url)
                            return .handled
                        })
                }

                if !forwarded.attachments.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(forwarded.attachments) { attachment in
                            AttachmentRow(
                                attachment: attachment,
                                message: message,
                                accessToken: accessToken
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

    /// Formats the message timestamp: time for today, "Yesterday"-style for
    /// yesterday, weekday + time within the week, else a short date.
    private func formatFullDate(_ date: Date) -> String {
        let now = Date()
        let calendar = Calendar.current
        let localeID = L.isRussian ? "ru_RU" : "en_US"
        
        if calendar.isDateInToday(date) {
            let formatter = DateFormatter()
            formatter.timeStyle = .short
            return formatter.string(from: date)
        } else if calendar.isDateInYesterday(date) {
            let formatter = DateFormatter()
            formatter.dateFormat = L.str("date.yesterday")
            return formatter.string(from: date)
        } else if let daysAgo = calendar.dateComponents([.day], from: date, to: now).day, daysAgo < 7 {
            let formatter = DateFormatter()
            formatter.dateFormat = "EEEE, HH:mm"
            formatter.locale = Locale(identifier: localeID)
            return formatter.string(from: date)
        } else {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            formatter.locale = Locale(identifier: localeID)
            return formatter.string(from: date)
        }
    }
}


/// Renders one attachment: an inline preview for images plus a download
/// button, or a file card with icon, name and size for other files.
struct AttachmentRow: View {
    let attachment: Attachment
    let message: Message
    let accessToken: String
    @State private var imageData: Data?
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

    /// GIF-состояние (запасной источник — GIF-вложение).
    @State private var gifSource: GifSource?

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
            .onAppear { isInViewport = true }
            .onDisappear { isInViewport = false }
            .task(id: isInViewport) {
                guard isInViewport else { return }
                if attachment.isGif {
                    // GIF: через GifLoader, не привязан к жизненному циклу строки
                    return
                }
                guard attachment.isImage else { return }
                // Cached bytes cost nothing to show, so they skip the delay.
                if ImageCache.shared.get(forKey: imageCacheKey) == nil {
                    try? await Task.sleep(for: .seconds(Self.imageLoadDelay))
                    guard !Task.isCancelled else { return }
                }
                // The slot height is settled before the bytes are requested, so
                // the picture cannot reflow the feed when it arrives.
                await resolveDimensions()
                guard !Task.isCancelled else { return }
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
                if let imageData, let nsImage = NSImage(data: imageData) {
                    VStack(alignment: .leading, spacing: 4) {
                        imageSlot(aspectRatio: reservedAspectRatio) {
                            Image(nsImage: nsImage)
                                .resizable()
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
                        imageSlot(aspectRatio: reservedAspectRatio) {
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
                        imageSlot(aspectRatio: reservedAspectRatio) {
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
    
    /// Lays the image out at a fixed height derived from its aspect ratio, so the
    /// placeholder and the decoded picture occupy exactly the same space and the
    /// row height does not change when the download finishes.
    private func imageSlot<Content: View>(aspectRatio: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        content()
            .aspectRatio(aspectRatio, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: Self.maxImageHeight)
            .clipShape(RoundedRectangle(cornerRadius: 8))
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
                    isVisible: isInViewport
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

    /// Falls back to the decoded image's own ratio only when the header probe
    /// never answered. When it did, `reservedAspectRatio` is what the row was
    /// laid out with before the bytes were requested and must stand, otherwise
    /// the very picture we reserved room for would still move everything below
    /// it when it lands.
    private func adoptAspectRatioIfProbeMissed(_ image: NSImage) {
        guard !wasReservedFromProbe else { return }
        let size = image.size
        guard size.width > 0, size.height > 0 else { return }
        reservedAspectRatio = size.width / size.height
    }

    /// Asks the server for just the first bytes of the image so the slot can be
    /// laid out at its final height before the full download completes. Falls
    /// back to a remembered size from a previous run, and finally to 16:9.
    private func resolveDimensions() async {
        let key = imageCacheKey
        if let cached = ImageDimensions.shared.cachedSize(forKey: key) {
            await MainActor.run {
                self.reservedAspectRatio = cached.width / cached.height
                self.wasReservedFromProbe = true
            }
            return
        }

        let measured = await ImageDimensions.shared.resolveSize(forKey: key) {
            await self.probeImageDimensions()
        }
        guard !Task.isCancelled, let measured else { return }
        await MainActor.run {
            self.reservedAspectRatio = measured.width / measured.height
            self.wasReservedFromProbe = true
        }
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

    /// Loads the attachment image: hits the memory/disk cache first, otherwise
    /// downloads and decodes the bytes, keeping the decode off the main actor.
    private func loadImage() async {
        let cacheKey = imageCacheKey
        if let cachedData = ImageCache.shared.get(forKey: cacheKey) {
            PerfBeacon.measure("Image", phase: "nsImageDecode", minMs: 3, detail: "cacheHit, bytes=\(cachedData.count)") {
                _ = NSImage(data: cachedData)
            }
            if let nsImage = NSImage(data: cachedData) {
                rememberDimensions(of: nsImage, forKey: cacheKey)
                await MainActor.run {
                    adoptAspectRatioIfProbeMissed(nsImage)
                    self.imageData = cachedData
                    self.isLoading = false
                }
            } else {
                await MainActor.run {
                    self.isLoading = false
                }
            }
            return
        }
        
        PerfBeacon.start("Image", phase: "loadImageData")
        do {
            let data = try await loadImageData()
            PerfBeacon.end("Image", phase: "loadImageData", detail: "bytes=\(data.count), key=\(cacheKey)")
            if Task.isCancelled { return }
            ImageCache.shared.set(data, forKey: cacheKey)
            PerfBeacon.measure("Image", phase: "nsImageDecode", minMs: 3, detail: "network, bytes=\(data.count)") {
                _ = NSImage(data: data)
            }
            if let nsImage = NSImage(data: data) {
                rememberDimensions(of: nsImage, forKey: cacheKey)
                await MainActor.run {
                    adoptAspectRatioIfProbeMissed(nsImage)
                    self.imageData = data
                    self.isLoading = false
                }
            } else {
                await MainActor.run {
                    self.isLoading = false
                }
            }
        } catch {
            PerfBeacon.end("Image", phase: "loadImageData", detail: "ERROR \(error.localizedDescription)")
            if Task.isCancelled { return }
            print("❌ Failed to load image: \(error)")
            await MainActor.run {
                self.isLoading = false
            }
        }
    }

    private var imageCacheKey: String {
        attachmentCacheKey
    }

    /// Remembers a decoded image's pixel size so the next render can reserve
    /// the exact slot height without a network round trip.
    private func rememberDimensions(of image: NSImage, forKey key: String) {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return }
        ImageDimensions.shared.store(CGSize(width: size.width, height: size.height), forKey: key)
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
    
    /// Formats a byte count using the system file-size formatter.
    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
