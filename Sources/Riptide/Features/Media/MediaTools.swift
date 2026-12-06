import SwiftUI
import TorrentKit

/// Play (sequential + open in a player) and missing-data handling (detect, Locate…).
/// STUB — owned by the History/Media agent.
@MainActor
@Observable
final class MediaTools: AppFeature {
    func play(_ id: String, model: AppModel) {}
    func locate(_ ids: Set<String>, model: AppModel) {}
}

/// Row in the sidebar's Transfers section (e.g. "Missing files").
struct MissingDataSidebarRow: View {
    var body: some View { EmptyView() }
}
