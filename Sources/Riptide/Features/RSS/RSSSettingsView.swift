import SwiftUI
import TorrentKit

/// Settings ▸ RSS tab.
struct RSSSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var confirmClear = false

    var body: some View {
        @Bindable var rss = model.features.rss
        Form {
            Section {
                Toggle("Download matching items automatically", isOn: $rss.settings.autoDownload)
            } header: {
                Text("Auto-Download")
            } footer: {
                Text("When off, feeds still refresh and rules still mark matching items, but nothing is added.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Feeds") {
                Picker("Refresh feeds every", selection: $rss.settings.refreshMinutes) {
                    ForEach(RSSFormat.intervals, id: \.self) { Text(RSSFormat.interval($0)).tag($0) }
                }
                Picker("Items kept per feed", selection: $rss.settings.maxItemsPerFeed) {
                    ForEach([50, 100, 200, 500, 1000], id: \.self) { Text(String($0)).tag($0) }
                }
                LabeledContent("Subscriptions") {
                    HStack {
                        Text("\(rss.feeds.count) feed\(rss.feeds.count == 1 ? "" : "s"), \(rss.rules.count) rule\(rss.rules.count == 1 ? "" : "s")")
                            .foregroundStyle(.secondary)
                        Button("Open RSS Feeds…") { openWindow(id: "rss") }
                    }
                }
            }
            Section {
                LabeledContent("Downloaded from feeds") {
                    HStack {
                        Text("\(rss.downloads.count) item\(rss.downloads.count == 1 ? "" : "s")").foregroundStyle(.secondary)
                        Button("Clear History…") { confirmClear = true }.disabled(rss.downloads.isEmpty)
                    }
                }
                if !rss.downloads.isEmpty {
                    ForEach(rss.downloads.suffix(5).reversed(), id: \.self) { d in
                        LabeledContent(d.title) {
                            Text(d.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                    }
                }
            } header: {
                Text("History")
            } footer: {
                Text("Riptide remembers what it added from feeds so nothing is downloaded twice, even after you remove the torrent.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Clear the RSS download history?", isPresented: $confirmClear) {
            Button("Clear History", role: .destructive) { rss.clearDownloadHistory() }
        } message: {
            Text("Items still in the feeds may be downloaded again by rules without the smart episode filter.")
        }
    }
}
