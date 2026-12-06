import Foundation

/// Totals Riptide has transferred across launches (like Transmission's stats.json).
public struct AllTimeStats: Codable, Equatable, Sendable {
    public var uploaded: Int64 = 0
    public var downloaded: Int64 = 0
    public var sessions = 0
    public var activeSeconds: Double = 0
    public var since = Date()
    /// Session counters already folded into the totals (reset when a new session starts).
    public var accountedUploaded: Int64 = 0
    public var accountedDownloaded: Int64 = 0

    public init() {}

    public var ratio: Double { Statistics.ratio(uploaded: uploaded, downloaded: downloaded) }

    /// Call when the engine starts: counters restart from zero.
    public mutating func beginSession() {
        sessions += 1
        accountedUploaded = 0
        accountedDownloaded = 0
    }

    /// Folds the growth of the (cumulative, per-session) counters into the totals.
    public mutating func absorb(_ c: SessionCounters) {
        if c.uploadedPayload >= accountedUploaded { uploaded += c.uploadedPayload - accountedUploaded }
        if c.downloadedPayload >= accountedDownloaded { downloaded += c.downloadedPayload - accountedDownloaded }
        accountedUploaded = c.uploadedPayload
        accountedDownloaded = c.downloadedPayload
    }
}

/// Lifetime totals another client recorded (read-only), e.g. Transmission before the migration.
public struct TransferHistory: Equatable, Sendable {
    public var uploaded: Int64
    public var downloaded: Int64
    public var sessions: Int
    public var activeSeconds: Int64
    public var filesAdded: Int
    public var ratio: Double { Statistics.ratio(uploaded: uploaded, downloaded: downloaded) }

    /// ~/Library/Application Support/Transmission/stats.json
    public static func transmission(directory: URL = TransmissionImporter.defaultDirectory) -> TransferHistory? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("stats.json")),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func n(_ k: String) -> Int64 { (d[k] as? NSNumber)?.int64Value ?? 0 }
        return TransferHistory(uploaded: n("uploaded-bytes"), downloaded: n("downloaded-bytes"),
                               sessions: Int(n("session-count")), activeSeconds: n("seconds-active"),
                               filesAdded: Int(n("files-added")))
    }
}

public enum Statistics {
    public static func ratio(uploaded: Int64, downloaded: Int64) -> Double {
        downloaded > 0 ? Double(uploaded) / Double(downloaded) : (uploaded > 0 ? .infinity : 0)
    }

    public struct Totals: Equatable, Sendable {
        public var torrents = 0
        public var size: Int64 = 0
        public var uploaded: Int64 = 0
        public var downloaded: Int64 = 0
        public var seeding = 0
        public var downloading = 0
        public var transferringNow = 0
        public var seedingSeconds: Int64 = 0
        public var ratio: Double { Statistics.ratio(uploaded: uploaded, downloaded: downloaded) }
    }

    public struct GroupTotals: Identifiable, Equatable, Sendable {
        public var id: String { group?.id.uuidString ?? "none" }
        public var group: TorrentGroup?
        public var totals: Totals
    }

    /// Lifetime totals over the library (per-torrent counters include history imported from Transmission).
    /// "Downloaded" counts what each torrent downloaded, or its size when it arrived complete.
    public static func totals(_ torrents: [TorrentStatus], transferring: Set<String> = []) -> Totals {
        var t = Totals()
        for s in torrents {
            t.torrents += 1
            t.size += s.totalWanted
            t.uploaded += s.uploaded
            t.downloaded += s.downloaded > 0 ? s.downloaded : s.totalWantedDone
            if s.activity == .seeding { t.seeding += 1 }
            if s.activity == .downloading || s.activity == .downloadingMetadata { t.downloading += 1 }
            if transferring.contains(s.id) { t.transferringNow += 1 }
            t.seedingSeconds += s.seedingSeconds
        }
        return t
    }

    public static func byGroup(_ torrents: [TorrentStatus], library: LibraryState,
                               transferring: Set<String> = []) -> [GroupTotals] {
        var buckets: [UUID?: [TorrentStatus]] = [:]
        for s in torrents { buckets[library.groupID(of: s.id), default: []].append(s) }
        var rows = library.groups.compactMap { g in
            buckets[g.id].map { GroupTotals(group: g, totals: totals($0, transferring: transferring)) }
        }
        if let ungrouped = buckets[nil] { rows.append(GroupTotals(group: nil, totals: totals(ungrouped, transferring: transferring))) }
        return rows
    }

    public static func topUploaders(_ torrents: [TorrentStatus], limit: Int = 5) -> [TorrentStatus] {
        Array(torrents.sorted { $0.uploaded > $1.uploaded }.prefix(limit))
    }
}
