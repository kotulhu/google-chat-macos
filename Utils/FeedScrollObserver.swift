import SwiftUI
import AppKit

/// Scroll phase/mode for the feed viewport observer.
enum FeedScrollPhase: String, Equatable {
    case idle
    case userScrolling
    case inertial
    case programmatic
}

/// Observed viewport/scroll state reported by the NSScrollView bridge.
struct FeedScrollState: Equatable {
    var phase: FeedScrollPhase = .idle
    var isPinnedToBottom: Bool = true
    var distanceToBottom: CGFloat = 0
    var viewportHeight: CGFloat = 0
    var contentHeight: CGFloat = 0
}

@MainActor
final class FeedScrollBridge: ObservableObject {
    @Published private(set) var state = FeedScrollState()
    fileprivate weak var scrollView: NSScrollView?
    fileprivate weak var clipView: NSClipView?
    nonisolated(unsafe) fileprivate var programmaticUntil: Date?

    var currentOffset: CGFloat? { clipView?.bounds.origin.y }
    var isAttached: Bool { scrollView != nil && clipView != nil }

    var isUserOrInertialScrolling: Bool {
        state.phase == .userScrolling || state.phase == .inertial
    }

    func markProgrammatic() {
        programmaticUntil = Date().addingTimeInterval(0.35)
    }

    func scrollBy(deltaY: CGFloat) {
        guard let clipView, abs(deltaY) > 0.5 else { return }
        markProgrammatic()
        let current = clipView.bounds.origin
        let proposed = NSPoint(x: current.x, y: current.y + deltaY)
        let constrained = clipView.constrainBoundsRect(NSRect(origin: proposed, size: clipView.bounds.size)).origin
        clipView.scroll(to: constrained)
        scrollView?.reflectScrolledClipView(clipView)
#if DEBUG
        if ReactionDiagnosticsLogger.shared.isEnabled {
            let docH = scrollView?.documentView?.bounds.height ?? 0
            let vpH = clipView.bounds.height
            ReactionDiagnosticsLogger.shared.log(
                stage: "scroll_anchor", messageId: nil, spaceId: nil, createdTime: nil, loadedVia: "FeedScrollBridge",
                fields: [
                    "event": "programmatic_scroll",
                    "source": "scrollBridge.scrollBy",
                    "action": "nsclip_scrollBy",
                    "deltaY": Double(deltaY),
                    "clipOriginYBefore": Double(current.y),
                    "clipOriginYAfter": Double(constrained.y),
                    "contentHeight": Double(docH),
                    "viewportHeight": Double(vpH),
                    "maxOffset": Double(max(0, docH - vpH))
                ]
            )
        }
#endif
    }

    func scrollToBottom() {
        guard let scrollView, let clipView else { return }
        markProgrammatic()
        let docHeight = scrollView.documentView?.bounds.height ?? 0
        let maxY = max(0, docHeight - clipView.bounds.height)
        let current = clipView.bounds.origin
        let proposed = NSPoint(x: current.x, y: maxY)
        let constrained = clipView.constrainBoundsRect(NSRect(origin: proposed, size: clipView.bounds.size)).origin
        clipView.scroll(to: constrained)
        scrollView.reflectScrolledClipView(clipView)
#if DEBUG
        if ReactionDiagnosticsLogger.shared.isEnabled {
            ReactionDiagnosticsLogger.shared.log(
                stage: "scroll_anchor", messageId: nil, spaceId: nil, createdTime: nil, loadedVia: "FeedScrollBridge",
                fields: [
                    "event": "programmatic_scroll",
                    "source": "scrollBridge.scrollToBottom",
                    "action": "nsclip_scrollToBottom",
                    "clipOriginYBefore": Double(current.y),
                    "clipOriginYAfter": Double(constrained.y),
                    "contentHeight": Double(docHeight),
                    "viewportHeight": Double(clipView.bounds.height),
                    "maxOffset": Double(maxY),
                    "distanceToBottomBefore": Double(max(0, docHeight - (current.y + clipView.bounds.height))),
                    "distanceToBottomAfter": Double(max(0, docHeight - (constrained.y + clipView.bounds.height)))
                ]
            )
        }
#endif
    }

    fileprivate func updateState(_ state: FeedScrollState) {
        FeedDiagnostics.shared.motion(state.phase.rawValue)
        guard self.state != state else { return }
        self.state = state
    }
}

/// Bridges the enclosing NSScrollView to publish scroll phase and bottom-pinning
/// state. Used by Step 4 (observation/newRules); legacy mode can ignore it.
struct FeedScrollObserver: NSViewRepresentable {
    @ObservedObject var bridge: FeedScrollBridge

    func makeNSView(context: Context) -> NSView {
        let view = ObserverView()
        view.bridge = bridge
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? ObserverView)?.bridge = bridge
    }

    final class ObserverView: NSView {
        weak var bridge: FeedScrollBridge? {
            didSet { attachIfNeeded() }
        }
        private weak var observedScrollView: NSScrollView?
        private weak var observedClipView: NSClipView?
        private var observers: [NSObjectProtocol] = []
        private var isLiveScrolling = false
        private var settlingGesture = false
        private var lastBoundsChangeAt: Date?
        private var settleWork: DispatchWorkItem?
        private var lastEmitted: FeedScrollState?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.attachIfNeeded() }
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            DispatchQueue.main.async { [weak self] in self?.attachIfNeeded() }
        }

        deinit {
            let center = NotificationCenter.default
            observers.forEach { center.removeObserver($0) }
            settleWork?.cancel()
        }

        private func attachIfNeeded() {
            guard let scrollView = enclosingScrollView else { return }
            if scrollView === observedScrollView { return }

            let center = NotificationCenter.default
            observers.forEach { center.removeObserver($0) }
            observers.removeAll()

            observedScrollView = scrollView
            let clip = scrollView.contentView
            observedClipView = clip
            clip.postsBoundsChangedNotifications = true

            Task { @MainActor [weak self, weak scrollView, weak clip] in
                self?.bridge?.scrollView = scrollView
                self?.bridge?.clipView = clip
            }

            observers.append(center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scrollView, queue: .main) { [weak self] _ in
                self?.isLiveScrolling = true
                self?.settlingGesture = true
                self?.emit()
            })
            observers.append(center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scrollView, queue: .main) { [weak self] _ in
                self?.isLiveScrolling = false
                self?.scheduleSettle()
                self?.emit()
            })
            observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                self?.handleBoundsChanged()
            })

            emit()
        }

        private func handleBoundsChanged() {
            lastBoundsChangeAt = Date()
            scheduleSettle()
            emit()
        }

        private func scheduleSettle() {
            settleWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let quietFor = Date().timeIntervalSince(self.lastBoundsChangeAt ?? .distantPast)
                if !self.isLiveScrolling && quietFor >= 0.18 {
                    self.settlingGesture = false
                    self.emit()
                }
            }
            settleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
        }

        private func emit() {
            guard let scrollView = observedScrollView, let clip = observedClipView else { return }
            let docHeight = scrollView.documentView?.bounds.height ?? 0
            let viewportHeight = clip.bounds.height
            let visibleMaxY = clip.bounds.origin.y + viewportHeight
            let distanceToBottom = max(0, docHeight - visibleMaxY)
            let pinned = distanceToBottom <= 64

            let phase: FeedScrollPhase
            let bridgeProgrammatic = (bridge?.programmaticUntil ?? .distantPast) > Date()
            // A layout-induced bounds notification is not a wheel gesture.
            if isLiveScrolling {
                phase = .userScrolling
            } else if settlingGesture {
                phase = .inertial
            } else if bridgeProgrammatic {
                phase = .programmatic
            } else {
                phase = .idle
            }

            let state = FeedScrollState(
                phase: phase,
                isPinnedToBottom: pinned,
                distanceToBottom: distanceToBottom,
                viewportHeight: viewportHeight,
                contentHeight: docHeight
            )
            guard state != lastEmitted else { return }
            lastEmitted = state
            let bridge = self.bridge
            Task { @MainActor in
                bridge?.updateState(state)
            }

            #if DEBUG
            if ReactionDiagnosticsLogger.shared.isEnabled {
                let maxOffset = max(0, docHeight - viewportHeight)
                let clipOriginY = Double(clip.bounds.origin.y)
                let overshoot = Double(clip.bounds.origin.y - maxOffset)
                ReactionDiagnosticsLogger.shared.log(
                    stage: "scroll_anchor",
                    messageId: nil,
                    spaceId: nil,
                    createdTime: nil,
                    loadedVia: "FeedScrollObserver",
                    fields: [
                        "event": "scroll_phase",
                        "phase": phase.rawValue,
                        "isPinnedToBottom": pinned,
                        "distanceToBottom": Double(distanceToBottom),
                        "viewportHeight": Double(viewportHeight),
                        "contentHeight": Double(docHeight),
                        "clipOriginY": clipOriginY,
                        "maxOffset": Double(maxOffset),
                        "scrollOvershoot": overshoot
                    ]
                )
            }
            #endif
        }
    }
}
