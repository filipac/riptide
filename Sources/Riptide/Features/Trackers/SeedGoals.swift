import SwiftUI
import TorrentKit

/// Seeding goals per tracker (hit-and-run protection). STUB — owned by the Trackers agent.
@MainActor
@Observable
final class SeedGoals: AppFeature {}

/// Row in the sidebar's Transfers section (e.g. "Seeding goal not met").
struct SeedGoalSidebarRow: View {
    var body: some View { EmptyView() }
}

/// Row in the inspector's Transfer section showing the torrent's goal progress.
struct SeedGoalInspectorRow: View {
    let torrent: TorrentStatus
    var body: some View { EmptyView() }
}
