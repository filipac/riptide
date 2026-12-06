import SwiftUI
import TorrentKit

/// qBittorrent-compatible Web API (for Sonarr/Radarr/Prowlarr and remote apps). STUB — owned by the Web API agent.
@MainActor
@Observable
final class WebAPIServer: AppFeature {}

/// Settings ▸ Remote tab.
struct WebAPISettingsView: View {
    var body: some View { Form { Text("Web API settings") }.formStyle(.grouped) }
}
