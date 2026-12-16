import SwiftUI
import TorrentKit
import UniformTypeIdentifiers

struct PadContentView: View {
    @Environment(PadModel.self) private var model
    @State private var importing = false
    @State private var askingMagnet = false
    @State private var magnetText = ""
    @State private var showingSettings = false

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            TorrentList()
                .navigationTitle("Riptide")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showingSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        Button { model.showingMap.toggle() } label: {
                            Label("Swarm Map", systemImage: "point.3.filled.connected.trianglepath.dotted")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button { importing = true } label: { Label("Open .torrent File…", systemImage: "doc") }
                            Button {
                                magnetText = UIPasteboard.general.string?.hasPrefix("magnet:") == true ? UIPasteboard.general.string ?? "" : ""
                                askingMagnet = true
                            } label: { Label("Add Magnet Link…", systemImage: "link") }
                        } label: { Label("Add", systemImage: "plus") }
                    }
                }
                .safeAreaInset(edge: .bottom) { StatusStrip() }
        } detail: {
            if model.showingMap {
                SwarmMapView(source: model)
                    .navigationTitle("Swarm Map")
                    .navigationBarTitleDisplayMode(.inline)
            } else if let id = model.selection, model.status(id) != nil {
                TorrentDetail(id: id)
            } else {
                ContentUnavailableView("No Torrent Selected", systemImage: "arrow.down.circle",
                                       description: Text("Add a .torrent file or magnet link, or send one from Riptide on your Mac."))
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { urls.forEach(model.open) }
        }
        .alert("Add Magnet Link", isPresented: $askingMagnet) {
            TextField("magnet:?xt=urn:btih:…", text: $magnetText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Add") {
                let link = magnetText.trimmingCharacters(in: .whitespacesAndNewlines)
                if link.hasPrefix("magnet:") { model.queueAdd([model.magnetEntry(link)]) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .overlay(alignment: .top) {
            if let toast = model.toast {
                Label(toast, systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: model.toast)
        .sheet(item: $model.pendingAdd) { PadAddSheet(pending: $0) }
        .sheet(isPresented: $showingSettings) { PadSettings() }
        .alert("Riptide", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") {}
        } message: { Text(model.errorMessage ?? "") }
    }
}

// MARK: - List

private struct TorrentList: View {
    @Environment(PadModel.self) private var model
    @State private var confirmRemove: String?

    var body: some View {
        @Bindable var model = model
        let visible = model.visible
        List(selection: Binding(get: { model.selection }, set: { model.selection = $0; if $0 != nil { model.showingMap = false } })) {
            Picker("Show", selection: $model.filter) {
                ForEach(PadModel.Filter.allCases) { Text($0.shortTitle).accessibilityLabel($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .listRowSeparator(.hidden)
            if visible.isEmpty {
                Text(model.torrents.isEmpty ? "No torrents yet." : SearchQuery(model.searchText).isEmpty
                     ? "Nothing here." : "No matches in this view.")
                    .foregroundStyle(.secondary)
            }
            ForEach(visible) { t in
                TorrentRowView(t: t)
                    .tag(t.id)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { confirmRemove = t.id } label: { Label("Remove", systemImage: "trash") }
                        if t.isPaused {
                            Button { model.resume(t.id) } label: { Label("Resume", systemImage: "play.fill") }.tint(.green)
                        } else {
                            Button { model.pause(t.id) } label: { Label("Pause", systemImage: "pause.fill") }.tint(.orange)
                        }
                    }
                    .contextMenu {
                        if t.isPaused { Button("Resume", systemImage: "play.fill") { model.resume(t.id) } }
                        else { Button("Pause", systemImage: "pause.fill") { model.pause(t.id) } }
                        if let magnet = model.magnet(t.id) {
                            Button("Copy Magnet Link", systemImage: "link") { UIPasteboard.general.string = magnet }
                        }
                        SendToMenu(ids: [t.id])
                        Button("Remove…", systemImage: "trash", role: .destructive) { confirmRemove = t.id }
                    }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $model.searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Filter torrents")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .confirmationDialog("Remove this torrent?", isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }),
                            titleVisibility: .visible) {
            if let id = confirmRemove {
                Button("Remove", role: .destructive) { model.remove(id, deleteData: false) }
                Button("Remove and Delete Data", role: .destructive) { model.remove(id, deleteData: true) }
            }
        } message: {
            Text("“Remove” keeps the downloaded files in Files ▸ On My \(ThisDevice.model) ▸ Riptide.")
        }
    }
}

struct TorrentRowView: View {
    let t: TorrentStatus
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(Fmt.wrappable(t.name)).font(.body.weight(.medium)).lineLimit(2)
            PadProgressBar(value: t.progress, tint: activityColor(t.activity))
            HStack(spacing: 10) {
                Text(t.activity.label).foregroundStyle(activityColor(t.activity))
                Text(Fmt.percent(t.progress))
                if t.downloadRate > 0 { Text("↓ \(Fmt.speedAlways(t.downloadRate))") }
                if t.uploadRate > 0 { Text("↑ \(Fmt.speedAlways(t.uploadRate))") }
                if let eta = t.eta { Text(Fmt.eta(eta)) }
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        .padding(.vertical, 4)
    }
}

func activityColor(_ a: TorrentActivity) -> Color {
    switch a {
    case .downloading, .downloadingMetadata: .blue
    case .seeding: .green
    case .paused, .queued: .gray
    case .checking, .moving: .orange
    case .error: .red
    }
}

struct PadProgressBar: View {
    let value: Double
    let tint: Color
    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.secondary.opacity(0.18))
            Capsule().fill(tint).scaleEffect(x: max(0.0001, min(value, 1)), y: 1, anchor: .leading)
        }
        .frame(height: 6)
    }
}

private struct StatusStrip: View {
    @Environment(PadModel.self) private var model
    var body: some View {
        HStack {
            Label(Fmt.speedAlways(model.totalDownloadRate), systemImage: "arrow.down").foregroundStyle(.blue)
            Label(Fmt.speedAlways(model.totalUploadRate), systemImage: "arrow.up").foregroundStyle(.green)
            Spacer()
            if model.waitingForWiFi {
                Label("Waiting for Wi-Fi", systemImage: "wifi.slash").foregroundStyle(.orange)
            }
            if model.keepAwake && model.torrents.contains(where: { $0.activity == .downloading }) {
                Image(systemName: "sun.max").foregroundStyle(.orange).help("Keeping the screen awake while downloading")
            }
        }
        .font(.caption.monospacedDigit())
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.bar)
    }
}

// MARK: - Detail

private struct TorrentDetail: View {
    @Environment(PadModel.self) private var model
    let id: String

    var body: some View {
        @Bindable var model = model
        if let t = model.status(id) {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(Fmt.wrappable(t.name)).font(.title3.weight(.semibold)).lineLimit(3)
                    PadProgressBar(value: t.progress, tint: activityColor(t.activity))
                    DetailStats(t: t)
                    if !t.error.isEmpty { Text(t.error).font(.callout).foregroundStyle(.red) }
                    Picker("", selection: $model.detailTab) {
                        ForEach(PadModel.DetailTab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                .padding()
                Divider()
                Group {
                    switch model.detailTab {
                    case .files: FilesPane(id: id, files: model.details?.id == id ? model.details?.files ?? [] : [])
                    case .peers: PeersPane(peers: model.details?.id == id ? model.details?.peers ?? [] : [])
                    case .trackers: TrackersPane(trackers: model.details?.id == id ? model.details?.trackers ?? [] : [])
                    case .map: SwarmMapView(source: model, focus: id)
                    case .info: InfoPane(t: t)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if t.isPaused {
                        Button { model.resume(id) } label: { Label("Resume", systemImage: "play.fill") }
                    } else {
                        Button { model.pause(id) } label: { Label("Pause", systemImage: "pause.fill") }
                    }
                    SendToMenu(ids: [id])
                    Button {
                        // Opens the Files app at the torrent's folder.
                        if let url = URL(string: "shareddocuments://" + t.savePath) { UIApplication.shared.open(url) }
                    } label: { Label("Show in Files", systemImage: "folder") }
                }
            }
        }
    }
}

/// Progress, state, ETA and speeds: one row when it fits (iPad), else two (iPhone) instead of wrapping each item.
private struct DetailStats: View {
    let t: TorrentStatus

    var body: some View {
        let summary = Text("\(Fmt.percent(t.progress)) of \(Fmt.bytes(t.totalWanted))")
        let state = Text(t.activity.label).foregroundStyle(activityColor(t.activity))
        let eta = t.eta.map { Text("ETA \(Fmt.eta($0))") }
        let rates = HStack(spacing: 12) {
            Text("↓ \(Fmt.speedAlways(t.downloadRate))").foregroundStyle(.blue)
            Text("↑ \(Fmt.speedAlways(t.uploadRate))").foregroundStyle(.green)
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                summary
                state
                eta
                Spacer(minLength: 16)
                rates
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 16) {
                    summary
                    state
                    Spacer(minLength: 0)
                }
                HStack(spacing: 16) {
                    eta
                    Spacer(minLength: 0)
                    rates
                }
            }
        }
        .lineLimit(1)
        .font(.callout.monospacedDigit())
    }
}

private struct FilesPane: View {
    @Environment(PadModel.self) private var model
    let id: String
    let files: [TorrentFile]
    var body: some View {
        if files.isEmpty {
            ContentUnavailableView("No File List Yet", systemImage: "doc", description: Text("Waiting for metadata…"))
        } else {
            List(files) { f in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(Fmt.wrappable((f.path as NSString).lastPathComponent)).lineLimit(2)
                        Text("\(Fmt.bytes(f.size)) · \(Fmt.percent(f.progress))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Spacer()
                    Picker("", selection: Binding(get: { f.priority }, set: { model.setFilePriority(id, file: f.index, priority: $0) })) {
                        Text("Skip").tag(0)
                        Text("Low").tag(1)
                        Text("Normal").tag(4)
                        Text("High").tag(7)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .listStyle(.plain)
        }
    }
}

private struct PeersPane: View {
    let peers: [PeerInfo]
    var body: some View {
        if peers.isEmpty {
            ContentUnavailableView("No Peers Connected", systemImage: "person.2", description: Text("Peers appear as they connect."))
        } else {
            List(peers.sorted { $0.downloadRate + $0.uploadRate > $1.downloadRate + $1.uploadRate }) { p in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(p.client.isEmpty ? p.ip : p.client).lineLimit(1)
                        Text("\(p.ip) · \(p.isUTP ? "µTP" : "TCP")\(p.isSeed ? " · seed" : "") · has \(Fmt.percent(p.progress))")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        if p.downloadRate > 0 { Text("↓ \(Fmt.speedAlways(p.downloadRate))").foregroundStyle(.blue) }
                        if p.uploadRate > 0 { Text("↑ \(Fmt.speedAlways(p.uploadRate))").foregroundStyle(.green) }
                    }
                    .font(.caption.monospacedDigit())
                }
            }
            .listStyle(.plain)
        }
    }
}

private struct TrackersPane: View {
    let trackers: [TrackerInfo]
    var body: some View {
        if trackers.isEmpty {
            ContentUnavailableView("No Trackers", systemImage: "antenna.radiowaves.left.and.right")
        } else {
            List(trackers) { t in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(t.host).bold()
                        Spacer()
                        Text(label(t.status)).font(.caption).foregroundStyle(.secondary)
                    }
                    if t.seeds >= 0 { Text("\(t.seeds) seeds, \(t.peers) peers").font(.caption).foregroundStyle(.secondary) }
                    if !t.message.isEmpty { Text(t.message).font(.caption).foregroundStyle(.red) }
                }
            }
            .listStyle(.plain)
        }
    }
    private func label(_ s: TrackerInfo.Status) -> String {
        switch s {
        case .notContacted: "Standby"
        case .working: "Working"
        case .updating: "Announcing…"
        case .error: "Error"
        case .skipped: "Skipped"
        }
    }
}

private struct InfoPane: View {
    let t: TorrentStatus
    var body: some View {
        Form {
            LabeledContent("Downloaded", value: Fmt.bytes(t.downloaded))
            LabeledContent("Uploaded", value: Fmt.bytes(t.uploaded))
            LabeledContent("Ratio", value: Fmt.ratio(t.ratio))
            LabeledContent("Peers", value: "\(t.connectedPeers) connected (\(t.connectedSeeds) seeds)")
            LabeledContent("Type", value: t.isPrivate ? "Private" : "Public")
            LabeledContent("Added", value: t.addedDate.formatted())
            if let done = t.completedDate { LabeledContent("Completed", value: done.formatted()) }
            LabeledContent("Saved in") { Text((t.savePath as NSString).lastPathComponent).textSelection(.enabled) }
            LabeledContent("Info hash") { Text(t.id).font(.caption.monospaced()).textSelection(.enabled) }
        }
    }
}

// MARK: - Add

private struct PadAddSheet: View {
    @Environment(PadModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let pending: PadPendingAdd
    @State private var start = true
    @State private var pickingFolder = false
    /// nil: this iPad; else a Mac to send these to instead.
    @State private var target: String?
    @State private var skipped: [UUID: Set<Int>] = [:]

    var body: some View {
        NavigationStack {
            Form {
                if let note = pending.note {
                    Label(note, systemImage: "laptopcomputer.and.arrow.down").foregroundStyle(.secondary)
                }
                ForEach(pending.entries) { e in
                    Section(e.name) {
                        if let size = e.size { LabeledContent("Size", value: Fmt.bytes(size)) }
                        if e.files.count > 1 {
                            ForEach(e.files, id: \.index) { f in
                                Toggle(isOn: Binding(
                                    get: { !(skipped[e.id]?.contains(f.index) ?? false) },
                                    set: { on in
                                        var set = skipped[e.id] ?? []
                                        if on { set.remove(f.index) } else { set.insert(f.index) }
                                        skipped[e.id] = set
                                    })) {
                                    VStack(alignment: .leading) {
                                        Text((f.path as NSString).lastPathComponent).lineLimit(2)
                                        Text(Fmt.bytes(f.size)).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                if !model.sharing.devices.isEmpty {
                    Section {
                        Picker("Download on", selection: $target) {
                            Label("This \(ThisDevice.model)", systemImage: ThisDevice.symbol).tag(String?.none)
                            ForEach(model.sharing.devices) { d in Label(d.name, systemImage: "laptopcomputer").tag(String?.some(d.id)) }
                        }
                    } footer: {
                        if let target { Text("\(target) shows its own Add sheet to choose the folder and files.") }
                    }
                }
                Section {
                    Toggle("Start downloading", isOn: $start)
                    LabeledContent("Saves to") {
                        HStack {
                            Text(model.downloadLocationName).foregroundStyle(.secondary)
                            Button("Change…") { pickingFolder = true }
                        }
                    }
                }
            }
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { model.chooseDownloadFolder(url) }
            }
            .navigationTitle(pending.entries.count == 1 ? "Add Torrent" : "Add \(pending.entries.count) Torrents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(target.map { "Send to \($0)" } ?? "Add") {
                        if let target, let device = model.sharing.devices.first(where: { $0.id == target }) {
                            var files: [(name: String, url: URL)] = []
                            var magnets: [String] = []
                            for e in pending.entries {
                                switch e.source {
                                case .file(let url): files.append((e.name, url))
                                case .magnet(let link): magnets.append(link)
                                }
                            }
                            model.sharing.send(files: files, magnets: magnets, to: device)
                        } else {
                            model.add(pending, start: start, skipped: skipped)
                        }
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Settings

private struct PadSettings: View {
    @Environment(PadModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var pickingFolder = false
    @AppStorage(DownloadContinuation.enabledKey) private var backgroundDownloads = true
    @AppStorage(LiveDownloadActivity.enabledKey) private var liveActivity = true

    var body: some View {
        @Bindable var model = model
        @Bindable var sharing = model.sharing
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Download to", value: model.downloadLocationName)
                    Button("Choose Folder…") { pickingFolder = true }
                    if model.customFolder != nil { Button("Use Riptide's Folder") { model.useAppFolder() } }
                    Toggle("Keep downloading in the background", isOn: $backgroundDownloads)
                    Toggle("Show downloads on the Lock Screen", isOn: $liveActivity)
                        .onChange(of: liveActivity) { _, on in model.liveActivity.setEnabled(on) }
                    Toggle("Keep the screen awake while downloading", isOn: $model.keepAwake)
                } header: {
                    Text("Downloads")
                } footer: {
                    Text("Any folder in Files works, including external drives; torrents already added stay where they are. When you start a download, \(ThisDevice.system) lets it continue after you leave Riptide and shows its progress; it may still stop it early. Without that, the Lock Screen shows Riptide's own card with progress, speed and time left (and when downloads paused). Seeding only runs while Riptide is open.")
                }
                Section("Speed") {
                    Toggle("Limit download speed", isOn: $model.settings.downloadLimitEnabled)
                    if model.settings.downloadLimitEnabled {
                        Stepper("\(model.settings.downloadLimitKBps) KB/s", value: $model.settings.downloadLimitKBps, in: 50...100_000, step: 250)
                    }
                    Toggle("Limit upload speed", isOn: $model.settings.uploadLimitEnabled)
                    if model.settings.uploadLimitEnabled {
                        Stepper("\(model.settings.uploadLimitKBps) KB/s", value: $model.settings.uploadLimitKBps, in: 10...100_000, step: 100)
                    }
                }
                Section {
                    Toggle("Use cellular data", isOn: $model.settings.allowCellular)
                    LabeledContent("Peer port") {
                        TextField("Port", value: $model.settings.peerPort, format: .number.grouping(.never))
                            .keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 100)
                    }
                    Toggle("DHT", isOn: $model.settings.dhtEnabled)
                    Toggle("µTP", isOn: $model.settings.utpEnabled)
                    Picker("Client identity", selection: Binding(
                        get: { model.settings.identity.presetID },
                        set: { id in if let p = ClientIdentity.preset(id: id) { model.settings.identity = p.identity } })) {
                        ForEach(ClientIdentity.presets) { Text($0.title).tag($0.id) }
                    }
                    Toggle("Show as Riptide to devices on your network", isOn: $model.settings.riptideOnLAN)
                } header: {
                    Text("Network")
                } footer: {
                    Text("With cellular data off, Riptide only transfers over Wi-Fi (or a wired adapter) and waits while there's none.")
                }
                Section {
                    Toggle("Receive torrents from your Mac", isOn: $sharing.receiveEnabled)
                    LabeledContent("Name") {
                        TextField(ThisDevice.model, text: $sharing.deviceName).multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Status", value: sharing.status)
                } header: {
                    Text("Send to \(ThisDevice.model)")
                } footer: {
                    Text("On the Mac, right-click torrents ▸ Send to, or use the toolbar's Send button.")
                }
                Section {
                    LabeledContent("libtorrent", value: TorrentSession.libtorrentVersion)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { model.chooseDownloadFolder(url) }
            }
        }
    }
}

/// "Send to ▸ Mac": the other devices running Riptide on this network.
struct SendToMenu: View {
    @Environment(PadModel.self) private var model
    let ids: [String]
    var body: some View {
        let sharing = model.sharing
        Menu {
            if sharing.devices.isEmpty {
                Text("No Mac running Riptide found")
            } else {
                ForEach(sharing.devices) { d in
                    Button(d.name, systemImage: "laptopcomputer") { sharing.send(ids, to: d) }
                }
            }
        } label: {
            if sharing.sending != nil { ProgressView() } else { Label("Send to", systemImage: "laptopcomputer.and.arrow.down") }
        }
        .disabled(sharing.sending != nil)
    }
}
