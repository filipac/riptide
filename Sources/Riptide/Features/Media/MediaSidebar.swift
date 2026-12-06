import SwiftUI
import TorrentKit

/// Sidebar sections for TV shows (seasons appear under the selected show) and movie collections, detected from
/// release names by `MediaCatalog`.
struct MediaSidebarSections: View {
    @Environment(AppModel.self) private var model
    @AppStorage("sidebarShowsExpanded") private var showsExpanded = true
    @AppStorage("sidebarCollectionsExpanded") private var collectionsExpanded = true

    var body: some View {
        let catalog = model.catalog
        if !catalog.shows.isEmpty {
            Section("TV Shows", isExpanded: $showsExpanded) {
                ForEach(catalog.shows) { show in
                    Label(show.name, systemImage: "tv")
                        .badge(show.torrentIDs.count)
                        .tag(SidebarItem.show(show.id))
                        .help(show.seasons.isEmpty ? show.name
                              : "\(show.name): \(show.seasons.count == 1 ? "season" : "seasons") \(show.seasons.map { String($0.number) }.joined(separator: ", "))")
                    // Seasons drop down under the selected show (or while one of its seasons is selected).
                    if show.seasons.count > 1 && isExpanded(show.id) {
                        ForEach(show.seasons) { season in
                            Label("Season \(String(season.number))", systemImage: "number")
                                .badge(season.torrentIDs.count)
                                .padding(.leading, 18)
                                .tag(SidebarItem.season(show.id, season.number))
                        }
                    }
                }
            }
        }
        if !catalog.collections.isEmpty {
            Section("Movie Collections", isExpanded: $collectionsExpanded) {
                ForEach(catalog.collections) { collection in
                    Label(collection.name, systemImage: "film.stack")
                        .badge(collection.torrentIDs.count)
                        .tag(SidebarItem.collection(collection.id))
                }
            }
        }
    }

    private func isExpanded(_ show: String) -> Bool {
        switch model.sidebarSelection {
        case .show(let id): id == show
        case .season(let id, _): id == show
        default: false
        }
    }
}
