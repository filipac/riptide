import AppKit
import SwiftUI
import TorrentKit

/// The Create Torrent window (File ▸ Create Torrent…, ⌘N). The scene sizes the window to this view.
struct CreateTorrentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        CreateTorrentForm(form: model.features.creator.form)
    }
}

private struct CreateTorrentForm: View {
    @Environment(AppModel.self) private var model
    @Bindable var form: CreateTorrentModel
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                contentSection
                trackersSection
                optionsSection
            }
            .formStyle(.grouped)
            .disabled(form.isCreating)
            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(minHeight: 56)
        }
        .frame(width: 600)
        .frame(minHeight: 480, idealHeight: 850)
        .dropDestination(for: URL.self) { urls, _ in
            guard !form.isCreating, let url = urls.first(where: \.isFileURL) else { return false }
            form.setSource(url)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(3)
                    .allowsHitTesting(false)
            }
        }
        .onAppear { form.windowAppeared(model: model) }
    }

    // MARK: Sections

    private var contentSection: some View {
        Section("Content") {
            if let url = form.scanningURL {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Reading “\(url.lastPathComponent)”…").foregroundStyle(.secondary)
                }
            } else if let s = form.source {
                HStack(spacing: 12) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: s.url.path))
                        .resizable()
                        .frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(summary(s)).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Button("Choose…") { form.chooseSource() }
                }
                .help(s.url.path)
                if !s.hiddenFiles.isEmpty { warning(hiddenFilesText(s.hiddenFiles)) }
                LabeledContent("Save as") {
                    HStack {
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(form.output?.lastPathComponent ?? "–")
                            Text(form.output.map { "in " + abbreviated($0.deletingLastPathComponent().path) } ?? "")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 330, alignment: .trailing)
                        .help(form.output?.path ?? "")
                        Button("Change…") { form.chooseOutput() }
                    }
                }
            } else {
                dropZone
            }
            if let error = form.scanError { warning(error, symbol: "xmark.octagon.fill", color: .red) }
        }
    }

    private var dropZone: some View {
        VStack(spacing: 8) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.secondary)
            Text("Drop a file or folder here").foregroundStyle(.secondary)
            Button("Choose File or Folder…") { form.chooseSource() }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
        }
    }

    private var trackersSection: some View {
        Section("Trackers") {
            VStack(alignment: .leading, spacing: 6) {
                editor($form.trackersText, placeholder: "https://tracker.example/announce/passkey")
                HStack(spacing: 12) {
                    Text(tierSummary).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Toggle("Remember", isOn: $form.rememberTrackers)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .help("Fill in these trackers next time. They're kept in the Keychain, since announce URLs contain your passkey.")
                    Menu("Use Trackers From") {
                        // For a torrent without a tracker of your own; also turns Private off.
                        Button("Public Trackers (\(TrackerTiers.publicTrackers.count) open trackers)") { form.usePublicTrackers() }
                        if !form.trackerSets.isEmpty {
                            Divider()
                            ForEach(form.trackerSets) { set in
                                Button(set.label) { form.trackersText = set.text }
                            }
                        }
                    }
                    .menuStyle(.button)
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .font(.caption)
                }
            }
            if !form.invalidTrackers.isEmpty {
                warning("Not a tracker URL: " + form.invalidTrackers.prefix(2).joined(separator: ", ")
                        + (form.invalidTrackers.count > 2 ? " …" : ""), color: .red)
            }
            LabeledContent {
                TextField("Source tag", text: $form.sourceTag, prompt: Text("None"))
                    .labelsHidden()
                    .frame(width: 120)
            } label: {
                Text("Source tag")
                Text("Asked for by some private trackers; it changes the info-hash.")
            }
            Toggle(isOn: $form.isPrivate) {
                Text("Private torrent")
                Text("No DHT, peer exchange or local discovery. Required by private trackers.")
            }
            if form.isPrivate && form.tiers.isEmpty { warning("A private torrent without trackers can't find peers.") }
            if form.isPrivate && form.usesPublicTrackers {
                warning("Public trackers with a private torrent: peers can only be found through these trackers (no DHT or peer exchange).")
            }
        }
    }

    private var optionsSection: some View {
        Section {
            LabeledContent {
                TextField("Web seeds", text: $form.webSeedsText, prompt: Text("None"), axis: .vertical)
                    .labelsHidden()
                    .lineLimit(1...3)
                    .autocorrectionDisabled()
            } label: {
                Text("Web seeds")
                Text("HTTP mirrors of the same files, one per line.")
            }
            if !form.invalidWebSeeds.isEmpty { warning("Web seeds must be http or https URLs.", color: .red) }
            TextField("Comment", text: $form.comment, prompt: Text("None"))
            Picker("Piece size", selection: $form.pieceSize) {
                Text("Automatic: \(pieceText(form.automaticPieceSize))").tag(0)
                Divider()
                ForEach(PieceSize.choices, id: \.self) { size in
                    Text(pieceText(size)).tag(size)
                }
            }
            Picker("Format", selection: $form.format) {
                ForEach(TorrentFormat.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Options")
        } footer: {
            Text(form.format.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Footer

    @ViewBuilder private var footer: some View {
        switch form.phase {
        case .editing, .failed:
            HStack(spacing: 12) {
                if case .failed(let message) = form.phase {
                    Label(message, systemImage: "xmark.octagon.fill").foregroundStyle(.red).lineLimit(2)
                } else if let blocker = form.blocker {
                    Text(blocker).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("Create") { form.create(model: model) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(form.blocker != nil)
            }
        case .creating(let done, let total):
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(done), total: Double(max(total, 1)))
                    Text("Hashing pieces: \(done.formatted()) of \(total.formatted())")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Button("Cancel") { form.cancel(model: model) }
                    .keyboardShortcut(.cancelAction)
            }
        case .created(let created):
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label {
                        Text("Created “\(created.file.lastPathComponent)”").lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    Spacer()
                    Button("Show in Finder") { form.revealCreated() }
                }
                HStack {
                    if created.added {
                        Label("Seeding from \(abbreviated(created.contentFolder.path))", systemImage: "arrow.up.circle")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Picker("Group", selection: $form.seedGroup) {
                            Text("No Group").tag(UUID?.none)
                            ForEach(model.library.groups) { g in
                                Text(g.name).tag(UUID?.some(g.id))
                            }
                        }
                        .fixedSize()
                        Button("Start Seeding") { form.startSeeding(model: model) }
                            .keyboardShortcut(.defaultAction)
                            .help("Add it to Riptide with \(abbreviated(created.contentFolder.path)) as its folder; the files are checked, then seeded.")
                    }
                    Spacer()
                    Button("Create Another") { form.startOver(keepContent: true) }
                }
                if let error = form.seedError { Text(error).font(.callout).foregroundStyle(.red) }
            }
        }
    }

    // MARK: Helpers

    private func editor(_ text: Binding<String>, placeholder: String) -> some View {
        TextEditor(text: text)
            .font(.system(.callout, design: .monospaced))
            .autocorrectionDisabled()
            .scrollContentBackground(.hidden)
            .padding(4)
            .frame(height: 92)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            .overlay(alignment: .topLeading) {
                if text.wrappedValue.isEmpty {
                    Text(placeholder)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .allowsHitTesting(false)
                }
            }
    }

    private func warning(_ text: String, symbol: String = "exclamationmark.triangle.fill", color: Color = .orange) -> some View {
        Label {
            Text(text).font(.callout)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
    }

    private var tierSummary: String {
        let tiers = form.tiers
        let count = tiers.joined().count
        if count == 0 { return "One URL per line; a blank line starts a backup tier." }
        return "\(count) tracker\(count == 1 ? "" : "s") in \(tiers.count) tier\(tiers.count == 1 ? "" : "s")"
            + " (blank line = new tier)"
    }

    private func summary(_ s: SourceSummary) -> String {
        let files = s.isDirectory ? " in \(s.fileCount.formatted()) file\(s.fileCount == 1 ? "" : "s")" : ""
        return Fmt.bytes(s.totalSize) + files + " · " + abbreviated(s.url.deletingLastPathComponent().path)
    }

    private func hiddenFilesText(_ files: [String]) -> String {
        let names = files.prefix(2).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        return "Leaves out \(files.count) hidden file\(files.count == 1 ? "" : "s") (\(names)\(files.count > 2 ? ", …" : "")), "
            + "like qBittorrent: private trackers often reject torrents that contain them."
    }

    private func pieceText(_ size: Int) -> String {
        guard let count = form.pieceCount(size) else { return PieceSize.label(size) }
        return "\(PieceSize.label(size)) · \(count.formatted()) piece\(count == 1 ? "" : "s")"
    }

    private func abbreviated(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
}
