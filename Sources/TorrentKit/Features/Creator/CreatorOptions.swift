import Foundation

/// Tracker lists as typed in the Create Torrent window: one URL per line, a blank line starts a new tier
/// (the convention qBittorrent and Transmission use). Trackers in a tier are mirrors; later tiers are backups.
public enum TrackerTiers {
    public static func parse(_ text: String) -> [[String]] {
        var tiers: [[String]] = []
        var current: [String] = []
        var seen = Set<String>()
        // "\r\n" is one Character, so Windows line endings split the same way.
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if !current.isEmpty { tiers.append(current) }
                current = []
            } else if seen.insert(line).inserted {
                current.append(line)
            }
        }
        if !current.isEmpty { tiers.append(current) }
        return tiers
    }

    public static func format(_ tiers: [[String]]) -> String {
        tiers.map { $0.joined(separator: "\n") }.joined(separator: "\n\n")
    }

    /// URLs separated by newlines or spaces (web seeds), de-duplicated.
    public static func urls(in text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isWhitespace).map(String.init).filter { seen.insert($0).inserted }
    }

    /// Long-running open trackers for torrents made without a tracker of your own. Each is its own tier, so
    /// clients announce to all of them rather than treating them as mirrors; the HTTP one covers networks that
    /// block UDP. Public torrents also find peers through DHT and peer exchange.
    public static let publicTrackers = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.demonii.com:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://tracker.dler.org:6969/announce",
        "udp://open.tracker.cl:1337/announce",
        "http://tracker.opentrackr.org:1337/announce",
    ]

    /// `publicTrackers` in the editor's format: one tier per tracker.
    public static var publicTrackersText: String { publicTrackers.joined(separator: "\n\n") }

    public static func isAnnounceURL(_ s: String) -> Bool { hasHost(s, schemes: ["http", "https", "udp", "ws", "wss"]) }
    public static func isWebSeedURL(_ s: String) -> Bool { hasHost(s, schemes: ["http", "https"]) }

    private static func hasHost(_ s: String, schemes: Set<String>) -> Bool {
        guard let c = URLComponents(string: s), let scheme = c.scheme?.lowercased(), let host = c.host else { return false }
        return schemes.contains(scheme) && !host.isEmpty
    }

    /// Rebuilds tiers from libtorrent's flat (url, tier) list, e.g. to reuse an existing torrent's trackers.
    public static func tiers(from entries: [(url: String, tier: Int)]) -> [[String]] {
        Dictionary(grouping: entries, by: \.tier).sorted { $0.key < $1.key }.map { $0.value.map(\.url) }
    }

    /// Distinct tracker lists among `lists`, most used first (ties by host names). Empty lists are skipped.
    public static func commonSets(_ lists: [[[String]]], limit: Int = 12) -> [(tiers: [[String]], count: Int)] {
        var counts: [[[String]]: Int] = [:]
        for l in lists where !l.isEmpty { counts[l, default: 0] += 1 }
        return counts.map { (tiers: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : hosts($0.tiers).joined() < hosts($1.tiers).joined() }
            .prefix(limit).map { $0 }
    }

    /// Host names in order of appearance, for labels that mustn't show the passkey in the URL path.
    public static func hosts(_ tiers: [[String]]) -> [String] {
        var seen = Set<String>()
        return tiers.joined().compactMap { URLComponents(string: $0)?.host }.filter { seen.insert($0).inserted }
    }
}

public enum PieceSize {
    public static let minimum = 16 * 1024
    /// Sizes offered in the picker: 16 KiB … 64 MiB.
    public static let choices: [Int] = (14...26).map { 1 << $0 }
    /// Automatic sizes stop here; larger pieces trouble some older clients.
    public static let automaticMaximum = 16 * 1024 * 1024
    /// Automatic choice keeps the torrent at or below this many pieces. That reproduces the table private
    /// trackers publish (1 GiB → 512 KiB, 2 GiB → 1 MiB, 8 GiB → 4 MiB, 16 GiB+ → 16 MiB) and keeps
    /// .torrent files small without making pieces so large that partial downloads waste much.
    public static let targetPieceCount: Int64 = 2048

    /// The smallest power of two (16 KiB … 16 MiB) giving at most `targetPieceCount` pieces.
    public static func automatic(for totalSize: Int64) -> Int {
        var size = minimum
        while size < automaticMaximum, pieces(totalSize, size) > targetPieceCount { size <<= 1 }
        return size
    }

    /// Pieces the torrent will have. v2 and hybrid torrents start every file on a piece boundary
    /// (hybrid pads the v1 view to match), so each file rounds up on its own.
    public static func pieceCount(fileSizes: [Int64], pieceSize: Int, format: TorrentFormat) -> Int {
        guard pieceSize > 0 else { return 0 }
        switch format {
        case .v1: return Int(pieces(fileSizes.reduce(0, +), pieceSize))
        case .hybrid, .v2: return Int(fileSizes.reduce(0) { $0 + pieces($1, pieceSize) })
        }
    }

    public static func label(_ size: Int) -> String {
        size >= 1 << 20 ? "\(size >> 20) MiB" : "\(size >> 10) KiB"
    }

    private static func pieces(_ bytes: Int64, _ size: Int) -> Int64 { (max(0, bytes) + Int64(size) - 1) / Int64(size) }
}

public enum TorrentFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case hybrid, v1, v2

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .hybrid: "Hybrid"
        case .v1: "v1"
        case .v2: "v2"
        }
    }

    public var summary: String {
        switch self {
        case .hybrid: "Hybrid carries v1 and v2 hashes, so every client can use it."
        case .v1: "v1 is classic BitTorrent. Pick it when a tracker rejects v2 or hybrid torrents (many private trackers do)."
        case .v2: "v2 uses SHA-256 and per-file hashes, but older clients and many trackers can't use it."
        }
    }

    public var engineFormat: TorrentSession.CreateOptions.Format {
        switch self {
        case .hybrid: .hybrid
        case .v1: .v1
        case .v2: .v2
        }
    }
}

/// What the Create Torrent window remembers between uses (creator.json). The tracker list itself is not
/// here: announce URLs carry passkeys, so the app keeps it in the Keychain and this only records that it did.
public struct CreatorPreferences: Codable, Equatable, Sendable {
    public var sourceTag = ""
    public var isPrivate = false
    public var format: TorrentFormat = .hybrid
    public var rememberTrackers = true
    public var hasSavedTrackers = false
    /// Group last used for "Start Seeding".
    public var seedGroup: UUID?

    public init() {}

    private enum CodingKeys: String, CodingKey { case sourceTag, isPrivate, format, rememberTrackers, hasSavedTrackers, seedGroup }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sourceTag = (try? c.decodeIfPresent(String.self, forKey: .sourceTag)) ?? ""
        isPrivate = (try? c.decodeIfPresent(Bool.self, forKey: .isPrivate)) ?? false
        format = (try? c.decodeIfPresent(TorrentFormat.self, forKey: .format)) ?? .hybrid
        rememberTrackers = (try? c.decodeIfPresent(Bool.self, forKey: .rememberTrackers)) ?? true
        hasSavedTrackers = (try? c.decodeIfPresent(Bool.self, forKey: .hasSavedTrackers)) ?? false
        seedGroup = try? c.decodeIfPresent(UUID.self, forKey: .seedGroup)
    }
}
