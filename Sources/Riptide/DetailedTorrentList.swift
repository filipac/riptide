import AppKit
import SwiftUI
import TorrentKit

enum ListMode: String, CaseIterable {
    case compact, detailed, grid
}

/// Sort choices for the detailed list (it has no column headers). Shares `model.sortOrder` with the table.
enum SortKey: String, CaseIterable, Identifiable {
    // Every sortable column of the compact table, so a column click can be remembered too.
    case added, name, size, progress, status, upload, download, ratio, uploaded, seeds, peers, eta, group, queue, completed
    case sessionDownloaded, sessionUploaded
    var id: String { rawValue }

    /// Keys offered in the Sort menu (detailed and grid modes).
    static let menuCases: [SortKey] = [.added, .completed, .name, .size, .progress, .status, .upload, .download, .ratio, .uploaded,
                                       .sessionDownloaded, .sessionUploaded, .seeds]

    var label: String {
        switch self {
        case .added: "Date Added"
        case .name: "Name"
        case .size: "Size"
        case .progress: "Progress"
        case .status: "Status"
        case .upload: "Upload Speed"
        case .download: "Download Speed"
        case .ratio: "Ratio"
        case .uploaded: "Uploaded"
        case .seeds: "Seeds"
        case .peers: "Peers"
        case .eta: "ETA"
        case .group: "Group"
        case .queue: "Queue Position"
        case .completed: "Date Completed"
        case .sessionDownloaded: "Downloaded This Session"
        case .sessionUploaded: "Uploaded This Session"
        }
    }

    func comparator(_ order: SortOrder) -> KeyPathComparator<TorrentRow> {
        switch self {
        case .added: KeyPathComparator(\TorrentRow.added, order: order)
        case .name: KeyPathComparator(\TorrentRow.name, order: order)
        case .size: KeyPathComparator(\TorrentRow.size, order: order)
        case .progress: KeyPathComparator(\TorrentRow.progress, order: order)
        case .status: KeyPathComparator(\TorrentRow.statusText, order: order)
        case .upload: KeyPathComparator(\TorrentRow.uploadRate, order: order)
        case .download: KeyPathComparator(\TorrentRow.downloadRate, order: order)
        case .ratio: KeyPathComparator(\TorrentRow.ratio, order: order)
        case .uploaded: KeyPathComparator(\TorrentRow.uploaded, order: order)
        case .seeds: KeyPathComparator(\TorrentRow.seeds, order: order)
        case .peers: KeyPathComparator(\TorrentRow.peers, order: order)
        case .eta: KeyPathComparator(\TorrentRow.eta, order: order)
        case .group: KeyPathComparator(\TorrentRow.groupName, order: order)
        case .queue: KeyPathComparator(\TorrentRow.queuePosition, order: order)
        case .completed: KeyPathComparator(\TorrentRow.completed, order: order)
        case .sessionDownloaded: KeyPathComparator(\TorrentRow.sessionDownloaded, order: order)
        case .sessionUploaded: KeyPathComparator(\TorrentRow.sessionUploaded, order: order)
        }
    }

    /// First-click direction: biggest/fastest/newest first for numbers and dates; A→Z for text,
    /// soonest ETA and queue position 1 first.
    var defaultOrder: SortOrder {
        switch self {
        case .name, .status, .group, .eta, .queue: .forward
        default: .reverse
        }
    }

    var natural: KeyPathComparator<TorrentRow> { comparator(defaultOrder) }

    // MARK: Persistence (UserDefaults "sortKey" / "sortAscending")

    static let defaultOrder = [SortKey.added.comparator(.reverse)]

    static func loadOrder() -> [KeyPathComparator<TorrentRow>] {
        let d = UserDefaults.standard
        guard let raw = d.string(forKey: "sortKey"), let key = SortKey(rawValue: raw) else { return defaultOrder }
        return [key.comparator(d.bool(forKey: "sortAscending") ? .forward : .reverse)]
    }

    static func save(_ order: [KeyPathComparator<TorrentRow>]) {
        guard let first = order.first, let key = matching(first) else { return }
        UserDefaults.standard.set(key.rawValue, forKey: "sortKey")
        UserDefaults.standard.set(first.order == .forward, forKey: "sortAscending")
    }

    /// The key a comparator sorts by, if it is one of ours.
    static func matching(_ c: KeyPathComparator<TorrentRow>?) -> SortKey? {
        guard let c else { return nil }
        return allCases.first { $0.comparator(c.order).keyPath == c.keyPath }
    }
}

/// One torrent per row with room for the details the compact table hides.
struct DetailedTorrentList: View {
    @Environment(AppModel.self) private var model
    @Binding var confirmRemove: (ids: Set<String>, deleteData: Bool)?

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selection) {
            ForEach(model.rows) { row in
                DetailedTorrentRow(row: row)
                    .tag(row.id)
                    .draggable(row.id)
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: String.self) { ids in
            TorrentContextMenu(ids: ids, confirmRemove: $confirmRemove)
        } primaryAction: { ids in
            // Double-click / Return opens the inspector; Show in Finder is in the context menu.
            model.openInspector(for: ids)
        }
        .onDeleteCommand { confirmRemove = (model.selection, false) }
    }
}

struct DetailedTorrentRow: View {
    let row: TorrentRow

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(row.groupColor.map { Color(hex: $0) } ?? Color.secondary.opacity(0.25))
                .frame(width: 4)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(row.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.name)
                    Spacer(minLength: 8)
                    StatusPill(text: row.statusText, color: pillColor)
                }
                HStack(spacing: 8) {
                    ProgressBar(value: row.progress, tint: activityTint(row.activity))
                    Text(Fmt.percent(row.progress)).font(.caption).monospacedDigit()
                        .frame(width: 48, alignment: .trailing)
                }
                Text(infoLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let problem {
                    Text(problem.text).font(.caption).foregroundStyle(problem.color).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.trailing, 4)
    }

    private var pillColor: Color {
        if row.activity == .error { return .red }
        if !row.trackerError.isEmpty { return .orange }
        return activityTint(row.activity)
    }

    private var problem: (text: String, color: Color)? {
        if !row.error.isEmpty { return ("Error: \(row.error)", .red) }
        if !row.trackerError.isEmpty { return ("Tracker: \(row.trackerError)", .orange) }
        return nil
    }

    /// One compact line; Text truncates it at the window edge.
    private var infoLine: String {
        var parts: [String] = []
        if !row.groupName.isEmpty { parts.append(row.groupName) }
        parts.append(Fmt.bytes(row.size))
        if row.downloadRate > 0 || row.activity == .downloading { parts.append("↓ \(Fmt.speedAlways(row.downloadRate))") }
        parts.append("↑ \(Fmt.speedAlways(row.uploadRate))")
        parts.append("ratio \(Fmt.ratio(row.ratio))")
        parts.append("uploaded \(Fmt.bytes(row.uploaded))")
        var peers = "\(row.seeds + row.peers) connected"
        if row.swarmSeeds >= 0 { peers += " · swarm \(row.swarmSeeds) seeds / \(max(row.swarmPeers, 0)) leechers" }
        parts.append(peers)
        if row.eta != Int.max { parts.append("ETA \(Fmt.eta(row.eta))") }
        if row.completed != .distantPast {
            parts.append("completed \(row.completed.formatted(date: .abbreviated, time: .shortened))")
        } else {
            parts.append("added \(row.added.formatted(date: .abbreviated, time: .omitted))")
        }
        return parts.joined(separator: "  ·  ")
    }
}

struct StatusPill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

/// Right-click menu shared by the compact table and the detailed list.
struct TorrentContextMenu: View {
    @Environment(AppModel.self) private var model
    let ids: Set<String>
    @Binding var confirmRemove: (ids: Set<String>, deleteData: Bool)?

    var body: some View {
        if !ids.isEmpty {
            Button("Start") { model.start(ids) }
            Button("Force Start") { model.start(ids, force: true) }
            Button("Pause") { model.pause(ids) }
            Divider()
            Menu("Group") {
                Button("No Group") { model.assign(ids, to: nil) }
                Divider()
                ForEach(model.library.groups) { g in
                    Button(g.name) { model.assign(ids, to: g.id) }
                }
            }
            Button("Edit Speed Limits…") { model.editingSpeedLimits = SpeedLimitSelection(ids: ids) }
            // Queue order only applies to downloads: libtorrent drops finished torrents from the queue.
            let queued = ids.filter { id in model.status(id).map { $0.remaining > 0 || !$0.hasMetadata } ?? false }
            Menu("Download Queue") {
                if queued.isEmpty {
                    Text("Only downloads have a queue position")
                } else {
                    Button("Move to Top") { model.moveInQueue(queued, .top) }
                    Button("Move Up") { model.moveInQueue(queued, .up) }
                    Button("Move Down") { model.moveInQueue(queued, .down) }
                    Button("Move to Bottom") { model.moveInQueue(queued, .bottom) }
                }
            }
            Divider()
            Button("Verify Local Data") { model.recheck(ids) }
            Button("Ask Trackers for More Peers") { model.reannounce(ids) }
            Button("Move Data To…") {
                if let url = Panels.chooseFolder(title: "Move data to", start: nil) { model.setLocation(ids, to: url) }
            }
            Button("Show in Finder") { Self.showInFinder(ids, model: model) }
            Button("Add Peer…") { model.addPeerTargets = ids }
            SendToMenu(ids: ids)
            if ids.count == 1, let id = ids.first { Button("Play") { model.features.media.play(id, model: model) } }
            Button("Locate Missing Files…") { model.features.media.locate(ids, model: model) }
            Divider()
            Button(ids.count == 1 ? "Copy Magnet Link" : "Copy Magnet Links") { model.features.creator.copyMagnets(ids, model: model) }
            Button("Export .torrent…") { model.features.creator.export(ids, model: model) }
            Button("Edit Trackers…") { model.features.trackers.edit(ids, model: model) }
            let allPublic = ids.allSatisfy { model.library.torrents[$0]?.noSeeding == true }
            Button(allPublic ? "Allow Seeding" : "Public: Don't Seed When Finished") { model.setNoSeeding(ids, !allPublic) }
            let allPriority = ids.allSatisfy { model.library.torrents[$0]?.priorityUpload == true }
            Button(allPriority ? "Stop Upload Priority" : "Priority Upload") { model.setPriorityUpload(ids, !allPriority) }
            Divider()
            Button("Remove") { confirmRemove = (ids, false) }
            Button("Remove and Delete Data", role: .destructive) { confirmRemove = (ids, true) }
        }
    }

    @MainActor
    static func showInFinder(_ ids: Set<String>, model: AppModel) {
        let urls = ids.compactMap { model.status($0) }.map {
            URL(fileURLWithPath: $0.savePath).appendingPathComponent($0.name)
        }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }
}
