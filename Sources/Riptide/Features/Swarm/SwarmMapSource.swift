import Foundation
import TorrentKit

/// What the Swarm Map needs from an app model; the Mac's AppModel and the iPad's PadModel both provide it, so
/// SwarmMapView.swift compiles into both apps unchanged.
@MainActor
protocol SwarmMapSource: AnyObject {
    var torrents: [TorrentStatus] { get }
    /// Torrents with traffic in the last few seconds.
    var transferring: Set<String> { get }
    /// Polled while a map is visible, at `mapRefreshInterval`.
    var mapPeers: [String: [PeerInfo]] { get }
    var mapStatuses: [String: TorrentStatus] { get }
    var mapRefreshInterval: TimeInterval { get }
    var ownAddresses: [InterfaceAddress] { get }
    var totalDownloadRate: Int { get }
    var totalUploadRate: Int { get }
    func setMapRefresh(_ interval: TimeInterval)
    func mapAppeared(focus: String?)
    func mapDisappeared(focus: String?)
    func status(_ id: String) -> TorrentStatus?
    /// The single-torrent map's peers when no fresher map poll has them yet (the inspector's list).
    func focusPeers(_ id: String) -> [PeerInfo]
    /// A torrent node was clicked.
    func openTorrent(_ id: String)
    /// ISO country code for a peer, when a country database is available.
    func country(for ip: String) -> String?
}

#if os(macOS)
extension AppModel: SwarmMapSource {
    func focusPeers(_ id: String) -> [PeerInfo] { details?.id == id ? details?.peers ?? [] : [] }
    func openTorrent(_ id: String) { openInspector(for: [id]) }
    func country(for ip: String) -> String? { features.blocklist.country(for: ip) }
}
#endif
