import ActivityKit
import Foundation

/// The Lock Screen Live Activity for downloads (shared by the app, which starts and updates it, and the
/// RiptideLiveActivity widget extension, which draws it). Keep ContentState small: ActivityKit caps it at 4 KB.
struct DownloadActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// The torrent's name, or "3 torrents".
        var title: String
        var count: Int
        /// Wanted bytes downloaded / wanted in total, over the torrents shown.
        var done: Int64
        var total: Int64
        var downRate: Int
        var upRate: Int
        var peers: Int
        /// When the download should finish at the current speed (drawn as a live countdown); nil = unknown.
        var finishes: Date?
        /// All of them finished: the activity's final state.
        var finished: Bool

        var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    }
}
