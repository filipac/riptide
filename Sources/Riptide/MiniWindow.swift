import AppKit
import SwiftUI
import TorrentKit

/// Mini window preferences (UI-only, UserDefaults).
enum MiniWindowPrefs {
    static let openKey = "miniWindowOpen"     // mini mode was on at quit → it comes back at launch
    static let showAllKey = "miniShowAll"     // default false: active torrents only
    static let pinnedKey = "miniPinned"       // default true: stays above other windows
    // Pinned by default: when the main window goes away a tiling manager (AeroSpace) grows the remaining windows,
    // which would cover an unpinned mini window.
    static var pinned: Bool { UserDefaults.standard.object(forKey: pinnedKey) as? Bool ?? true }
}

/// A small window with the active (or all) torrents, used instead of the main window.
///
/// An NSPanel rather than a SwiftUI `Window`: it reports the floating-window accessibility subrole and has no
/// full-screen button, which is how tiling window managers (AeroSpace) recognise windows to leave floating, and
/// its level can follow the pin button (macOS 14 has no `windowLevel` scene modifier).
///
/// Swapping windows: AeroSpace treats "one window of an app disappears and another appears" between two of its
/// refreshes as a native tab switch, and the new window takes over the old one's tile (so the mini window got
/// tiled full size). The outgoing window is therefore retired instead of closed: invisible and click-through at
/// once, closed a second later, so AeroSpace sees the two changes separately.
@MainActor
final class MiniWindowController: NSObject, NSWindowDelegate {
    static let shared = MiniWindowController()
    private var panel: MiniPanel?
    private var retiring: Set<ObjectIdentifier> = []

    var isOpen: Bool { panel.map { $0.isVisible && !retiring.contains(ObjectIdentifier($0)) } ?? false }

    func show(model: AppModel) {
        let panel = panel ?? makePanel(model: model)
        self.panel = panel
        revive(panel)
        setPinned(MiniWindowPrefs.pinned)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func close() { if let panel { retire(panel) } }

    /// Hides `window` now and closes it shortly after (see the type's note on AeroSpace).
    func retire(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard window.isVisible, !retiring.contains(id) else { return }
        retiring.insert(id)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
            guard retiring.remove(id) != nil else { return }  // shown again meanwhile
            window.close()
            window.alphaValue = 1
            window.ignoresMouseEvents = false
        }
    }

    /// Cancels a pending retire when the window is wanted again.
    func revive(_ window: NSWindow) {
        guard retiring.remove(ObjectIdentifier(window)) != nil else { return }
        window.alphaValue = 1
        window.ignoresMouseEvents = false
    }

    /// Pinned: above every app's windows. Unpinned: an ordinary window that other windows can cover.
    func setPinned(_ pinned: Bool) {
        guard let panel else { return }
        panel.isFloatingPanel = pinned
        panel.level = pinned ? .floating : .normal
        // Follow the user across Spaces while pinned, like other always-on-top utility windows.
        panel.collectionBehavior = pinned ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.fullScreenAuxiliary]
    }

    func windowWillClose(_ notification: Notification) {
        // Closing the mini window ends mini mode (quitting doesn't close windows, so the mode survives a relaunch).
        UserDefaults.standard.set(false, forKey: MiniWindowPrefs.openKey)
    }

    private func makePanel(model: AppModel) -> MiniPanel {
        let panel = MiniPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 420),
                              styleMask: [.titled, .closable, .resizable, .utilityWindow],
                              backing: .buffered, defer: false)
        panel.title = "Riptide"
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.contentMinSize = NSSize(width: 280, height: 180)
        let host = NSHostingController(rootView: MiniWindowView().environment(model))
        host.sizingOptions = []  // the window size is the user's, not the list's ideal size
        panel.contentViewController = host
        panel.setContentSize(NSSize(width: 360, height: 420))
        panel.delegate = self
        if !panel.setFrameUsingName("RiptideMiniWindow") {
            // First time: top-right corner of the screen, out of the way.
            if let screen = NSScreen.main?.visibleFrame {
                panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - panel.frame.width - 24, y: screen.maxY - 24))
            }
        }
        panel.setFrameAutosaveName("RiptideMiniWindow")
        return panel
    }
}

final class MiniPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    /// Utility panels already report this; stated explicitly because tiling managers key off it.
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .floatingWindow }
}

extension AppModel {
    /// Swaps the main window for the mini window (toolbar, ⇧⌘M, menu bar panel, riptide://window/mini).
    func switchToMiniWindow() {
        let mini = MiniWindowController.shared
        mini.show(model: self)
        for window in NSApp.windows where window.isVisible && Self.isMainWindow(window) { mini.retire(window) }
        UserDefaults.standard.set(true, forKey: MiniWindowPrefs.openKey)
    }

    /// Back to the full window.
    func switchToMainWindow() {
        UserDefaults.standard.set(false, forKey: MiniWindowPrefs.openKey)
        DockVisibility.showApp()
        // A main window still being retired is the same SwiftUI window: make it visible again before reopening.
        for window in NSApp.windows where Self.isMainWindow(window) { MiniWindowController.shared.revive(window) }
        if let open = openMainWindowAction {
            open()
        } else {
            NSApp.windows.first(where: Self.isMainWindow)?.makeKeyAndOrderFront(nil)
        }
        MiniWindowController.shared.close()
    }

    func toggleMiniWindow() {
        if MiniWindowController.shared.isOpen { switchToMainWindow() } else { switchToMiniWindow() }
    }

    static func isMainWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel) && window.identifier?.rawValue.hasPrefix("main") == true
    }

    /// Torrents for the mini window: downloads first, then by name, so rows don't jump as speeds change.
    func miniRows(all: Bool) -> [TorrentRow] {
        let chosen = all ? torrents : torrents.filter { transferring.contains($0.id) }
        return makeRows(chosen).sorted { a, b in
            if a.isComplete != b.isComplete { return !a.isComplete }
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
    }
}

struct MiniWindowView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(MiniWindowPrefs.showAllKey) private var showAll = false
    @AppStorage(MiniWindowPrefs.pinnedKey) private var pinned = true
    @State private var selection = Set<String>()

    var body: some View {
        let rows = model.miniRows(all: showAll)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Show", selection: $showAll) {
                    Text("Active").tag(false)
                    Text("All").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 4)
                Toggle(isOn: $pinned) {
                    Image(systemName: pinned ? "pin.fill" : "pin")
                }
                .toggleStyle(.button)
                .help(pinned ? "Pinned: stays on top of other windows. Click to unpin." : "Keep on top of other windows")
                Button { model.switchToMainWindow() } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .help("Switch to the full window (⇧⌘M)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            Divider()
            if rows.isEmpty {
                ContentUnavailableView(showAll ? "No Torrents" : "Nothing Is Transferring",
                                       systemImage: showAll ? "tray" : "pause.circle",
                                       description: showAll ? nil : Text("Torrents appear here while they upload or download."))
                    .frame(maxHeight: .infinity)
            } else {
                List(rows, selection: $selection) { row in
                    MiniTorrentRow(row: row).tag(row.id)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .contextMenu(forSelectionType: String.self) { ids in
                    if !ids.isEmpty {
                        Button("Start") { model.start(ids) }
                        Button("Pause") { model.pause(ids) }
                        Divider()
                        Button("Show in Finder") { TorrentContextMenu.showInFinder(ids, model: model) }
                        Button("Show in Riptide") { showInMainWindow(ids) }
                    }
                } primaryAction: { ids in
                    showInMainWindow(ids)
                }
            }
            Divider()
            HStack(spacing: 10) {
                Label(Fmt.speedAlways(model.totalDownloadRate), systemImage: "arrow.down").foregroundStyle(.blue)
                Label(Fmt.speedAlways(model.totalUploadRate), systemImage: "arrow.up").foregroundStyle(.green)
                Spacer(minLength: 4)
                Text("\(model.transferring.count) active · \(model.torrents.count) total").foregroundStyle(.secondary)
            }
            .font(.caption)
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .frame(minWidth: 280, minHeight: 180)
        .onChange(of: pinned) { _, on in MiniWindowController.shared.setPinned(on) }
    }

    /// Double-click: the full window with these torrents selected and the inspector open.
    private func showInMainWindow(_ ids: Set<String>) {
        model.switchToMainWindow()
        model.openInspector(for: ids)
    }
}

struct MiniTorrentRow: View {
    let row: TorrentRow

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(row.groupColor.map { Color(hex: $0) } ?? Color.secondary.opacity(0.35))
                    .frame(width: 7, height: 7)
                Text(row.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.name)
                Spacer(minLength: 6)
                Text(rates).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            }
            .font(.callout)
            HStack(spacing: 6) {
                if !row.isComplete {
                    ProgressBar(value: row.progress, tint: activityTint(row.activity))
                }
                Text(detail)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(row.activity == .error ? Color.red : Color.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                if row.isComplete { Spacer(minLength: 0) }
            }
            .padding(.leading, 13)
        }
        .padding(.vertical, 2)
    }

    private var rates: String {
        var parts: [String] = []
        if row.downloadRate > 0 { parts.append("↓ \(Fmt.speedAlways(row.downloadRate))") }
        if row.uploadRate > 0 { parts.append("↑ \(Fmt.speedAlways(row.uploadRate))") }
        return parts.joined(separator: "  ")
    }

    private var detail: String {
        if !row.error.isEmpty { return "Error: \(row.error)" }
        var parts: [String] = []
        if row.isComplete {
            parts.append(row.statusText)
            parts.append("ratio \(Fmt.ratio(row.ratio))")
        } else {
            parts.append(Fmt.percent(row.progress))
            if row.eta != Int.max { parts.append("ETA \(Fmt.eta(row.eta))") } else { parts.append(row.statusText) }
        }
        let connected = row.seeds + row.peers
        if connected > 0 { parts.append("\(connected) peers") }
        return parts.joined(separator: " · ")
    }
}
