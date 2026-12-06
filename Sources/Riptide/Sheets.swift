import AppKit
import SwiftUI
import TorrentKit

struct AddTorrentSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let pending: PendingAdd

    @State private var entries: [PendingAdd.Entry] = []
    @State private var magnetText = ""
    @State private var group: UUID?
    @State private var savePath = ""
    @State private var customPath = false
    @State private var startNow = true
    /// Per torrent, per libtorrent file index: priority (0 = skip). Missing = normal (4).
    @State private var priorities: [UUID: [Int: Int]] = [:]
    @State private var shownEntry: UUID?
    @State private var magnetsPaused = false
    /// "Public torrent": stop when finished, don't seed.
    @State private var publicTorrent = false
    /// "Download on": nil = this Mac, else another Mac running Riptide to send these to instead.
    @State private var target: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(entries.isEmpty ? "Add Magnet Link" : "Add \(entries.count) Torrent\(entries.count == 1 ? "" : "s")")
                .font(.headline)
            if let note = pending.note {
                Label(note, systemImage: "laptopcomputer.and.arrow.down")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !entries.isEmpty {
                List(entries) { e in
                    HStack {
                        Image(systemName: e.error != nil ? "exclamationmark.triangle" : (e.size == nil ? "link" : "doc"))
                            .foregroundStyle(e.error != nil ? .red : .secondary)
                        Text(e.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if let err = e.error { Text(err).font(.caption).foregroundStyle(.red).lineLimit(1) }
                        else if let s = e.size { Text(Fmt.bytes(s)).foregroundStyle(.secondary).monospacedDigit() }
                    }
                }
                .frame(minHeight: 60, maxHeight: entries.count > 1 ? 140 : 70)
                fileChooser
            }
            TextField("Paste magnet links (one per line)", text: $magnetText, axis: .vertical)
                .lineLimit(2...5)
                .font(.system(.body, design: .monospaced))
            Form {
                // Other Macs running Riptide: send these there instead of adding them here.
                if !model.features.sharing.devices.isEmpty {
                    Picker("Download on", selection: $target) {
                        Label("This Mac", systemImage: "desktopcomputer").tag(String?.none)
                        ForEach(model.features.sharing.devices) { d in
                            Label(d.name, systemImage: "laptopcomputer").tag(String?.some(d.id))
                        }
                    }
                    if let target {
                        Text("\(target) shows its own Add sheet to choose the folder and files.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Group {
                Picker("Group", selection: $group) {
                    Text("No Group").tag(UUID?.none)
                    ForEach(model.library.groups) { g in
                        HStack { Circle().fill(Color(hex: g.colorHex)).frame(width: 8, height: 8); Text(g.name) }
                            .tag(UUID?.some(g.id))
                    }
                }
                LabeledContent("Save to") {
                    HStack {
                        Text(savePath).lineLimit(1).truncationMode(.middle)
                        Button("Change…") {
                            if let url = Panels.chooseFolder(title: "Save torrents to", start: savePath) {
                                savePath = url.path
                                customPath = true
                            }
                        }
                    }
                }
                Toggle("Start when added", isOn: $startNow)
                Toggle("Public torrent: stop when finished, don't seed", isOn: $publicTorrent)
                    .help("The torrent is stopped as soon as the download completes and never seeds (until you turn this off in the inspector).")
                if publicTorrent, case let n = entries.filter(\.isPrivate).count, n > 0 {
                    Label("\(n == 1 ? "This torrent is" : "\(n) torrents are") private: private trackers usually require seeding and may penalize hit-and-runs.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                if magnetText.contains("magnet:") {
                    Toggle("Add magnet links paused so I can choose files first", isOn: $magnetsPaused)
                        .help("A magnet link's file list arrives with its metadata; pick files in the inspector's Files tab, then start it.")
                }
                }
                .disabled(target != nil)
            }
            .formStyle(.columns)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(target.map { "Send to \($0)" } ?? "Add") {
                    if let target, let device = model.features.sharing.devices.first(where: { $0.id == target }) {
                        let links = magnetText.split(whereSeparator: \.isNewline)
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { $0.hasPrefix("magnet:") }
                        let files = entries.compactMap { e -> (name: String, url: URL)? in
                            if case .file(let url) = e.source, e.error == nil { return (e.name, url) }
                            return nil
                        }
                        model.features.sharing.send(files: files, magnets: links, to: device)
                        dismiss()
                        return
                    }
                    let magnets = magnetText.split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { $0.hasPrefix("magnet:") }
                        .map(model.magnetEntry)
                    let files = entries.filter { !$0.files.isEmpty }
                    var prios: [UUID: [Int]] = [:]
                    for e in files {
                        var arr = Array(repeating: 4, count: max(e.totalFileEntries, e.files.count))
                        for (i, p) in priorities[e.id] ?? [:] where i < arr.count { arr[i] = p }
                        if arr.contains(where: { $0 != 4 }) { prios[e.id] = arr }
                    }
                    model.add(entries, group: group, savePath: savePath, start: startNow, filePriorities: prios,
                              noSeeding: publicTorrent)
                    if !magnets.isEmpty {
                        model.add(magnets, group: group, savePath: savePath, start: startNow && !magnetsPaused,
                                  noSeeding: publicTorrent)
                        if magnetsPaused {
                            model.inspectorTab = .files
                            model.showInspector = true
                        }
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(entries.allSatisfy { $0.error != nil } && !magnetText.contains("magnet:"))
            }
        }
        .padding(20)
        .frame(width: 640)
        .onAppear {
            entries = pending.entries.filter { if case .file = $0.source { true } else { false } }
            magnetText = pending.entries.compactMap { if case .magnet(let m) = $0.source { m } else { nil } }.joined(separator: "\n")
            shownEntry = entries.first { !$0.files.isEmpty }?.id
            if case .group(let g) = model.sidebarSelection {
                group = g
            } else if let first = pending.entries.first {
                // Group rules (Settings ▸ Automation) pre-select a group so its folder shows here too.
                let source: TorrentSession.AddRequest.Source = switch first.source {
                case .file(let url): .torrentFile(url)
                case .magnet(let link): .magnet(link)
                }
                group = model.features.automation.suggestedGroup(for: source, model: model)
            }
            startNow = model.settings.startWhenAdded
            // Default from Settings ▸ Transfers, but never for torrents marked private.
            publicTorrent = model.settings.publicByDefault && !pending.entries.contains(where: \.isPrivate)
            savePath = model.savePath(for: group)
        }
        .onChange(of: group) { if !customPath { savePath = model.savePath(for: group) } }
    }
}

extension AddTorrentSheet {
    /// File list with a checkbox and priority per file, for the torrent picked in the popup.
    @ViewBuilder
    var fileChooser: some View {
        let withFiles = entries.filter { $0.files.count > 1 }
        if let entry = withFiles.first(where: { $0.id == shownEntry }) ?? withFiles.first {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    if withFiles.count > 1 {
                        Picker("Files of", selection: Binding(get: { entry.id }, set: { shownEntry = $0 })) {
                            ForEach(withFiles) { Text($0.name).lineLimit(1).tag($0.id) }
                        }
                        .frame(maxWidth: 320)
                    } else {
                        Text("Files").font(.headline)
                    }
                    Spacer()
                    Button("All") { setAll(entry, 4) }.controlSize(.small)
                    Button("None") { setAll(entry, 0) }.controlSize(.small)
                }
                Table(entry.files) {
                    TableColumn("") { f in
                        Toggle("", isOn: Binding(
                            get: { priority(entry, f) > 0 },
                            set: { setPriority(entry, f, $0 ? 4 : 0) }))
                        .labelsHidden()
                    }
                    .width(22)
                    TableColumn("File") { f in
                        Text(f.path).lineLimit(1).truncationMode(.head).help(f.path)
                            .foregroundStyle(priority(entry, f) > 0 ? .primary : .secondary)
                    }
                    TableColumn("Size") { f in Text(Fmt.bytes(f.size)).monospacedDigit() }.width(75)
                    TableColumn("Priority") { f in
                        Picker("", selection: Binding(get: { priority(entry, f) }, set: { setPriority(entry, f, $0) })) {
                            Text("Skip").tag(0)
                            Text("Low").tag(1)
                            Text("Normal").tag(4)
                            Text("High").tag(7)
                        }
                        .labelsHidden()
                    }
                    .width(90)
                }
                .frame(height: min(260, CGFloat(entry.files.count) * 24 + 30))
                let chosen = entry.files.filter { priority(entry, $0) > 0 }
                Text("Downloading \(chosen.count) of \(entry.files.count) files · \(Fmt.bytes(chosen.reduce(0) { $0 + $1.size })) of \(Fmt.bytes(entry.files.reduce(0) { $0 + $1.size }))")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    func priority(_ e: PendingAdd.Entry, _ f: PendingAdd.FileChoice) -> Int { priorities[e.id]?[f.index] ?? 4 }

    func setPriority(_ e: PendingAdd.Entry, _ f: PendingAdd.FileChoice, _ p: Int) {
        priorities[e.id, default: [:]][f.index] = p
    }

    func setAll(_ e: PendingAdd.Entry, _ p: Int) {
        priorities[e.id] = Dictionary(uniqueKeysWithValues: e.files.map { ($0.index, p) })
    }
}

struct TransmissionImportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var directory = TransmissionImporter.defaultDirectory
    @State private var plan: TransmissionImporter.Plan?
    @State private var loadError: String?
    @State private var options = TransmissionImporter.Options()
    @State private var running = false
    @State private var progress = (0, 0)
    @State private var report: TransmissionImporter.Report?
    @State private var transmissionRunning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import from Transmission").font(.title2.bold())
            if let report {
                ImportReportView(report: report)
                HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            } else {
                content
            }
        }
        .padding(20)
        .frame(width: 620)
        .onAppear(perform: load)
    }

    @ViewBuilder
    private var content: some View {
        LabeledContent("Transmission data") {
            HStack {
                Text(directory.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Button("Choose…") {
                    if let url = Panels.chooseFolder(title: "Transmission data folder", start: directory.path) {
                        directory = url
                        load()
                    }
                }
            }
        }
        if let loadError {
            Label(loadError, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
        }
        if let plan {
            let complete = plan.items.filter(\.isComplete).count
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(plan.items.count) torrents — \(complete) complete, \(plan.items.count - complete) incomplete")
                    Text("\(Fmt.bytes(plan.items.reduce(0) { $0 + $1.uploaded })) uploaded so far (kept for ratios)")
                        .foregroundStyle(.secondary)
                    if !plan.groups.isEmpty {
                        HStack(spacing: 10) {
                            Text("Groups:")
                            ForEach(plan.groups, id: \.index) { g in
                                HStack(spacing: 4) {
                                    Circle().fill(Color(hex: g.colorHex)).frame(width: 8, height: 8)
                                    Text("\(g.name) (\(plan.items.filter { $0.groupIndex == g.index }.count))")
                                }
                            }
                        }
                    }
                    ForEach(plan.warnings, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Toggle("Seed complete torrents immediately (skip the hash check, verify pieces as they're requested)",
                   isOn: $options.skipHashCheckForComplete)
            Toggle("Import groups and assign torrents to them", isOn: $options.importGroups)
            Toggle("Keep torrents that are paused in Transmission paused", isOn: $options.keepPausedState)
            Toggle("Import preferences (queue, speed limits, ratio, peer limits, encryption)", isOn: $options.importPreferences)
            Text("Transmission's files are only read, never changed. Riptide keeps its own peer port (\(String(model.settings.peerPort)))\(plan.preferences.bindPort.map { "; Transmission used \(String($0))" } ?? "").")
                .font(.caption).foregroundStyle(.secondary)
            if transmissionRunning {
                Label("Transmission is running. Quit it first so both apps don't seed the same torrents with different peer IDs.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            if running {
                ProgressView(value: Double(progress.0), total: Double(max(progress.1, 1))) {
                    Text("Adding \(progress.0) of \(progress.1)…")
                }
            }
            HStack {
                Button("Check Again") { load() }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import \(plan.items.count) Torrents") { run(plan) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(running || plan.items.isEmpty)
            }
        }
    }

    private func load() {
        transmissionRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: TransmissionImporter.bundleID).isEmpty
        do {
            plan = try TransmissionImporter.plan(directory: directory)
            loadError = nil
        } catch {
            plan = nil
            loadError = error.localizedDescription
        }
    }

    private func run(_ plan: TransmissionImporter.Plan) {
        running = true
        Task {
            let r = await model.importFromTransmission(plan, options: options) { done, total in progress = (done, total) }
            running = false
            report = r
        }
    }
}

private struct ImportReportView: View {
    let report: TransmissionImporter.Report
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("\(report.imported) torrents imported", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            Text("• \(report.seedingImmediately) seeding right away without a hash check")
            Text("• \(report.needsCheck) being verified first (incomplete or files changed on disk)")
            if report.alreadyPresent > 0 { Text("• \(report.alreadyPresent) were already in Riptide") }
            if !report.groupsCreated.isEmpty { Text("• Groups created: \(report.groupsCreated.joined(separator: ", "))") }
            if !report.failures.isEmpty {
                Text("Failed:").bold().padding(.top, 4)
                ForEach(Array(report.failures.enumerated()), id: \.offset) { _, f in
                    Text("\(f.name): \(f.error)").font(.caption).foregroundStyle(.red)
                }
            }
        }
    }
}
