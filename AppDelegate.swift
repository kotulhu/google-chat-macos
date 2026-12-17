import Cocoa
import GoogleSignIn
import UserNotifications

class AppDelegate: NSObject, NSApplicationDelegate {

    /// Owns the window close handler for its whole lifetime (the window's
    /// `delegate` property is weak, so the strong reference is required).
    private var windowCloseDelegate: WindowCloseDelegate?

    /// App-level delegate: finishes launch setup, registers the OAuth URL
    /// handler and the notification authorization. Also swaps the window close
    /// button to minimize instead of quitting.
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent launching a second app instance; activate the existing one instead.
        if let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { !$0.isEqual(NSRunningApplication.current) }
            if let existing = others.first {
                print("⚠️ Another instance is already running; activating it and terminating this one.")
                existing.activate(options: [.activateAllWindows])
                NSApp.terminate(nil)
                return
            }
        }

        // Single-window app: disable macOS window tabbing ("+" new-tab affordance).
        NSWindow.allowsAutomaticWindowTabbing = false

        print("✅ AppDelegate: applicationDidFinishLaunching")
        
        let appleEventManager = NSAppleEventManager.shared()
        appleEventManager.setEventHandler(self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL))
        
        UNUserNotificationCenter.current().delegate = self
        // Authorization is asked here rather than lazily at first send: without
        // it every later `add()` is rejected and the failure is invisible. The
        // startup notification is posted as soon as permission is confirmed.
        Task {
            if await LocalNotifier.requestAuthorization() {
                await LocalNotifier.sendWelcomeIfNeeded()
            } else {
                print("🔔 Notifications are not allowed — nothing will be posted")
            }
        }

        // Attach the close→minimize handler as soon as the SwiftUI window is
        // materialized (the WindowGroup window appears right after launch).
        let closeDelegate = WindowCloseDelegate()
        windowCloseDelegate = closeDelegate
        DispatchQueue.main.async {
            if let window = NSApplication.shared.windows.first {
                window.tabbingMode = .disallowed
                window.delegate = closeDelegate
            }
        }
    }
    
    /// Forwards a Google OAuth redirect URL to the Google Sign-In framework.
    @objc func handleGetURLEvent(_ event: NSAppleEventDescriptor?, withReplyEvent replyEvent: NSAppleEventDescriptor?) {
        if let urlString = event?.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
           let url = URL(string: urlString) {
            GIDSignIn.sharedInstance.handle(url)
        }
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// Decides how a notification is presented while the app is in the
    /// foreground: banner and sound. The red dock dot is not part of this — it
    /// is driven exclusively by `NSApp.dockTile.badgeLabel` in the view model,
    /// so there is a single owner for the badge.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let content = notification.request.content
        print("🔔 willPresent: title=\"\(content.title)\" body=\"\(content.body.prefix(60))\" sound=\(content.sound != nil)")
        
        completionHandler([.alert, .sound])
    }

    /// Handles a click on a delivered notification: restores the window to the
    /// front and routes to the chat whose space id was stored in the payload.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        guard let spaceID = userInfo["spaceId"] as? String else {
            print("🔔 didReceive: notification has no spaceId")
            completionHandler()
            return
        }

        DispatchQueue.main.async {
            if let window = NSApplication.shared.windows.first {
                if window.isMiniaturized {
                    window.deminiaturize(nil)
                }
                window.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            NotificationCenter.default.post(name: .openSpaceFromNotification, object: nil, userInfo: ["spaceId": spaceID])
        }
        completionHandler()
    }
}
