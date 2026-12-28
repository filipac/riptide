import SwiftUI
import TorrentKit
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @State private var confirmRemove: (ids: Set<String>, deleteData: Bool)?
    @State private var peerAddress = ""
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var showFilters = false
    @State private var list = TorrentListPresentation()

    var body: some View {
        @Bindable var model = model
        // The split view's minimum includes both side panels. Give it the proposed
        // window size without letting that minimum propagate back to NSWindow.
        GeometryReader { window in
            let narrow = window.size.width < TorrentListLayout.tableWidth
            Group {
                if list.windowState == .closed {
                    // A closed Window can retain its content. Release its tables until it reopens.
                    Color.clear
                } else if narrow {
                    VStack(spacing: 0) {
                        ActiveFilterBar()
                        library(stackInspector: true)
                    }
                } else {
                    splitView
                }
            }
            .toolbar(removing: window.size.width < 500 ? titleItem : nil)
            .toolbar {
                if narrow { filtersButton }
                if window.size.width < 1040 {
                    smallToolbar(width: window.size.width)
                } else {
                    toolbar
                }
            }
        }
        .frame(minHeight: 280)
        .background {
            TorrentWindowReader(list: list, model: model, showingList: model.sidebarSelection != .swarmMap,
                                accessibilityActive: voiceOver || switchControl)
                .frame(width: 0, height: 0)
        }
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "Filter torrents")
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
        .sheet(item: $model.editingSpeedLimits) { selection in
            SpeedLimitsSheet(selection: selection, limits: model.features.webAPI.speedLimits)
        }
        .sheet(item: $model.editingGroup) { group in
            GroupEditorSheet(group: group)
        }
        .sheet(isPresented: Binding(
            get: { model.features.trackers.editorIDs != nil },
            set: { if !$0 { model.features.trackers.editorIDs = nil } })) {
            TrackerEditorSheet()
        }
        // Remove requests from the toolbar, Delete key and context menus: an alert with a delete-data checkbox.
        .onChange(of: confirmRemove?.ids) { _, _ in
            guard let request = confirmRemove else { return }
            confirmRemove = nil
            RemoveConfirmation.present(ids: request.ids, deleteData: request.deleteData, model: model)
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

    private var splitView: some View {
        @Bindable var model = model
        return NavigationSplitView(columnVisibility: $columns) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 320)
        } detail: {
            // Decide whether to stack before the inspector takes any space.
            // Measuring after it opens would make it alternate between positions.
            GeometryReader { pane in
                if pane.size.width >= TorrentListLayout.tableWidth {
                    library(stackInspector: false)
                        .inspector(isPresented: $model.showInspector) {
                            InspectorView()
                                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                                .inspectorColumnWidth(min: 280, ideal: TorrentListLayout.inspectorWidth, max: 520)
                        }
                } else {
                    library(stackInspector: true)
                }
            }
        }
    }

    /// Keep the selection and inspector open as the side panel moves below the list.
    private func library(stackInspector: Bool) -> some View {
        VStack(spacing: 0) {
            if let error = model.engineError {
                Banner(text: "The torrent engine failed to start: \(error)", level: .bad)
            }
            if let conflict = model.connectivity.report?.conflict {
                PortConflictBanner(conflict: conflict)
            }
            if model.sidebarSelection == .swarmMap {
                SwarmMapView(source: model)
            } else {
                ScrollViewReader { proxy in
                    torrentList
                        .task(id: model.listMode) {
                            // Keep the name column in view even when the table scrolls horizontally.
                            if let id = model.selection.first { proxy.scrollTo(id, anchor: .leading) }
                        }
                }
                // AppKit creates off-screen row views in response to accessibility cell queries.
                // Keep the window discoverable and the table accessible during normal resizing.
                .accessibilityHidden(parked)
            }
            if stackInspector && model.showInspector {
                Divider()
                InspectorView(stacked: true)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            }
            StatusBar()
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .onGeometryChange(for: ListMode.self) { ListMode.fitting(width: $0.size.width) } action: {
            model.listLayout.resize(to: $0)
        }
    }

    private var parked: Bool { list.windowState == .parked && !voiceOver && !switchControl }

    @ViewBuilder
    private var torrentList: some View {
        switch model.listMode {
        case .compact: TorrentTable(list: list, parked: parked, confirmRemove: $confirmRemove)
        case .detailed: DetailedTorrentList(rows: list.rows, confirmRemove: $confirmRemove)
        case .grid: TorrentGrid(rows: list.rows, confirmRemove: $confirmRemove)
        }
    }

    private var titleItem: ToolbarDefaultItemKind? {
        if #available(macOS 15, *) { return .title }
        return nil
    }

    @ToolbarContentBuilder
    private var filtersButton: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { showFilters.toggle() } label: { Label("Filters", systemImage: "sidebar.left") }
                .help("Show filters and groups")
                .keyboardShortcut("s", modifiers: [.control, .command])
                .popover(isPresented: $showFilters) {
                    SidebarView()
                        .frame(width: 250, height: 490)
                        .onChange(of: model.sidebarSelection) { showFilters = false }
                }
        }
    }

    @ToolbarContentBuilder
    private func smallToolbar(width: CGFloat) -> some ToolbarContent {
        if width >= 360 {
            ToolbarItem(placement: .primaryAction) {
                Menu { addActions } label: { Label("Add", systemImage: "plus") }
            }
        }
        if width >= 520 {
            ToolbarItemGroup(placement: .primaryAction) { transferActions }
        }
        if width >= 360 {
            ToolbarItem(placement: .primaryAction) { inspectorButton }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                if width < 360 {
                    addActions
                    inspectorButton
                    Divider()
                }
                modePicker.pickerStyle(.inline)
                sortMenu
                Divider()
                if width < 520 { transferActions }
                SendToMenu(ids: model.selection).disabled(model.selection.isEmpty)
                Divider()
                speedActions
                miniWindowButton
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
        }
    }

    // Separate groups give each set of actions its own capsule on the glass toolbar.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) { addActions }
        ToolbarItemGroup(placement: .primaryAction) {
            transferActions
            SendToToolbarButton()
        }
        ToolbarItemGroup(placement: .primaryAction) {
            modePicker
                .pickerStyle(.segmented)
                .help("Compact table, detailed rows or cards (⌘1 / ⌘2 / ⌘3). The view adjusts to the list width.")
            if model.listMode != .compact { sortMenu }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            speedActions
            inspectorButton
            miniWindowButton
        }
    }

    private var modePicker: some View {
        @Bindable var model = model
        return Picker("View", selection: $model.listMode) {
            Label("Compact", systemImage: "list.bullet").tag(ListMode.compact)
            Label("Detailed", systemImage: "rectangle.grid.1x2").tag(ListMode.detailed)
            Label("Grid", systemImage: "square.grid.2x2").tag(ListMode.grid)
        }
    }

    @ViewBuilder
    private var addActions: some View {
        Button { Panels.chooseTorrents(model) } label: { Label("Add Torrent", systemImage: "plus") }
            .help("Add .torrent files (⌘O)")
        Button { model.pendingAdd = PendingAdd(entries: []) } label: { Label("Add Magnet", systemImage: "link.badge.plus") }
            .help("Add a magnet link (⌘U)")
    }

    @ViewBuilder
    private var transferActions: some View {
        Button { model.start(model.selection) } label: { Label("Start", systemImage: "play.fill") }
            .disabled(model.selection.isEmpty)
        Button { model.pause(model.selection) } label: { Label("Pause", systemImage: "pause.fill") }
            .disabled(model.selection.isEmpty)
        Button { confirmRemove = (model.selection, false) } label: { Label("Remove", systemImage: "trash") }
            .disabled(model.selection.isEmpty)
    }

    @ViewBuilder
    private var speedActions: some View {
        Toggle(isOn: Binding(get: { model.settings.altSpeedEnabled }, set: { model.settings.altSpeedEnabled = $0 })) {
            Label("Speed Limit", systemImage: "tortoise")
        }
        .help("Alternative speed limits")
        Toggle(isOn: Binding(get: { model.settings.prioritizeDownloads }, set: { model.settings.prioritizeDownloads = $0 })) {
            Label("Prioritize Downloads", systemImage: "arrow.down.to.line")
        }
        .help("While something downloads, cap uploads at \(model.settings.prioritizedUploadKBps) KB/s (⌥⌘D)")
    }

    private var inspectorButton: some View {
        Button { model.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
            .help("Show or hide the inspector")
    }

    private var miniWindowButton: some View {
        Button { model.switchToMiniWindow() } label: { Label("Mini Window", systemImage: "pip.enter") }
            .help("Switch to a small window with the active torrents (⇧⌘M)")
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
        .help(text)
    }
}

struct PortConflictBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    let conflict: PortConflict

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill")
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(conflict.message)
                    Spacer()
                    actions
                }
                HStack {
                    Text("Port \(String(conflict.port)) is in use").lineLimit(2)
                    Spacer()
                    Menu("Resolve…") { actions }.fixedSize()
                }
            }
        }
        .padding(8)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 40, maxHeight: 40)
        .clipped()
        .foregroundStyle(.white)
        .background(Color.red.opacity(0.85))
        .help(conflict.message)
    }

    @ViewBuilder
    private var actions: some View {
        Button("Retry") { model.retryListening() }
        Button("Choose Another Port…") {
            UserDefaults.standard.set("network", forKey: "settingsTab")
            openSettings()
        }
    }
}

struct StatusBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let down = Fmt.speedAlways(model.totalDownloadRate)
        let up = Fmt.speedAlways(model.totalUploadRate)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                rates(down, up, totals: true)
                limits
                Spacer()
                count
                port
                Text(model.settings.identity.userAgent)
                    .foregroundStyle(.secondary)
                    .help("Client identity sent to trackers and peers")
            }
            HStack(spacing: 12) {
                rates(down, up)
                limits.labelStyle(.iconOnly)
                Spacer()
                count
                port
            }
            HStack(spacing: 8) {
                rates(down, up)
                limits.labelStyle(.iconOnly)
                Spacer(minLength: 0)
                port
            }
            HStack(spacing: 8) {
                rates(down, up)
                limits.labelStyle(.iconOnly)
                Spacer(minLength: 0)
                port.labelStyle(.iconOnly)
            }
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

    @ViewBuilder
    private func rates(_ down: String, _ up: String, totals: Bool = false) -> some View {
        HStack(spacing: 6) {
            Label(down, systemImage: "arrow.down")
                .foregroundStyle(.blue)
                .frame(width: totals ? 92 : nil, alignment: .leading)
            if totals {
                Text(Fmt.bytes(model.sessionCounters.downloadedPayload)).foregroundStyle(.secondary)
                    .frame(minWidth: 56, alignment: .leading)
            }
        }
        .help("Download speed · downloaded this session")
        HStack(spacing: 6) {
            Label(up, systemImage: "arrow.up")
                .foregroundStyle(.green)
                .frame(width: totals ? 92 : nil, alignment: .leading)
            if totals {
                Text(Fmt.bytes(model.sessionCounters.uploadedPayload)).foregroundStyle(.secondary)
                    .frame(minWidth: 56, alignment: .leading)
            }
        }
        .help("Upload speed · uploaded this session")
    }

    private var count: some View {
        Text("\(model.torrents.count) torrents · DHT \(model.dhtNodes) nodes")
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var limits: some View {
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
    }

    private var port: some View {
        let headline = model.connectivity.headline
        let description = "Port \(model.settings.peerPort): \(headline.text)"
        return Button {
            UserDefaults.standard.set("network", forKey: "settingsTab")
            openSettings()
        } label: {
            Label {
                Text(verbatim: description)
            } icon: {
                if model.connectivity.isChecking {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle().fill(color(headline.level)).frame(width: 8, height: 8)
                        .padding(4).contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(.plain)
        .help("\(description) · Open connectivity diagnostics")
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
