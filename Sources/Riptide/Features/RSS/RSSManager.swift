import SwiftUI
import TorrentKit

/// RSS feeds and auto-download rules. STUB — owned by the RSS agent.
@MainActor
@Observable
final class RSSManager: AppFeature {}

/// The RSS window (Window ▸ RSS Feeds).
struct RSSWindowView: View {
    var body: some View { Text("RSS — not implemented yet").frame(minWidth: 600, minHeight: 400) }
}

/// Settings ▸ RSS tab.
struct RSSSettingsView: View {
    var body: some View { Form { Text("RSS settings") }.formStyle(.grouped) }
}
