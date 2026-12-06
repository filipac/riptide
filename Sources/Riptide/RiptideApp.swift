import AppKit
import SwiftUI
import TorrentKit
import UniformTypeIdentifiers

@main
struct RiptideApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared
    @AppStorage(MenuBarPrefs.enabledKey) private var menuBarEnabled = true

    var body: some Scene {
        Window("Riptide", id: "main") {
            // No minimum frame here: a root min size fights NSSplitView's own column minimums and
            // AppKit aborts with an update-constraints loop. The columns define the minimum instead.
            ContentView()
                .environment(model)
        }
        .defaultSize(width: 1280, height: 760)
        .commands { RiptideCommands(model: model) }

        Window("RSS Feeds", id: "rss") {
            RSSWindowView()
                .environment(model)
        }
        .defaultSize(width: 980, height: 640)

        Window("Create Torrent", id: "create") {
            CreateTorrentView()
                .environment(model)
        }
        .windowResizability(.contentSize)

        Window("Statistics", id: "stats") {
            StatsView()
                .environment(model)
        }
        .defaultSize(width: 880, height: 760)

        Settings {
            SettingsView()
                .environment(model)
        }

        MenuBarExtra(isInserted: $menuBarEnabled) {
            MenuBarPanel()
                .environment(model)
        } label: {
            MenuBarLabel()
                .environment(model)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminationSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // SIGTERM (`pkill Riptide`, e.g. from `build-app.sh --remote`) quits like ⌘Q, so resume data gets saved.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        terminationSignal = source
        // Running from Downloads (e.g. after AirDrop)? Offer to move to /Applications, once the UI is up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { MoveToApplications.offerIfNeeded() } }
        AppearanceMode.applySaved()
        // Torrent files and magnet links are delivered through application(_:open:).
        // Show the Dock icon only while a window is open (menu bar mode); re-evaluate as windows come and go.
        // Mini mode survives a relaunch: swap the main window for the mini window once SwiftUI has opened it.
        if UserDefaults.standard.bool(forKey: MiniWindowPrefs.openKey) {
            DispatchQueue.main.async { MainActor.assumeIsolated { AppModel.shared.switchToMiniWindow() } }
        }
        let center = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.didBecomeKeyNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                // After the close finishes, so the closing window no longer counts as visible.
                DispatchQueue.main.async { MainActor.assumeIsolated { DockVisibility.update() } }
            }
        }
    }

    /// Clicking the Dock icon (or reopening from Finder) with no window open shows the main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { MainActor.assumeIsolated { AppModel.shared.openMainWindowAction?() } }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { AppModel.shared.open(urls) }
    }

    /// Keep seeding after the window closes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { AppModel.shared.shutdown() }
        return .terminateNow
    }
}

struct RiptideCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @AppStorage("listMode") private var listMode: ListMode = .compact

    var body: some Commands {
        CommandGroup(before: .sidebar) {
            Picker("List Style", selection: $listMode) {
                Text("Compact List").tag(ListMode.compact).keyboardShortcut("1")
                Text("Detailed List").tag(ListMode.detailed).keyboardShortcut("2")
                Text("Grid").tag(ListMode.grid).keyboardShortcut("3")
            }
            .pickerStyle(.inline)
            Divider()
        }
        CommandGroup(after: .newItem) {
            Button("Add Torrent File…") { Panels.chooseTorrents(model) }
                .keyboardShortcut("o")
            Button("Add Magnet Link…") { model.pendingAdd = PendingAdd(entries: []) }
                .keyboardShortcut("u")
            Divider()
            Button("Create Torrent…") { openWindow(id: "create") }
                .keyboardShortcut("n")
            Button("RSS Feeds") { openWindow(id: "rss") }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Divider()
            Button("Import from Transmission…") { model.showTransmissionImport = true }
        }
        CommandMenu("Transfers") {
            Button("Start") { model.start(model.selection) }
                .keyboardShortcut("r")
                .disabled(model.selection.isEmpty)
            Button("Force Start") { model.start(model.selection, force: true) }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(model.selection.isEmpty)
            Button("Pause") { model.pause(model.selection) }
                .keyboardShortcut(".")
                .disabled(model.selection.isEmpty)
            Divider()
            Button("Start All") { model.start(Set(model.torrents.map(\.id))) }
            Button("Pause All") { model.pause(Set(model.torrents.map(\.id))) }
            Divider()
            Button("Verify Local Data") { model.recheck(model.selection) }
                .disabled(model.selection.isEmpty)
            Button("Ask Trackers for More Peers") { model.reannounce(model.selection) }
                .disabled(model.selection.isEmpty)
            Divider()
            Toggle("Speed Limit (Turtle Mode)", isOn: Binding(
                get: { model.settings.altSpeedEnabled },
                set: { model.settings.altSpeedEnabled = $0 }))
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Toggle("Prioritize Downloads", isOn: Binding(
                get: { model.settings.prioritizeDownloads },
                set: { model.settings.prioritizeDownloads = $0 }))
                .keyboardShortcut("d", modifiers: [.command, .option])
            Divider()
            Button("Mini Window") { model.toggleMiniWindow() }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Button("Statistics") { openWindow(id: "stats") }
                .keyboardShortcut("s", modifiers: [.command, .option])
            Button("Test Connectivity") { model.connectivity.testNow() }
        }
    }
}

@MainActor
enum Panels {
    static func chooseTorrents(_ model: AppModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "torrent") ?? .data]
        panel.allowsMultipleSelection = true
        panel.title = "Add Torrents"
        if panel.runModal() == .OK { model.open(panel.urls) }
    }

    static func chooseFolder(title: String, start: String?) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.title = title
        if let start { panel.directoryURL = URL(fileURLWithPath: start) }
        return panel.runModal() == .OK ? panel.url : nil
    }
}
