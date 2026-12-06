import AppKit
import SwiftUI
import TorrentKit

/// Trackers: sidebar section per tracker, bulk tracker/passkey editing, "remove unregistered".
///
/// Tracker lists aren't in the status snapshot, so they're fetched off the main thread (at launch, for new
/// torrents, after metadata arrives and every 5 minutes) and cached per torrent. Hosts sharing a tier are one
/// tracker (mirrors), see `TrackerGrouping`. URLs carry passkeys: only hosts are logged, URLs are shown masked.
@MainActor
@Observable
final class TrackerTools: AppFeature {
    /// Torrents whose tracker editor sheet is open (nil = closed). ContentView presents TrackerEditorSheet.
    var editorIDs: Set<String>?
    /// Torrent id → its trackers, as last fetched.
    private(set) var lists: [String: [TrackerEntry]] = [:]
    private(set) var grouping = TrackerGrouping()
    /// Torrent id → "Unregistered torrent" reason, remembered across launches: paused torrents don't announce,
    /// so AppModel.trackerErrors forgets them after a restart.
    private(set) var unregistered: [String: String] = [:]

    @ObservationIgnored private var store: JSONStore<Stored>?
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var lastFullRefresh = Date.distantPast
    private static let refreshInterval: TimeInterval = 300

    private struct Stored: Codable {
        var unregistered: [String: String] = [:]
    }

    // MARK: AppFeature

    func start(model: AppModel) {
        store = JSONStore(url: model.stateDirectory.appendingPathComponent("trackers.json"))
        unregistered = store?.load()?.unregistered ?? [:]
        refreshAll(model: model)
    }

    func tick(model: AppModel) {
        if Date().timeIntervalSince(lastFullRefresh) > Self.refreshInterval {
            refreshAll(model: model)
            return
        }
        let ids = Set(model.torrents.map(\.id))
        let missing = ids.subtracting(lists.keys)
        if !missing.isEmpty { fetch(missing, model: model) }
        let gone = Set(lists.keys).subtracting(ids).subtracting(inFlight)
        if !gone.isEmpty {
            lists = lists.filter { ids.contains($0.key) }
            grouping = TrackerGrouping(lists)
        }
        let goneUnregistered = Set(unregistered.keys).subtracting(ids)
        if !goneUnregistered.isEmpty && !ids.isEmpty {
            goneUnregistered.forEach { unregistered[$0] = nil }
            save()
        }
    }

    func handle(_ event: EngineEvent, model: AppModel) {
        switch event {
        case .metadataReceived(let id):
            fetch([id], model: model)
        case .trackerError(let id, _, let message) where TrackerFailure.isUnregistered(message):
            if unregistered[id] != message {
                unregistered[id] = message
                save()
            }
        case .trackerReply(let id, _):
            if unregistered.removeValue(forKey: id) != nil { save() }
        default:
            break
        }
    }

    func stop(model: AppModel) { save() }

    private func save() { try? store?.save(Stored(unregistered: unregistered)) }

    // MARK: Fetching

    private func refreshAll(model: AppModel) {
        lastFullRefresh = Date()
        fetch(Set(model.torrents.map(\.id)), model: model)
    }

    private func fetch(_ ids: Set<String>, model: AppModel) {
        let ids = ids.subtracting(inFlight)
        guard let session = model.session, !ids.isEmpty else { return }
        inFlight.formUnion(ids)
        Task.detached(priority: .utility) { [weak self] in
            let fetched = TrackerTools.fetchLists(Array(ids), session: session)
            await self?.absorb(fetched)
        }
    }

    /// Blocking; call off the main thread.
    nonisolated static func fetchLists(_ ids: [String], session: TorrentSession) -> [String: [TrackerEntry]] {
        var out: [String: [TrackerEntry]] = [:]
        for id in ids { out[id] = session.trackers(id).map { TrackerEntry(url: $0.url, tier: $0.tier) } }
        return out
    }

    private func absorb(_ fetched: [String: [TrackerEntry]]) {
        inFlight.subtract(fetched.keys)
        var next = lists
        for (id, list) in fetched { next[id] = list }
        guard next != lists else { return }
        lists = next
        grouping = TrackerGrouping(next)
    }

    // MARK: Identity

    /// Identity key (primary host) for any host or mirror.
    func key(forHost host: String) -> String { grouping.key(forHost: host) ?? host.lowercased() }

    /// The trackers a torrent announces to (empty = none); nil while its list hasn't been fetched yet.
    func keys(of t: TorrentStatus) -> Set<String>? {
        if let keys = grouping.keys(of: t.id) { return keys }
        // Not fetched yet: the tracker in use, from the status snapshot.
        let host = TrackerURL.host(t.currentTracker)
        return host.isEmpty ? nil : [key(forHost: host)]
    }

    /// True when `torrent` announces to `host` or one of its mirrors (SidebarItem.tracker(host));
    /// "" selects torrents without trackers.
    func matches(_ torrent: TorrentStatus, host: String, model: AppModel) -> Bool {
        if host.isEmpty { return lists[torrent.id]?.isEmpty == true }
        return keys(of: torrent)?.contains(key(forHost: host)) ?? false
    }

    func torrentIDs(tracker key: String, model: AppModel) -> Set<String> {
        Set(model.torrents.filter { matches($0, host: key, model: model) }.map(\.id))
    }

    /// Short, unique names for identity keys ("filelist.io"; the full host when two trackers share a domain).
    func displayNames(_ keys: [String]) -> [String: String] {
        let short = keys.map { TrackerURL.displayName(host: $0) }
        var uses: [String: Int] = [:]
        short.forEach { uses[$0, default: 0] += 1 }
        var out: [String: String] = [:]
        for (key, name) in zip(keys, short) { out[key] = uses[name, default: 0] > 1 ? key : name }
        return out
    }

    func displayName(_ key: String) -> String {
        let all = grouping.identities.map(\.key)
        return displayNames(all.contains(key) ? all : all + [key])[key] ?? key
    }

    struct SidebarRow: Identifiable, Hashable {
        let id: String           // identity key; "" = no tracker
        let name: String
        let hosts: [String]
        var count = 0
        var errors = 0
        var unregistered = 0
    }

    /// One row per tracker in use, most torrents first.
    func sidebarRows(model: AppModel) -> [SidebarRow] {
        var rows: [String: SidebarRow] = [:]
        let names = displayNames(grouping.identities.map(\.key))
        var trackerless = 0
        for t in model.torrents {
            guard let keys = keys(of: t) else { continue }
            if keys.isEmpty { trackerless += 1; continue }
            let reason = model.trackerErrors[t.id]
            let dead = isUnregistered(t.id, model: model)
            for k in keys {
                var row = rows[k] ?? SidebarRow(id: k, name: names[k] ?? k, hosts: grouping.identity(k)?.hosts ?? [k])
                row.count += 1
                if reason != nil || dead { row.errors += 1 }
                if dead { row.unregistered += 1 }
                rows[k] = row
            }
        }
        var sorted = rows.values.sorted { ($1.count, $0.name) < ($0.count, $1.name) }
        if trackerless > 0 { sorted.append(SidebarRow(id: "", name: "No Tracker", hosts: [], count: trackerless)) }
        return sorted
    }

    // MARK: Editing

    /// Context menu: Edit Trackers…
    func edit(_ ids: Set<String>, model: AppModel) {
        guard !ids.isEmpty else { return }
        editorIDs = ids
    }

    /// Replaces tracker lists (libtorrent re-announces each changed torrent) and updates the cache.
    func apply(_ changes: [String: [TrackerEntry]], model: AppModel) {
        guard let session = model.session, !changes.isEmpty else { return }
        var next = lists
        for (id, list) in changes {
            session.replaceTrackers(id, list.map { (url: $0.url, tier: $0.tier) })
            next[id] = list
        }
        lists = next
        grouping = TrackerGrouping(next)
        let hosts = Set(changes.values.joined().map(\.host)).sorted()
        model.log("Edited the trackers of \(changes.count) torrent(s); trackers now: \(hosts.isEmpty ? "none" : hosts.joined(separator: ", "))")
    }

    /// Settings ▸ Trackers: replaces text in every torrent's tracker URLs, on freshly read lists.
    /// Returns how many torrents changed; results that aren't valid tracker URLs are skipped.
    func replaceInAllURLs(find: String, with replacement: String, caseSensitive: Bool, model: AppModel) async -> Int {
        guard let session = model.session, !find.isEmpty else { return 0 }
        let ids = model.torrents.map(\.id)
        let fresh = await Task.detached(priority: .userInitiated) { TrackerTools.fetchLists(ids, session: session) }.value
        absorb(fresh)
        let plan = TrackerRewrite.plan(fresh, find: find, with: replacement, caseSensitive: caseSensitive)
            .filter { $0.invalidURLs.isEmpty }
        apply(Dictionary(uniqueKeysWithValues: plan.map { ($0.torrentID, $0.after) }), model: model)
        return plan.count
    }

    /// The cached lists of the torrents currently in the session.
    func currentLists(model: AppModel) -> [String: [TrackerEntry]] {
        let ids = Set(model.torrents.map(\.id))
        return lists.filter { ids.contains($0.key) }
    }

    // MARK: Unregistered torrents

    func isUnregistered(_ id: String, model: AppModel) -> Bool {
        unregistered[id] != nil || model.trackerErrors[id].map(TrackerFailure.isUnregistered) == true
    }

    /// Torrents the tracker reports as unregistered (deleted there), optionally of one tracker, by name.
    func unregisteredTorrents(model: AppModel, tracker key: String? = nil) -> [TorrentStatus] {
        model.torrents
            .filter { t in isUnregistered(t.id, model: model) && (key.map { matches(t, host: $0, model: model) } ?? true) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Asks (listing the names), then removes the torrents and keeps their data.
    func confirmRemoveUnregistered(model: AppModel, tracker key: String? = nil) {
        let victims = unregisteredTorrents(model: model, tracker: key)
        let alert = NSAlert()
        guard !victims.isEmpty else {
            alert.messageText = "No unregistered torrents"
            alert.informativeText = "No tracker has reported a torrent as unregistered. Paused torrents don't announce, so they're only detected after they run once."
            present(alert) { _ in }
            return
        }
        alert.messageText = victims.count == 1 ? "Remove 1 unregistered torrent?" : "Remove \(victims.count) unregistered torrents?"
        alert.informativeText = "The tracker no longer knows these torrents (they were deleted there), so they can't be seeded to it. They're removed from Riptide; downloaded files stay where they are."
        alert.accessoryView = Self.nameList(victims.map { t in
            let reason = model.trackerErrors[t.id] ?? unregistered[t.id] ?? ""
            return reason.isEmpty ? t.name : "\(t.name) — \(reason)"
        })
        alert.addButton(withTitle: victims.count == 1 ? "Remove Torrent" : "Remove \(victims.count) Torrents")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        // Removing is the destructive choice; Return cancels.
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        let ids = Set(victims.map(\.id))
        present(alert) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            model.remove(ids, deleteData: false)
            ids.forEach { self?.unregistered[$0] = nil }
            self?.save()
            model.log("Removed \(ids.count) unregistered torrent(s), data kept: \(victims.map(\.name).joined(separator: ", "))")
        }
    }

    private func present(_ alert: NSAlert, then: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            Task { @MainActor in then(await alert.beginSheetModal(for: window)) }
        } else {
            then(alert.runModal())
        }
    }

    /// Scrollable list of names for an alert.
    private static func nameList(_ names: [String]) -> NSView {
        let width: CGFloat = 380
        let height = min(220, CGFloat(names.count) * 17 + 10)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        text.textContainerInset = NSSize(width: 4, height: 4)
        text.string = names.joined(separator: "\n")
        text.autoresizingMask = [.width]
        scroll.documentView = text
        return scroll
    }
}

/// Sidebar section listing trackers (inserted below Groups).
struct TrackerSidebarSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let tools = model.features.trackers
        let rows = tools.sidebarRows(model: model)
        if !rows.isEmpty {
            Section("Trackers") {
                ForEach(rows) { row in
                    TrackerSidebarRowView(row: row)
                        .tag(SidebarItem.tracker(row.id))
                        .contextMenu { menu(row) }
                }
            }
        }
    }

    @ViewBuilder
    private func menu(_ row: TrackerTools.SidebarRow) -> some View {
        let tools = model.features.trackers
        Button("Edit Trackers…") { tools.edit(tools.torrentIDs(tracker: row.id, model: model), model: model) }
        if !row.id.isEmpty {
            Button(row.unregistered > 0 ? "Remove Unregistered (\(row.unregistered))…" : "Remove Unregistered…") {
                tools.confirmRemoveUnregistered(model: model, tracker: row.id)
            }
            .disabled(row.unregistered == 0)
            Divider()
            Button("Seeding Goal…") {
                UserDefaults.standard.set("trackers", forKey: "settingsTab")
                model.openSettingsAction?()
            }
        }
    }
}

private struct TrackerSidebarRowView: View {
    let row: TrackerTools.SidebarRow

    var body: some View {
        HStack(spacing: 6) {
            Label(row.name, systemImage: row.id.isEmpty ? "antenna.radiowaves.left.and.right.slash" : "antenna.radiowaves.left.and.right")
                .lineLimit(1)
            Spacer(minLength: 4)
            if row.errors > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text("\(row.errors)")
                }
                .font(.caption)
                .foregroundStyle(.orange)
            }
        }
        .badge(row.count)
        .help(help)
    }

    private var help: String {
        var lines: [String] = []
        if !row.hosts.isEmpty { lines.append(row.hosts.joined(separator: ", ")) }
        lines.append(row.count == 1 ? "1 torrent" : "\(row.count) torrents")
        if row.errors > 0 { lines.append("\(row.errors) with tracker errors" + (row.unregistered > 0 ? " (\(row.unregistered) unregistered)" : "")) }
        return lines.joined(separator: "\n")
    }
}
