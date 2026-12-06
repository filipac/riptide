import SwiftUI
import TorrentKit

enum RSSSidebarItem: Hashable {
    case all
    case feed(UUID)
    case rules
}

/// The RSS window (File ▸ RSS Feeds, ⇧⌘R): feeds | items | item detail, or rules | rule editor.
struct RSSWindowView: View {
    @Environment(AppModel.self) private var model
    @State private var sidebar: RSSSidebarItem? = .all
    @State private var itemSelection: Set<String> = []
    @State private var ruleSelection: UUID?
    @State private var feedEditor: RSSFeedEditor.Mode?

    private var rss: RSSManager { model.features.rss }

    var body: some View {
        NavigationSplitView {
            RSSSidebar(selection: $sidebar, editor: $feedEditor)
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 320)
        } content: {
            Group {
                if sidebar == .rules {
                    RSSRuleList(selection: $ruleSelection)
                } else {
                    RSSItemTable(scope: sidebar ?? .all, selection: $itemSelection)
                }
            }
            .navigationSplitViewColumnWidth(min: 320, ideal: 520)
        } detail: {
            if sidebar == .rules {
                if let id = ruleSelection, rss.rules.contains(where: { $0.id == id }) {
                    RSSRuleEditor(ruleID: id).id(id)
                } else {
                    ContentUnavailableView("No Rule Selected", systemImage: "line.3.horizontal.decrease.circle",
                                           description: Text("Rules download new feed items whose titles match their filters."))
                }
            } else {
                RSSItemDetail(keys: itemSelection)
            }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if sidebar == .rules {
                    Button { ruleSelection = rss.addRule() } label: { Label("New Rule", systemImage: "plus") }
                        .help("New rule")
                } else {
                    Button { markAllRead() } label: { Label("Mark All as Read", systemImage: "envelope.open") }
                        .help("Mark all as read")
                    Button { refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        .help(currentFeed == nil ? "Refresh all feeds" : "Refresh this feed")
                        .keyboardShortcut("r", modifiers: [.command, .option])
                        .disabled(rss.feeds.isEmpty)
                }
            }
        }
        .sheet(item: $feedEditor) { RSSFeedEditor(mode: $0) { id in if let id { sidebar = .feed(id) } } }
        .onChange(of: sidebar) { itemSelection = [] }
        .onChange(of: rss.rules.map(\.id)) { _, ids in if let id = ruleSelection, !ids.contains(id) { ruleSelection = nil } }
    }

    private var currentFeed: UUID? { if case .feed(let id) = sidebar { id } else { nil } }

    private var title: String {
        switch sidebar {
        case .feed(let id): rss.feed(id)?.displayName ?? "RSS Feeds"
        case .rules: "Download Rules"
        default: "RSS Feeds"
        }
    }

    private func refresh() {
        if let id = currentFeed { rss.refresh(id) } else { rss.refreshAll() }
    }

    private func markAllRead() { rss.markAllRead(currentFeed) }
}

// MARK: - Sidebar

private struct RSSSidebar: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: RSSSidebarItem?
    @Binding var editor: RSSFeedEditor.Mode?
    @State private var removing: RSSFeed?

    private var rss: RSSManager { model.features.rss }

    var body: some View {
        List(selection: $selection) {
            Section("Feeds") {
                Label("All Items", systemImage: "tray.full")
                    .badge(rss.totalUnread)
                    .tag(RSSSidebarItem.all)
                ForEach(rss.feeds) { feed in
                    RSSFeedRow(feed: feed, refreshing: rss.refreshing.contains(feed.id))
                        .tag(RSSSidebarItem.feed(feed.id))
                        .contextMenu {
                            Button("Refresh") { rss.refresh(feed.id) }.disabled(!feed.enabled)
                            Button("Mark All as Read") { rss.markAllRead(feed.id) }
                            Divider()
                            Button("Edit Feed…") { editor = .edit(feed.id) }
                            Button("Remove Feed…", role: .destructive) { removing = feed }
                        }
                }
            }
            Section("Auto-Download") {
                Label("Rules", systemImage: "line.3.horizontal.decrease.circle")
                    .badge(rss.rules.filter(\.enabled).count)
                    .tag(RSSSidebarItem.rules)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if !rss.settings.autoDownload {
                    Label("Auto-download is off (Settings ▸ RSS)", systemImage: "pause.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 2) {
                    Button { editor = .add } label: { Image(systemName: "plus").frame(width: 20, height: 18) }
                        .help("Add a feed")
                    Button {
                        if case .feed(let id) = selection, let f = rss.feed(id) { removing = f }
                    } label: { Image(systemName: "minus").frame(width: 20, height: 18) }
                        .help("Remove the selected feed")
                        .disabled({ if case .feed = selection { false } else { true } }())
                    Spacer()
                }
                .buttonStyle(.borderless)
            }
            .padding(8)
        }
        .confirmationDialog("Remove “\(removing?.displayName ?? "")”?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove Feed", role: .destructive) {
                if let f = removing {
                    if selection == .feed(f.id) { selection = .all }
                    rss.removeFeed(f.id)
                }
                removing = nil
            }
        } message: {
            Text("Its item history goes too. Torrents already added stay, and rules that only watched this feed are turned off.")
        }
    }
}

private struct RSSFeedRow: View {
    @Environment(AppModel.self) private var model
    let feed: RSSFeed
    let refreshing: Bool

    var body: some View {
        Label {
            Text(feed.displayName).lineLimit(1).foregroundStyle(feed.enabled ? .primary : .secondary)
        } icon: {
            if refreshing {
                ProgressView().controlSize(.small)
            } else if feed.lastError != nil {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else {
                Image(systemName: feed.enabled ? "dot.radiowaves.up.forward" : "pause.circle")
            }
        }
        .badge(feed.unreadCount)
        .help(tooltip)
    }

    private var tooltip: String {
        var lines = [SecretMasker.mask(feed.url)]
        if !feed.enabled { lines.append("Paused") }
        lines.append("Last refreshed: \(Fmt.relative(feed.lastRefresh))")
        let minutes = feed.refreshMinutes ?? model.features.rss.settings.refreshMinutes
        lines.append("Refreshes every \(RSSFormat.interval(minutes))")
        if let e = feed.lastError {
            lines.append("Error\(feed.consecutiveFailures > 1 ? " (\(feed.consecutiveFailures)× in a row)" : ""): \(e)")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Items

struct RSSRow: Identifiable, Hashable {
    let id: String
    let feedID: UUID
    let feedName: String
    let item: RSSItem
    var title: String { item.title }
    var date: Date { item.date }
    var size: Int64 { item.size ?? -1 }
}

private struct RSSItemTable: View {
    @Environment(AppModel.self) private var model
    let scope: RSSSidebarItem
    @Binding var selection: Set<String>
    @State private var sortOrder = [KeyPathComparator(\RSSRow.date, order: .reverse)]
    @State private var search = ""
    @State private var errors: [String] = []

    private var rss: RSSManager { model.features.rss }

    var body: some View {
        let rows = self.rows
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("") { r in
                Circle().fill(r.item.read ? Color.clear : Color.accentColor).frame(width: 7, height: 7)
            }
            .width(10)
            TableColumn("Title", value: \.title) { r in
                Text(r.title).lineLimit(1).truncationMode(.middle).help(r.title)
            }
            TableColumn("Feed") { r in Text(r.feedName).lineLimit(1).foregroundStyle(.secondary) }
                .width(min: 60, ideal: 110)
            TableColumn("Published", value: \.date) { r in
                Text(r.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 90, ideal: 130)
            TableColumn("Size", value: \.size) { r in Text(Fmt.bytes(r.size)).monospacedDigit() }
                .width(min: 50, ideal: 70)
            TableColumn("State") { r in RSSStateLabel(state: rss.state(of: r.item, feedID: r.feedID)) }
                .width(min: 80, ideal: 150)
        }
        .contextMenu(forSelectionType: String.self) { keys in
            let chosen = rows.filter { keys.contains($0.id) }
            Button(chosen.count > 1 ? "Download \(chosen.count) Items" : "Download") {
                Task { errors = await RSSActions.download(chosen, group: nil, start: nil, model: model) }
            }
            .disabled(chosen.allSatisfy { $0.item.downloadSource == nil })
            Divider()
            Button("Mark as Read") { rss.setRead(keys, true) }
            Button("Mark as Unread") { rss.setRead(keys, false) }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Filter items")
        .overlay {
            if rows.isEmpty {
                if rss.feeds.isEmpty {
                    ContentUnavailableView {
                        Label("No Feeds", systemImage: "dot.radiowaves.up.forward")
                    } description: {
                        Text("Add a feed with the + button below the sidebar. Private tracker feeds work too — their passkeys are never shown or logged.")
                    }
                } else if !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    ContentUnavailableView("No Items", systemImage: "tray", description: Text(emptyText))
                }
            }
        }
        .onChange(of: selection) { _, keys in
            // Like Mail: looking at an item marks it read.
            if keys.count == 1 { rss.setRead(keys, true) }
        }
        .alert("Some items weren't added", isPresented: Binding(get: { !errors.isEmpty }, set: { if !$0 { errors = [] } })) {
            Button("OK") { errors = [] }
        } message: {
            Text(errors.prefix(5).joined(separator: "\n"))
        }
    }

    private var emptyText: String {
        if case .feed(let id) = scope, let f = rss.feed(id) {
            if let e = f.lastError { return "The last refresh failed: \(e)" }
            if f.lastRefresh == nil { return rss.refreshing.contains(id) ? "Loading…" : "Not refreshed yet." }
        }
        return "The feeds have no items yet."
    }

    private var rows: [RSSRow] {
        let feeds: [RSSFeed] = switch scope {
        case .feed(let id): rss.feed(id).map { [$0] } ?? []
        default: rss.feeds
        }
        let q = search.trimmingCharacters(in: .whitespaces)
        let rows = feeds.flatMap { f in
            f.items.lazy.filter { q.isEmpty || $0.title.localizedCaseInsensitiveContains(q) }
                .map { RSSRow(id: RSSManager.key(f.id, $0.id), feedID: f.id, feedName: f.displayName, item: $0) }
        }
        return rows.sorted(using: sortOrder + [KeyPathComparator(\RSSRow.id)])
    }
}

struct RSSStateLabel: View {
    let state: RSSManager.ItemState

    var body: some View {
        switch state {
        case .new: Text("New").foregroundStyle(.tint)
        case .read: Text("")
        case .downloading: HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("Downloading…") }
        case .downloaded: Label(state.label, systemImage: "checkmark.circle.fill").foregroundStyle(.green).lineLimit(1)
        case .matched: Label(state.label, systemImage: "line.3.horizontal.decrease.circle").foregroundStyle(.orange).lineLimit(1)
        }
    }
}

/// Download actions shared by the table's context menu and the detail pane.
@MainActor
enum RSSActions {
    /// Adds the rows one by one; returns what went wrong, for the caller to show.
    static func download(_ rows: [RSSRow], group: UUID?, start: Bool?, model: AppModel) async -> [String] {
        var errors: [String] = []
        for r in rows where r.item.downloadSource != nil {
            do {
                let result = try await model.features.rss.download(r.item, feedID: r.feedID, group: group, start: start)
                if result.duplicate { errors.append("“\(r.title)” is already in the list.") }
            } catch {
                errors.append("“\(r.title)”: \(RSSManager.describe(error))")
            }
        }
        return errors
    }
}

// MARK: - Detail

private struct RSSItemDetail: View {
    @Environment(AppModel.self) private var model
    let keys: Set<String>
    @State private var group: UUID?
    @State private var startNow = true
    @State private var busy = false
    @State private var messages: [String] = []

    private var rss: RSSManager { model.features.rss }

    var body: some View {
        let rows = selectedRows
        Group {
            if rows.isEmpty {
                ContentUnavailableView("No Item Selected", systemImage: "doc.text.magnifyingglass")
            } else if rows.count == 1, let row = rows.first {
                single(row)
            } else {
                VStack(spacing: 16) {
                    ContentUnavailableView("\(rows.count) Items Selected", systemImage: "doc.on.doc",
                                           description: Text(Fmt.bytes(rows.reduce(0) { $0 + max(0, $1.size) })))
                    downloadBox(rows).frame(maxWidth: 360)
                }
                .padding()
            }
        }
        .onAppear { startNow = model.settings.startWhenAdded; preselectGroup(rows) }
        .onChange(of: keys) { messages = []; preselectGroup(selectedRows) }
    }

    private var selectedRows: [RSSRow] {
        rss.feeds.flatMap { f in
            f.items.compactMap { i in
                let k = RSSManager.key(f.id, i.id)
                return keys.contains(k) ? RSSRow(id: k, feedID: f.id, feedName: f.displayName, item: i) : nil
            }
        }
    }

    /// Default group: the one of the rule the item matches, if any.
    private func preselectGroup(_ rows: [RSSRow]) {
        guard let r = rows.first else { return }
        let rule = rss.rules.first { $0.enabled && $0.applies(to: r.feedID) && RSSRuleMatcher($0).matchesFilters(r.title) }
        group = rule?.groupID.flatMap { model.library.group($0)?.id }
    }

    private func single(_ row: RSSRow) -> some View {
        let item = row.item
        let state = rss.state(of: item, feedID: row.feedID)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(item.title).font(.title3.bold()).textSelection(.enabled)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    info("Feed", row.feedName)
                    info("Published", item.published.map { $0.formatted(date: .long, time: .shortened) } ?? "Unknown (first seen \(item.firstSeen.formatted(date: .abbreviated, time: .shortened)))")
                    if let size = item.size { info("Size", Fmt.bytes(size)) }
                    if let ep = RSSEpisode.parse(item.title), !ep.label.isEmpty { info("Episode", ep.label) }
                    if let hash = item.infoHash { info("Info hash", hash, mono: true) }
                    switch item.downloadSource {
                    case .magnet(let m): info("Magnet", SecretMasker.mask(m), mono: true)
                    case .torrentURL(let u): info("Download", SecretMasker.mask(u), mono: true)
                    case nil: info("Download", "No link in the feed")
                    }
                    if state != .read && state != .new {
                        GridRow {
                            Text("State").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                            RSSStateLabel(state: state)
                        }
                    }
                }
                .font(.callout)
                downloadBox([row])
                if let summary = item.summary, !summary.isEmpty {
                    Divider()
                    Text(summary).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func info(_ label: String, _ value: String, mono: Bool = false) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value)
                .font(mono ? .system(.callout, design: .monospaced) : .callout)
                .lineLimit(mono ? 2 : nil).truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private func downloadBox(_ rows: [RSSRow]) -> some View {
        let downloadable = rows.filter { $0.item.downloadSource != nil }
        let already = rows.allSatisfy { rss.isDownloaded($0.feedID, $0.item) }
        return Card {
            HStack {
                Picker("Group", selection: $group) {
                    Text("No Group").tag(UUID?.none)
                    ForEach(model.library.groups) { g in
                        HStack { Circle().fill(Color(hex: g.colorHex)).frame(width: 8, height: 8); Text(g.name) }
                            .tag(UUID?.some(g.id))
                    }
                }
                .frame(maxWidth: 260)
                Toggle("Start", isOn: $startNow)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(already ? "Download Again" : (rows.count > 1 ? "Download \(downloadable.count)" : "Download")) {
                    busy = true
                    Task {
                        messages = await RSSActions.download(downloadable, group: group, start: startNow, model: model)
                        busy = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(downloadable.isEmpty || busy)
            }
            Text("Saves to \(model.savePath(for: group))").font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
            ForEach(messages, id: \.self) { Text($0).font(.caption).foregroundStyle(.red) }
        }
    }
}

// MARK: - Feed editor

struct RSSFeedEditor: View {
    enum Mode: Identifiable, Hashable {
        case add
        case edit(UUID)
        var id: String { if case .edit(let id) = self { id.uuidString } else { "add" } }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let mode: Mode
    var onDone: (UUID?) -> Void = { _ in }

    @State private var url = ""
    @State private var name = ""
    @State private var interval: Int?
    @State private var enabled = true
    @State private var error: String?

    private var rss: RSSManager { model.features.rss }
    private var existing: RSSFeed? { if case .edit(let id) = mode { rss.feed(id) } else { nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing == nil ? "Add Feed" : "Edit Feed").font(.headline)
            Form {
                if let existing {
                    LabeledContent("Address") {
                        Text(SecretMasker.mask(existing.url)).font(.system(.body, design: .monospaced))
                            .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    }
                    TextField("New address", text: $url, prompt: Text("Paste to replace (optional)"))
                } else {
                    TextField("Address", text: $url, prompt: Text("https://tracker.example/rss.php?passkey=…"))
                }
                TextField("Name", text: $name, prompt: Text(existing?.title ?? "The feed's title"))
                Picker("Refresh every", selection: $interval) {
                    Text("Default (\(RSSFormat.interval(rss.settings.refreshMinutes)))").tag(Int?.none)
                    Divider()
                    ForEach(RSSFormat.intervals, id: \.self) { Text(RSSFormat.interval($0)).tag(Int?.some($0)) }
                }
                Toggle("Refresh automatically", isOn: $enabled)
            }
            .formStyle(.columns)
            Text("Passkeys in feed and download addresses are hidden everywhere Riptide shows or logs them.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(existing == nil ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(existing == nil && url.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            guard let existing else { return }
            name = existing.name
            interval = existing.refreshMinutes
            enabled = existing.enabled
        }
    }

    private func save() {
        do {
            if let existing {
                try rss.updateFeed(existing.id, url: url, name: name, refreshMinutes: interval, enabled: enabled)
                onDone(existing.id)
            } else {
                onDone(try rss.addFeed(url: url, name: name, refreshMinutes: interval, enabled: enabled))
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

enum RSSFormat {
    static let intervals = [5, 10, 15, 30, 60, 120, 360, 720, 1440]

    static func interval(_ minutes: Int) -> String {
        if minutes % 1440 == 0 { return minutes == 1440 ? "1 day" : "\(minutes / 1440) days" }
        if minutes % 60 == 0 { return minutes == 60 ? "1 hour" : "\(minutes / 60) hours" }
        return "\(minutes) minutes"
    }
}
