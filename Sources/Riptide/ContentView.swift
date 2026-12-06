import SwiftUI
import TorrentKit
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @State private var confirmRemove: (ids: Set<String>, deleteData: Bool)?
    @State private var peerAddress = ""
    @AppStorage("listMode") private var listMode: ListMode = .compact

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 320)
        } detail: {
            VStack(spacing: 0) {
                if let error = model.engineError {
                    Banner(text: "The torrent engine failed to start: \(error)", level: .bad)
                }
                if let conflict = model.connectivity.report?.conflict {
                    PortConflictBanner(conflict: conflict)
                }
                if model.sidebarSelection == .swarmMap {
                    SwarmMapView()
                } else {
                    switch listMode {
                    case .compact: TorrentTable(confirmRemove: $confirmRemove)
                    case .detailed: DetailedTorrentList(confirmRemove: $confirmRemove)
                    case .grid: TorrentGrid(confirmRemove: $confirmRemove)
                    }
                }
                StatusBar()
            }
            // A content-independent minimum size: if the detail column's minimum followed its
            // (changing) content, NSSplitView would re-layout every update and AppKit aborts with
            // "more Update Constraints in Window passes than there are views".
            .frame(minWidth: 480, maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)
            .inspector(isPresented: $model.showInspector) {
                InspectorView()
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .inspectorColumnWidth(min: 280, ideal: 340, max: 520)
            }
        }
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "Filter torrents")
        .toolbar { toolbar }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.pathExtension.lowercased() == "torrent" else { return }
                    Task { @MainActor in AppModel.shared.open([url]) }
                }
            }
            return true
        }
        .sheet(item: $model.pendingAdd) { pending in
            AddTorrentSheet(pending: pending)
        }
        .sheet(isPresented: $model.showTransmissionImport) {
            TransmissionImportSheet()
        }
        .sheet(item: $model.editingGroup) { group in
            GroupEditorSheet(group: group)
        }
        .sheet(isPresented: Binding(
            get: { model.features.trackers.editorIDs != nil },
            set: { if !$0 { model.features.trackers.editorIDs = nil } })) {
            TrackerEditorSheet()
        }
        .alert("Remove \(confirmRemove?.ids.count ?? 0) torrent(s)?", isPresented: Binding(
            get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } })) {
            if let c = confirmRemove {
                Button(c.deleteData ? "Remove and Delete Data" : "Remove", role: .destructive) {
                    model.remove(c.ids, deleteData: c.deleteData)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmRemove?.deleteData == true
                 ? "The downloaded files will be deleted permanently."
                 : "Downloaded files stay where they are.")
        }
        .alert("Add Peer", isPresented: Binding(
            get: { model.addPeerTargets != nil }, set: { if !$0 { model.addPeerTargets = nil } })) {
            TextField("192.168.1.20:15927", text: $peerAddress)
            Button("Connect") {
                if let ids = model.addPeerTargets { model.addPeer(peerAddress, to: ids) }
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: {
            let n = model.addPeerTargets?.count ?? 0
            Text("Address of a computer that has \(n == 1 ? "this torrent" : "these \(n) torrents"), e.g. 192.168.1.20:15927 or macbook.local (port defaults to \(String(model.settings.peerPort))). Private torrents can't find computers on your network by themselves.")
        }
        .alert("Riptide", isPresented: Binding(
            get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .task {
            model.openSettingsAction = { openSettings() }
            model.openStatsAction = { openWindow(id: "stats") }
            // The menu bar item normally provides this; without it the mini window still needs a way back.
            if model.openMainWindowAction == nil {
                model.openMainWindowAction = { DockVisibility.showApp(); openWindow(id: "main") }
            }
            offerTransmissionImportOnce()
        }
    }

    /// Separate groups instead of Divider()s: on the glass toolbar (macOS 26+) a Divider renders as an empty
    /// slot inside the capsule, and each group gets its own capsule anyway.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { Panels.chooseTorrents(model) } label: { Label("Add Torrent", systemImage: "plus") }
                .help("Add .torrent files (⌘O)")
            Button { model.pendingAdd = PendingAdd(entries: []) } label: { Label("Add Magnet", systemImage: "link.badge.plus") }
                .help("Add a magnet link (⌘U)")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.start(model.selection) } label: { Label("Start", systemImage: "play.fill") }
                .disabled(model.selection.isEmpty)
            Button { model.pause(model.selection) } label: { Label("Pause", systemImage: "pause.fill") }
                .disabled(model.selection.isEmpty)
            Button { confirmRemove = (model.selection, false) } label: { Label("Remove", systemImage: "trash") }
                .disabled(model.selection.isEmpty)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Picker("View", selection: $listMode) {
                Label("Compact", systemImage: "list.bullet").tag(ListMode.compact)
                Label("Detailed", systemImage: "rectangle.grid.1x2").tag(ListMode.detailed)
                Label("Grid", systemImage: "square.grid.2x2").tag(ListMode.grid)
            }
            .pickerStyle(.segmented)
            .help("Compact table, detailed rows or cards (⌘1 / ⌘2 / ⌘3)")
            if listMode != .compact { sortMenu }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Toggle(isOn: Binding(get: { model.settings.altSpeedEnabled }, set: { model.settings.altSpeedEnabled = $0 })) {
                Label("Speed Limit", systemImage: "tortoise")
            }
            .help("Alternative speed limits")
            Toggle(isOn: Binding(get: { model.settings.prioritizeDownloads }, set: { model.settings.prioritizeDownloads = $0 })) {
                Label("Prioritize Downloads", systemImage: "arrow.down.to.line")
            }
            .help("While something downloads, cap uploads at \(model.settings.prioritizedUploadKBps) KB/s (⌥⌘D)")
            Button { model.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
                .help("Show or hide the inspector")
            Button { model.switchToMiniWindow() } label: { Label("Mini Window", systemImage: "pip.enter") }
                .help("Switch to a small window with the active torrents (⇧⌘M)")
        }
    }

    private var sortMenu: some View {
        let current = SortKey.matching(model.sortOrder.first)
        let order = model.sortOrder.first?.order ?? .reverse
        return Menu {
            Picker("Sort by", selection: Binding(
                get: { current ?? .added },
                set: { model.sortOrder = [$0.natural] })) {
                ForEach(SortKey.menuCases) { Text($0.label).tag($0) }
                if let current, !SortKey.menuCases.contains(current) { Text(current.label).tag(current) }
            }
            .pickerStyle(.inline)
            Divider()
            Picker("Order", selection: Binding(
                get: { order },
                set: { model.sortOrder = [(current ?? .added).comparator($0)] })) {
                Text("Ascending").tag(SortOrder.forward)
                Text("Descending").tag(SortOrder.reverse)
            }
            .pickerStyle(.inline)
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
        }
        .help("Sort the list")
    }

    private func offerTransmissionImportOnce() {
        let key = "offeredTransmissionImport"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        let hasData = FileManager.default.fileExists(
            atPath: TransmissionImporter.defaultDirectory.appendingPathComponent("Torrents").path)
        if hasData && model.torrents.isEmpty { model.showTransmissionImport = true }
    }
}

struct Banner: View {
    let text: String
    let level: ConnectivityMonitor.Level
    var body: some View {
        HStack {
            Image(systemName: level == .bad ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
            Text(text).lineLimit(2)
            Spacer()
        }
        .padding(8)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 36, maxHeight: 36)
        .clipped()
        .foregroundStyle(.white)
        .background(level == .bad ? Color.red.opacity(0.85) : Color.orange.opacity(0.85))
    }
}

struct PortConflictBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    let conflict: PortConflict

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill")
            Text(conflict.message).lineLimit(2)
            Spacer()
            Button("Retry") { model.retryListening() }
            Button("Choose Another Port…") {
                UserDefaults.standard.set("network", forKey: "settingsTab")
                openSettings()
            }
        }
        .padding(8)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 40, maxHeight: 40)
        .clipped()
        .foregroundStyle(.white)
        .background(Color.red.opacity(0.85))
    }
}

struct StatusBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let headline = model.connectivity.headline
        HStack(spacing: 14) {
            // Speed, then the payload moved since Riptide started (session counters from libtorrent).
            HStack(spacing: 6) {
                Label(Fmt.speedAlways(model.totalDownloadRate), systemImage: "arrow.down")
                    .foregroundStyle(.blue)
                    .frame(width: 92, alignment: .leading)
                Text(Fmt.bytes(model.sessionCounters.downloadedPayload)).foregroundStyle(.secondary)
                    .frame(minWidth: 56, alignment: .leading)
            }
            .help("Download speed · downloaded this session")
            HStack(spacing: 6) {
                Label(Fmt.speedAlways(model.totalUploadRate), systemImage: "arrow.up")
                    .foregroundStyle(.green)
                    .frame(width: 92, alignment: .leading)
                Text(Fmt.bytes(model.sessionCounters.uploadedPayload)).foregroundStyle(.secondary)
                    .frame(minWidth: 56, alignment: .leading)
            }
            .help("Upload speed · uploaded this session")
            if model.settings.altSpeedEnabled {
                Label("Turtle", systemImage: "tortoise.fill").foregroundStyle(.orange)
            }
            if model.lanUploadActive {
                Label("Local network first · internet ↑ ≤ \(model.settings.lanInternetUploadKBps) KB/s", systemImage: "network")
                    .foregroundStyle(.teal)
                    .help(model.lanUploads.isEmpty ? "A local upload just finished; the cap lifts after 30 s"
                                                   : "Uploading to a computer on your network")
            }
            if model.uploadPriorityActive {
                Label("Upload priority · others ↑ ≤ \(model.othersBudgetKBps) KB/s", systemImage: "arrow.up.to.line")
                    .foregroundStyle(.green)
            } else if model.downloadPriorityActive {
                Label("Downloads first · ↑ ≤ \(model.settings.prioritizedUploadKBps) KB/s", systemImage: "arrow.down.to.line")
                    .foregroundStyle(.blue)
            }
            Spacer()
            Text("\(model.torrents.count) torrents · DHT \(model.dhtNodes) nodes")
                .foregroundStyle(.secondary)
            Button {
                UserDefaults.standard.set("network", forKey: "settingsTab")
                openSettings()
            } label: {
                HStack(spacing: 5) {
                    Circle().fill(color(headline.level)).frame(width: 8, height: 8)
                    Text(verbatim: "Port \(model.settings.peerPort): \(headline.text)")
                    if model.connectivity.isChecking { ProgressView().controlSize(.mini) }
                }
            }
            .buttonStyle(.plain)
            .help("Open connectivity diagnostics")
            Text(model.settings.identity.userAgent)
                .foregroundStyle(.secondary)
                .help("Client identity sent to trackers and peers")
        }
        .font(.caption)
        .monospacedDigit()
        .lineLimit(1)
        .padding(.horizontal, 10)
        // Fixed height and a zero minimum width: the texts change every second and must
        // never feed back into the window's layout (see the note in ContentView).
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 24, maxHeight: 24, alignment: .leading)
        .clipped()
        .background(.bar)
    }

    private func color(_ level: ConnectivityMonitor.Level) -> Color {
        switch level {
        case .good: .green
        case .warn: .orange
        case .bad: .red
        case .neutral: .gray
        }
    }
}
