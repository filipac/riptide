import SwiftUI
import TorrentKit

/// Copy magnet link, export .torrent, create torrents. STUB — owned by the Creator agent.
@MainActor
@Observable
final class CreatorTools: AppFeature {
    func copyMagnets(_ ids: Set<String>, model: AppModel) {}
    func export(_ ids: Set<String>, model: AppModel) {}
}

/// The Create Torrent window (File ▸ Create Torrent…).
struct CreateTorrentView: View {
    var body: some View { Text("Create Torrent — not implemented yet").frame(minWidth: 520, minHeight: 420) }
}
