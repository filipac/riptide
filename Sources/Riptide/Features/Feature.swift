import Foundation
import Observation
import TorrentKit

/// A feature module. Each lives in its own folder under Features/ and owns its state, persistence
/// (a JSON file in `model.stateDirectory`, named after the feature) and views. AppModel calls these hooks;
/// features call AppModel's public API (addTorrent, start, pause, assign, setLocation, session, settings, log…).
@MainActor
protocol AppFeature: AnyObject {
    /// Once, after the engine started and saved torrents were restored.
    func start(model: AppModel)
    /// Every polling tick (~1 s), after `model.torrents` was refreshed.
    func tick(model: AppModel)
    /// Every engine event, after AppModel handled it.
    func handle(_ event: EngineEvent, model: AppModel)
    /// Before the engine shuts down (save state here).
    func stop(model: AppModel)
    /// Sidebar filters contributed by the feature: `SidebarItem.feature(key)`. Return nil for keys you don't own.
    func sidebarFilter(_ key: String, matches torrent: TorrentStatus, model: AppModel) -> Bool?
}

extension AppFeature {
    func start(model: AppModel) {}
    func tick(model: AppModel) {}
    func handle(_ event: EngineEvent, model: AppModel) {}
    func stop(model: AppModel) {}
    func sidebarFilter(_ key: String, matches torrent: TorrentStatus, model: AppModel) -> Bool? { nil }
}

/// Every feature module, created once. Add new modules here.
@MainActor
@Observable
final class FeatureHub {
    let trackers = TrackerTools()          // Features/Trackers
    let seedGoals = SeedGoals()            // Features/Trackers
    let automation = Automation()          // Features/Automation
    let notifications = Notifications()    // Features/Automation
    let webAPI = WebAPIServer()            // Features/WebAPI
    let rss = RSSManager()                 // Features/RSS
    let blocklist = Blocklist()            // Features/Blocklist
    let history = HistoryRecorder()        // Features/History
    let media = MediaTools()               // Features/Media
    let creator = CreatorTools()           // Features/Creator
    let sharing = LocalSharing()           // Features/Sharing

    var all: [AppFeature] { [trackers, seedGoals, automation, notifications, webAPI, rss, blocklist, history, media, creator, sharing] }

    func matches(_ key: String, _ t: TorrentStatus, model: AppModel) -> Bool {
        for f in all { if let r = f.sidebarFilter(key, matches: t, model: model) { return r } }
        return false
    }
}
