import SwiftUI
import AppKit

/// Named space used by row frames and the visible rect of the chat feed.
enum FeedCoordinateSpace {
    static let name = "chat-feed"
}

/// Layout snapshot of the feed: every materialized row plus the viewport,
/// both in `FeedCoordinateSpace` coordinates (origin at the top of the stack).
struct FeedLayoutSnapshot: Equatable {
    var frames: [String: CGRect] = [:]
    var viewport: CGRect = .zero
    /// Frame of the whole scroll content in the same coordinate space as
    /// `viewport`. Needed to know the real content bottom even when the bottom
    /// sentinel is not materialised by the lazy stack.
    var content: CGRect = .zero
}

struct FeedLayoutKey: PreferenceKey {
    static var defaultValue = FeedLayoutSnapshot()

    static func reduce(value: inout FeedLayoutSnapshot, nextValue: () -> FeedLayoutSnapshot) {
        let next = nextValue()
        if !next.frames.isEmpty {
            value.frames.merge(next.frames, uniquingKeysWith: { $1 })
        }
        if next.viewport != .zero {
            value.viewport = next.viewport
        }
        if next.content != .zero {
            value.content = next.content
        }
    }
}

@MainActor
final class FeedViewportVisibility: ObservableObject {
    static let dummy = FeedViewportVisibility()

    @Published var intersectingIDs: Set<String> = []
    /// Current feed mode; mirrored by controller so media rows can decide
    /// whether to defer size application.
    @Published var mode: FeedScrollMode = FeedScrollMode.current()

    func isIntersecting(_ id: String) -> Bool {
        intersectingIDs.contains(id)
    }

    func shouldDeferMediaResize(for rowID: String) -> Bool {
        guard mode == .newRules else { return false }
        guard !rowID.isEmpty else { return false }
        return intersectingIDs.contains(rowID)
    }
}

enum FeedScrollMode: String {
    case legacy
    case observation
    case newRules

    static let defaultsKey = "feedScrollMode"

    static func current() -> FeedScrollMode {
        let raw = UserDefaults.standard.string(forKey: defaultsKey) ?? FeedScrollMode.newRules.rawValue
        return FeedScrollMode(rawValue: raw) ?? .newRules
    }
}

/// Keeps the feed viewport stable while row heights change.
///
/// Legacy mode preserves the old anchor behavior. Observation mode uses the
/// legacy behavior but emits detailed decision logs. New-rules mode applies
/// Step 4: pinned-to-bottom follow, no programmatic scroll during user
/// scroll/inertia, and delta compensation for above-viewport changes.
@MainActor
final class FeedViewportAnchorController {
    static let bottomSentinelID = "feed-bottom"

    /// Distance from the content bottom within which the feed is considered
    /// "following the newest messages".
    static let bottomSlack: CGFloat = 64
    /// How far the anchored row may drift before we restore.
    static let driftThreshold: CGFloat = 8

    private(set) var isPinnedToBottom = true
    private(set) var anchorID = FeedViewportAnchorController.bottomSentinelID
    private(set) var mode: FeedScrollMode = FeedScrollMode.current()

    weak var scrollBridge: FeedScrollBridge?
    let visibility = FeedViewportVisibility()

    private var frames: [String: CGRect] = [:]
    private var rowHeights: [String: CGFloat] = [:]
    private var viewport: CGRect = .zero
    private var content: CGRect = .zero
    private var ignoreUntil: Date?
    private var lastRestoreAt: Date?
    private var lastUserScrollAt: Date?
    private var pendingRestore: DispatchWorkItem?
    private var pendingDeltaY: CGFloat = 0
#if DEBUG
    private var layoutPassCountSinceReset: Int = 0
#endif

    func reset() {
        pendingRestore?.cancel()
        pendingRestore = nil
        ignoreUntil = nil
        lastUserScrollAt = nil
        frames = [:]
        rowHeights = [:]
        viewport = .zero
        content = .zero
        isPinnedToBottom = true
        anchorID = Self.bottomSentinelID
        pendingDeltaY = 0
        mode = FeedScrollMode.current()
        visibility.mode = mode
        visibility.intersectingIDs = []
#if DEBUG
        layoutPassCountSinceReset = 0
#endif
    }

    /// Call before `scrollTo` from a button or quote tap so the next layout
    /// pass recaptures the new target instead of yanking back to the old one.
    func beginProgrammaticScroll() {
        ignoreUntil = Date().addingTimeInterval(0.4)
        pendingRestore?.cancel()
        pendingRestore = nil
        pendingDeltaY = 0
    }

    /// Applies a debug-menu strategy switch immediately, without restarting.
    /// Keeps the current scroll position; the next layout pass uses the new
    /// rules (legacy / observation / newRules).
    func updateMode(_ newMode: FeedScrollMode) {
        guard newMode != mode else { return }
        pendingRestore?.cancel()
        pendingRestore = nil
        pendingDeltaY = 0
        mode = newMode
        visibility.mode = newMode
#if DEBUG
        if ReactionDiagnosticsLogger.shared.isEnabled {
            ReactionDiagnosticsLogger.shared.log(
                stage: "scroll_anchor",
                messageId: nil,
                spaceId: nil,
                createdTime: nil,
                loadedVia: nil,
                fields: [
                    "event": "scroll_mode_changed",
                    "mode": newMode.rawValue,
                    "isPinnedToBottom": isPinnedToBottomNow(bridgeState: scrollBridge?.state)
                ]
            )
        }
#endif
    }

    /// Ingests a layout snapshot.
    func handle(_ snapshot: FeedLayoutSnapshot, proxy: ScrollViewProxy) {
#if DEBUG
        layoutPassCountSinceReset += 1
#endif
        let hadContent = content != .zero
        let previousContent = content
        let previousHeights = rowHeights
        let previousFrames = frames

        frames = snapshot.frames
        if snapshot.viewport != .zero {
            viewport = snapshot.viewport
        }
        if snapshot.content != .zero {
            content = snapshot.content
        }

        let rowHeightChanged = snapshot.frames.contains { id, frame in
            guard let oldHeight = previousHeights[id] else { return false }
            return abs(frame.height - oldHeight) > 0.5
        }
        let contentHeightChanged = hadContent
            && abs(content.height - previousContent.height) > 0.5
        let layoutChanged = rowHeightChanged || contentHeightChanged

        if hadContent, !layoutChanged,
           abs(content.minY - previousContent.minY) > 0.5 {
            // Content did not reflow, so a moved content origin means the
            // reader is scrolling. Do not fight the scroll with a restore.
            lastUserScrollAt = Date()
        }

        let bridgeState = scrollBridge?.state
        let userScrollingNow = isUserScrollingNow(bridgeState: bridgeState)
        let pinnedNow = isPinnedToBottomNow(bridgeState: bridgeState)
        updateVisibility(snapshot: snapshot)

#if DEBUG
        if layoutChanged || mode == .observation {
            logDecision(
                snapshot: snapshot,
                previousHeights: previousHeights,
                previousFrames: previousFrames,
                previousContent: previousContent,
                rowHeightChanged: rowHeightChanged,
                contentHeightChanged: contentHeightChanged,
                userScrollingNow: userScrollingNow,
                pinnedNow: pinnedNow,
                bridgeState: bridgeState
            )
        }
#endif

        rowHeights = frames.mapValues(\.height)

        switch mode {
        case .legacy:
            handleLegacy(layoutChanged: layoutChanged, proxy: proxy)
        case .observation:
            // Observation: keep legacy behavior, logs above are the dry-run output.
            handleLegacy(layoutChanged: layoutChanged, proxy: proxy)
        case .newRules:
            handleNewRules(
                snapshot: snapshot,
                previousHeights: previousHeights,
                previousFrames: previousFrames,
                layoutChanged: layoutChanged,
                rowHeightChanged: rowHeightChanged,
                contentHeightChanged: contentHeightChanged,
                userScrollingNow: userScrollingNow,
                pinnedNow: pinnedNow,
                proxy: proxy
            )
        }
    }

    func restore(proxy: ScrollViewProxy) {
        switch mode {
        case .legacy, .observation:
            applyLegacy(proxy: proxy)
        case .newRules:
            if isPinnedToBottomNow(bridgeState: scrollBridge?.state) {
                scrollToBottom(proxy: proxy, reason: "restore_new_mode")
            }
            // Not pinned: no anchor-id restore in new mode.
        }
    }

    private func handleLegacy(layoutChanged: Bool, proxy: ScrollViewProxy) {
        if layoutChanged {
            scheduleLegacyRestoreIfNeeded(proxy: proxy)
        } else {
            pendingRestore?.cancel()
            pendingRestore = nil
            recaptureAnchor()
        }
    }

    private func handleNewRules(
        snapshot: FeedLayoutSnapshot,
        previousHeights: [String: CGFloat],
        previousFrames: [String: CGRect],
        layoutChanged: Bool,
        rowHeightChanged: Bool,
        contentHeightChanged: Bool,
        userScrollingNow: Bool,
        pinnedNow: Bool,
        proxy: ScrollViewProxy
    ) {
        isPinnedToBottom = pinnedNow
        anchorID = Self.bottomSentinelID

        guard layoutChanged else {
            pendingRestore?.cancel()
            pendingRestore = nil
            pendingDeltaY = 0
            return
        }

        // During user scroll/inertia: forbid any programmatic shifts.
        if userScrollingNow {
            pendingRestore?.cancel()
            pendingRestore = nil
            pendingDeltaY = 0
#if DEBUG
            logAction("deferred_user_scrolling", deltaY: 0, userScrollingNow: true, pinnedNow: pinnedNow)
#endif
            return
        }
        // Step 3: no fixed 0.4s ignore window in newRules; settle debounce in
        // scheduleBottomRestore() decides when to scroll. Keep ignore only for
        // legacy/observation paths (handled elsewhere).

        if pinnedNow {
            pendingDeltaY = 0
            scheduleBottomRestore(proxy: proxy)
            return
        }

        // Not pinned: compensate above-viewport changes by delta; never store anchor id.
        let delta = computeAboveViewportDelta(
            snapshot: snapshot,
            previousHeights: previousHeights,
            previousFrames: previousFrames
        )
        guard abs(delta) > 0.5 else {
            pendingDeltaY = 0
            return
        }
        pendingDeltaY += delta
        let deltaToApply = pendingDeltaY
        pendingRestore?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !self.isUserScrollingNow(bridgeState: self.scrollBridge?.state) else {
#if DEBUG
                self.logAction("deferred_user_scrolling", deltaY: deltaToApply, userScrollingNow: true, pinnedNow: self.isPinnedToBottomNow(bridgeState: self.scrollBridge?.state))
#endif
                return
            }
            if self.isPinnedToBottomNow(bridgeState: self.scrollBridge?.state) {
                self.pendingDeltaY = 0
                self.scrollToBottom(proxy: proxy, reason: "bottom_after_layout")
                return
            }
            self.lastRestoreAt = Date()
            self.pendingDeltaY = 0
            self.scrollBridge?.scrollBy(deltaY: deltaToApply)
#if DEBUG
            self.logAction("compensate_above_delta", deltaY: deltaToApply, userScrollingNow: false, pinnedNow: false)
#endif
        }
        pendingRestore = work
        DispatchQueue.main.async(execute: work)
    }

    private func computeAboveViewportDelta(
        snapshot: FeedLayoutSnapshot,
        previousHeights: [String: CGFloat],
        previousFrames: [String: CGRect]
    ) -> CGFloat {
        let vp = snapshot.viewport != .zero ? snapshot.viewport : viewport
        guard vp.height > 1 else { return 0 }
        var delta: CGFloat = 0

        for (id, frame) in snapshot.frames {
            if let oldHeight = previousHeights[id] {
                let newHeight = frame.height
                let d = newHeight - oldHeight
                guard abs(d) > 0.5 else { continue }
                let oldFrame = previousFrames[id] ?? frame
                // Classify by previous frame (before this layout pass effect is visible).
                if oldFrame.maxY <= vp.minY + 1 {
                    delta += d // above viewport
                }
                // intersects/below: no compensation in new mode.
            } else {
                // Newly materialized row. If it is fully above viewport, its
                // insertion pushes visible content down by its height.
                if frame.maxY <= vp.minY + 1 {
                    delta += frame.height
                }
            }
        }

        // Rows removed above viewport (rare) should compensate in opposite direction.
        for (id, oldFrame) in previousFrames {
            guard snapshot.frames[id] == nil else { continue }
            guard let oldHeight = previousHeights[id] else { continue }
            if oldFrame.maxY <= vp.minY + 1 {
                delta -= oldHeight
            }
        }
        return delta
    }

    private func isUserScrollingNow(bridgeState: FeedScrollState?) -> Bool {
        if let bridgeState {
            if bridgeState.phase == .userScrolling || bridgeState.phase == .inertial || bridgeState.phase == .programmatic {
                return bridgeState.phase != .programmatic ? true : false
            }
        }
        guard let lastUserScrollAt else { return false }
        return Date().timeIntervalSince(lastUserScrollAt) < 1.0
    }

    private func isPinnedToBottomNow(bridgeState: FeedScrollState?) -> Bool {
        if let bridgeState {
            return bridgeState.isPinnedToBottom
        }
        guard viewport.height > 1 else { return isPinnedToBottom }
        return contentBottom - viewport.maxY < Self.bottomSlack
    }

    private func positionRelativeToViewport(_ frame: CGRect) -> String {
        let vp = viewport
        if frame.maxY <= vp.minY + 1 { return "above" }
        if frame.minY >= vp.maxY - 1 { return "below" }
        return "intersects"
    }

    private func updateVisibility(snapshot: FeedLayoutSnapshot) {
        let vp = snapshot.viewport != .zero ? snapshot.viewport : viewport
        updateVisibility(viewportRect: vp)
    }

    /// Refreshes visibility from the scroll bridge (called on scroll state changes).
    /// Uses bridge viewport metrics when available so deferral releases after scroll.
    func updateVisibilityFromBridgeState() {
        let bridge = scrollBridge?.state
        let vp: CGRect
        if let bridge, bridge.contentHeight > 1, bridge.viewportHeight > 1 {
            let minY = max(0, bridge.contentHeight - bridge.viewportHeight - bridge.distanceToBottom)
            vp = CGRect(x: 0, y: minY, width: max(viewport.width, 1), height: bridge.viewportHeight)
        } else {
            vp = viewport
        }
        updateVisibility(viewportRect: vp)
    }

    private func updateVisibility(viewportRect: CGRect) {
        guard viewportRect.height > 1 else { return }
        var intersecting: Set<String> = []
        intersecting.reserveCapacity(16)
        for (id, frame) in frames {
            guard id != Self.bottomSentinelID else { continue }
            if frame.maxY > viewportRect.minY + 1 && frame.minY < viewportRect.maxY - 1 {
                intersecting.insert(id)
            }
        }
        if intersecting != visibility.intersectingIDs {
            visibility.intersectingIDs = intersecting
#if DEBUG
            if ReactionDiagnosticsLogger.shared.isEnabled {
                ReactionDiagnosticsLogger.shared.log(
                    stage: "scroll_anchor",
                    messageId: nil,
                    spaceId: nil,
                    createdTime: nil,
                    loadedVia: nil,
                    fields: [
                        "event": "visibility_update",
                        "mode": mode.rawValue,
                        "intersectingCount": intersecting.count,
                        "viewportMinY": Double(viewportRect.minY),
                        "viewportHeight": Double(viewportRect.height)
                    ]
                )
            }
#endif
        }
    }

    private func scheduleBottomRestore(proxy: ScrollViewProxy) {
        if let lastRestoreAt, Date().timeIntervalSince(lastRestoreAt) < 0.05 { return }
        guard viewport.height > 1 || (scrollBridge?.state.viewportHeight ?? 0) > 1 else { return }
        let distance = scrollBridge?.state.distanceToBottom ?? (contentBottom - viewport.maxY)
        guard distance > Self.driftThreshold else { return }
        // Step 3: wait for layout to settle (height quiet for ~120ms) instead of
        // scrolling immediately during a burst of layout passes.
        pendingRestore?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Re-check distance after settle.
            let d = self.scrollBridge?.state.distanceToBottom ?? (self.contentBottom - self.viewport.maxY)
            guard d > Self.driftThreshold else { return }
            self.scrollToBottom(proxy: proxy, reason: "pinned_bottom_settled")
        }
        pendingRestore = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func scrollToBottom(proxy: ScrollViewProxy, reason: String) {
        lastRestoreAt = Date()
#if DEBUG
        logAction(reason, deltaY: 0, userScrollingNow: isUserScrollingNow(bridgeState: scrollBridge?.state), pinnedNow: true)
#endif
        // One owner for bottom pin in newRules: AppKit bridge (matches compensation path).
        // Legacy/observation keep ScrollViewReader for compatibility.
        switch mode {
        case .legacy, .observation:
            proxy.scrollTo(Self.bottomSentinelID, anchor: .bottom)
        case .newRules:
            if scrollBridge?.isAttached == true {
                scrollBridge?.scrollToBottom()
            } else {
                proxy.scrollTo(Self.bottomSentinelID, anchor: .bottom)
            }
        }
    }

    // MARK: - Legacy path (kept for comparison)

    private var contentBottom: CGFloat {
        content != .zero ? content.maxY : (frames.values.map(\.maxY).max() ?? viewport.maxY)
    }

    private func recaptureAnchor() {
        guard viewport.height > 1 else { return }
        isPinnedToBottom = contentBottom - viewport.maxY < Self.bottomSlack
        if isPinnedToBottom {
            anchorID = Self.bottomSentinelID
            return
        }
        let mid = viewport.midY
        if let hit = frames.first(where: { $0.key != Self.bottomSentinelID && $0.value.minY <= mid && $0.value.maxY >= mid }) {
            anchorID = hit.key
            return
        }
        let nearest = frames
            .filter { $0.key != Self.bottomSentinelID }
            .min(by: { abs($0.value.midY - mid) < abs($1.value.midY - mid) })
        anchorID = nearest?.key ?? Self.bottomSentinelID
    }

    private func scheduleLegacyRestoreIfNeeded(proxy: ScrollViewProxy) {
        if let ignoreUntil, Date() < ignoreUntil { return }
        if let lastRestoreAt, Date().timeIntervalSince(lastRestoreAt) < 0.05 { return }
        // Never yank the feed while the reader is actively scrolling.
        if let lastUserScrollAt, Date().timeIntervalSince(lastUserScrollAt) < 0.15 { return }
        guard viewport.height > 1 else { return }

        let drifted: Bool
        if isPinnedToBottom {
            drifted = contentBottom - viewport.maxY > Self.driftThreshold
        } else if let frame = frames[anchorID] {
            drifted = abs(frame.midY - viewport.midY) > Self.driftThreshold
        } else {
            drifted = false
        }
        guard drifted else { return }

        pendingRestore?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.applyLegacy(proxy: proxy)
        }
        pendingRestore = work
        DispatchQueue.main.async(execute: work)
    }

    private func applyLegacy(proxy: ScrollViewProxy) {
        lastRestoreAt = Date()
#if DEBUG
        if ReactionDiagnosticsLogger.shared.isEnabled {
            let contentOff = viewport.minY
            let target = isPinnedToBottom || anchorID == Self.bottomSentinelID
                ? Self.bottomSentinelID
                : anchorID
            ReactionDiagnosticsLogger.shared.log(
                stage: "scroll_anchor",
                messageId: String(target.suffix(6)),
                spaceId: nil,
                createdTime: nil,
                loadedVia: nil,
                fields: [
                    "event": "programmatic_scroll",
                    "mode": mode.rawValue,
                    "isUserScrolling": isUserScrollingNow(bridgeState: scrollBridge?.state),
                    "isPinnedToBottom": isPinnedToBottom,
                    "source": isPinnedToBottom ? "anchor_restore_bottom" : "anchor_restore_center",
                    "contentOffsetBefore": Double(contentOff),
                    "contentOffsetAfter": NSNull(),
                    "targetAnchor": target,
                ]
            )
        }
#endif
        if isPinnedToBottom || anchorID == Self.bottomSentinelID {
            proxy.scrollTo(Self.bottomSentinelID, anchor: .bottom)
        } else {
            proxy.scrollTo(anchorID, anchor: .center)
        }
    }

    // MARK: - DEBUG decision logs

#if DEBUG
    private func logDecision(
        snapshot: FeedLayoutSnapshot,
        previousHeights: [String: CGFloat],
        previousFrames: [String: CGRect],
        previousContent: CGRect,
        rowHeightChanged: Bool,
        contentHeightChanged: Bool,
        userScrollingNow: Bool,
        pinnedNow: Bool,
        bridgeState: FeedScrollState?
    ) {
        guard ReactionDiagnosticsLogger.shared.isEnabled else { return }
        let vp = snapshot.viewport != .zero ? snapshot.viewport : viewport

        var changedRows: [(id: String, old: CGFloat, new: CGFloat, frame: CGRect, position: String)] = []
        for (id, frame) in snapshot.frames {
            guard let old = previousHeights[id], abs(frame.height - old) > 0.5 else { continue }
            let oldFrame = previousFrames[id] ?? frame
            changedRows.append((id: id, old: old, new: frame.height, frame: frame, position: positionRelativeToViewport(oldFrame)))
        }

        for row in changedRows {
            let decision: String
            if userScrollingNow {
                decision = "defer_user_scrolling"
            } else if pinnedNow {
                decision = "pinned_bottom_follow"
            } else {
                switch row.position {
                case "above": decision = "compensate_delta"
                case "intersects": decision = "defer_until_out_of_viewport"
                case "below": decision = "apply_immediately"
                default: decision = "apply_immediately"
                }
            }

            ReactionDiagnosticsLogger.shared.log(
                stage: "scroll_anchor",
                messageId: String(row.id.suffix(6)),
                spaceId: nil,
                createdTime: nil,
                loadedVia: nil,
                fields: [
                    "event": "row_height_change",
                    "mode": mode.rawValue,
                    "phase": bridgeState?.phase.rawValue ?? "unknown",
                    "oldHeight": Double(row.old),
                    "newHeight": Double(row.new),
                    "delta": Double(row.new - row.old),
                    "position": row.position,
                    "decision": decision,
                    "isUserScrolling": userScrollingNow,
                    "isPinnedToBottom": pinnedNow,
                    "source": "layout_change",
                    "contentOffsetBefore": Double(vp.minY),
                    "contentHeightChanged": contentHeightChanged,
                    "distanceToBottom": bridgeState.map { Double($0.distanceToBottom) } ?? NSNull()
                ]
            )
        }

        if changedRows.isEmpty && contentHeightChanged {
            let decision = userScrollingNow ? "defer_user_scrolling" : (pinnedNow ? "pinned_bottom_follow" : "compensate_delta")
            ReactionDiagnosticsLogger.shared.log(
                stage: "scroll_anchor",
                messageId: "",
                spaceId: nil,
                createdTime: nil,
                loadedVia: nil,
                fields: [
                    "event": "content_height_change",
                    "mode": mode.rawValue,
                    "phase": bridgeState?.phase.rawValue ?? "unknown",
                    "decision": decision,
                    "isUserScrolling": userScrollingNow,
                    "isPinnedToBottom": pinnedNow,
                    "source": "layout_change",
                    "contentOffsetBefore": Double(vp.minY),
                    "contentHeightChanged": true,
                    "previousContentHeight": Double(previousContent.height),
                    "newContentHeight": Double(snapshot.content.height),
                    "distanceToBottom": bridgeState.map { Double($0.distanceToBottom) } ?? NSNull()
                ]
            )
        }
    }

    private func logAction(_ action: String, deltaY: CGFloat, userScrollingNow: Bool, pinnedNow: Bool) {
        guard ReactionDiagnosticsLogger.shared.isEnabled else { return }
        let sentinel = frames[Self.bottomSentinelID]
        let docH = content.height
        let vpH = viewport.height
        let maxOffset = max(0, docH - vpH)
        ReactionDiagnosticsLogger.shared.log(
            stage: "scroll_anchor",
            messageId: nil,
            spaceId: nil,
            createdTime: nil,
            loadedVia: nil,
            fields: [
                "event": "programmatic_scroll",
                "mode": mode.rawValue,
                "phase": scrollBridge?.state.phase.rawValue ?? "unknown",
                "action": action,
                "deltaY": Double(deltaY),
                "isUserScrolling": userScrollingNow,
                "isPinnedToBottom": pinnedNow,
                "distanceToBottom": scrollBridge.map { Double($0.state.distanceToBottom) } ?? NSNull(),
                "source": action,
                "contentHeight": Double(docH),
                "viewportHeight": Double(vpH),
                "viewportMinY": Double(viewport.minY),
                "maxOffset": Double(maxOffset),
                "sentinelMinY": sentinel.map { Double($0.minY) } ?? NSNull(),
                "sentinelMaxY": sentinel.map { Double($0.maxY) } ?? NSNull(),
                "frameCount": frames.count,
                "layoutPassCount": layoutPassCountSinceReset
            ]
        )
    }
#endif
}

extension View {
    /// Reports this view's frame as a feed scroll target.
    func feedAnchorTarget(id: String) -> some View {
        background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: FeedLayoutKey.self,
                    value: FeedLayoutSnapshot(frames: [id: geo.frame(in: .named(FeedCoordinateSpace.name))])
                )
            }
        )
    }

    /// Reports the visible rect of the scroll view in feed coordinates.
    func feedViewportReporter() -> some View {
        overlay {
            GeometryReader { geo in
                Color.clear.preference(
                    key: FeedLayoutKey.self,
                    value: FeedLayoutSnapshot(viewport: geo.frame(in: .named(FeedCoordinateSpace.name)))
                )
            }
            .allowsHitTesting(false)
        }
    }

    /// Reports the full scroll content rect. Unlike the bottom sentinel this
    /// stays available while the lazy stack has not materialised the end of
    /// the conversation, so "am I at the bottom?" remains correct after the
    /// reader scrolls far into history.
    func feedContentReporter() -> some View {
        background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: FeedLayoutKey.self,
                    value: FeedLayoutSnapshot(content: geo.frame(in: .named(FeedCoordinateSpace.name)))
                )
            }
        )
    }
}
