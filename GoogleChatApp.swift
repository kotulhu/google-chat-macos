import SwiftUI
import GoogleSignIn
import AppKit

/// Posted when the user chooses the Debug → Dump reactions report menu item.
extension Notification.Name {
    static let dumpReactionsReport = Notification.Name("dumpReactionsReport")
    static let debugTryAcceptMessageRequest = Notification.Name("debugTryAcceptMessageRequest")
}

@main
struct ChatSandboxApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var authManager = GoogleAuthManager()
    @AppStorage(FeedDiagnostics.key) private var motionLogging = true
    @State private var showAbout = false
#if DEBUG
    @AppStorage("feedScrollMode") private var feedScrollMode: String = FeedScrollMode.newRules.rawValue
#endif
    
    /// The application entry point: owns a single main window, the settings scene
    /// and the app menu commands (About / Settings).
    var body: some Scene {
        Window("Google Chat", id: "main") {
            ContentView()
                .environmentObject(authManager)
                .onOpenURL { url in
                    print("📲 onOpenURL received URL: \(url.absoluteString)")
                    let handled = GIDSignIn.sharedInstance.handle(url)
                    print("📲 GoogleSignIn.handle returned: \(handled)")
                }
                .onAppear {
                    authManager.configure()
                }
                .sheet(isPresented: $showAbout) {
                    AboutView()
                }
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)
        .commands {
            // Block creating additional windows (File > New Window).
            CommandGroup(replacing: .newItem) { }
            CommandGroup(replacing: .appInfo) {
                Button(L.str("about")) {
                    showAbout = true
                }
            }
            CommandGroup(replacing: .appSettings) {
                SettingsLink { Text(L.str("settings")) }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu(L.str("motion.menu")) {
                Toggle(L.str("motion.enabled"), isOn: Binding(
                    get: { motionLogging },
                    set: { FeedDiagnostics.shared.setEnabled($0) }
                ))
                Button(L.str("motion.mark")) { FeedDiagnostics.shared.mark() }
                    .keyboardShortcut("j", modifiers: [.command, .option])
                    .disabled(!motionLogging)
                Button(L.str("motion.folder")) {
                    let folder = FeedDiagnostics.directory
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(folder)
                }
            }
            #if DEBUG
            CommandMenu("Debug") {
                Button("Dump reactions report") {
                    NotificationCenter.default.post(name: .dumpReactionsReport, object: nil)
                }
                .keyboardShortcut("r", modifiers: [.command, .option])

                Divider()
                Button("Try accept message request via API…") {
                    NotificationCenter.default.post(name: .debugTryAcceptMessageRequest, object: nil)
                }

                Divider()
                Text("Scroll strategy (feedScrollMode)")
                Picker("Scroll strategy", selection: $feedScrollMode) {
                    Text("Legacy (old behavior)").tag(FeedScrollMode.legacy.rawValue)
                    Text("New (newRules: anchor/compensation)").tag(FeedScrollMode.newRules.rawValue)
                    Text("Observation (log only)").tag(FeedScrollMode.observation.rawValue)
                }
                .pickerStyle(.inline)

                Divider()
                Button("Open diagnostics log folder") {
                    let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/GogolChat")
                    NSWorkspace.shared.open(dir)
                }
            }
            #endif
        }
        
        Settings {
            SettingsView()
        }
    }
}
