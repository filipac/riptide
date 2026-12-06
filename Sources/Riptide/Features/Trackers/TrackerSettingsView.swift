import SwiftUI
import TorrentKit

/// Settings ▸ Trackers tab: seeding goals, unregistered torrents, bulk find & replace in tracker URLs.
struct TrackerSettingsView: View {
    var body: some View {
        Form {
            SeedGoalSettingsSection()
            UnregisteredSection()
            BulkReplaceSection()
        }
        .formStyle(.grouped)
    }
}

private struct UnregisteredSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let tools = model.features.trackers
        let victims = tools.unregisteredTorrents(model: model)
        Section {
            LabeledContent("Reported as unregistered") {
                HStack {
                    Text(victims.isEmpty ? "None" : "\(victims.count) torrent\(victims.count == 1 ? "" : "s")")
                        .foregroundStyle(.secondary)
                    Button("Remove Unregistered…") { tools.confirmRemoveUnregistered(model: model) }
                        .disabled(victims.isEmpty)
                }
            }
        } header: {
            Text("Unregistered torrents")
        } footer: {
            Text("A tracker answers “Unregistered torrent” when the torrent was deleted there; it can't be seeded to that tracker any more. Removing keeps the downloaded files. Paused torrents don't announce, so they're detected once they run.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct BulkReplaceSection: View {
    @Environment(AppModel.self) private var model
    @State private var find = ""
    @State private var replacement = ""
    @State private var matchCase = true
    @State private var showSecrets = false
    @State private var confirming = false
    @State private var working = false
    @State private var result: String?

    var body: some View {
        let tools = model.features.trackers
        let plan = TrackerRewrite.plan(tools.currentLists(model: model), find: find, with: replacement, caseSensitive: matchCase)
        let invalid = plan.filter { !$0.invalidURLs.isEmpty }.count
        let urls = plan.reduce(0) { $0 + $1.renames.count }
        Section {
            TextField("Find", text: $find, prompt: Text("old passkey or domain"))
            TextField("Replace with", text: $replacement, prompt: Text("new passkey or domain"))
            Toggle("Match case", isOn: $matchCase)
            if !find.isEmpty {
                if plan.isEmpty {
                    Text("No tracker URL contains this text.").foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(urls) URL\(urls == 1 ? "" : "s") in \(plan.count) torrent\(plan.count == 1 ? "" : "s")")
                                .fontWeight(.medium)
                            Spacer()
                            Toggle("Show passkeys", isOn: $showSecrets).toggleStyle(.checkbox).controlSize(.small)
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(plan) { change in ChangePreview(change: change, showSecrets: showSecrets) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: min(180, CGFloat(plan.count) * 44))
                        if invalid > 0 {
                            Label("\(invalid) torrent\(invalid == 1 ? "" : "s") would get an invalid tracker URL and will be skipped.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange).font(.caption)
                        }
                    }
                }
            }
            HStack {
                if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button(plan.count - invalid > 0 ? "Replace in \(plan.count - invalid) Torrent\(plan.count - invalid == 1 ? "" : "s")…" : "Replace…") {
                    confirming = true
                }
                .disabled(plan.count - invalid == 0 || working)
            }
        } header: {
            Text("Replace in all tracker URLs")
        } footer: {
            Text("For a new passkey or a tracker's new domain. Plain text, not a pattern. Changed torrents announce right away with their new URLs.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .confirmationDialog("Replace text in the tracker URLs of \(plan.count - invalid) torrent\(plan.count - invalid == 1 ? "" : "s")?",
                            isPresented: $confirming) {
            Button("Replace") { run() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Their tracker lists are replaced and each torrent announces with the new URLs.")
        }
    }

    private func run() {
        working = true
        result = nil
        let (f, r, c) = (find, replacement, matchCase)
        Task {
            let n = await model.features.trackers.replaceInAllURLs(find: f, with: r, caseSensitive: c, model: model)
            working = false
            result = "Updated \(n) torrent\(n == 1 ? "" : "s")."
            find = ""
            replacement = ""
        }
    }
}

private struct ChangePreview: View {
    @Environment(AppModel.self) private var model
    let change: TrackerRewrite.Change
    let showSecrets: Bool

    var body: some View {
        // The first URL that changes stands for the rest (mirrors change the same way).
        let first = change.renames.first
        VStack(alignment: .leading, spacing: 1) {
            Text(model.status(change.torrentID)?.name ?? change.torrentID).lineLimit(1).truncationMode(.middle)
            Text("\(shown(first?.from ?? ""))  →  \(shown(first?.to ?? ""))" + (change.renames.count > 1 ? "  (+\(change.renames.count - 1))" : ""))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(change.invalidURLs.isEmpty ? Color.secondary : Color.red)
                .lineLimit(1).truncationMode(.middle)
        }
    }

    private func shown(_ url: String) -> String { showSecrets ? url : TrackerURL.masked(url) }
}
