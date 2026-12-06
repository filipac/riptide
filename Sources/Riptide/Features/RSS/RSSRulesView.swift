import SwiftUI
import TorrentKit

/// Rules in priority order (the first rule that matches an item downloads it).
struct RSSRuleList: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: UUID?

    private var rss: RSSManager { model.features.rss }

    var body: some View {
        List(selection: $selection) {
            ForEach(rss.rules) { rule in
                HStack(alignment: .firstTextBaseline) {
                    Toggle("", isOn: Binding(get: { rule.enabled }, set: { rss.setRuleEnabled(rule.id, $0) }))
                        .labelsHidden()
                        .toggleStyle(.checkbox)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rule.name.isEmpty ? "Untitled rule" : rule.name).lineLimit(1)
                        Text(summary(rule)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .tag(rule.id)
                .contextMenu {
                    Button("Delete Rule", role: .destructive) { rss.removeRule(rule.id) }
                }
            }
            .onMove { rss.moveRules(from: $0, to: $1) }
        }
        .overlay {
            if rss.rules.isEmpty {
                ContentUnavailableView {
                    Label("No Rules", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("A rule downloads feed items whose titles match it — e.g. every new episode of a show in 1080p.")
                } actions: {
                    Button("New Rule") { selection = rss.addRule() }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 2) {
                Button { selection = rss.addRule() } label: { Image(systemName: "plus").frame(width: 20, height: 18) }
                    .help("New rule")
                Button {
                    if let id = selection { rss.removeRule(id); selection = nil }
                } label: { Image(systemName: "minus").frame(width: 20, height: 18) }
                    .help("Delete the selected rule")
                    .disabled(selection == nil)
                Spacer()
                Text("First matching rule wins · drag to reorder").font(.caption).foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .padding(8)
        }
    }

    private func summary(_ rule: RSSRule) -> String {
        var parts: [String] = []
        let must = rule.mustContain.trimmingCharacters(in: .whitespaces)
        parts.append(must.isEmpty ? "matches nothing yet" : must)
        if !rule.episodeFilter.isEmpty { parts.append(rule.episodeFilter) }
        if let last = rule.lastMatch { parts.append("last \(Fmt.relative(last))") }
        return parts.joined(separator: " · ")
    }
}

/// Edits a copy of the rule; Save applies it (and runs it over the feeds), so half-typed filters
/// never download anything. Switching to another rule keeps the edits.
struct RSSRuleEditor: View {
    @Environment(AppModel.self) private var model
    let ruleID: UUID
    @State private var draft = RSSRule(name: "")
    @State private var loaded = false

    private var rss: RSSManager { model.features.rss }
    private var saved: RSSRule? { rss.rules.first { $0.id == ruleID } }
    private var dirty: Bool { loaded && saved.map { Self.editable($0) != Self.editable(draft) } ?? false }

    /// The user-editable part of a rule (auto-download updates the episode memory and last match meanwhile).
    private static func editable(_ rule: RSSRule) -> RSSRule {
        var r = rule
        r.downloadedEpisodes = []
        r.lastMatch = nil
        return r
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name)
                Toggle("Enabled", isOn: $draft.enabled)
            }
            filterSection
            Section {
                Toggle("Smart episode filter", isOn: $draft.smartEpisodeFilter)
                Toggle("Only items published after \(draft.createdAt.formatted(date: .abbreviated, time: .shortened))",
                       isOn: $draft.onlyNewItems)
                sizeLimit("Minimum size", \.minSize, default: 100)
                sizeLimit("Maximum size", \.maxSize, default: 20_000)
            } header: {
                Text("Conditions")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("The smart filter downloads each episode once (S01E05, 1x05, a season pack or a dated episode); a REPACK or PROPER may replace it once. Items without a size always pass the size limits.")
                    if !draft.downloadedEpisodes.isEmpty {
                        HStack {
                            Text("Remembers \(draft.downloadedEpisodes.count) downloaded episode\(draft.downloadedEpisodes.count == 1 ? "" : "s").")
                            Button("Forget") {
                                rss.forgetEpisodes(of: ruleID)
                                draft.downloadedEpisodes = []
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            feedsSection
            addSection
            previewSection
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                if dirty { Text("Unsaved changes").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("Revert") { if let saved { draft = saved } }.disabled(!dirty)
                Button("Save") { save() }
                    .keyboardShortcut("s")
                    .disabled(!dirty)
            }
            .padding(10)
            .background(.bar)
        }
        .onAppear {
            if let saved { draft = saved }
            loaded = true
        }
        .onDisappear { if dirty { save() } }
    }

    private func save() {
        // Keep the smart filter's memory current (auto-download may have added episodes meanwhile).
        if let saved { draft.downloadedEpisodes = saved.downloadedEpisodes; draft.lastMatch = saved.lastMatch }
        rss.updateRule(draft)
    }

    // MARK: Sections

    private var filterSection: some View {
        Section {
            Toggle("Use regular expressions", isOn: $draft.useRegex)
            TextField("Must contain", text: $draft.mustContain,
                      prompt: Text(draft.useRegex ? "show\\.name.*1080p" : "show name 1080p"))
                .font(.system(.body, design: .monospaced))
            if let e = textError(draft.mustContain) { error(e) }
            TextField("Must not contain", text: $draft.mustNotContain, prompt: Text(draft.useRegex ? "" : "hdr | 720p"))
                .font(.system(.body, design: .monospaced))
            if let e = textError(draft.mustNotContain) { error(e) }
            TextField("Episode filter", text: $draft.episodeFilter, prompt: Text("S01E01-  or  1x01-1x10;2x"))
                .font(.system(.body, design: .monospaced))
            if let e = episodeError { error(e) }
        } header: {
            Text("Filter")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(draft.useRegex
                     ? "Case-insensitive regular expressions, searched anywhere in the title."
                     : "* matches anything, ? one character. Words separated by spaces must all appear (any order); | separates alternatives. Use * alone to match every item.")
                Text("Episodes: S01E05 or 1x05 · ranges 1x05-1x10 · open-ended S01E05- · whole seasons S02 or 2x · several separated by ;")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var feedsSection: some View {
        Section("Feeds") {
            Toggle("All feeds", isOn: Binding(
                get: { draft.feedIDs.isEmpty },
                set: { all in draft.feedIDs = all ? [] : Array(rss.feeds.prefix(1).map(\.id)) }))
                .disabled(rss.feeds.isEmpty)
            if !draft.feedIDs.isEmpty {
                ForEach(rss.feeds) { feed in
                    let on = draft.feedIDs.contains(feed.id)
                    Toggle(feed.displayName, isOn: Binding(
                        get: { on },
                        set: { if $0 { draft.feedIDs.append(feed.id) } else { draft.feedIDs.removeAll { $0 == feed.id } } }))
                        // Unticking the last feed would silently mean "all feeds".
                        .disabled(on && draft.feedIDs.count == 1)
                }
            }
        }
    }

    private var addSection: some View {
        Section("Add As") {
            Picker("Group", selection: $draft.groupID) {
                Text("No Group").tag(UUID?.none)
                ForEach(model.library.groups) { g in
                    HStack { Circle().fill(Color(hex: g.colorHex)).frame(width: 8, height: 8); Text(g.name) }
                        .tag(UUID?.some(g.id))
                }
            }
            LabeledContent("Save to") {
                HStack {
                    Text(draft.savePath ?? model.savePath(for: draft.groupID))
                        .foregroundStyle(draft.savePath == nil ? .secondary : .primary)
                        .lineLimit(1).truncationMode(.middle)
                    Button("Choose…") {
                        if let url = Panels.chooseFolder(title: "Save items from this rule to",
                                                         start: draft.savePath ?? model.savePath(for: draft.groupID)) {
                            draft.savePath = url.path
                        }
                    }
                    if draft.savePath != nil { Button("Use Group’s Folder") { draft.savePath = nil } }
                }
            }
            Toggle("Add paused", isOn: $draft.addPaused)
                .help("Otherwise follows Settings ▸ General ▸ Start transfers when added.")
        }
    }

    @ViewBuilder
    private var previewSection: some View {
        let candidates = rss.preview({ var d = draft; d.downloadedEpisodes = saved?.downloadedEpisodes ?? []; return d }())
        let downloads = candidates.filter { if case .download = $0.result { true } else { false } }.count
        Section {
            if candidates.isEmpty {
                Text(draft.mustContain.trimmingCharacters(in: .whitespaces).isEmpty
                     ? "Fill in “Must contain” to see which items match."
                     : "No item in the feeds’ history matches.")
                    .foregroundStyle(.secondary)
            }
            ForEach(candidates.suffix(150).reversed(), id: \.self) { c in
                HStack(alignment: .firstTextBaseline) {
                    icon(c.result)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.item.title).lineLimit(1).truncationMode(.middle).help(c.item.title)
                        Text(subtitle(c)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        } header: {
            Text("Matching Items")
        } footer: {
            if !candidates.isEmpty {
                Text("\(candidates.count) match\(candidates.count == 1 ? "" : "es"), \(downloads) would download"
                     + (draft.enabled && rss.settings.autoDownload ? " when you save." : " (rule or auto-download is off)."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Helpers

    @ViewBuilder
    private func icon(_ r: RSSRuleMatcher.Result) -> some View {
        switch r {
        case .download: Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
        case .skipped(.alreadyDownloaded): Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
        default: Image(systemName: "minus.circle").foregroundStyle(.secondary)
        }
    }

    private func subtitle(_ c: RSSAutoDownloader.Candidate) -> String {
        var parts = [rss.feed(c.feedID)?.displayName ?? "", c.item.date.formatted(date: .abbreviated, time: .shortened)]
        if let s = c.item.size { parts.append(Fmt.bytes(s)) }
        switch c.result {
        case .download: parts.append(draft.enabled ? "Will download" : "Would download")
        case .skipped(let why): parts.append(why.label)
        case .noMatch: break
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func error(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
    }

    private func textError(_ text: String) -> String? {
        do { _ = try RSSTextFilter(text, regex: draft.useRegex); return nil } catch { return error.localizedDescription }
    }

    private var episodeError: String? {
        let text = draft.episodeFilter.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        do { _ = try RSSEpisodeFilter(text); return nil } catch { return error.localizedDescription }
    }

    /// "[x] Minimum size [ 700 ] MB" bound to an optional byte count.
    private func sizeLimit(_ title: String, _ path: WritableKeyPath<RSSRule, Int64?>, default value: Int64) -> some View {
        HStack {
            Toggle(title, isOn: Binding(
                get: { draft[keyPath: path] != nil },
                set: { draft[keyPath: path] = $0 ? (draft[keyPath: path] ?? value << 20) : nil }))
            Spacer()
            TextField("", value: Binding(
                get: { Int((draft[keyPath: path] ?? value << 20) >> 20) },
                set: { draft[keyPath: path] = Int64(max(0, $0)) << 20 }), format: .number.grouping(.never))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 80)
                .disabled(draft[keyPath: path] == nil)
            Text("MB").foregroundStyle(.secondary)
        }
    }
}
