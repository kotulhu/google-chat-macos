import SwiftUI

/// Наблюдает за высотой главного окна приложения, чтобы ограничить поле
/// ввода сообщения 50% от высоты окна.
final class WindowHeightObserver: ObservableObject {
    @Published var height: CGFloat = 600
    private var observer: NSObjectProtocol?

    init() {
        if let window = NSApp.windows.first {
            height = window.frame.height
        }
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if let window = NSApp.windows.first {
                self.height = window.frame.height
            }
        }
    }

    deinit {
        if let observer = observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

/// The root view of the app.
///
/// Shows the login screen while the user is signed out and the main chat
/// interface as soon as authentication succeeds.
struct ContentView: View {
    @StateObject private var authManager = GoogleAuthManager()
    @AppStorage(ChatSyncMode.key) private var syncMode = ChatSyncMode.polling
    @StateObject private var chatVM = ChatViewModel()
    @State private var newMessageText = ""
    @State private var isAuthenticating = false
    @State private var isCreateChatOpen = false
    @State private var spaceFilterText = ""

    /// Launch-time auth orchestration: while `.checking` the window shows a
    /// loading view instead of an empty (unauthorized) chat screen.
    private enum LaunchState: Equatable {
        case checking
        case ready
        case failed(String)
    }
    @State private var launchState: LaunchState = .checking

    var body: some View {
        Group {
            switch launchState {
            case .checking:
                launchingView
            case .ready:
                if !authManager.isSignedIn {
                    loginView
                } else {
                    mainChatView
                        .onAppear {
                            if chatVM.spaces.isEmpty && !authManager.accessToken.isEmpty {
                                chatVM.configure(with: authManager.accessToken, authManager: authManager)
                                Task {
                                    await authManager.ensureDirectoryScopeIfNeeded()
                                    await chatVM.loadSpaces()
                                }
                            }
                        }
                        .onReceive(NotificationCenter.default.publisher(for: .openSpaceFromNotification)) { note in
                            guard let spaceID = note.userInfo?["spaceId"] as? String else { return }
                            chatVM.openSpace(withID: spaceID)
                        }
                        .onReceive(NotificationCenter.default.publisher(for: .dumpReactionsReport)) { _ in
                            if let reportURL = chatVM.dumpReactionsReport() {
                                print("📄 Reactions report saved to: \(reportURL.path)")
                                NSSound.beep()
                            } else {
                                print("⚠️ Could not write reactions report (diagnostics disabled?)")
                            }
                        }
                        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                            Task { await chatVM.refreshSelectedMessageRequestState(reason: "foreground") }
                        }
                        #if DEBUG
                        .onReceive(NotificationCenter.default.publisher(for: .debugTryAcceptMessageRequest)) { _ in
                            Task { await chatVM.runDebugAcceptMessageRequestExperiment() }
                        }
                        #endif
                }
            case .failed(let message):
                authErrorView(message: message)
            }
        }
        .task {
            guard launchState == .checking else { return }
            await runAuthCheck()
        }
    }

    /// Runs `ensureAuthorized()` on launch. A cached session jumps straight to
    /// the chat screen; otherwise the normal login view appears.
    private func runAuthCheck() async {
        authManager.configure()
        let result = await authManager.ensureAuthorized()
        switch result {
        case .authorized, .needsSignIn:
            launchState = .ready
        case .failed(let message):
            launchState = .failed(message)
        }
    }

    /// Loading state shown while the cached session is being validated.
    var launchingView: some View {
        VStack(spacing: 20) {
            Image(systemName: "message.circle.fill")
                .font(.system(size: 80))
                .foregroundColor(.accentColor)

            ProgressView()
                .progressViewStyle(.circular)

            Text(L.str("auth.checking"))
                .foregroundColor(.secondary)
        }
        .frame(width: 400, height: 300)
    }

    /// Shown when the cached session could not be refreshed and the token was
    /// deliberately kept (network / transient error): the user can retry or
    /// sign in interactively without dropping authorization.
    func authErrorView(message: String) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 60))
                .foregroundColor(.orange)

            Text(L.str("auth.check.failed"))
                .font(.title2)
                .bold()

            Text(message)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            Button(L.str("auth.retry")) {
                launchState = .checking
                Task { await runAuthCheck() }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(width: 400, height: 300)
    }

    /// The sign-in screen shown before a Google account is connected.
    var loginView: some View {
        VStack(spacing: 20) {
            Image(systemName: "message.circle.fill")
                .font(.system(size: 80))
                .foregroundColor(.accentColor)

            Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Google Chat")
                .font(.largeTitle)
                .bold()

            Text(L.str("login.prompt"))
                .foregroundColor(.secondary)

            if isAuthenticating {
                ProgressView()
                    .progressViewStyle(.circular)
            } else {
                Button(L.str("login.button")) {
                    print("🔘 Login button clicked")
                    isAuthenticating = true
                    authManager.configure()
                    authManager.signIn { success, emailOrError in
                        isAuthenticating = false
                        if success {
                            print("✅ Sign in succeeded")
                            self.chatVM.sendWelcomeNotification()
                            self.chatVM.configure(with: self.authManager.accessToken, authManager: self.authManager)
                            self.chatVM.startTokenRefreshTimer(authManager: self.authManager)
                            Task {
                                await self.authManager.ensureDirectoryScopeIfNeeded()
                                await self.chatVM.loadSpaces()
                            }
                        } else {
                            print("❌ Error: \(emailOrError)")
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(width: 400, height: 300)
    }
    
    /// The authenticated chat interface: a space list on the left and the
    /// detail pane on the right.
    var mainChatView: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                if let warning = chatVM.syncWarning {
                    Text(warning).font(.caption).foregroundStyle(.orange).padding(6)
                }
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                    TextField(L.str("filter.placeholder"), text: $spaceFilterText)
                        .textFieldStyle(.plain)
                    if !spaceFilterText.isEmpty {
                        Button {
                            spaceFilterText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(.secondary)
                        .help(L.str("filter.clear"))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(NSColor.controlBackgroundColor))
                .overlay(Divider(), alignment: .bottom)

                List(selection: $chatVM.selectedSpace) {
                    if chatVM.isLoading && chatVM.spaces.isEmpty {
                        ProgressView()
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else if filteredSpaces.isEmpty {
                        Text(spaceFilterText.isEmpty ? L.str("no.chats") : L.str("nothing.found"))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(filteredSpaces) { space in
                            HStack {
                                Image(systemName: iconForSpace(space))
                                    .foregroundColor(.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(space.name)
                                        .font(.body)
                                    if space.isIncomingMessageRequest {
                                        Text(L.str("message.request.list_badge"))
                                            .font(.caption)
                                            .foregroundColor(.blue)
                                            .lineLimit(1)
                                    } else if let lastMsg = space.lastMessage {
                                        Text(lastMsg)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                if space.isPinned {
                                    Image(systemName: "pin.fill")
                                        .font(.caption)
                                        .foregroundColor(.accentColor)
                                }
                                Spacer()
                                if space.unreadCount > 0 {
                                    let personal = !space.unreadMentionIDs.isEmpty
                                    Text((personal ? "@ " : "") + String(space.unreadCount))
                                        .font(.caption)
                                        .padding(6)
                                        .background(personal ? Color.purple : Color.red)
                                        .foregroundColor(.white)
                                        .clipShape(Capsule())
                                }
                            }
                            .contentShape(Rectangle())
                            .contextMenu {
                                Button(space.isPinned ? L.str("space.unpin") : L.str("space.pin")) {
                                    chatVM.togglePinned(for: space.id)
                                }
                                Divider()
                                Button(L.str("space.markRead")) {
                                    Task { await chatVM.markSpaceAsRead(space.id) }
                                }
                                .disabled(space.unreadCount == 0)
                                Button(L.str("space.markUnread")) {
                                    Task { await chatVM.markSpaceAsUnread(space.id) }
                                }
                                .disabled(space.unreadCount > 0)
                            }
                            .tag(space)
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 250)
            .toolbar {
                ToolbarItem {
                    Button {
                        isCreateChatOpen = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .help(L.str("new.chat"))
                }
                ToolbarItem {
                    HStack {
                        Text(authManager.userEmail)
                            .font(.caption)
                        Button(L.str("sign.out")) {
                            authManager.signOut()
                            chatVM.clearData()
                            chatVM.stopTokenRefreshTimer()
                        }
                        .font(.caption)
                    }
                }
            }
            .sheet(isPresented: $isCreateChatOpen) {
                CreateChatView(chatVM: chatVM)
            }
            .onChange(of: syncMode) { _, _ in chatVM.changeSyncMode() }
            .onChange(of: chatVM.selectedSpace?.id) { _ in
                if let space = chatVM.selectedSpace {
                    chatVM.stopPolling()
                    chatVM.isLoading = true
                    chatVM.messages = []
                    chatVM.currentSpaceMembers = []
                    Task {
                        await chatVM.loadMessages(for: space)
                        guard chatVM.selectedSpace?.id == space.id else { return }
                        await chatVM.loadMembers(for: space.id)
                        guard chatVM.selectedSpace?.id == space.id else { return }
                        chatVM.startPolling(for: space)
                    }
                } else {
                    chatVM.stopPolling()
                }
            }
        } detail: {
            if let space = chatVM.selectedSpace {
                ChatDetailView(space: space, chatVM: chatVM, scheduledStore: ScheduledMessageStore.shared)
                    .id(space.id)
            } else {
                ContentUnavailableView(
                    L.str("select.chat"),
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text(L.str("select.chat.hint"))
                )
            }
        }
        .frame(minWidth: 700, minHeight: 500)
    }
    
    private func iconForSpace(_ space: ChatSpace) -> String {
        switch space.type {
        case .channel: return "number"
        case .direct: return "person"
        case .group: return "person.3"
        }
    }

    /// Spaces that match the current sidebar filter query.
    private var filteredSpaces: [ChatSpace] {
        let query = spaceFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return chatVM.spaces }
        return chatVM.spaces.filter {
            $0.name.localizedStandardContains(query)
        }
    }
}

/// The detail pane for a single chat: message list, attachment strip,
/// mention autocomplete and the message input bar.
struct ChatDetailView: View {
    /// Id of the zero-height marker that closes the feed. While the reader is
    /// following the newest messages the viewport is pinned to this sentinel
    /// rather than to a live row (rows re-measure as images stream in).
    private static let feedBottomID = FeedViewportAnchorController.bottomSentinelID

    let space: ChatSpace
    @ObservedObject var chatVM: ChatViewModel
    @ObservedObject var scheduledStore: ScheduledMessageStore
    @State private var newMessageText = ""
    @State private var selectedFiles: [URL] = []
    @State private var pinPreview: Message?
    @State private var scrollProxy: ScrollViewProxy?
    @State private var feedAnchor = FeedViewportAnchorController()
    @StateObject private var feedScrollBridge = FeedScrollBridge()
    @State private var pinFeedToBottom = true
    @State private var positioned = false
    @State private var firstUnreadID: String?
    @State private var openingLayout = FeedLayoutSnapshot()
#if DEBUG
    /// Mirrors the Debug-menu strategy switch so it applies without relaunch.
    @AppStorage(FeedScrollMode.defaultsKey) private var feedScrollMode: String = FeedScrollMode.newRules.rawValue
#endif
    @State private var mentionQuery: String?
    @State private var inputHeight: CGFloat = 36
    @StateObject private var windowObserver = WindowHeightObserver()
    @State private var isShowingMembers = false
    @State private var isQuickReactionPickerPresented = false
    private let quickReactionEmojis = ["👍", "❤️", "😂", "😮", "😢", "🙏", "🔥", "🎉", "👀", "✅"]
    @State private var editingMessage: Message?
    @State private var editingText = ""
    @State private var quotedDraft: Message?
    @State private var isAddCustomEmojiOpen = false
    @State private var scheduleSendLater = false
    @State private var scheduleDate = Date().addingTimeInterval(300)
    @State private var overdueBlinking = false
    
    var body: some View {
        VStack(spacing: 0) {
            headerBar
            if let warning = chatVM.pinCache[space.id]?.error {
                Text(warning).font(.caption).foregroundStyle(.orange).padding(6)
            }
            requestPendingBanner
            exportErrorBanner
            messageList
            scheduledBottomBar
            mentionBar
            attachmentStrip
            quoteStrip
            composerBar
        }
        .onChange(of: chatVM.exportResultURL) { url in
            guard let url else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
            chatVM.clearExportResult()
        }
        .sheet(item: $pinPreview) { row in
            VStack {
                HStack {
                    Label(L.str("pins.title"), systemImage: "pin.fill").font(.headline)
                    Spacer()
                    Button(L.str("close")) { pinPreview = nil }.keyboardShortcut(.cancelAction)
                }
                Divider()
                ScrollView {
                    MessageBubbleView(message: row, accessToken: chatVM.accessToken,
                                      mentionDisplayNames: mentionDisplayNames,
                                      nameResolver: chatVM.nameResolver, myUserID: chatVM.myUserId, memberAvatarURLs: memberAvatarURLs)
                }
            }.padding().frame(width: 640, height: 480)
        }
        .sheet(isPresented: $isAddCustomEmojiOpen) {
            AddCustomEmojiView(chatVM: chatVM)
        }
    }

    /// Fixed draft-style banner for a scheduled message. It is deliberately a
    /// sibling of the scroll view, so it never appears as a chat message or
    /// moves while the user reads the history.
    @ViewBuilder private var scheduledBottomBar: some View {
        if let scheduled = scheduledStore.message(forSpaceId: space.id) {
            scheduledPreviewRow(scheduled)
                .padding(.horizontal)
                .padding(.vertical, 4)
                .background(.bar)
                .overlay(Divider(), alignment: .top)
        }
    }

    /// Banner shown when an archive export fails (dismissed manually).
    private var exportErrorBanner: some View {
        Group {
            if let exportError = chatVM.exportError {
                HStack(spacing: 8) {
                    Label(exportError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.red)
                    Spacer()
                    Button(L.str("general.ok")) {
                        chatVM.clearExportError()
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1))
                .overlay(Divider(), alignment: .bottom)
            }
        }
    }

    /// A persistent warning shown when the open chat is a not-yet-accepted
    /// DM request: the other user must accept it before messages can be sent.
    private var requestPendingBanner: some View {
        Group {
            if chatVM.selectedSpaceIsRequestPending {
                Label(L.str("dm.request.pending"), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12))
                    .overlay(Divider(), alignment: .bottom)
            }
        }
    }

    /// The chat title bar with the member-management button.
    private var headerBar: some View {
        HStack {
            Text(space.name)
                .font(.headline)
            
            Spacer()
            
            MessagePinsButton(model: chatVM, space: space.id) { row in
                guard chatVM.feed.rows.contains(where: { $0.id == row.id }),
                      let scrollProxy else {
                    pinPreview = row
                    return
                }
                pinFeedToBottom = false
                feedAnchor.beginProgrammaticScroll()
                scrollProxy.scrollTo(row.id, anchor: .center)
            }
            Menu {
                Button {
                    chatVM.exportArchive(allChats: false)
                } label: {
                    Label(L.str("export.current"), systemImage: "square.and.arrow.up")
                }
                Button {
                    chatVM.exportArchive(allChats: true)
                } label: {
                    Label(L.str("export.all"), systemImage: "square.and.arrow.up.fill")
                }
            } label: {
                Label(L.str("export.menu"), systemImage: "archivebox")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L.str("export.menu"))
            
            if space.type != .direct {
                Button {
                    isShowingMembers = true
                } label: {
                    Label(L.str("members.toolbar", String(memberEmails.count)), systemImage: "person.2")
                }
                .help(L.str("members.help"))
                .sheet(isPresented: $isShowingMembers) {
                    MemberManagementView(space: space, chatVM: chatVM)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.windowBackgroundColor))
        .overlay(Divider(), alignment: .bottom)
        .task(id: space.id) {
            if space.type != .direct {
                await chatVM.loadMembers(for: space.id)
            }
        }
    }

    // Freeze the boundary for this visit. New receipts and polls only update the count.
    @MainActor private func restoreReadingPosition(_ proxy: ScrollViewProxy) async {
        guard !positioned, chatVM.readyFeedID == space.id, !chatVM.messages.isEmpty else { return }
        let boundary = ReadingBoundary(oldestFirst: chatVM.feed.rows,
                                       lastRead: chatVM.loadLastReadTimestamp(for: space.id))
        firstUnreadID = boundary.firstUnread
        var target = boundary.lastRead ?? firstUnreadID ?? Self.feedBottomID
        // LazyVStack estimates offscreen heights. Verify the actual row after layout.
        for delay in [0, 60, 120, 180, 240] {
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled, chatVM.selectedSpace?.id == space.id else { return }
            if feedScrollBridge.isUserOrInertialScrolling { break }
            let viewport = openingLayout.viewport
            if delay > 0, viewport.height > 0 {
                if let firstUnreadID {
                    if let frame = openingLayout.frames[firstUnreadID],
                       frame.minY >= viewport.minY - 1, frame.minY < viewport.maxY - 32 { break }
                    // The previous message may itself be taller than the window.
                    if openingLayout.frames[target]?.intersects(viewport) == true {
                        target = firstUnreadID
                    }
                } else if openingLayout.frames[target]?.intersects(viewport) == true { break }
            }
            feedAnchor.beginProgrammaticScroll()
            proxy.scrollTo(target, anchor: target == Self.feedBottomID ? .bottom : .top)
        }
        if FeedScrollMode.current() == .newRules {
            feedAnchor.handle(openingLayout, proxy: proxy, geometry: chatVM.feed.geometry)
        }
        positioned = true
        openingLayout = FeedLayoutSnapshot()
    }

    /// The scrolling message list with lazy-name rendering and the loading
    /// preloader overlay.
    private var messageList: some View {
        let memberAvatars = memberAvatarURLs
        let names = mentionDisplayNames
        let feed = chatVM.feed
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: FeedGeometry.spacing) {
                    topHistoryBar
                    ForEach(feed.rows) { row in
                        let message = row.message
                        VStack(alignment: .leading, spacing: 4) {
                            if message.id == firstUnreadID {
                                HStack {
                                    Rectangle().frame(height: 1)
                                    Text(L.str("feed.newMessages")).font(.caption.bold()).fixedSize()
                                    Rectangle().frame(height: 1)
                                }
                                .foregroundStyle(Color.accentColor)
                                .padding(.vertical, 8)
                            }
                            messageRow(row, names: names, memberAvatars: memberAvatars)
                            if !message.isThreadReply && chatVM.isThreadExpanded(message.threadName) {
                                threadRepliesView(for: message, names: names, memberAvatars: memberAvatars)
                            }
                            threadExpander(for: message)
                        }
                        .id(message.id)
                        .feedAnchorTarget(id: message.id)
                    }
                    Color.clear
                        .frame(height: 1)
                        .id(Self.feedBottomID)
                        .feedAnchorTarget(id: Self.feedBottomID)
                }
                .padding()
                .feedContentReporter()
                .background(FeedScrollObserver(bridge: feedScrollBridge).frame(width: 0, height: 0))
            }
            .defaultScrollAnchor(.bottom)
            .opacity(positioned || chatVM.messages.isEmpty ? 1 : 0)
            .task(id: chatVM.readyFeedID == space.id && !chatVM.messages.isEmpty) {
                await restoreReadingPosition(proxy)
            }
            .feedViewportReporter()
            .coordinateSpace(name: FeedCoordinateSpace.name)
            .onPreferenceChange(FeedLayoutKey.self) { snapshot in
                DispatchQueue.main.async {
                    guard chatVM.selectedSpace?.id == space.id else { return }
                    guard positioned else {
                        openingLayout = snapshot
                        return
                    }
                    feedAnchor.handle(snapshot, proxy: proxy, geometry: feed.geometry)
                    let pinned = feedAnchor.isPinnedToBottom
                    if pinFeedToBottom != pinned { pinFeedToBottom = pinned }
                }
            }
            .onChange(of: feedScrollBridge.state) {
                feedAnchor.updateVisibilityFromBridgeState()
            }
#if DEBUG
            .onChange(of: feedScrollMode) { _ in
                feedAnchor.updateMode(FeedScrollMode.current())
            }
#endif
            .onAppear {
                scrollProxy = proxy
                feedAnchor.scrollBridge = feedScrollBridge
#if DEBUG
                if ReactionDiagnosticsLogger.shared.isEnabled {
                    ReactionDiagnosticsLogger.shared.log(
                        stage: "scroll_anchor",
                        messageId: "",
                        spaceId: space.id,
                        createdTime: nil,
                        loadedVia: nil,
                        fields: [
                            "event": "feed_opened",
                            "layout": "ScrollView + LazyVStack + ScrollViewReader",
                            "mode": FeedScrollMode.current().rawValue,
                            "anchor": feedAnchor.anchorID,
                            "isPinnedToBottom": feedAnchor.isPinnedToBottom,
                            "messagesCount": chatVM.messages.count,
                            "bottomSentinelID": FeedViewportAnchorController.bottomSentinelID,
                            "bottomSlack": Double(FeedViewportAnchorController.bottomSlack),
                            "driftThreshold": Double(FeedViewportAnchorController.driftThreshold),
                        ]
                    )
                }
#endif
            }
            .onChange(of: feed.orderRevision) { _ in
                PerfBeacon.mark("Render", phase: "messagesChanged", detail: "count=\(chatVM.messages.count)")
                if positioned && pinFeedToBottom {
                    // New rules: never programmatic scroll during user scroll/inertia.
                    if FeedScrollMode.current() == .newRules && feedScrollBridge.isUserOrInertialScrolling {
#if DEBUG
                        if ReactionDiagnosticsLogger.shared.isEnabled {
                            ReactionDiagnosticsLogger.shared.log(
                                stage: "scroll_anchor",
                                messageId: nil, spaceId: space.id, createdTime: nil, loadedVia: nil,
                                fields: [
                                    "event": "programmatic_scroll",
                                    "source": "onChange_feedOrder",
                                    "action": "skipped_user_scrolling",
                                    "mode": FeedScrollMode.current().rawValue,
                                    "isPinnedToBottom": pinFeedToBottom
                                ]
                            )
                        }
#endif
                        return
                    }
                    // Step 1: one bottom-pin owner. In newRules anchor controller owns it
                    // (AppKit bridge). Legacy keeps the old ScrollViewReader nudge.
                    if FeedScrollMode.current() == .newRules {
#if DEBUG
                        if ReactionDiagnosticsLogger.shared.isEnabled {
                            let st = feedScrollBridge.state
                            ReactionDiagnosticsLogger.shared.log(
                                stage: "scroll_anchor",
                                messageId: nil, spaceId: space.id, createdTime: nil, loadedVia: nil,
                                fields: [
                                    "event": "programmatic_scroll",
                                    "source": "onChange_feedOrder",
                                    "action": "delegated_to_anchor_controller",
                                    "mode": FeedScrollMode.current().rawValue,
                                    "isPinnedToBottom": pinFeedToBottom,
                                    "bridgePhase": st.phase.rawValue,
                                    "bridgeDistanceToBottom": Double(st.distanceToBottom),
                                    "bridgeContentHeight": Double(st.contentHeight),
                                    "bridgeViewportHeight": Double(st.viewportHeight),
                                    "bridgeMaxOffset": Double(max(0, st.contentHeight - st.viewportHeight))
                                ]
                            )
                        }
#endif
                        // Do not scroll here; anchor.handle() will pin after layout settles.
                        return
                    }
#if DEBUG
                    if ReactionDiagnosticsLogger.shared.isEnabled {
                        let st = feedScrollBridge.state
                        ReactionDiagnosticsLogger.shared.log(
                            stage: "scroll_anchor",
                            messageId: nil, spaceId: space.id, createdTime: nil, loadedVia: nil,
                            fields: [
                                "event": "programmatic_scroll",
                                "source": "onChange_feedOrder",
                                "action": "proxy_scrollTo_bottomSentinel",
                                "mode": FeedScrollMode.current().rawValue,
                                "isPinnedToBottom": pinFeedToBottom,
                                "bridgePhase": st.phase.rawValue,
                                "bridgeDistanceToBottom": Double(st.distanceToBottom),
                                "bridgeContentHeight": Double(st.contentHeight),
                                "bridgeViewportHeight": Double(st.viewportHeight),
                                "bridgeMaxOffset": Double(max(0, st.contentHeight - st.viewportHeight))
                            ]
                        )
                    }
#endif
                    feedAnchor.beginProgrammaticScroll()
                    proxy.scrollTo(Self.feedBottomID, anchor: .bottom)
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            jumpToNewestButton
        }
        .overlay {
            if chatVM.isExporting {
                VStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.regular)
                    Text(L.str("export.exporting"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(16)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            } else if chatVM.isLoading || chatVM.isSending {
                ProgressView()
                    .controlSize(.large)
            }
        }
    }

    /// Bar at the very top of the feed: a button to load the previous page of
    /// older messages, replaced by a spinner while that request is in flight.
    /// The bar keeps a fixed height in both states, so starting a page load
    /// does not shift the whole feed by the height of the button.
    @ViewBuilder private var topHistoryBar: some View {
        if chatVM.hasMoreMessages || chatVM.isLoadingPreviousMessages {
            HStack {
                Spacer()
                if chatVM.isLoadingPreviousMessages {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button {
                        Task { await chatVM.loadPreviousMessages() }
                    } label: {
                        Label(L.str("history.load.previous"), systemImage: "arrow.up.circle")
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
            }
            .frame(height: Self.historyBarHeight)
        }
    }

    /// Height reserved for the "load previous messages" bar.
    private static let historyBarHeight: CGFloat = 40

    /// Preview of a scheduled (pending) or overdue message shown at the top of
    /// the feed — visually distinct from real attachments (clock icon + send
    /// time). Overdue entries blink and auto-remove after ~10 seconds.
    @ViewBuilder private func scheduledPreviewRow(_ scheduled: ScheduledMessage) -> some View {
        if scheduled.status == .overdue {
            overdueScheduledRow(scheduled)
                .task(id: scheduled.id) {
                    chatVM.handleScheduledForOpenedSpace(space.id)
                }
                .onAppear {
                    withAnimation(.easeInOut(duration: 0.35).repeatForever(autoreverses: true)) {
                        overdueBlinking = true
                    }
                }
                .opacity(overdueBlinking ? 1.0 : 0.25)
        } else {
            pendingScheduledRow(scheduled)
        }
    }

    private func pendingScheduledRow(_ scheduled: ScheduledMessage) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "clock")
                .font(.title3)
                .foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(L.str("schedule.planned", scheduledTimeString(scheduled.scheduledAt)))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                if !scheduled.text.isEmpty {
                    Text(scheduled.text)
                        .font(.caption)
                        .lineLimit(2)
                        .foregroundColor(.secondary)
                }
                if !scheduled.attachmentFileURLs.isEmpty {
                    Label(L.str("schedule.attachments", String(scheduled.attachmentFileURLs.count)), systemImage: "paperclip")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            Button {
                chatVM.cancelScheduledMessage(in: space.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help(L.str("schedule.cancel"))
        }
        .padding(8)
        .background(Color.orange.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.35)))
        .cornerRadius(8)
        .padding(.vertical, 4)
    }

    private func overdueScheduledRow(_ scheduled: ScheduledMessage) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.clock")
                .font(.title3)
                .foregroundColor(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(L.str("schedule.overdue"))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.red)
                if !scheduled.text.isEmpty {
                    Text(scheduled.text)
                        .font(.caption)
                        .lineLimit(2)
                        .foregroundColor(.secondary)
                }
                Text(L.str("schedule.overdue.hint"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(8)
        .background(Color.red.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.45)))
        .cornerRadius(8)
        .padding(.vertical, 4)
    }

    /// Localized short "d MMM yyyy, HH:mm" rendering for the scheduled send time.
    private func scheduledTimeString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L.isRussian ? "ru_RU" : "en_US")
        formatter.dateFormat = L.isRussian ? "d MMM yyyy, HH:mm" : "MMM d, yyyy, HH:mm"
        return formatter.string(from: date)
    }

    /// Blue banner shown instead of composer when current user is INVITED in a DM.
    private var messageRequestActionBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L.str("message.request.title"))
                        .font(.headline)
                        .foregroundColor(.white)
                    Text(L.str("message.request.body", chatVM.messageRequestDisplayName(for: space)))
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.95))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 8) {
                    Text(L.str("message.request.hint"))
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.9))
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 280, alignment: .trailing)
                    HStack(spacing: 12) {
                        Button(L.str("message.request.block")) {
                            chatVM.openMessageRequestInWeb(spaceId: space.id)
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)

                        Button(L.str("message.request.accept")) {
                            chatVM.openMessageRequestInWeb(spaceId: space.id)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.white)
                        .foregroundStyle(Color(red: 0.11, green: 0.37, blue: 0.78))
                    }
                }
            }
        }
        .padding(16)
        .background(Color(red: 0.11, green: 0.37, blue: 0.78))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
        .padding(.vertical, 10)
        .overlay(Divider(), alignment: .top)
    }

    private var jumpToNewestButton: some View {
        let unread = chatVM.unreadCount(for: space.id)
        return Button {
            if chatVM.browsingHistory {
                Task {
                    await chatVM.loadMessages(for: space)
                    guard chatVM.selectedSpace?.id == space.id else { return }
                    await Task.yield()
                    scrollToNewestMessage()
                }
            } else {
                scrollToNewestMessage()
            }
        } label: {
            HStack(spacing: 5) {
                if chatVM.browsingHistory { Text(L.str("history.latest")) }
                Image(systemName: unread > 0 ? "arrow.down.circle.fill" : "arrow.down.to.line")
                if unread > 0 {
                    Text("\(unread)")
                        .font(.caption)
                        .fontWeight(.semibold)
                }
            }
            .font(.body)
            .padding(.horizontal, unread > 0 ? 12 : 9)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.secondary.opacity(0.3)))
        }
        .buttonStyle(.plain)
        .padding(.trailing, 12)
        .padding(.bottom, 12)
        .help(L.str("jump.unread.hint"))
    }

    /// Scrolls the message list to the end of the feed.
    ///
    /// Deliberately unanimated: the reader pressed a "go to the end" button and
    /// expects to be there at once.
    private func scrollToNewestMessage() {
#if DEBUG
        if ReactionDiagnosticsLogger.shared.isEnabled {
            let st = feedScrollBridge.state
            ReactionDiagnosticsLogger.shared.log(
                stage: "scroll_anchor",
                messageId: nil, spaceId: space.id, createdTime: nil, loadedVia: nil,
                fields: [
                    "event": "programmatic_scroll",
                    "source": "jumpToNewestMessage",
                    "action": "proxy_scrollTo_bottomSentinel",
                    "mode": FeedScrollMode.current().rawValue,
                    "bridgePhase": st.phase.rawValue,
                    "bridgeDistanceToBottom": Double(st.distanceToBottom),
                    "bridgeContentHeight": Double(st.contentHeight),
                    "bridgeViewportHeight": Double(st.viewportHeight),
                    "bridgeMaxOffset": Double(max(0, st.contentHeight - st.viewportHeight))
                ]
            )
        }
#endif
        pinFeedToBottom = true
        feedAnchor.beginProgrammaticScroll()
        scrollProxy?.scrollTo(Self.feedBottomID, anchor: .bottom)
    }

    private var memberAvatarURLs: [String: URL] { chatVM.memberAvatars }

    /// One message row bound to the scroll context, so the huge init call does
    /// not burden the body's type checker.
    private func messageRow(_ row: FeedRow, names: [String: String], memberAvatars: [String: URL]) -> some View {
        let message = row.message
        let pin = chatVM.pinCache[space.id]?.items.first { $0.message == message.id }
        let title = chatVM.threadActionTitle(for: message)
        let unread = chatVM.hasUnreadReplies(for: message, in: space.id)
        return FeedBubble(row: row, pin: pin, title: title, unread: unread,
                          token: chatVM.accessToken, user: chatVM.myUserId,
                          names: names, avatars: memberAvatars) {
            MessageBubbleView(
                message: message,
                accessToken: chatVM.accessToken,
                onSenderTap: { userId in
                    Task { await chatVM.openDirectChat(with: userId) }
                },
                mentionDisplayNames: names,
                onViewportVisible: { messageId in
                    chatVM.markReactionViewportVisible(id: messageId)
                },
                onViewportHidden: { messageId in
                    chatVM.markReactionViewportHidden(id: messageId)
                },
                onToggleReaction: { messageId, emoji in
                    await chatVM.toggleReaction(messageId: messageId, emoji: emoji)
                },
                onEdit: { message in
                    editingMessage = message
                    editingText = message.text
                },
                onDelete: { message in
                    Task { await chatVM.deleteMessage(message) }
                },
                pinned: pin != nil,
                onChangePin: {
                    Task { await chatVM.changePin(message.id, in: space.id, remove: pin) }
                },
                onQuote: { message in
                    quotedDraft = message
                },
                onReplyInThread: { message in
                    chatVM.beginThreadReply(to: message)
                    newMessageText = ""
                },
                threadActionTitle: title,
                hasUnreadThreadReplies: unread,
                onAddCustomIcon: {
                    isAddCustomEmojiOpen = true
                },
                resolveQuotedMessage: { _ in row.quote },
                onQuoteTap: { quotedId in
                    pinFeedToBottom = false
                    feedAnchor.beginProgrammaticScroll()
                    withAnimation(.easeInOut(duration: 0.25)) {
                        scrollProxy?.scrollTo(quotedId, anchor: .center)
                    }
                },
                viewportVisibility: feedAnchor.visibility,
                nameResolver: chatVM.nameResolver,
                myUserID: chatVM.myUserId,
                memberAvatarURLs: memberAvatars
            )
        }
        .equatable()
        .modifier(MessageReadObserver(enabled: positioned, messageID: message.id) {
            chatVM.markMessageAsRead(message, in: space.id)
        })
    }

    /// The replies of a thread, rendered nested under their root and indented,
    /// matching the Google Chat layout.
    private func threadRepliesView(for root: Message, names: [String: String], memberAvatars: [String: URL]) -> some View {
        let threadName = root.threadName ?? ""
        let replies = chatVM.feed.replies[threadName] ?? []
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(replies) { reply in
                HStack(alignment: .top, spacing: 0) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color.accentColor.opacity(0.35))
                        .frame(width: 2)
                    messageRow(reply, names: names, memberAvatars: memberAvatars)
                        .padding(.leading, 8)
                }
                // Keeps quote jumps and the scroll anchor working for replies,
                // which sit outside the root's row id.
                .id(reply.id)
                .feedAnchorTarget(id: reply.id)
            }
            if chatVM.isThreadLoading(threadName) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(L.str("thread.loading"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.leading, 10)
                .padding(.vertical, 2)
            }
        }
        .padding(.leading, 12)
    }

    /// The "Show N replies" toggle under a thread root.
    ///
    /// Rendered only when a reply actually exists (or is being fetched): the API
    /// gives every message a thread, so gating on the thread alone would stamp a
    /// useless "Ответов 0" row under all 5 500 messages and reshape the feed.
    @ViewBuilder private func threadExpander(for root: Message) -> some View {
        let threadName = root.threadName ?? ""
        let count = chatVM.replyCount(inThreadNamed: threadName)
        let expanded = chatVM.isThreadExpanded(threadName)
        let loading = chatVM.isThreadLoading(threadName)
        if chatVM.canExpandThread(root) {
            Button {
                Task { await chatVM.toggleThread(rootMessageId: root.id) }
            } label: {
                HStack(spacing: 4) {
                    if loading {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.caption2)
                        Text(expanderTitle(count: count, expanded: expanded))
                            .font(.caption)
                        Image(systemName: "chevron.down")
                            .font(.caption2)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                }
                .foregroundColor(Color.accentColor)
                .padding(.vertical, 2)
                .padding(.leading, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.leading, 12)
            .help(expanded ? L.str("thread.hide") : L.str("thread.show", count))
        }
    }

    /// Title of the thread toggle: hidden while collapsing, singular for a
    /// single reply, plural otherwise, and a placeholder while loading.
    private func expanderTitle(count: Int, expanded: Bool) -> String {
        if expanded { return L.str("thread.hide") }
        if count == 1 { return L.str("thread.reply.one") }
        if count == 0 { return L.str("thread.loading") }
        return L.str("thread.replies", count)
    }

    /// The mention autocomplete strip shown while typing an @ mention.
    @ViewBuilder private var mentionBar: some View {
        if let mentionQuery,
           !filteredMentionUsers(query: mentionQuery).isEmpty {
            MentionAutocompleteView(users: filteredMentionUsers(query: mentionQuery)) { user in
                insertMention(user)
            }
            .padding(.horizontal)
            .padding(.bottom, 4)
        }
    }

    /// The horizontal strip listing files selected for upload.
    @ViewBuilder private var attachmentStrip: some View {
        if !selectedFiles.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(selectedFiles, id: \.self) { file in
                        HStack {
                            Image(systemName: "doc")
                            Text(file.lastPathComponent)
                                .lineLimit(1)
                            Button {
                                selectedFiles.removeAll { $0 == file }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(4)
                        .background(Color.gray.opacity(0.2))
                        .cornerRadius(8)
                    }
                }
                .padding(.horizontal)
            }
            .frame(height: 40)
        }
    }

    /// The strip showing the message selected for quoting before a send, with
    /// a remove button.  Mirrors the original client's "quoted attachment".
    @ViewBuilder private var quoteStrip: some View {
        if chatVM.threadReplyTarget != nil {
            threadReplyStrip
        }
        if let quoted = quotedDraft {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.accentColor.opacity(0.6))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(quoted.authorName.isEmpty ? L.str("quote.original") : quoted.authorName)
                        .font(.caption.italic())
                        .foregroundColor(.secondary)
                    if !quoted.text.isEmpty {
                        Text(quoted.text)
                            .font(.caption.italic())
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                Button {
                    quotedDraft = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help(L.str("quote.remove"))
            }
            .padding(8)
            .background(Color.gray.opacity(0.15))
            .cornerRadius(8)
            .padding(.horizontal)
            .padding(.bottom, 4)
        }
    }

    /// Banner shown while the composer is scoped to a thread, with a button to
    /// leave the thread and post to the conversation again.
    private var threadReplyStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .foregroundColor(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(L.str("thread.replying"))
                    .font(.caption.weight(.semibold))
                if let rootId = chatVM.threadReplyTarget?.rootMessageId,
                   let root = chatVM.messages.first(where: { $0.id == rootId }),
                   !root.text.isEmpty {
                    Text(root.text)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
            Button {
                chatVM.cancelThreadReply()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help(L.str("thread.cancel"))
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.12))
        .cornerRadius(8)
        .padding(.horizontal)
        .padding(.bottom, 4)
    }

    /// The bottom bar: message edit mode or the composer with attachments.
    private var composerBar: some View {
        Group {
            if chatVM.selectedSpaceIsIncomingMessageRequest {
                messageRequestActionBanner
            } else if let msg = editingMessage {
                HStack {
                    TextField(L.str("edit.placeholder"), text: $editingText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { saveEditedMessage(msg) }
                    Button(L.str("save")) {
                        saveEditedMessage(msg)
                    }
                    .disabled(editingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .buttonStyle(.borderedProminent)
                    Button(L.str("cancel")) {
                        editingMessage = nil
                    }
                }
            } else {
                HStack {
                    Button(action: selectFiles) {
                        Image(systemName: selectedFiles.isEmpty ? "paperclip" : "paperclip.badge.ellipsis")
                    }
                    .help(L.str("attach.files"))

                    Button {
                        isQuickReactionPickerPresented.toggle()
                    } label: {
                        Image(systemName: "face.smiling")
                    }
                    .help(L.str("reaction.quick.send"))
                    .popover(isPresented: $isQuickReactionPickerPresented, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L.str("reaction.quick.title"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                            LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 6), count: 5), spacing: 6) {
                                ForEach(quickReactionEmojis, id: \.self) { emoji in
                                    Button {
                                        sendQuickReactionMessage(emoji)
                                    } label: {
                                        Text(emoji)
                                            .font(.title3)
                                            .frame(width: 32, height: 32)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(10)
                        .frame(width: 220)
                    }
                    
                    MessageInputTextView(
                        text: $newMessageText,
                        onSend: { sendInputMessage() },
                        onHeightChange: { height in
                            inputHeight = min(height, windowObserver.height * 0.5)
                        },
                        maxHeight: windowObserver.height * 0.5
                    )
                    .frame(height: inputHeight)
                    .padding(8)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(8)
                    .overlay(
                        Group {
                            if newMessageText.isEmpty && selectedFiles.isEmpty {
                                Text(L.str("message.placeholder"))
                                    .font(.body)
                                    .foregroundColor(Color.secondary.opacity(0.7))
                                    .padding(.horizontal, 13)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .allowsHitTesting(false)
                            }
                        },
                        alignment: .leading
                    )
                    .onChange(of: newMessageText) { text in
                        updateMentionQuery(from: text)
                    }
                    .onAppear {
                        Task { await chatVM.loadMembers(for: space.id) }
                    }
                    
if scheduleSendLater, chatVM.threadReplyTarget == nil {
                        DatePicker(
                            "",
                            selection: $scheduleDate,
                            in: Date().addingTimeInterval(60) ... Date().addingTimeInterval(60 * 60 * 24 * 365),
                            displayedComponents: [.date, .hourAndMinute]
                        )
                        .datePickerStyle(.compact)
                        .labelsHidden()
                        .fixedSize()
                        .help(L.str("schedule.date"))
                    }
                    
                    Toggle(isOn: $scheduleSendLater) {
                        Text(L.str("schedule.later"))
                            .font(.caption)
                            .foregroundColor(scheduledStore.hasScheduled(in: space.id) ? Color.secondary : Color.primary)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(scheduledStore.hasScheduled(in: space.id))
                    .help(scheduledStore.hasScheduled(in: space.id) ? L.str("schedule.blocked") : L.str("schedule.later.help"))
                    .onChange(of: scheduleSendLater) { on in
                        if on {
                            scheduleDate = Date().addingTimeInterval(300)
                        }
                    }
                    
                    Button(L.str(scheduleSendLater ? "schedule.confirm" : "send")) {
                        sendInputMessage()
                    }
                    .disabled(chatVM.selectedSpaceIsRequestPending || (newMessageText.isEmpty && selectedFiles.isEmpty && quotedDraft == nil))
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding()
        .background(Color(NSColor.windowBackgroundColor))
        .overlay(Divider(), alignment: .top)
    }
    
    /// Saves the edited text of a message through the view model, exiting edit
    /// mode only after the API confirms the update.
    private func saveEditedMessage(_ message: Message) {
        Task {
            if await chatVM.updateMessage(message, text: editingText) {
                editingMessage = nil
            }
        }
    }

    /// Sends an emoji reaction as a standalone message. The picker stays open so
    /// several reactions can be sent in a row.
    private func sendQuickReactionMessage(_ emoji: String) {
        guard !chatVM.selectedSpaceIsIncomingMessageRequest && !chatVM.selectedSpaceIsRequestPending else { return }
        Task {
            let sent = await chatVM.sendMessage(emoji)
            guard sent else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                pinFeedToBottom = true
                feedAnchor.beginProgrammaticScroll()
                scrollProxy?.scrollTo(Self.feedBottomID, anchor: .bottom)
            }
        }
    }

    /// Uploads any selected attachments and sends the composed message,
    /// then clears the input and scrolls to the newest row.
    private func sendInputMessage() {
        let text = newMessageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !selectedFiles.isEmpty || quotedDraft != nil else { return }
        guard !chatVM.isSending else { return }
        guard !chatVM.selectedSpaceIsIncomingMessageRequest && !chatVM.selectedSpaceIsRequestPending else { return }
        let quoteId = quotedDraft?.id
        let quoteLastUpdateTime = quotedDraft?.lastUpdateTime
        let threadTarget = chatVM.threadReplyTarget
        if scheduleSendLater, threadTarget == nil {
            let scheduled = chatVM.scheduleMessage(
                spaceId: space.id,
                text: text,
                attachments: selectedFiles,
                quotedMessageId: quoteId,
                quotedLastUpdateTime: quoteLastUpdateTime,
                at: scheduleDate
            )
            if scheduled {
                scheduleSendLater = false
                newMessageText = ""
                selectedFiles = []
                quotedDraft = nil
            }
            return
        }
        chatVM.isSending = true
        Task {
            defer { chatVM.isSending = false }
            var attachmentUploadTokens: [String] = []
            var uploadFailed = false
            for fileURL in selectedFiles {
                do {
                    let uploadToken = try await chatVM.uploadFile(fileURL: fileURL, to: space.id)
                    attachmentUploadTokens.append(uploadToken)
                } catch {
                    uploadFailed = true
                    print("Failed to upload \(fileURL.lastPathComponent): \(error)")
                }
            }
            if uploadFailed {
                return
            }
            let sent = await chatVM.sendMessage(text, attachments: attachmentUploadTokens, quotedMessageId: quoteId, quotedLastUpdateTime: quoteLastUpdateTime, threadTarget: threadTarget)
            guard sent else { return }
            newMessageText = ""
            selectedFiles = []
            quotedDraft = nil
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                pinFeedToBottom = true
                feedAnchor.beginProgrammaticScroll()
                scrollProxy?.scrollTo(Self.feedBottomID, anchor: .bottom)
            }
        }
    }
    
    /// Tracks the word following the last "@" in the input so the mention
    /// autocomplete list can be shown while the user is typing a mention.
    private func updateMentionQuery(from text: String) {
        guard let atIndex = text.lastIndex(of: "@") else {
            mentionQuery = nil
            return
        }
        
        let query = String(text[text.index(after: atIndex)...])
        if query.contains(where: { $0.isWhitespace || $0 == "\n" }) {
            mentionQuery = nil
        } else {
            mentionQuery = query
        }
    }
    
    /// Users of the current space that match the mention query by name or email.
    private func filteredMentionUsers(query: String) -> [ChatUser] {
        let lowercasedQuery = query.lowercased()
        return chatVM.currentSpaceMembers.filter { user in
            lowercasedQuery.isEmpty
                || user.displayTitle.lowercased().contains(lowercasedQuery)
                || (user.email?.lowercased().contains(lowercasedQuery) == true)
        }
    }
    
    private var mentionDisplayNames: [String: String] { chatVM.memberNames }

    /// Unique, sorted list of e-mails (or display titles) of the space members.
    private var memberEmails: [String] {
        Array(Set(chatVM.currentSpaceMembers
            .map { user in user.email?.isEmpty == false ? user.email! : user.displayTitle }
            .filter { !$0.isEmpty })
        )
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
    
    /// Replaces the "@query" suffix with a formatted chat mention tag.
    private func insertMention(_ user: ChatUser) {
        guard let atIndex = newMessageText.lastIndex(of: "@") else { return }
        newMessageText.replaceSubrange(atIndex..<newMessageText.endIndex, with: "<\(user.id)> ")
        mentionQuery = nil
    }
    
    /// Presents the system file picker and stores the chosen files as pending
    /// attachments for the next message.
    private func selectFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.begin { response in
            if response == .OK {
                selectedFiles = panel.urls
            }
        }
    }
}

private struct MessageReadObserver: ViewModifier {
    let enabled: Bool
    let messageID: String
    let read: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Bool.self) { proxy in
                guard let viewport = proxy.bounds(of: .scrollView), proxy.size.height > 0 else { return false }
                let row = CGRect(origin: .zero, size: proxy.size)
                return viewport.intersection(row).height >= min(40, row.height * 0.6)
            } action: { visible = $0 }
            .task(id: enabled && visible && phase == .active ? messageID : nil) {
                guard enabled, visible, phase == .active else { return }
                // Ignore transient rows while positioning or scrolling quickly.
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                read()
            }
    }
}

private struct FeedBubble: View, Equatable {
    let row: FeedRow
    let pin: MessagePin?
    let title: String
    let unread: Bool
    let token: String
    let user: String
    let names: [String: String]
    let avatars: [String: URL]
    let build: () -> MessageBubbleView

    // Compare actual inputs, not the action closures recreated by the parent.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row === rhs.row && lhs.pin == rhs.pin && lhs.title == rhs.title &&
        lhs.unread == rhs.unread && lhs.token == rhs.token && lhs.user == rhs.user &&
        lhs.names == rhs.names && lhs.avatars == rhs.avatars
    }

    var body: some View { build() }
}

private struct ReadingBoundary {
    let lastRead: String?
    let firstUnread: String?

    init(oldestFirst rows: [FeedRow], lastRead mark: Date?) {
        guard let mark, let first = rows.first(where: { !$0.message.isFromMe && $0.message.timestamp > mark }) else {
            lastRead = nil
            firstUnread = nil
            return
        }
        firstUnread = first.id
        lastRead = rows.last(where: { $0.message.timestamp <= mark })?.id
    }
}
