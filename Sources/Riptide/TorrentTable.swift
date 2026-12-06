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
            TableColumn("Name", sortUsing: SortKey.name.natural) { row in
                HStack(spacing: 6) {
                    if let c = row.groupColor { Circle().fill(Color(hex: c)).frame(width: 8, height: 8) }
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                }
                .help(row.name)
            }
            .width(min: 180, ideal: 340)
            TableColumn("Size", sortUsing: SortKey.size.natural) { Text(Fmt.bytes($0.size)).monospacedDigit() }
                .width(min: 60, ideal: 80)
            TableColumn("Progress", sortUsing: SortKey.progress.natural) { row in
                HStack(spacing: 6) {
                    ProgressBar(value: row.progress, tint: tint(row.activity))
                    Text(Fmt.percent(row.progress)).monospacedDigit().frame(width: 46, alignment: .trailing)
                }
            }
            .width(min: 110, ideal: 150)
            TableColumn("Status", sortUsing: SortKey.status.natural) { row in
                Text(row.statusText)
                    .foregroundStyle(row.activity == .error ? .red : (row.trackerError.isEmpty ? .primary : .orange))
                    .help(!row.error.isEmpty ? row.error : (!row.trackerError.isEmpty ? row.trackerError : row.statusText))
            }
            .width(min: 80, ideal: 110)
            TableColumn("Down", sortUsing: SortKey.download.natural) { Text(Fmt.speed($0.downloadRate)).monospacedDigit() }
                .width(min: 60, ideal: 80)
            TableColumn("Up", sortUsing: SortKey.upload.natural) { Text(Fmt.speed($0.uploadRate)).monospacedDigit() }
                .width(min: 60, ideal: 80)
            }
            Group {
            TableColumn("ETA", sortUsing: SortKey.eta.natural) { Text(Fmt.eta($0.eta)).monospacedDigit() }
                .width(min: 50, ideal: 70)
            TableColumn("Ratio", sortUsing: SortKey.ratio.natural) { Text(Fmt.ratio($0.ratio)).monospacedDigit() }
                .width(min: 40, ideal: 55)
            TableColumn("Uploaded", sortUsing: SortKey.uploaded.natural) { Text(Fmt.bytes($0.uploaded)).monospacedDigit() }
                .width(min: 60, ideal: 80)
            TableColumn("Seeds", sortUsing: SortKey.seeds.natural) { row in
                Text("\(row.seeds)" + (row.swarmSeeds >= 0 ? " (\(row.swarmSeeds))" : ""))
                    .monospacedDigit()
            }
            .width(min: 55, ideal: 85)
            TableColumn("Peers", sortUsing: SortKey.peers.natural) { row in
                Text("\(row.peers)" + (row.swarmPeers >= 0 ? " (\(row.swarmPeers))" : ""))
                    .monospacedDigit()
            }
            .width(min: 55, ideal: 85)
            TableColumn("Group", sortUsing: SortKey.group.natural) { Text($0.groupName).foregroundStyle(.secondary) }
                .width(min: 50, ideal: 90)
            TableColumn("#", sortUsing: SortKey.queue.natural) { row in
                Text(row.queuePosition == Int.max ? (row.isComplete ? "–" : "") : "\(row.queuePosition + 1)")
                    .monospacedDigit()
                    .foregroundStyle(row.queuePosition == Int.max ? .secondary : .primary)
                    .help(row.isComplete ? "Finished torrents leave the download queue; all seeds run unless the seed queue is on."
                                         : "Position in the download queue")
            }
            .width(min: 24, ideal: 32)
            TableColumn("Added", sortUsing: SortKey.added.natural) { Text($0.added, format: .dateTime.year().month().day()).monospacedDigit() }
                .width(min: 70, ideal: 90)
            TableColumn("Completed", sortUsing: SortKey.completed.natural) { row in
                Text(row.completed == .distantPast ? "" : row.completed.formatted(date: .numeric, time: .shortened))
                    .monospacedDigit()
            }
            .width(min: 80, ideal: 120)
            }
        } rows: {
            ForEach(model.rows) { row in
                TableRow(row).draggable(row.id)
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            TorrentContextMenu(ids: ids, confirmRemove: $confirmRemove)
        } primaryAction: { ids in
            // Double-click / Return opens the inspector; Show in Finder is in the context menu.
            model.openInspector(for: ids)
        }
        .onDeleteCommand { confirmRemove = (model.selection, false) }
    }

    private func tint(_ a: TorrentActivity) -> Color { activityTint(a) }
}

func activityTint(_ a: TorrentActivity) -> Color {
    switch a {
    case .seeding: .green
    case .paused, .queued: .gray
    case .error: .red
    case .checking, .moving: .orange
    default: .blue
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
