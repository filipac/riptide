import AppKit
import ServiceManagement
import SwiftUI
import TorrentKit

/// Menu bar preferences (UI-only, so they live in UserDefaults rather than EngineSettings).
enum MenuBarPrefs {
    static let enabledKey = "menuBarEnabled"          // default true
    static let hideDockKey = "menuBarHideDock"        // default true
    static let speedsKey = "menuBarSpeeds"            // default false
    static let activityDotKey = "menuBarActivityDot"  // default false

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static var hideDock: Bool { UserDefaults.standard.object(forKey: hideDockKey) as? Bool ?? true }
}

/// Shows the Dock icon only while a Riptide window is open (when the menu bar icon is on and the
/// preference allows), so closing the window leaves a menu-bar-only app that keeps seeding.
@MainActor
enum DockVisibility {
    static func update() {
        // The mini window is a floating panel, not a reason to keep the Dock icon.
        let titledWindowOpen = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) && !($0 is MiniPanel) }
        let accessory = MenuBarPrefs.enabled && MenuBarPrefs.hideDock && !titledWindowOpen
        let policy: NSApplication.ActivationPolicy = accessory ? .accessory : .regular
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    /// Brings the app forward with a Dock icon before showing a window from the menu bar.
    static func showApp() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate()
    }
}

struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @AppStorage(MenuBarPrefs.speedsKey) private var showSpeeds = false
    @AppStorage(MenuBarPrefs.activityDotKey) private var showDot = false

    var body: some View {
        // Same rule as the Active filter: traffic in the last 10 s.
        let active = !model.transferring.isEmpty
        HStack(spacing: 4) {
            if showDot {
                Image(nsImage: active ? Self.wavesWithDot : Self.waves)
            } else {
                Image(systemName: active ? "water.waves.and.arrow.up" : "water.waves")
            }
            if showSpeeds {
                Text("↓\(Fmt.speedAlways(model.totalDownloadRate)) ↑\(Fmt.speedAlways(model.totalUploadRate))")
                    .monospacedDigit()
            }
        }
        // The label lives as long as the menu bar item, so it can hand out openWindow for the Dock / commands.
        .task { model.openMainWindowAction = { DockVisibility.showApp(); openWindow(id: "main") } }
    }

    // A menu bar label shows only its first image, as a monochrome template, so the dot is drawn into one
    // full-colour image. Drawing handlers run when the status item draws, so `labelColor` resolves to the
    // menu bar's appearance (light or dark wallpaper), not the app's.
    private static let waves = icon(dot: false)
    private static let wavesWithDot = icon(dot: true)

    private static func icon(dot: Bool) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        guard let symbol = NSImage(systemSymbolName: "water.waves", accessibilityDescription: "Riptide")?
            .withSymbolConfiguration(config) else { return NSImage() }
        let glyph = symbol.size
        let diameter: CGFloat = 6, gap: CGFloat = 3
        let size = NSSize(width: glyph.width + (dot ? gap + diameter : 0), height: max(glyph.height, diameter))
        let image = NSImage(size: size, flipped: false) { _ in
            let tinted = NSImage(size: glyph, flipped: false) { rect in
                symbol.draw(in: rect)
                NSColor.labelColor.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: NSRect(x: 0, y: (size.height - glyph.height) / 2, width: glyph.width, height: glyph.height))
            if dot {
                NSColor.systemGreen.setFill()
                NSBezierPath(ovalIn: NSRect(x: size.width - diameter, y: (size.height - diameter) / 2,
                                            width: diameter, height: diameter)).fill()
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = dot ? "Riptide, transferring" : "Riptide"
        return image
    }
}

struct MenuBarPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let active = model.torrents.filter { model.transferring.contains($0.id) }
            .sorted { $0.uploadRate + $0.downloadRate > $1.uploadRate + $1.downloadRate }
        let headline = model.connectivity.headline
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Riptide").font(.headline)
                Spacer()
                Circle().fill(headline.level == .good ? .green : (headline.level == .bad ? .red : .orange)).frame(width: 7, height: 7)
                Text(headline.text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing: 14) {
                Label(Fmt.speedAlways(model.totalDownloadRate), systemImage: "arrow.down").foregroundStyle(.blue)
                Label(Fmt.speedAlways(model.totalUploadRate), systemImage: "arrow.up").foregroundStyle(.green)
                Spacer()
                Text("\(active.count) active · \(model.torrents.count) total").font(.caption).foregroundStyle(.secondary)
            }
            .monospacedDigit()

            Divider()
            if active.isEmpty {
                Text("Nothing is transferring right now.").font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(active.prefix(6)) { t in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(t.name).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 6)
                                Text(t.downloadRate > 0 ? "↓ \(Fmt.speedAlways(t.downloadRate))" : "↑ \(Fmt.speedAlways(t.uploadRate))")
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            if t.remaining > 0 { ProgressBar(value: t.progress, tint: .blue) }
                        }
                    }
                    if active.count > 6 { Text("and \(active.count - 6) more").font(.caption2).foregroundStyle(.secondary) }
                }
            }

            Divider()
            HStack {
                Button("Open Riptide") { MenuBarPanelControl.close(); model.switchToMainWindow() }
                Button("Statistics") { MenuBarPanelControl.close(); DockVisibility.showApp(); openWindow(id: "stats") }
                Spacer()
                Button { MenuBarPanelControl.close(); model.switchToMiniWindow() } label: {
                    Image(systemName: "pip.enter")
                }
                .help("Mini window with the active torrents (⇧⌘M)")
                Toggle(isOn: Binding(get: { model.settings.prioritizeDownloads }, set: { model.settings.prioritizeDownloads = $0 })) {
                    Image(systemName: "arrow.down.to.line")
                }
                .toggleStyle(.button)
                .help("Prioritize downloads: cap uploads while something downloads")
                Toggle(isOn: Binding(get: { model.settings.altSpeedEnabled }, set: { model.settings.altSpeedEnabled = $0 })) {
                    Image(systemName: "tortoise")
                }
                .toggleStyle(.button)
                .help("Alternative speed limits")
            }
            HStack {
                let anyRunning = model.torrents.contains { !$0.isPaused }
                Button(anyRunning ? "Pause All" : "Resume All") {
                    let ids = Set(model.torrents.map(\.id))
                    if anyRunning { model.pause(ids) } else { model.start(ids) }
                }
                Spacer()
                Button("Settings…") { MenuBarPanelControl.close(); DockVisibility.showApp(); openSettings() }
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(12)
        .frame(width: 330)
        .background(WindowReader { MenuBarPanelControl.panel = $0 })
        .onAppear { MenuBarPanelControl.startWatchingClicks() }
        .onDisappear { MenuBarPanelControl.stopWatchingClicks() }
    }
}

/// Closing the MenuBarExtra panel ourselves (SwiftUI has no API for it on macOS 14).
///
/// The panel only closes on its own when it loses key status, and it isn't always key (the app may not be
/// active when the icon is clicked), so clicks elsewhere sometimes left it open. Clicks outside it now close it,
/// and so do the buttons that open a window. Closing goes through the status item's own button so SwiftUI's
/// presented state stays in sync; hiding the window directly would leave it "open" and the next click on the
/// icon would do nothing.
@MainActor
enum MenuBarPanelControl {
    static weak var panel: NSWindow?
    private static var monitors: [Any] = []

    static func close() {
        guard let panel, panel.isVisible else { return }
        if let button = statusButton() { button.performClick(nil) } else { panel.orderOut(nil) }
    }

    static func startWatchingClicks() {
        stopWatchingClicks()
        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        // Clicks in other apps, the desktop or other menu bar items.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mouseDown, handler: { _ in
            MainActor.assumeIsolated { close() }
        }) { monitors.append(global) }
        // Clicks in Riptide's own windows. Clicks on the menu bar icon toggle the panel themselves.
        if let local = NSEvent.addLocalMonitorForEvents(matching: mouseDown, handler: { event in
            MainActor.assumeIsolated {
                let window = event.window
                let onIcon = window.map { String(describing: type(of: $0)).contains("StatusBar") } ?? false
                if window !== panel && !onIcon { close() }
            }
            return event
        }) { monitors.append(local) }
    }

    static func stopWatchingClicks() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    private static func statusButton() -> NSStatusBarButton? {
        for window in NSApp.windows where String(describing: type(of: window)).contains("StatusBar") {
            if let button = findButton(in: window.contentView) { return button }
        }
        return nil
    }

    private static func findButton(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton { return button }
        for sub in view.subviews { if let found = findButton(in: sub) { return found } }
        return nil
    }
}

/// Hands out the NSWindow a SwiftUI view lives in.
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = ReaderView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ReaderView: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }
}

/// Menu bar + login preferences for Settings ▸ General.
struct MenuBarSettingsSection: View {
    @AppStorage(MenuBarPrefs.enabledKey) private var enabled = true
    @AppStorage(MenuBarPrefs.hideDockKey) private var hideDock = true
    @AppStorage(MenuBarPrefs.speedsKey) private var speeds = false
    @AppStorage(MenuBarPrefs.activityDotKey) private var activityDot = false
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginMessage: String?

    var body: some View {
        Section("Menu bar") {
            Toggle("Show Riptide in the menu bar", isOn: $enabled)
            Toggle("Hide the Dock icon when no Riptide window is open", isOn: $hideDock)
                .disabled(!enabled)
            Toggle("Show transfer speeds next to the icon", isOn: $speeds)
                .disabled(!enabled)
            Toggle("Show a green dot while a torrent is active", isOn: $activityDot)
                .disabled(!enabled)
                .help("Active means uploading or downloading in the last 10 seconds, like the Active filter.")
            Toggle("Open at login", isOn: $openAtLogin)
                .onChange(of: openAtLogin) { _, on in setLogin(on) }
            if let loginMessage { Text(loginMessage).font(.caption).foregroundStyle(.secondary) }
            Text("Closing the window keeps Riptide seeding in the background.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: enabled) { DockVisibility.update() }
        .onChange(of: hideDock) { DockVisibility.update() }
    }

    private func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginMessage = SMAppService.mainApp.status == .requiresApproval
                ? "Approve Riptide in System Settings ▸ General ▸ Login Items." : nil
        } catch {
            loginMessage = error.localizedDescription
            openAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
