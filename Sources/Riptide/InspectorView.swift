import SwiftUI
import TorrentKit

struct InspectorView: View {
    @Environment(AppModel.self) private var model
    var stacked = false

    var body: some View {
        VStack(spacing: 0) {
            if stacked {
                HStack {
                    if model.selection.count == 1 {
                        ViewThatFits(in: .horizontal) {
                            tabs.pickerStyle(.segmented)
                            tabs.pickerStyle(.menu)
                        }
                    } else {
                        Text("Inspector").font(.headline)
                    }
                    Spacer(minLength: 0)
                    Button { model.showInspector = false } label: {
                        Label("Close Inspector", systemImage: "xmark.circle.fill")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                .padding(8)
                Divider()
            } else if model.selection.count == 1 {
                tabs.pickerStyle(.segmented).padding(8)
                Divider()
            }
            if model.selection.count == 1, let id = model.selection.first, let t = model.status(id) {
                Group {
                    switch model.inspectorTab {
                    case .general: GeneralTab(t: t)
                    case .files: FilesTab(id: id, files: model.details?.id == id ? model.details?.files ?? [] : [])
                    case .trackers: TrackersTab(trackers: model.details?.id == id ? model.details?.trackers ?? [] : [])
                    case .peers: PeersTab(id: id, peers: model.details?.id == id ? model.details?.peers ?? [] : [])
                    case .map: SwarmMapView(source: model, focus: id)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            } else if model.selection.count > 1 {
                ContentUnavailableView {
                    Label("\(model.selection.count) Torrents Selected", systemImage: "square.stack")
                } actions: {
                    Button("Edit Speed Limits…") { model.editingSpeedLimits = SpeedLimitSelection(ids: model.selection) }
                }
            } else {
                ContentUnavailableView("No Selection", systemImage: "info.circle")
            }
        }
    }

    private var tabs: some View {
        @Bindable var model = model
        return Picker("Inspector", selection: $model.inspectorTab) {
            ForEach(AppModel.InspectorTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden()
    }
}

private struct GeneralTab: View {
    @Environment(AppModel.self) private var model
    let t: TorrentStatus

    var body: some View {
        let meta = model.library.torrents[t.id] ?? TorrentMeta()
        Form {
            Section {
                LabeledContent("Name") { Text(t.name).textSelection(.enabled) }
                LabeledContent("Status", value: t.error.isEmpty ? t.activity.label : "Error: \(t.error)")
                LabeledContent("Progress", value: "\(Fmt.percent(t.progress)) of \(Fmt.bytes(t.totalWanted))")
                LabeledContent("Location") { Text(t.savePath).textSelection(.enabled).lineLimit(2).truncationMode(.middle) }
                LabeledContent("Type", value: t.isPrivate ? "Private (tracker only, no DHT or peer exchange)" : "Public")
                LabeledContent("Info hash") { Text(t.id).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
            }
            Section("Transfer") {
                LabeledContent("Downloaded", value: Fmt.bytes(t.downloaded))
                LabeledContent("Uploaded", value: Fmt.bytes(t.uploaded))
                LabeledContent("Ratio", value: Fmt.ratio(t.ratio))
                LabeledContent("Speed", value: "↓ \(Fmt.speedAlways(t.downloadRate))  ↑ \(Fmt.speedAlways(t.uploadRate))")
                LabeledContent("Peers", value: "\(t.connectedPeers) connected (\(t.connectedSeeds) seeds) · swarm \(t.scrapeComplete < 0 ? "?" : "\(t.scrapeComplete)") seeds / \(t.scrapeIncomplete < 0 ? "?" : "\(t.scrapeIncomplete)") peers")
                LabeledContent("Seeding time", value: Fmt.duration(t.seedingSeconds))
                SeedGoalInspectorRow(torrent: t)
                // Private tracker URLs carry the passkey: never show it in full.
                LabeledContent("Tracker", value: t.currentTracker.isEmpty ? "–" : TrackerURL.masked(t.currentTracker))
                LabeledContent("Queue", value: t.queuePosition >= 0
                    ? "#\(t.queuePosition + 1) in the download queue"
                    : (t.remaining == 0 ? "Not queued (finished torrents always seed unless the seed queue is on)" : "Not queued"))
                LabeledContent("Added", value: t.addedDate.formatted())
                if let done = t.completedDate { LabeledContent("Completed", value: done.formatted()) }
                if t.isSeedMode { Text("Seeding without a prior hash check; pieces are verified as peers request them.").font(.caption).foregroundStyle(.secondary) }
            }
            InspectorSpeedLimits(id: t.id)
            Section("Options") {
                Picker("Group", selection: Binding(
                    get: { meta.groupID }, set: { model.assign([t.id], to: $0) })) {
                    Text("No Group").tag(UUID?.none)
                    ForEach(model.library.groups) { Text($0.name).tag(UUID?.some($0.id)) }
                }
                Picker("Stop seeding at ratio", selection: Binding(
                    get: { meta.ratioMode }, set: { model.setSeedLimits(t.id, ratioMode: $0, ratio: meta.ratioLimit) })) {
                    Text("Global setting").tag(SeedLimitMode.global)
                    Text("Custom").tag(SeedLimitMode.custom)
                    Text("Never").tag(SeedLimitMode.unlimited)
                }
                if meta.ratioMode == .custom {
                    TextField("Ratio", value: Binding(
                        get: { meta.ratioLimit }, set: { model.setSeedLimits(t.id, ratioMode: .custom, ratio: $0) }),
                              format: .number.precision(.fractionLength(2)))
                }
                Toggle("Download in order", isOn: Binding(get: { t.isSequential }, set: { model.setSequential([t.id], $0) }))
                Toggle("Public torrent: stop when finished, don't seed", isOn: Binding(
                    get: { meta.noSeeding }, set: { model.setNoSeeding([t.id], $0) }))
                Toggle(isOn: Binding(get: { meta.priorityUpload }, set: { model.setPriorityUpload([t.id], $0) })) {
                    Text("Priority upload")
                    Text("While this torrent uploads, the others share \(model.settings.priorityUploadOthersKBps) KB/s. For copying to another computer.")
                }
                if meta.noSeeding && t.isPrivate {
                    Label("This torrent is private: its tracker probably expects you to seed it.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct FilesTab: View {
    @Environment(AppModel.self) private var model
    let id: String
    let files: [TorrentFile]

    var body: some View {
        if files.isEmpty {
            ContentUnavailableView("No File List Yet", systemImage: "doc", description: Text("Waiting for metadata…"))
        } else {
            Table(files) {
                TableColumn("File") { f in Text(f.path).lineLimit(1).truncationMode(.head).help(f.path) }
                TableColumn("Size") { Text(Fmt.bytes($0.size)).monospacedDigit() }.width(70)
                TableColumn("Done") { Text(Fmt.percent($0.progress)).monospacedDigit() }.width(55)
                TableColumn("Priority") { f in
                    Picker("", selection: Binding(get: { f.priority }, set: { model.setFilePriority(id, file: f.index, priority: $0) })) {
                        Text("Skip").tag(0)
                        Text("Low").tag(1)
                        Text("Normal").tag(4)
                        Text("High").tag(7)
                    }
                    .labelsHidden()
                }
                .width(85)
            }
        }
    }
}

private struct TrackersTab: View {
    let trackers: [TrackerInfo]
    var body: some View {
        List(trackers) { t in
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(color(t.status)).frame(width: 8, height: 8)
                    // The host first: mirrors of one tracker differ only there.
                    Text(t.host).bold().lineLimit(1)
                    Spacer(minLength: 4)
                    Text(label(t.status)).font(.caption).foregroundStyle(.secondary)
                }
                .help(TrackerURL.masked(t.url))
                Text("Tier \(t.tier + 1)" + (t.seeds >= 0 ? " · \(t.seeds) seeds, \(t.peers) peers, \(t.downloaded) downloads" : ""))
                    .font(.caption).foregroundStyle(.secondary)
                if !t.message.isEmpty {
                    Text(t.message).font(.caption).foregroundStyle(.red)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(t.endpoints, id: \.localAddress) { e in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: symbol(e.status)).foregroundStyle(color(e.status)).font(.caption2)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("from \(e.localAddress)").font(.system(.caption2, design: .monospaced))
                                .lineLimit(1).truncationMode(.middle)
                            Text(endpointText(e)).font(.caption2)
                                .foregroundStyle(e.status == .error ? Color.red : Color.secondary)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .help(e.message)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func endpointText(_ e: TrackerInfo.Endpoint) -> String {
        switch e.status {
        case .skipped: return e.localAddress.contains(":") ? "skipped: tracker has no IPv6 address" : "skipped: tracker not reachable from here"
        case .working: return "announced"
        case .updating: return "announcing…"
        case .error: return e.message.isEmpty ? "failed" : e.message
        case .notContacted: return "waiting (one tracker per tier; used if the others fail)"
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

    private func symbol(_ s: TrackerInfo.Status) -> String {
        switch s {
        case .working: "checkmark.circle.fill"
        case .updating: "arrow.triangle.2.circlepath"
        case .error: "xmark.circle.fill"
        case .skipped: "minus.circle"
        case .notContacted: "circle"
        }
    }

    private func color(_ s: TrackerInfo.Status) -> Color {
        switch s {
        case .working: .green
        case .updating: .blue
        case .error: .red
        case .notContacted, .skipped: .gray
        }
    }
}

private struct PeersTab: View {
    @Environment(AppModel.self) private var model
    let id: String
    let peers: [PeerInfo]
    @State private var selection = Set<PeerInfo.ID>()

    var body: some View {
        VStack(spacing: 0) {
            table
            Divider()
            HStack {
                Text("\(peers.count) connected").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Add Peer…") { model.addPeerTargets = [id] }
                    .help("Connect to a computer by address, e.g. another computer on your network")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }

    private var table: some View {
        let blocklist = model.features.blocklist
        return Table(peers, selection: $selection) {
            TableColumn("Address") { p in
                Text(address(p)).lineLimit(1).truncationMode(.middle)
            }
            // Empty until the country database is enabled (Settings ▸ Blocklist); lookups are cached per IP.
            TableColumn("Country") { p in
                if let code = blocklist.country(for: p.ip) {
                    Text("\(CountryDatabase.flag(code)) \(code)")
                        .help("\(Locale.current.localizedString(forRegionCode: code) ?? code) — \(CountryDatabase.attribution)")
                }
            }
            .width(52)
            TableColumn("Client") { Text($0.client).lineLimit(1) }
            TableColumn("Flags") { p in
                Text([p.isIncoming ? "in" : "out", p.isUTP ? "µTP" : "TCP", p.isEncrypted ? "enc" : nil, p.isSeed ? "seed" : nil]
                    .compactMap { $0 }.joined(separator: " "))
            }
            .width(90)
            TableColumn("Done") { Text(Fmt.percent($0.progress)).monospacedDigit() }.width(50)
            TableColumn("↓") { Text(Fmt.speed($0.downloadRate)).monospacedDigit() }.width(65)
            TableColumn("↑") { Text(Fmt.speed($0.uploadRate)).monospacedDigit() }.width(65)
        }
        .contextMenu(forSelectionType: PeerInfo.ID.self) { ids in
            let chosen = peers.filter { ids.contains($0.id) }
            if !chosen.isEmpty {
                Button(chosen.count == 1 ? "Copy Address" : "Copy \(chosen.count) Addresses") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(chosen.map(address).joined(separator: "\n"), forType: .string)
                }
                Divider()
                Button(chosen.count == 1 ? "Ban Peer" : "Ban \(chosen.count) Peers") {
                    let name = model.selection.first.flatMap { model.status($0)?.name }
                    blocklist.ban(chosen, torrentName: name)
                }
            }
        }
    }

    private func address(_ p: PeerInfo) -> String { (p.ip.contains(":") ? "[\(p.ip)]" : p.ip) + ":\(String(p.port))" }
}
