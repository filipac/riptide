import SwiftUI
import TorrentKit

/// Sheet for editing the trackers of the torrents in `model.features.trackers.editorIDs`: the union of their
/// trackers with tiers (add, remove, drag to reorder) and find & replace in the URLs. Nothing changes until Save.
struct TrackerEditorSheet: View {
    @Environment(AppModel.self) private var model
    @State private var editor: TrackerListEditor?
    @State private var selection: Set<UUID> = []
    @State private var newURL = ""
    @State private var newTier = 0
    @State private var find = ""
    @State private var replacement = ""
    @State private var matchCase = true
    @State private var showSecrets = false

    private var ids: Set<String> { model.features.trackers.editorIDs ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Edit Trackers").font(.headline)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if let editor {
                trackerList(editor)
                addRow
                findReplace(editor)
            } else {
                ProgressView("Reading trackers…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            footer
        }
        .padding(20)
        .frame(width: 680, height: 640)
        .task { await load() }
    }

    private var subtitle: String {
        if ids.count == 1, let id = ids.first { return model.status(id)?.name ?? "1 torrent" }
        return "\(ids.count) torrents"
    }

    private func load() async {
        let ids = Array(ids)
        guard let session = model.session else { editor = TrackerListEditor([:]); return }
        let lists = await Task.detached(priority: .userInitiated) { TrackerTools.fetchLists(ids, session: session) }.value
        editor = TrackerListEditor(lists)
    }

    // MARK: List

    private func trackerList(_ editor: TrackerListEditor) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            List(selection: $selection) {
                ForEach(editor.rows) { row in
                    TrackerEditorRow(row: row, total: editor.torrentIDs.count, showSecrets: showSecrets,
                                     tier: Binding(get: { row.tier }, set: { self.editor?.setTier(row.id, $0) }))
                        .tag(row.id)
                        .contextMenu {
                            Button("Remove") { remove(selection.contains(row.id) ? selection : [row.id]) }
                        }
                }
                .onMove { self.editor?.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .onDeleteCommand { remove(selection) }
            .overlay {
                if editor.rows.isEmpty { Text("No trackers").foregroundStyle(.secondary) }
            }
            HStack {
                Button { remove(selection) } label: { Image(systemName: "minus") }
                    .disabled(selection.isEmpty)
                    .help("Remove the selected trackers")
                Toggle("Show passkeys", isOn: $showSecrets).toggleStyle(.checkbox)
                Spacer()
                Text("Drag to reorder. One tracker per tier is used, the others are its fallbacks; every tier is announced to.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
        }
    }

    private func remove(_ rows: Set<UUID>) {
        editor?.remove(rows)
        selection.subtract(rows)
    }

    private var addRow: some View {
        let url = newURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = TrackerURL.isValid(url)
        return HStack {
            TextField("Add tracker", text: $newURL, prompt: Text("https://tracker.example.org/announce"))
                .onSubmit { if valid { add() } }
            Stepper("Tier \(newTier + 1)", value: $newTier, in: 0...30).fixedSize()
            Button("Add", action: add).disabled(!valid)
        }
        .help(url.isEmpty || valid ? "Added to every torrent in this editor" : "Not a tracker URL (http, https or udp)")
    }

    private func add() {
        editor?.add(newURL, tier: newTier)
        newURL = ""
    }

    // MARK: Find & replace

    private func findReplace(_ editor: TrackerListEditor) -> some View {
        let preview = editor.previewReplace(find: find, with: replacement, caseSensitive: matchCase)
        let affected = preview.reduce(into: Set<String>()) { $0.formUnion($1.row.torrents) }
        return GroupBox("Find & Replace in URLs") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    TextField("Find", text: $find, prompt: Text("old passkey or domain"))
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    TextField("Replace with", text: $replacement, prompt: Text("new passkey or domain"))
                    Toggle("Match case", isOn: $matchCase).toggleStyle(.checkbox)
                }
                .labelsHidden()
                if !find.isEmpty {
                    if preview.isEmpty {
                        Text("No tracker URL contains this text.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(preview.prefix(4), id: \.row.id) { change in
                            HStack(spacing: 6) {
                                Text(shown(change.row.url))
                                Image(systemName: "arrow.right")
                                Text(shown(change.url)).foregroundStyle(TrackerURL.isValid(change.url) ? Color.primary : Color.red)
                            }
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1).truncationMode(.middle)
                        }
                        if preview.count > 4 { Text("and \(preview.count - 4) more").font(.caption).foregroundStyle(.secondary) }
                        HStack(alignment: .firstTextBaseline) {
                            Text(affectedText(urls: preview.count, torrents: affected))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            Spacer()
                            Button("Replace All") {
                                self.editor?.replace(find: find, with: replacement, caseSensitive: matchCase)
                                find = ""
                                replacement = ""
                            }
                        }
                    }
                }
            }
            .padding(4)
        }
    }

    private func affectedText(urls: Int, torrents: Set<String>) -> String {
        let names = torrents.compactMap { model.status($0)?.name }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let list = names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " and \(names.count - 3) more" : "")
        return "\(urls) URL\(urls == 1 ? "" : "s") in \(torrents.count) torrent\(torrents.count == 1 ? "" : "s"): \(list)"
    }

    private func shown(_ url: String) -> String { showSecrets ? url : TrackerURL.masked(url) }

    // MARK: Footer

    private var footer: some View {
        let changes = editor?.changes ?? [:]
        let invalid = editor?.invalidRows.count ?? 0
        let emptied = changes.values.filter(\.isEmpty).count
        return HStack {
            if invalid > 0 {
                Label("\(invalid) URL\(invalid == 1 ? " isn't a valid tracker" : "s aren't valid trackers")", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.caption)
            } else if emptied > 0 {
                Label("\(emptied) torrent\(emptied == 1 ? "" : "s") will have no trackers", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.caption)
            } else if !changes.isEmpty {
                Text("Saving updates \(changes.count) torrent\(changes.count == 1 ? "" : "s"); they announce right away.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
            Button("Save") {
                model.features.trackers.apply(changes, model: model)
                close()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(changes.isEmpty || invalid > 0)
        }
    }

    private func close() { model.features.trackers.editorIDs = nil }
}

private struct TrackerEditorRow: View {
    let row: TrackerListEditor.Row
    let total: Int
    let showSecrets: Bool
    @Binding var tier: Int

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(row.host.isEmpty ? "Invalid URL" : row.host).fontWeight(.medium).lineLimit(1)
                Text(showSecrets ? row.url : TrackerURL.masked(row.url))
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            if row.isEdited && !row.isValid {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help("Not a valid tracker URL")
            }
            if total > 1 && row.torrents.count < total {
                Text("\(row.torrents.count) of \(total)").font(.caption).foregroundStyle(.secondary)
                    .help("Listed by \(row.torrents.count) of the \(total) torrents")
            }
            Stepper("Tier \(tier + 1)", value: $tier, in: 0...30).fixedSize()
        }
        .padding(.vertical, 2)
    }
}
