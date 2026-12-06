import Foundation
import SwiftUI
import TorrentKit

/// Watch folders, group auto-assign rules, move-on-complete per group and the alternative-speed
/// schedule. State lives in automation.json; the UI is Settings ▸ Automation.
@MainActor
@Observable
final class Automation: AppFeature {
    /// Edited directly by the settings UI; every change is saved.
    var state = AutomationState() { didSet { if state != oldValue { save() } } }
    /// Last thing that happened per watch folder (shown in Settings).
    private(set) var folderStatus: [UUID: String] = [:]

    @ObservationIgnored private var store: JSONStore<AutomationState>?
    @ObservationIgnored private var trackers: [UUID: WatchFolderTracker] = [:]
    @ObservationIgnored private var completions = CompletionTracker()
    @ObservationIgnored private var scanInFlight = false
    @ObservationIgnored private var lastScan = Date.distantPast
    @ObservationIgnored private var lastSchedule: SpeedSchedule?
    @ObservationIgnored private var started = false

    private static let scanInterval: TimeInterval = 2
    private static let unreadable = "Folder not found or not readable"

    // MARK: AppFeature

    func start(model: AppModel) {
        let store = JSONStore<AutomationState>(url: model.stateDirectory.appendingPathComponent("automation.json"))
        state = store.load() ?? AutomationState()
        self.store = store
        lastSchedule = state.schedule
        started = true
        applySchedule(model)
    }

    func tick(model: AppModel) {
        completions.update(model.torrents)
        applySchedule(model)
        scanWatchFolders(model)
    }

    func handle(_ event: EngineEvent, model: AppModel) {
        guard case .torrentFinished(let id) = event, completions.isRealCompletion(id), let t = model.status(id) else { return }
        let group = model.library.groupID(of: id)
        guard let dest = state.moveDestination(group: group, savePath: t.savePath) else { return }
        model.log("Finished in \(model.library.group(group)?.name ?? "group"): moving \(t.name) to \(dest)")
        model.setLocation([id], to: URL(fileURLWithPath: dest, isDirectory: true))
    }

    func stop(model: AppModel) { save() }

    private func save() {
        guard started else { return }
        do { try store?.save(state) } catch { AppModel.shared.log("Couldn't save automation.json: \(error.localizedDescription)") }
    }

    // MARK: Group rules

    /// The group the first matching rule picks for a torrent about to be added (AppModel.addTorrent
    /// asks when the caller passed no group). Reads the .torrent's name, trackers and files, or a
    /// magnet's `dn`/`tr`/`xl`.
    func suggestedGroup(for source: TorrentSession.AddRequest.Source, model: AppModel) -> UUID? {
        guard state.rules.contains(where: \.enabled), let candidate = Self.candidate(for: source) else { return nil }
        return matchGroup(candidate, model: model)
    }

    private func matchGroup(_ candidate: TorrentCandidate, model: AppModel) -> UUID? {
        let groups = Set(model.library.groups.map(\.id))
        guard let rule = GroupRule.firstMatch(state.rules, for: candidate, groups: groups) else { return nil }
        model.log("Group rule: \(candidate.name) → \(model.library.group(rule.groupID)?.name ?? "?")")
        return rule.groupID
    }

    private static func candidate(for source: TorrentSession.AddRequest.Source) -> TorrentCandidate? {
        switch source {
        case .torrentFile(let url): (try? Data(contentsOf: url)).flatMap { try? TorrentCandidate.parse(torrent: $0) }
        case .magnet(let link): TorrentCandidate.parse(magnet: link)
        case .resumeFile: nil
        }
    }

    // MARK: Speed schedule

    private func applySchedule(_ model: AppModel) {
        // An edited schedule applies right away instead of waiting for its next boundary.
        if state.schedule != lastSchedule {
            lastSchedule = state.schedule
            state.scheduleAppliedAt = nil
        }
        let now = Date()
        guard let want = state.schedule.pendingChange(lastApplied: state.scheduleAppliedAt, now: now) else { return }
        state.scheduleAppliedAt = now
        guard model.settings.altSpeedEnabled != want else { return }
        model.settings.altSpeedEnabled = want
        model.log("Speed schedule: alternative speed \(want ? "on" : "off")")
    }

    // MARK: Watch folders

    func addWatchFolder(_ url: URL) {
        guard !state.watchFolders.contains(where: { $0.path == url.path }) else { return }
        state.watchFolders.append(WatchFolder(path: url.path))
    }

    func removeWatchFolder(_ id: UUID) {
        state.watchFolders.removeAll { $0.id == id }
        state.watchHandled[id.uuidString] = nil
        trackers[id] = nil
        folderStatus[id] = nil
    }

    /// Lists the folders off the main thread every couple of seconds; files that stopped changing are added.
    private func scanWatchFolders(_ model: AppModel) {
        let folders = state.watchFolders.filter(\.enabled)
        guard !folders.isEmpty, !scanInFlight, Date().timeIntervalSince(lastScan) >= Self.scanInterval else { return }
        scanInFlight = true
        lastScan = Date()
        let targets = folders.map { ($0.id, $0.path) }
        Task.detached(priority: .utility) { [weak self] in
            var listings: [UUID: [WatchFileSample]] = [:]
            for (id, path) in targets { listings[id] = WatchFolderTracker.list(URL(fileURLWithPath: path, isDirectory: true)) }
            await self?.process(listings, scanned: targets.map(\.0))
        }
    }

    private func process(_ listings: [UUID: [WatchFileSample]], scanned: [UUID]) {
        scanInFlight = false
        let model = AppModel.shared
        let now = Date()
        for id in scanned {
            guard let folder = state.watchFolders.first(where: { $0.id == id && $0.enabled }) else { continue }
            guard let samples = listings[id] else {
                setStatus(id, Self.unreadable)
                continue
            }
            if folderStatus[id] == Self.unreadable { folderStatus[id] = nil }
            let key = id.uuidString
            // Forget handled files that are gone; a file saved again under the same name is new.
            let handled = WatchFolderTracker.prune(state.watchHandled[key] ?? [], keeping: samples)
            if handled != state.watchHandled[key] ?? [] { state.watchHandled[key] = handled.isEmpty ? nil : handled }
            var tracker = trackers[id] ?? WatchFolderTracker()
            let ready = tracker.ready(in: samples, handled: handled, now: now)
            trackers[id] = tracker
            for file in ready { importFile(file, from: folder, model: model) }
        }
    }

    private func importFile(_ file: WatchFileSample, from folder: WatchFolder, model: AppModel) {
        let url = URL(fileURLWithPath: folder.path, isDirectory: true).appendingPathComponent(file.name)
        let candidate = Self.candidate(for: .torrentFile(url))
        let name = candidate.map(\.name).flatMap { $0.isEmpty ? nil : $0 } ?? file.name
        let folderGroup = folder.groupID.flatMap { id in model.library.groups.contains { $0.id == id } ? id : nil }
        let group = (state.rules.contains(where: \.enabled) ? candidate.flatMap { matchGroup($0, model: model) } : nil) ?? folderGroup
        do {
            let r = try model.addTorrent(.torrentFile(url), group: group)
            if r.duplicate {
                model.log("Watch folder: \(name) is already in the list, skipped")
                setStatus(folder.id, "Skipped \(name) (already added)")
            } else {
                let groupName = model.library.group(group)?.name
                model.log("Watch folder: added \(name)" + (groupName.map { " to \($0)" } ?? "") + " from \(folder.path)")
                setStatus(folder.id, "Added \(name)")
                model.features.notifications.post("Torrent added", name + (groupName.map { " · \($0)" } ?? ""),
                                                  category: .watchFolder, torrentID: r.id)
            }
            finish(file, at: url, in: folder, model: model)
        } catch {
            // Left in place and not retried until the file changes.
            model.log("Watch folder: couldn't add \(file.name): \(error.localizedDescription)")
            setStatus(folder.id, "Couldn't add \(file.name): \(error.localizedDescription)")
            markHandled(file, in: folder)
            model.features.notifications.post("Couldn't add torrent", "\(file.name): \(error.localizedDescription)",
                                              category: .watchFolder)
        }
    }

    /// The folder's after-add action. Files that stay where they are are remembered as handled.
    private func finish(_ file: WatchFileSample, at url: URL, in folder: WatchFolder, model: AppModel) {
        let fm = FileManager.default
        do {
            switch folder.afterAdd {
            case .keep:
                markHandled(file, in: folder)
            case .moveToAdded:
                let added = url.deletingLastPathComponent().appendingPathComponent(WatchFolder.addedFolderName, isDirectory: true)
                try fm.createDirectory(at: added, withIntermediateDirectories: true)
                let taken = Set((try? fm.contentsOfDirectory(atPath: added.path)) ?? [])
                try fm.moveItem(at: url, to: added.appendingPathComponent(WatchFolderTracker.uniqueName(file.name, taken: taken)))
            case .trash:
                try fm.trashItem(at: url, resultingItemURL: nil)
            }
        } catch {
            model.log("Watch folder: couldn't \(folder.afterAdd == .trash ? "trash" : "move") \(file.name): \(error.localizedDescription)")
            markHandled(file, in: folder)
        }
    }

    private func markHandled(_ file: WatchFileSample, in folder: WatchFolder) {
        state.watchHandled[folder.id.uuidString, default: []].insert(file.signature)
    }

    private func setStatus(_ id: UUID, _ text: String) {
        if folderStatus[id] != text { folderStatus[id] = text }
    }

    // MARK: Move on complete

    func moveDestination(for group: UUID) -> String? { state.moveOnComplete[group.uuidString] }

    func setMoveDestination(_ path: String?, for group: UUID) { state.moveOnComplete[group.uuidString] = path }
}

// MARK: - Settings

/// Settings ▸ Automation tab (also hosts NotificationSettingsSection).
struct AutomationSettingsView: View {
    var body: some View {
        Form {
            WatchFoldersSection()
            GroupRulesSection()
            MoveOnCompleteSection()
            SpeedScheduleSection()
            NotificationSettingsSection()
        }
        .formStyle(.grouped)
    }
}

private struct GroupPicker: View {
    let title: String
    @Binding var selection: UUID?
    let groups: [TorrentGroup]
    var noneLabel = "None"

    var body: some View {
        Picker(title, selection: $selection) {
            Text(noneLabel).tag(UUID?.none)
            if !groups.isEmpty { Divider() }
            ForEach(groups) { g in Text(g.name).tag(UUID?.some(g.id)) }
        }
    }
}

private struct WatchFoldersSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let automation = model.features.automation
        Section {
            ForEach(automation.state.watchFolders) { current in
                // Bound by id, not index, so removing a row never reads a stale position.
                let folder = Binding(
                    get: { automation.state.watchFolders.first { $0.id == current.id } ?? current },
                    set: { new in
                        if let i = automation.state.watchFolders.firstIndex(where: { $0.id == current.id }) {
                            automation.state.watchFolders[i] = new
                        }
                    })
                WatchFolderRow(folder: folder, status: automation.folderStatus[current.id], groups: model.library.groups) {
                    automation.removeWatchFolder(current.id)
                }
            }
            Button("Add Watch Folder…") {
                if let url = Panels.chooseFolder(title: "Watch folder for .torrent files", start: nil) {
                    automation.addWatchFolder(url)
                }
            }
        } header: {
            Text("Watch folders")
        } footer: {
            Text(".torrent files saved into these folders are added once they finish writing. A matching group rule picks the group; otherwise the folder's group is used.")
        }
    }
}

private struct WatchFolderRow: View {
    @Binding var folder: WatchFolder
    let status: String?
    let groups: [TorrentGroup]
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("Enabled", isOn: $folder.enabled).labelsHidden()
                Image(systemName: "folder").foregroundStyle(.secondary)
                Button(folder.path) { NSWorkspace.shared.open(URL(fileURLWithPath: folder.path)) }
                    .buttonStyle(.link)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("Open in Finder")
                Spacer()
                Button("Remove", systemImage: "minus.circle", action: onRemove)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Stop watching this folder")
            }
            HStack(spacing: 16) {
                GroupPicker(title: "Group", selection: $folder.groupID, groups: groups)
                Picker("Afterwards", selection: $folder.afterAdd) {
                    Text("Keep the file").tag(WatchFolder.AfterAdd.keep)
                    Text("Move to “\(WatchFolder.addedFolderName)” subfolder").tag(WatchFolder.AfterAdd.moveToAdded)
                    Text("Move to Trash").tag(WatchFolder.AfterAdd.trash)
                }
            }
            .disabled(!folder.enabled)
            if let status {
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct GroupRulesSection: View {
    @Environment(AppModel.self) private var model
    @State private var editing: GroupRule?

    var body: some View {
        let automation = model.features.automation
        let rules = automation.state.rules
        Section {
            ForEach(Array(rules.enumerated()), id: \.element.id) { index, rule in
                let group = model.library.group(rule.groupID)
                HStack(spacing: 10) {
                    Toggle("Enabled", isOn: Binding(get: { rule.enabled }, set: { on in
                        if let i = automation.state.rules.firstIndex(where: { $0.id == rule.id }) { automation.state.rules[i].enabled = on }
                    }))
                    .labelsHidden()
                    Circle().fill(group.map { Color(hex: $0.colorHex) } ?? .secondary).frame(width: 9, height: 9)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group?.name ?? "Deleted group").foregroundStyle(group == nil ? .secondary : .primary)
                        Text(Self.summary(rule)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        Button("Move Up", systemImage: "chevron.up") { automation.state.rules.swapAt(index, index - 1) }
                            .disabled(index == 0)
                        Button("Move Down", systemImage: "chevron.down") { automation.state.rules.swapAt(index, index + 1) }
                            .disabled(index == rules.count - 1)
                        Button("Edit", systemImage: "pencil") { editing = rule }
                        Button("Delete", systemImage: "trash") { automation.state.rules.removeAll { $0.id == rule.id } }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                }
            }
            Button("Add Rule…") {
                if let first = model.library.groups.first { editing = GroupRule(groupID: first.id) }
            }
            .disabled(model.library.groups.isEmpty)
            // On one row: modifiers on a Section apply to every row in it.
            .sheet(item: $editing) { rule in
                GroupRuleEditor(rule: rule, groups: model.library.groups) { saved in
                    if let i = automation.state.rules.firstIndex(where: { $0.id == saved.id }) {
                        automation.state.rules[i] = saved
                    } else {
                        automation.state.rules.append(saved)
                    }
                }
            }
        } header: {
            Text("Group rules")
        } footer: {
            Text(model.library.groups.isEmpty
                 ? "Create a group first (sidebar ▸ Groups ▸ +)."
                 : "When a torrent is added without a group, the first matching rule from the top picks one, and with it the group's download folder. A rule matches when all of its conditions match.")
        }
    }

    static func summary(_ r: GroupRule) -> String {
        var parts: [String] = []
        if !r.trackerHosts.isEmpty { parts.append("tracker " + r.trackerHosts.joined(separator: " or ")) }
        if !r.namePattern.trimmingCharacters(in: .whitespaces).isEmpty {
            parts.append(r.nameMatch == .regex ? "name matches /\(r.namePattern)/" : "name contains “\(r.namePattern)”")
        }
        if !r.fileExtensions.isEmpty { parts.append("files " + r.fileExtensions.map { "." + $0 }.joined(separator: " ")) }
        switch (r.minSize, r.maxSize) {
        case let (lo?, hi?): parts.append("\(Fmt.bytes(lo))–\(Fmt.bytes(hi))")
        case let (lo?, nil): parts.append("at least \(Fmt.bytes(lo))")
        case let (nil, hi?): parts.append("at most \(Fmt.bytes(hi))")
        default: break
        }
        return parts.isEmpty ? "No conditions — never matches" : parts.joined(separator: " · ")
    }
}

private struct GroupRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var rule: GroupRule
    @State private var hosts: String
    @State private var extensions: String
    @State private var minSize: String
    @State private var maxSize: String
    @State private var minUnit: SizeUnit
    @State private var maxUnit: SizeUnit
    let groups: [TorrentGroup]
    let onSave: (GroupRule) -> Void

    enum SizeUnit: Int64, CaseIterable {
        case mb = 1_000_000, gb = 1_000_000_000
        var label: String { self == .mb ? "MB" : "GB" }
    }

    init(rule: GroupRule, groups: [TorrentGroup], onSave: @escaping (GroupRule) -> Void) {
        var rule = rule
        // A rule whose group was deleted gets a valid one (the picker needs a matching tag).
        if !groups.contains(where: { $0.id == rule.groupID }), let first = groups.first { rule.groupID = first.id }
        _rule = State(initialValue: rule)
        _hosts = State(initialValue: rule.trackerHosts.joined(separator: ", "))
        _extensions = State(initialValue: rule.fileExtensions.joined(separator: ", "))
        let (minText, minUnit) = Self.split(rule.minSize)
        let (maxText, maxUnit) = Self.split(rule.maxSize)
        _minSize = State(initialValue: minText)
        _maxSize = State(initialValue: maxText)
        _minUnit = State(initialValue: minUnit)
        _maxUnit = State(initialValue: maxUnit)
        self.groups = groups
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Put into group", selection: $rule.groupID) {
                        ForEach(groups) { g in Text(g.name).tag(g.id) }
                    }
                    Toggle("Enabled", isOn: $rule.enabled)
                }
                Section {
                    TextField("Tracker hosts", text: $hosts, prompt: Text("filelist.io, thefl.org"))
                    Picker("Name", selection: $rule.nameMatch) {
                        Text("contains").tag(GroupRule.NameMatch.contains)
                        Text("matches regular expression").tag(GroupRule.NameMatch.regex)
                    }
                    TextField("Name pattern", text: $rule.namePattern,
                              prompt: Text(rule.nameMatch == .regex ? "S\\d{2}E\\d{2}" : "1080p"))
                    if let error = built.patternError { Text(error).font(.caption).foregroundStyle(.red) }
                    TextField("File extensions", text: $extensions, prompt: Text("mkv, mp4"))
                    sizeRow("At least", text: $minSize, unit: $minUnit)
                    sizeRow("At most", text: $maxSize, unit: $maxUnit)
                } header: {
                    Text("Conditions")
                } footer: {
                    Text("Leave a condition empty to ignore it; all filled-in conditions must match. Hosts also match their subdomains. Magnet links have no file list, and a size only when the link includes one.")
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(built)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!built.hasConditions || built.patternError != nil)
            }
            .padding()
        }
        .frame(width: 520, height: 520)
    }

    private func sizeRow(_ title: String, text: Binding<String>, unit: Binding<SizeUnit>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, text: text, prompt: Text("any"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
                Picker(title, selection: unit) {
                    ForEach(SizeUnit.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    private var built: GroupRule {
        var r = rule
        r.trackerHosts = Self.list(hosts).map(GroupRule.normalizeHost).filter { !$0.isEmpty }
        r.fileExtensions = Self.list(extensions).map(GroupRule.normalizeExtension).filter { !$0.isEmpty }
        r.minSize = Self.bytes(minSize, minUnit)
        r.maxSize = Self.bytes(maxSize, maxUnit)
        return r
    }

    private static func list(_ s: String) -> [String] {
        s.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" }).map(String.init)
    }

    /// Accepts the locale's decimal separator and a dot.
    private static func bytes(_ text: String, _ unit: SizeUnit) -> Int64? {
        let t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let v = Double(t), v >= 0 else { return nil }
        return Int64(v * Double(unit.rawValue))
    }

    private static func split(_ bytes: Int64?) -> (String, SizeUnit) {
        guard let bytes else { return ("", .gb) }
        let unit: SizeUnit = bytes >= SizeUnit.gb.rawValue ? .gb : .mb
        let value = Double(bytes) / Double(unit.rawValue)
        return (value.formatted(.number.grouping(.never).precision(.fractionLength(0...2))), unit)
    }
}

private struct MoveOnCompleteSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let automation = model.features.automation
        Section {
            if model.library.groups.isEmpty {
                Text("No groups yet.").foregroundStyle(.secondary)
            }
            ForEach(model.library.groups) { group in
                let dest = automation.moveDestination(for: group.id)
                LabeledContent {
                    HStack {
                        Text(dest ?? "Don't move")
                            .foregroundStyle(dest == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Choose…") {
                            if let url = Panels.chooseFolder(title: "When a \(group.name) download finishes, move it to",
                                                             start: dest ?? group.savePath) {
                                automation.setMoveDestination(url.path, for: group.id)
                            }
                        }
                        if dest != nil {
                            Button("Don't Move", systemImage: "xmark.circle.fill") { automation.setMoveDestination(nil, for: group.id) }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Circle().fill(Color(hex: group.colorHex)).frame(width: 9, height: 9)
                        Text(group.name)
                    }
                }
            }
        } header: {
            Text("Move when finished")
        } footer: {
            Text("When a download in the group finishes, its data moves to the folder and keeps seeding from there.")
        }
    }
}

private struct SpeedScheduleSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var automation = model.features.automation
        let schedule = automation.state.schedule
        Section {
            Toggle("Use alternative speed on a schedule", isOn: $automation.state.schedule.enabled)
            LabeledContent("Days") {
                HStack(spacing: 4) {
                    ForEach(Self.weekdays, id: \.self) { day in
                        Toggle(Calendar.current.veryShortWeekdaySymbols[day - 1], isOn: Binding(
                            get: { schedule.days.contains(day) },
                            set: { on in
                                if on { automation.state.schedule.days.insert(day) } else { automation.state.schedule.days.remove(day) }
                            }))
                        .toggleStyle(.button)
                        .help(Calendar.current.weekdaySymbols[day - 1])
                    }
                }
            }
            .disabled(!schedule.enabled)
            DatePicker("From", selection: time(\.start, automation), displayedComponents: .hourAndMinute)
                .disabled(!schedule.enabled)
            DatePicker("To", selection: time(\.end, automation), displayedComponents: .hourAndMinute)
                .disabled(!schedule.enabled)
        } header: {
            Text("Speed schedule")
        } footer: {
            Text(footer(schedule))
        }
    }

    /// Weekdays in the order of the user's calendar (Monday first in most of Europe).
    private static var weekdays: [Int] {
        let first = Calendar.current.firstWeekday
        return (0..<7).map { (first - 1 + $0) % 7 + 1 }
    }

    /// Minutes after midnight ↔ a time today, for DatePicker.
    private func time(_ key: WritableKeyPath<SpeedSchedule, Int>, _ automation: Automation) -> Binding<Date> {
        Binding(
            get: {
                let m = automation.state.schedule[keyPath: key]
                return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                automation.state.schedule[keyPath: key] = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            })
    }

    private func footer(_ s: SpeedSchedule) -> String {
        let base = "Turns the alternative speed limits (Speed & Limits) on inside the window and off outside it. A window ending before it starts runs overnight; the same start and end means all day. Switching the turtle by hand holds until the next change."
        guard s.enabled else { return base }
        let now = Date()
        let state = s.isActive(at: now) ? "Inside the window now" : "Outside the window now"
        guard let next = s.nextChange(after: now) else { return "\(base)\n\(state)." }
        return "\(base)\n\(state); next change \(next.formatted(.relative(presentation: .named))) (\(next.formatted(date: .abbreviated, time: .shortened)))."
    }
}
