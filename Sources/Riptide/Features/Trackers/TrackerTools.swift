import SwiftUI
import TorrentKit

/// Trackers: sidebar section per tracker host, bulk tracker/passkey editing, "remove unregistered".
/// STUB — owned by the Trackers agent.
@MainActor
@Observable
final class TrackerTools: AppFeature {
    /// Torrents whose tracker editor sheet is open (nil = closed). ContentView presents TrackerEditorSheet.
    var editorIDs: Set<String>?

    /// True when `torrent` announces to `host` (SidebarItem.tracker(host)).
    func matches(_ torrent: TorrentStatus, host: String, model: AppModel) -> Bool { false }

    /// Context menu: Edit Trackers…
    func edit(_ ids: Set<String>, model: AppModel) { editorIDs = ids }
}

/// Sidebar section listing trackers (inserted below Groups).
struct TrackerSidebarSection: View {
    var body: some View { EmptyView() }
}

/// Sheet for editing the trackers of the torrents in `model.features.trackers.editorIDs`.
struct TrackerEditorSheet: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack { Text("Edit trackers — not implemented yet"); Button("Close") { model.features.trackers.editorIDs = nil } }
            .padding(30)
    }
}

/// Settings ▸ Trackers tab.
struct TrackerSettingsView: View {
    var body: some View { Form { Text("Tracker settings") }.formStyle(.grouped) }
}
