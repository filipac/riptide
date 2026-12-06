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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(entries.isEmpty ? "Add Magnet Link" : "Add \(entries.count) Torrent\(entries.count == 1 ? "" : "s")")
                .font(.headline)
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
                .frame(minHeight: 80, maxHeight: 200)
            }
            TextField("Paste magnet links (one per line)", text: $magnetText, axis: .vertical)
                .lineLimit(2...5)
                .font(.system(.body, design: .monospaced))
            Form {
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
            }
            .formStyle(.columns)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    let magnets = magnetText.split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { $0.hasPrefix("magnet:") }
                        .map(model.magnetEntry)
                    model.add(entries + magnets, group: group, savePath: savePath, start: startNow)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(entries.allSatisfy { $0.error != nil } && !magnetText.contains("magnet:"))
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            entries = pending.entries.filter { if case .file = $0.source { true } else { false } }
            magnetText = pending.entries.compactMap { if case .magnet(let m) = $0.source { m } else { nil } }.joined(separator: "\n")
            if case .group(let g) = model.sidebarSelection { group = g }
            startNow = model.settings.startWhenAdded
            savePath = model.savePath(for: group)
        }
        .onChange(of: group) { if !customPath { savePath = model.savePath(for: group) } }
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
