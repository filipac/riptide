import Foundation

/// A user-defined group of torrents (like Transmission's groups / qBittorrent's categories).
public struct TorrentGroup: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var colorHex: String
    /// Default save folder for torrents added to this group.
    public var savePath: String?

    public init(id: UUID = UUID(), name: String, colorHex: String = "#8E8E93", savePath: String? = nil) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
        self.savePath = savePath
    }

    public static let palette = ["#FF3B30", "#FF9500", "#FFCC00", "#34C759", "#00C7BE", "#007AFF", "#5856D6",
                                 "#AF52DE", "#FF2D55", "#A2845E", "#8E8E93"]
}

public enum SeedLimitMode: String, Codable, CaseIterable, Sendable {
    case global, custom, unlimited
}

/// App-level data per torrent that libtorrent doesn't store.
public struct TorrentMeta: Codable, Hashable, Sendable {
    public var groupID: UUID?
    public var ratioMode: SeedLimitMode = .global
    public var ratioLimit: Double = 2
    public var idleMode: SeedLimitMode = .global
    public var idleMinutes: Int = 30
    /// Set when the app stopped the torrent because a seeding limit was reached.
    public var stoppedBySeedLimit = false
    /// "Public torrent": stop as soon as the download finishes and never seed it.
    public var noSeeding = false
    /// "Priority upload": while this torrent uploads, the others share a small upload budget (`UploadPriority`).
    public var priorityUpload = false
    /// Peers added by hand or with Send to ("ip:port"), retried until the download completes.
    public var manualPeers: [String] = []

    public init(groupID: UUID? = nil) { self.groupID = groupID }

    private enum CodingKeys: String, CodingKey {
        case groupID, ratioMode, ratioLimit, idleMode, idleMinutes, stoppedBySeedLimit, noSeeding, priorityUpload, manualPeers
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        groupID = try? c.decodeIfPresent(UUID.self, forKey: .groupID)
        ratioMode = (try? c.decodeIfPresent(SeedLimitMode.self, forKey: .ratioMode)) ?? .global
        ratioLimit = (try? c.decodeIfPresent(Double.self, forKey: .ratioLimit)) ?? 2
        idleMode = (try? c.decodeIfPresent(SeedLimitMode.self, forKey: .idleMode)) ?? .global
        idleMinutes = (try? c.decodeIfPresent(Int.self, forKey: .idleMinutes)) ?? 30
        stoppedBySeedLimit = (try? c.decodeIfPresent(Bool.self, forKey: .stoppedBySeedLimit)) ?? false
        noSeeding = (try? c.decodeIfPresent(Bool.self, forKey: .noSeeding)) ?? false
        priorityUpload = (try? c.decodeIfPresent(Bool.self, forKey: .priorityUpload)) ?? false
        manualPeers = (try? c.decodeIfPresent([String].self, forKey: .manualPeers)) ?? []
    }
}

public struct LibraryState: Codable, Equatable, Sendable {
    public var groups: [TorrentGroup] = []
    public var torrents: [String: TorrentMeta] = [:]
    public init() {}

    public func group(_ id: UUID?) -> TorrentGroup? { id.flatMap { gid in groups.first { $0.id == gid } } }
    public func groupID(of torrentID: String) -> UUID? { torrents[torrentID]?.groupID }

    public mutating func assign(_ torrentIDs: some Sequence<String>, to groupID: UUID?) {
        for id in torrentIDs { torrents[id, default: TorrentMeta()].groupID = groupID }
    }

    /// Mutate a whole selection in one write to AppModel.library, which persists on change.
    public mutating func clearSeedStops(_ ids: Set<String>) {
        for id in ids where torrents[id]?.stoppedBySeedLimit == true {
            torrents[id]?.stoppedBySeedLimit = false
        }
    }

    public mutating func removeTorrents(_ ids: Set<String>) {
        for id in ids { torrents[id] = nil }
    }

    /// Finds a group by case-insensitive name, creating it when missing.
    @discardableResult
    public mutating func ensureGroup(named name: String, colorHex: String? = nil, savePath: String? = nil) -> UUID {
        if let g = groups.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return g.id }
        let g = TorrentGroup(name: name, colorHex: colorHex ?? TorrentGroup.palette[groups.count % TorrentGroup.palette.count],
                             savePath: savePath)
        groups.append(g)
        return g.id
    }

    public mutating func deleteGroup(_ id: UUID) {
        groups.removeAll { $0.id == id }
        for (k, v) in torrents where v.groupID == id { torrents[k]?.groupID = nil }
    }
}

/// JSON file persistence with atomic writes.
public struct JSONStore<Value: Codable> {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func load() -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    public func save(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}
