import SwiftUI
import TorrentKit

/// The selected filter is still in effect when the sidebar moves into a popover.
struct ActiveFilterBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let title {
            HStack {
                Label(title, systemImage: "line.3.horizontal.decrease.circle")
                    .lineLimit(1)
                    .help(title)
                Spacer()
                Button("Show All") { model.sidebarSelection = .status(.all) }
                    .buttonStyle(.link)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(.bar)
            Divider()
        }
    }

    private var title: String? {
        switch model.sidebarSelection {
        case nil, .status(.all), .swarmMap: nil
        case .status(let filter): filter.label
        case .group(let id): model.library.groups.first { $0.id == id }?.name
        case .ungrouped: "No Group"
        case .tracker(let key): key.isEmpty ? "No Tracker" : model.features.trackers.displayName(key)
        case .feature(SeedGoals.pendingKey): "Seeding goal not met"
        case .feature(MediaTools.missingFilter): "Missing files"
        case .feature(MediaTools.playingFilter): "Waiting to play"
        case .feature: "Filtered"
        case .show(let key): model.catalog.show(key)?.name
        case .season(let key, let number): "\(model.catalog.show(key)?.name ?? key) · Season \(number)"
        case .collection(let key): model.catalog.collection(key)?.name
        }
    }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        let groupCounts = model.groupCounts
        List(selection: $model.sidebarSelection) {
            Section("Transfers") {
                ForEach(StatusFilter.allCases.filter { !StatusFilter.kinds.contains($0) }, id: \.self) { f in
                    let n = model.count(f)
                    if [.all, .active, .recent, .downloading, .seeding, .paused].contains(f) || n > 0 {
                        Label(f.label, systemImage: f.symbol)
                            .badge(n)
                            .tag(SidebarItem.status(f))
                            .help(f == .recent ? "Finished in the last \(RecentWindow.label(model.settings.recentDownloadsHours))" : "")
                    }
                }
                // Feature filters (Features/Trackers, Features/Media).
                SeedGoalSidebarRow()
                MissingDataSidebarRow()
                Label("Swarm Map", systemImage: "point.3.filled.connected.trianglepath.dotted")
                    .badge(model.transferring.count)
                    .tag(SidebarItem.swarmMap)
                    .help("Live map of active torrents and their peers")
            }
            Section("Type") {
                ForEach(StatusFilter.kinds, id: \.self) { f in
                    Label(f.label, systemImage: f.symbol)
                        .badge(model.count(f))
                        .tag(SidebarItem.status(f))
                        .help(f == .privateTorrents ? "Torrents with the private flag (private trackers: no DHT or peer exchange, seeding expected)"
                                                    : "Torrents without the private flag")
                }
            }
            Section {
                ForEach(model.library.groups) { group in
                    GroupRow(group: group, count: groupCounts[group.id, default: 0])
                        .tag(SidebarItem.group(group.id))
                        .dropDestination(for: String.self) { ids, _ in
                            model.assign(expand(ids), to: group.id)
                            return true
                        }
                        .contextMenu {
                            Button("Start All in Group") { model.startAll(in: group.id) }
                            Button("Pause All in Group") { model.pauseAll(in: group.id) }
                            Divider()
                            Button("Edit Group…") { model.editingGroup = group }
                            Button("Delete Group", role: .destructive) {
                                if model.sidebarSelection == .group(group.id) { model.sidebarSelection = .status(.all) }
                                model.library.deleteGroup(group.id)
                            }
                        }
                }
                Label("No Group", systemImage: "tray")
                    .badge(groupCounts[nil, default: 0])
                    .tag(SidebarItem.ungrouped)
                    .dropDestination(for: String.self) { ids, _ in
                        model.assign(expand(ids), to: nil)
                        return true
                    }
            } header: {
                HStack {
                    Text("Groups")
                    Spacer()
                    Button {
                        model.editingGroup = TorrentGroup(name: "New Group",
                                                          colorHex: TorrentGroup.palette[model.library.groups.count % TorrentGroup.palette.count])
                    } label: { Image(systemName: "plus") }
                        .buttonStyle(.plain)
                        .help("New group")
                }
            }
            MediaSidebarSections()
            TrackerSidebarSection()
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button { openWindow(id: "stats") } label: {
                HStack {
                    Label("Statistics", systemImage: "chart.bar.xaxis")
                    Spacer()
                    Text("ratio \(Fmt.ratio(Statistics.totals(model.torrents).ratio))")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            // Opaque so sidebar rows scrolling underneath don't show through.
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
            .help("Transfer statistics (⌥⌘S)")
        }
    }

    /// Dragging one selected row drags the whole selection.
    private func expand(_ ids: [String]) -> Set<String> {
        let dragged = Set(ids)
        return dragged.isSubset(of: model.selection) || !dragged.isDisjoint(with: model.selection) ? model.selection.union(dragged) : dragged
    }
}

struct GroupRow: View {
    let group: TorrentGroup
    let count: Int
    var body: some View {
        HStack {
            Circle().fill(Color(hex: group.colorHex)).frame(width: 10, height: 10)
            Text(group.name)
            Spacer()
        }
        .badge(count)
    }
}

struct GroupEditorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var group: TorrentGroup
    @State private var color: Color = .gray
    @State private var moveExisting = false

    var isNew: Bool { !model.library.groups.contains { $0.id == group.id } }

    var body: some View {
        Form {
            TextField("Name", text: $group.name)
            ColorPicker("Color", selection: $color, supportsOpacity: false)
            LabeledContent("Download folder") {
                HStack {
                    Text(group.savePath ?? "Default (\(model.settings.defaultSavePath))")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(group.savePath == nil ? .secondary : .primary)
                    Button("Choose…") {
                        if let url = Panels.chooseFolder(title: "Folder for \(group.name)", start: group.savePath) {
                            group.savePath = url.path
                        }
                    }
                    if group.savePath != nil { Button("Reset") { group.savePath = nil } }
                }
            }
            Text("New torrents added to this group download here. Changing a torrent's group doesn't move its files.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .onAppear { color = Color(hex: group.colorHex) }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button(isNew ? "Create" : "Save") {
                    group.colorHex = color.hex
                    var lib = model.library
                    if let i = lib.groups.firstIndex(where: { $0.id == group.id }) { lib.groups[i] = group } else { lib.groups.append(group) }
                    model.library = lib
                    dismiss()
                }
                .disabled(group.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}
