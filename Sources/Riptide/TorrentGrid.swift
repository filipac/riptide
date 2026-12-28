import AppKit
import SwiftUI
import TorrentKit

/// Grid of cards, one per torrent. Click selects, ⌘-click toggles, ⇧-click extends.
struct TorrentGrid: View {
    @Environment(AppModel.self) private var model
    @Binding var confirmRemove: (ids: Set<String>, deleteData: Bool)?
    @State private var anchor: String?

    private let columns = [GridItem(.adaptive(minimum: 270), spacing: 12)]

    var body: some View {
        let rows = model.rows
        ScrollView {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(rows) { row in
                    TorrentCard(row: row, selected: model.selection.contains(row.id))
                        .contentShape(RoundedRectangle(cornerRadius: 12))
                        .onTapGesture { select(row.id, in: rows) }
                        .simultaneousGesture(TapGesture(count: 2).onEnded { model.openInspector(for: [row.id]) })
                        .draggable(row.id)
                        .contextMenu {
                            TorrentContextMenu(ids: model.selection.contains(row.id) ? model.selection : [row.id],
                                               confirmRemove: $confirmRemove)
                        }
                }
            }
            .padding(14)
        }
        .background(Color(nsColor: .controlBackgroundColor))
        // Clicking empty space clears the selection.
        .onTapGesture { model.selection = [] }
        .onDeleteCommand { confirmRemove = (model.selection, false) }
    }

    private func select(_ id: String, in rows: [TorrentRow]) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if model.selection.contains(id) { model.selection.remove(id) } else { model.selection.insert(id) }
            anchor = id
        } else if flags.contains(.shift), let anchor,
                  let a = rows.firstIndex(where: { $0.id == anchor }), let b = rows.firstIndex(where: { $0.id == id }) {
            model.selection = Set(rows[min(a, b)...max(a, b)].map(\.id))
        } else {
            model.selection = [id]
            anchor = id
        }
    }
}

struct TorrentCard: View {
    let row: TorrentRow
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Text(Fmt.wrappable(row.name))
                    .font(.callout.weight(.semibold))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.leading)
                    .help(row.name)
                Spacer(minLength: 4)
                StatusPill(text: shortStatus, color: pillColor)
            }
            .frame(minHeight: 36, alignment: .top)

            HStack(spacing: 6) {
                if !row.groupName.isEmpty {
                    Text(row.groupName)
                        .foregroundStyle(row.groupColor.map { Color(hex: $0) } ?? .secondary)
                        .help(row.groupName)
                        .layoutPriority(-1)
                    Text("·").foregroundStyle(.tertiary)
                }
                Text(Fmt.bytes(row.size))
                Spacer()
                Text(Fmt.percent(row.progress)).monospacedDigit()
            }
            .font(.caption)
            .lineLimit(1)
            .foregroundStyle(.secondary)

            ProgressBar(value: row.progress, tint: activityTint(row.activity))

            HStack(alignment: .firstTextBaseline) {
                speed("arrow.down", row.downloadRate, .blue)
                Spacer()
                speed("arrow.up", row.uploadRate, .green)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)

            HStack(spacing: 10) {
                stat("ratio", Fmt.ratio(row.ratio))
                stat("uploaded", Fmt.bytes(row.uploaded))
                stat("peers", row.swarmSeeds >= 0 ? "\(row.seeds + row.peers)/\(row.swarmSeeds + max(row.swarmPeers, 0))" : "\(row.seeds + row.peers)")
                if row.eta != Int.max { stat("ETA", Fmt.eta(row.eta)) }
            }

            if !row.error.isEmpty || !row.trackerError.isEmpty {
                Label(row.error.isEmpty ? row.trackerError : row.error,
                      systemImage: row.error.isEmpty ? "antenna.radiowaves.left.and.right.slash" : "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(row.error.isEmpty ? .orange : .red)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .padding(.top, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .top) {
            // Group color stripe.
            Rectangle().fill(row.groupColor.map { Color(hex: $0) } ?? .clear).frame(height: 4)
        }
        .background(selected ? Color.accentColor.opacity(0.14) : Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.18), lineWidth: selected ? 2 : 1)
        )
    }

    private var shortStatus: String {
        row.trackerError.isEmpty ? row.statusText : row.activity.label
    }

    private var pillColor: Color {
        if row.activity == .error { return .red }
        if !row.trackerError.isEmpty { return .orange }
        return activityTint(row.activity)
    }

    private func speed(_ symbol: String, _ rate: Int, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.caption.weight(.bold))
            Text(Fmt.speedAlways(rate)).font(.title3.weight(.semibold)).monospacedDigit()
        }
        .foregroundStyle(rate > 0 ? color : Color.secondary)
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.tertiary)
            Text(value).font(.caption).monospacedDigit().lineLimit(1)
        }
    }
}
