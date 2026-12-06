import AppKit
import SwiftUI
import TorrentKit

struct TorrentTable: View {
    @Environment(AppModel.self) private var model
    @Binding var confirmRemove: (ids: Set<String>, deleteData: Bool)?

    var body: some View {
        @Bindable var model = model
        Table(of: TorrentRow.self, selection: $model.selection, sortOrder: $model.sortOrder) {
            // TableColumnBuilder takes at most 10 columns per block.
            Group {
            TableColumn("Name", value: \TorrentRow.name) { row in
                HStack(spacing: 6) {
                    if let c = row.groupColor { Circle().fill(Color(hex: c)).frame(width: 8, height: 8) }
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                }
                .help(row.name)
            }
            .width(min: 180, ideal: 340)
            TableColumn("Size", value: \TorrentRow.size) { Text(Fmt.bytes($0.size)).monospacedDigit() }
                .width(min: 60, ideal: 80)
            TableColumn("Progress", value: \TorrentRow.progress) { row in
                HStack(spacing: 6) {
                    ProgressBar(value: row.progress, tint: tint(row.activity))
                    Text(Fmt.percent(row.progress)).monospacedDigit().frame(width: 46, alignment: .trailing)
                }
            }
            .width(min: 110, ideal: 150)
            TableColumn("Status", value: \TorrentRow.stateLabel) { row in
                Text(row.statusText)
                    .foregroundStyle(row.activity == .error ? .red : (row.trackerError.isEmpty ? .primary : .orange))
                    .help(!row.error.isEmpty ? row.error : (!row.trackerError.isEmpty ? row.trackerError : row.statusText))
            }
            .width(min: 80, ideal: 110)
            TableColumn("Down", value: \TorrentRow.downloadRate) { Text(Fmt.speed($0.downloadRate)).monospacedDigit() }
                .width(min: 60, ideal: 80)
            TableColumn("Up", value: \TorrentRow.uploadRate) { Text(Fmt.speed($0.uploadRate)).monospacedDigit() }
                .width(min: 60, ideal: 80)
            }
            Group {
            TableColumn("ETA", value: \TorrentRow.eta) { Text(Fmt.eta($0.eta)).monospacedDigit() }
                .width(min: 50, ideal: 70)
            TableColumn("Ratio", value: \TorrentRow.ratio) { Text(Fmt.ratio($0.ratio)).monospacedDigit() }
                .width(min: 40, ideal: 55)
            TableColumn("Seeds", value: \TorrentRow.seeds) { row in
                Text("\(row.seeds)" + (row.swarmSeeds >= 0 ? " (\(row.swarmSeeds))" : ""))
                    .monospacedDigit()
            }
            .width(min: 55, ideal: 85)
            TableColumn("Peers", value: \TorrentRow.peers) { row in
                Text("\(row.peers)" + (row.swarmPeers >= 0 ? " (\(row.swarmPeers))" : ""))
                    .monospacedDigit()
            }
            .width(min: 55, ideal: 85)
            TableColumn("Group", value: \TorrentRow.groupName) { Text($0.groupName).foregroundStyle(.secondary) }
                .width(min: 50, ideal: 90)
            TableColumn("#", value: \TorrentRow.queuePosition) { row in
                Text(row.queuePosition == Int.max ? (row.isComplete ? "–" : "") : "\(row.queuePosition + 1)")
                    .monospacedDigit()
                    .foregroundStyle(row.queuePosition == Int.max ? .secondary : .primary)
                    .help(row.isComplete ? "Finished torrents leave the download queue; all seeds run unless the seed queue is on."
                                         : "Position in the download queue")
            }
            .width(min: 24, ideal: 32)
            TableColumn("Added", value: \TorrentRow.added) { Text($0.added, format: .dateTime.year().month().day()).monospacedDigit() }
                .width(min: 70, ideal: 90)
            }
        } rows: {
            ForEach(model.rows) { row in
                TableRow(row).draggable(row.id)
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            contextMenu(ids)
        } primaryAction: { ids in
            showInFinder(ids)
        }
        .onDeleteCommand { confirmRemove = (model.selection, false) }
    }

    @ViewBuilder
    private func contextMenu(_ ids: Set<String>) -> some View {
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
            Button("Set Location…") {
                if let url = Panels.chooseFolder(title: "Move data to", start: nil) { model.setLocation(ids, to: url) }
            }
            Button("Show in Finder") { showInFinder(ids) }
            Divider()
            Button("Remove") { confirmRemove = (ids, false) }
            Button("Remove and Delete Data", role: .destructive) { confirmRemove = (ids, true) }
        }
    }

    private func showInFinder(_ ids: Set<String>) {
        let urls = ids.compactMap { model.status($0) }.map {
            URL(fileURLWithPath: $0.savePath).appendingPathComponent($0.name)
        }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    private func tint(_ a: TorrentActivity) -> Color {
        switch a {
        case .seeding: .green
        case .paused, .queued: .gray
        case .error: .red
        case .checking, .moving: .orange
        default: .blue
        }
    }
}

/// A thin progress bar drawn in SwiftUI. NSProgressIndicator-backed ProgressViews in every
/// row are expensive to rebuild each second and contributed to flicker while scrolling.
struct ProgressBar: View {
    let value: Double
    let tint: Color
    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.secondary.opacity(0.18))
            Capsule().fill(tint).scaleEffect(x: max(0.0001, min(value, 1)), y: 1, anchor: .leading)
        }
        .frame(height: 5)
    }
}
