import Foundation

/// A subscribed feed plus its bounded item history.
public struct RSSFeed: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    /// Full URL including any passkey. Never log or show it unmasked (`SecretMasker`).
    public var url: String
    /// User-given name; empty = the feed's own title.
    public var name: String
    /// Minutes between refreshes; nil = the global interval.
    public var refreshMinutes: Int?
    public var enabled: Bool
    /// The feed's own `<title>`.
    public var title: String?
    public var lastRefresh: Date?
    public var lastAttempt: Date?
    /// Masked error text of the last failed refresh.
    public var lastError: String?
    public var consecutiveFailures: Int
    /// Newest first, at most `RSSSettings.maxItemsPerFeed`.
    public var items: [RSSItem]

    public init(id: UUID = UUID(), url: String, name: String = "", refreshMinutes: Int? = nil, enabled: Bool = true) {
        self.id = id
        self.url = url
        self.name = name
        self.refreshMinutes = refreshMinutes
        self.enabled = enabled
        title = nil
        lastRefresh = nil
        lastAttempt = nil
        lastError = nil
        consecutiveFailures = 0
        items = []
    }

    public var displayName: String {
        if !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        if let title, !title.isEmpty { return title }
        return SecretMasker.mask(url)
    }

    public var unreadCount: Int { items.lazy.filter { !$0.read }.count }

    private enum CodingKeys: String, CodingKey {
        case id, url, name, refreshMinutes, enabled, title, lastRefresh, lastAttempt, lastError, consecutiveFailures, items
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        url = try c.decode(String.self, forKey: .url)
        name = c.value(.name, "")
        refreshMinutes = c.value(.refreshMinutes, nil)
        enabled = c.value(.enabled, true)
        title = c.value(.title, nil)
        lastRefresh = c.value(.lastRefresh, nil)
        lastAttempt = c.value(.lastAttempt, nil)
        lastError = c.value(.lastError, nil)
        consecutiveFailures = c.value(.consecutiveFailures, 0)
        items = c.value(.items, [])
    }
}

/// One feed entry (RSS `<item>` / Atom `<entry>`) as kept in the history.
public struct RSSItem: Codable, Identifiable, Hashable, Sendable {
    public struct Enclosure: Codable, Hashable, Sendable {
        public var url: String
        public var type: String?
        public var length: Int64?
        public init(url: String, type: String? = nil, length: Int64? = nil) {
            self.url = url
            self.type = type
            self.length = length
        }
    }

    /// Stable key within a feed: guid, else link, else enclosure URL, else title.
    public var id: String
    public var title: String
    public var link: String?
    public var guid: String?
    public var enclosure: Enclosure?
    public var published: Date?
    /// Plain-text description (tags stripped).
    public var summary: String?
    /// Lowercase hex v1 info-hash when the feed or a magnet link names it.
    public var infoHash: String?
    public var size: Int64?
    public var magnet: String?
    public var firstSeen: Date
    public var read: Bool

    public init(id: String, title: String, link: String? = nil, guid: String? = nil, enclosure: Enclosure? = nil,
                published: Date? = nil, summary: String? = nil, infoHash: String? = nil, size: Int64? = nil,
                magnet: String? = nil, firstSeen: Date = Date(), read: Bool = false) {
        self.id = id
        self.title = title
        self.link = link
        self.guid = guid
        self.enclosure = enclosure
        self.published = published
        self.summary = summary
        self.infoHash = infoHash
        self.size = size
        self.magnet = magnet
        self.firstSeen = firstSeen
        self.read = read
    }

    /// What to add: a magnet link, or the URL of a .torrent file. Private trackers usually put the
    /// passkey'd download URL in `<link>` (FileList) or in an enclosure.
    public enum Source: Hashable, Sendable {
        case magnet(String)
        case torrentURL(String)
    }

    public var downloadSource: Source? {
        if let magnet { return .magnet(magnet) }
        if let e = enclosure, !e.url.isEmpty, e.isTorrentLike { return .torrentURL(e.url) }
        if let link, !link.isEmpty { return .torrentURL(link) }
        if let e = enclosure, !e.url.isEmpty { return .torrentURL(e.url) }
        return nil
    }

    /// The date the item counts as published (feeds without dates: when Riptide first saw it).
    public var date: Date { published ?? firstSeen }
}

extension RSSItem.Enclosure {
    /// Enclosures can also be images or audio; only treat torrent-ish ones as the download.
    var isTorrentLike: Bool {
        guard let type = type?.lowercased(), !type.isEmpty else { return true }
        return type.contains("bittorrent") || type.contains("octet-stream") || url.lowercased().contains(".torrent")
    }
}

/// An auto-download rule, modelled after qBittorrent's RSS downloader.
public struct RSSRule: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    /// Empty = every feed.
    public var feedIDs: [UUID]
    /// Wildcards (`*`, `?`), whitespace = AND, `|` = OR; or a regular expression when `useRegex`.
    /// Empty matches nothing (use `*` for everything), so a half-written rule can't grab a whole feed.
    public var mustContain: String
    public var mustNotContain: String
    public var useRegex: Bool
    /// `S01E01-`, `1x01-1x10;2x`, … (`EpisodeFilter`); empty = off.
    public var episodeFilter: String
    /// Don't download an episode twice; REPACK/PROPER may replace it once.
    public var smartEpisodeFilter: Bool
    public var minSize: Int64?
    public var maxSize: Int64?
    /// Only items published after `createdAt`.
    public var onlyNewItems: Bool
    public var createdAt: Date
    public var groupID: UUID?
    /// nil = the group's folder or the default download folder.
    public var savePath: String?
    public var addPaused: Bool
    /// Episode keys already grabbed by this rule (smart filter), e.g. "S01E05", "S01E05-REPACK".
    public var downloadedEpisodes: [String]
    public var lastMatch: Date?

    public init(id: UUID = UUID(), name: String, enabled: Bool = true, feedIDs: [UUID] = [], mustContain: String = "",
                mustNotContain: String = "", useRegex: Bool = false, episodeFilter: String = "",
                smartEpisodeFilter: Bool = true, minSize: Int64? = nil, maxSize: Int64? = nil, onlyNewItems: Bool = true,
                createdAt: Date = Date(), groupID: UUID? = nil, savePath: String? = nil, addPaused: Bool = false) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.feedIDs = feedIDs
        self.mustContain = mustContain
        self.mustNotContain = mustNotContain
        self.useRegex = useRegex
        self.episodeFilter = episodeFilter
        self.smartEpisodeFilter = smartEpisodeFilter
        self.minSize = minSize
        self.maxSize = maxSize
        self.onlyNewItems = onlyNewItems
        self.createdAt = createdAt
        self.groupID = groupID
        self.savePath = savePath
        self.addPaused = addPaused
        downloadedEpisodes = []
        lastMatch = nil
    }

    public func applies(to feedID: UUID) -> Bool { feedIDs.isEmpty || feedIDs.contains(feedID) }

    private enum CodingKeys: String, CodingKey {
        case id, name, enabled, feedIDs, mustContain, mustNotContain, useRegex, episodeFilter, smartEpisodeFilter,
             minSize, maxSize, onlyNewItems, createdAt, groupID, savePath, addPaused, downloadedEpisodes, lastMatch
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = c.value(.name, "")
        enabled = c.value(.enabled, true)
        feedIDs = c.value(.feedIDs, [])
        mustContain = c.value(.mustContain, "")
        mustNotContain = c.value(.mustNotContain, "")
        useRegex = c.value(.useRegex, false)
        episodeFilter = c.value(.episodeFilter, "")
        smartEpisodeFilter = c.value(.smartEpisodeFilter, true)
        minSize = c.value(.minSize, nil)
        maxSize = c.value(.maxSize, nil)
        onlyNewItems = c.value(.onlyNewItems, true)
        createdAt = c.value(.createdAt, Date())
        groupID = c.value(.groupID, nil)
        savePath = c.value(.savePath, nil)
        addPaused = c.value(.addPaused, false)
        downloadedEpisodes = c.value(.downloadedEpisodes, [])
        lastMatch = c.value(.lastMatch, nil)
    }
}

public struct RSSSettings: Codable, Hashable, Sendable {
    /// Minutes between refreshes for feeds without their own interval.
    public var refreshMinutes = 30
    public var maxItemsPerFeed = 100
    public var autoDownload = true

    public static let minimumRefreshMinutes = 5

    public init() {}

    private enum CodingKeys: String, CodingKey { case refreshMinutes, maxItemsPerFeed, autoDownload }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        refreshMinutes = c.value(.refreshMinutes, 30)
        maxItemsPerFeed = c.value(.maxItemsPerFeed, 100)
        autoDownload = c.value(.autoDownload, true)
    }
}

/// Something Riptide added from a feed. Kept so nothing is grabbed twice across launches, even after
/// the item scrolled out of the feed's history or the torrent was removed.
public struct RSSDownloadRecord: Codable, Hashable, Sendable {
    public var feedID: UUID
    public var itemID: String
    public var title: String
    public var infoHash: String?
    public var ruleID: UUID?
    public var date: Date

    public init(feedID: UUID, itemID: String, title: String, infoHash: String?, ruleID: UUID?, date: Date = Date()) {
        self.feedID = feedID
        self.itemID = itemID
        self.title = title
        self.infoHash = infoHash
        self.ruleID = ruleID
        self.date = date
    }
}

/// Everything in rss.json.
public struct RSSState: Codable, Equatable, Sendable {
    public var feeds: [RSSFeed] = []
    public var rules: [RSSRule] = []
    public var settings = RSSSettings()
    /// Oldest first, bounded by `maxDownloadRecords`.
    public var downloads: [RSSDownloadRecord] = []

    public static let maxDownloadRecords = 5000

    public init() {}

    private enum CodingKeys: String, CodingKey { case feeds, rules, settings, downloads }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        feeds = c.value(.feeds, [])
        rules = c.value(.rules, [])
        settings = c.value(.settings, RSSSettings())
        downloads = c.value(.downloads, [])
    }
}

extension KeyedDecodingContainer {
    /// Tolerant decode: a missing or malformed field falls back to its default, so adding fields
    /// later doesn't throw away a user's feeds and rules.
    fileprivate func value<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
}
