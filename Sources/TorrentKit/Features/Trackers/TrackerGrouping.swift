import Foundation

/// Which hosts are one tracker. Hosts listed in the same tier of a torrent are mirrors — libtorrent announces
/// to one of them and falls back to the next — so they are merged across all torrents: FileList's
/// reactor.filelist.io + reactor.thefl.org, SpeedApp's three domains. Tiers with more than `maxMirrorTier`
/// hosts are lists of unrelated public trackers, not mirrors, and merge nothing.
/// An identity is keyed and named by its primary host: the one most often listed first.
public struct TrackerGrouping: Sendable, Equatable {
    public struct Identity: Sendable, Hashable, Identifiable {
        public var id: String { key }
        /// The primary host.
        public let key: String
        /// Primary host first, then its mirrors alphabetically.
        public let hosts: [String]
    }

    public static let maxMirrorTier = 4

    public private(set) var identities: [Identity] = []
    private var keyByHost: [String: String] = [:]
    private var keysByTorrent: [String: Set<String>] = [:]

    public init() {}

    public init(_ lists: [String: [TrackerEntry]]) {
        var parent: [String: String] = [:]
        func root(_ h: String) -> String {
            var x = h
            while let p = parent[x], p != x { x = p }
            return x
        }
        var listedFirst: [String: Int] = [:]
        var torrentsWith: [String: Int] = [:]
        var hostsByTorrent: [String: Set<String>] = [:]

        for (id, list) in lists {
            let entries = list.filter { !$0.host.isEmpty }
            let hosts = Set(entries.map(\.host))
            hostsByTorrent[id] = hosts
            for h in hosts {
                if parent[h] == nil { parent[h] = h }
                torrentsWith[h, default: 0] += 1
            }
            for (_, tier) in Dictionary(grouping: entries, by: \.tier) {
                var seen: [String] = []
                for e in tier where !seen.contains(e.host) { seen.append(e.host) }
                guard seen.count > 1, seen.count <= Self.maxMirrorTier else { continue }
                for h in seen.dropFirst() {
                    let a = root(seen[0]), b = root(h)
                    if a != b { parent[max(a, b)] = min(a, b) }
                }
            }
            // libtorrent lists trackers by tier; the first one is what the torrent announces to first.
            if let first = entries.enumerated().min(by: { ($0.element.tier, $0.offset) < ($1.element.tier, $1.offset) }) {
                listedFirst[first.element.host, default: 0] += 1
            }
        }

        let components = Dictionary(grouping: parent.keys, by: root)
        for (_, members) in components {
            let primary = members.max { a, b in
                (listedFirst[a] ?? 0, torrentsWith[a] ?? 0, b) < (listedFirst[b] ?? 0, torrentsWith[b] ?? 0, a)
            }!
            let hosts = [primary] + members.filter { $0 != primary }.sorted()
            identities.append(Identity(key: primary, hosts: hosts))
            for h in members { keyByHost[h] = primary }
        }
        identities.sort { $0.key < $1.key }
        for (id, hosts) in hostsByTorrent {
            keysByTorrent[id] = Set(hosts.compactMap { keyByHost[$0] })
        }
    }

    /// The identity key (primary host) for any of its hosts.
    public func key(forHost host: String) -> String? { keyByHost[host.lowercased()] }

    public func identity(_ key: String) -> Identity? { identities.first { $0.key == key } }

    /// The trackers a torrent announces to (empty = no trackers); nil when its list isn't known.
    public func keys(of torrentID: String) -> Set<String>? { keysByTorrent[torrentID] }
}
