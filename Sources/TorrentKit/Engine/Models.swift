import Foundation

public enum TorrentActivity: String, Sendable, CaseIterable {
    case checking, downloadingMetadata, downloading, seeding, paused, queued, error, moving

    public var label: String {
        switch self {
        case .checking: "Checking"
        case .downloadingMetadata: "Fetching metadata"
        case .downloading: "Downloading"
        case .seeding: "Seeding"
        case .paused: "Paused"
        case .queued: "Queued"
        case .error: "Error"
        case .moving: "Moving"
        }
    }
}

/// Snapshot of one torrent, refreshed by `TorrentSession.statuses()`.
public struct TorrentStatus: Identifiable, Sendable, Hashable {
    public let id: String
    public var name: String
    public var savePath: String
    public var error: String
    public var currentTracker: String
    public var rawState: Int32
    public var isPaused: Bool
    public var isAutoManaged: Bool
    public var isSequential: Bool
    public var hasMetadata: Bool
    public var isSeeding: Bool
    public var isFinished: Bool
    public var isMovingStorage: Bool
    public var isSeedMode: Bool
    public var progress: Double
    public var totalSize: Int64
    public var totalWanted: Int64
    public var totalWantedDone: Int64
    public var totalDone: Int64
    public var uploaded: Int64
    public var downloaded: Int64
    public var downloadRate: Int
    public var uploadRate: Int
    public var connectedSeeds: Int
    public var connectedPeers: Int
    public var swarmSeeds: Int
    public var swarmPeers: Int
    public var scrapeComplete: Int
    public var scrapeIncomplete: Int
    public var addedDate: Date
    public var completedDate: Date?
    public var seedingSeconds: Int64
    public var activeSeconds: Int64
    public var fileCount: Int
    public var queuePosition: Int
    /// The private flag (private trackers: no DHT/PEX, seeding expected). False until metadata is known.
    public var isPrivate: Bool

    public init(id: String, name: String, savePath: String = "", error: String = "", currentTracker: String = "",
                rawState: Int32 = 3, isPaused: Bool = false, isAutoManaged: Bool = true, isSequential: Bool = false,
                hasMetadata: Bool = true, isSeeding: Bool = false, isFinished: Bool = false,
                isMovingStorage: Bool = false, isSeedMode: Bool = false, progress: Double = 0, totalSize: Int64 = 0,
                totalWanted: Int64 = 0, totalWantedDone: Int64 = 0, totalDone: Int64 = 0, uploaded: Int64 = 0,
                downloaded: Int64 = 0, downloadRate: Int = 0, uploadRate: Int = 0, connectedSeeds: Int = 0,
                connectedPeers: Int = 0, swarmSeeds: Int = 0, swarmPeers: Int = 0, scrapeComplete: Int = -1,
                scrapeIncomplete: Int = -1, addedDate: Date = Date(), completedDate: Date? = nil,
                seedingSeconds: Int64 = 0, activeSeconds: Int64 = 0, fileCount: Int = 1, queuePosition: Int = -1,
                isPrivate: Bool = false) {
        self.id = id
        self.name = name
        self.savePath = savePath
        self.error = error
        self.currentTracker = currentTracker
        self.rawState = rawState
        self.isPaused = isPaused
        self.isAutoManaged = isAutoManaged
        self.isSequential = isSequential
        self.hasMetadata = hasMetadata
        self.isSeeding = isSeeding
        self.isFinished = isFinished
        self.isMovingStorage = isMovingStorage
        self.isSeedMode = isSeedMode
        self.progress = progress
        self.totalSize = totalSize
        self.totalWanted = totalWanted
        self.totalWantedDone = totalWantedDone
        self.totalDone = totalDone
        self.uploaded = uploaded
        self.downloaded = downloaded
        self.downloadRate = downloadRate
        self.uploadRate = uploadRate
        self.connectedSeeds = connectedSeeds
        self.connectedPeers = connectedPeers
        self.swarmSeeds = swarmSeeds
        self.swarmPeers = swarmPeers
        self.scrapeComplete = scrapeComplete
        self.scrapeIncomplete = scrapeIncomplete
        self.addedDate = addedDate
        self.completedDate = completedDate
        self.seedingSeconds = seedingSeconds
        self.activeSeconds = activeSeconds
        self.fileCount = fileCount
        self.queuePosition = queuePosition
        self.isPrivate = isPrivate
    }

    public var activity: TorrentActivity {
        if !error.isEmpty { return .error }
        if isMovingStorage { return .moving }
        if isPaused { return isAutoManaged ? .queued : .paused }
        switch rawState {
        case 1, 7: return .checking
        case 2: return .downloadingMetadata
        case 4, 5: return .seeding
        default: return isFinished ? .seeding : .downloading
        }
    }

    /// libtorrent's rates are moving averages that decay for several seconds after transfers stop. Show 0 once
    /// a torrent is paused, or (for downloads) has nothing left to fetch, so finished torrents don't linger as
    /// "downloading" in the list, the Active filter, totals or the prioritize-downloads cap.
    static func shownRate(_ raw: Int, paused: Bool, nothingLeft: Bool) -> Int {
        paused || nothingLeft ? 0 : raw
    }

    /// Finished downloading at or after `date` (imported torrents keep their original finish date).
    public func completed(since date: Date) -> Bool {
        guard let completedDate, remaining == 0 else { return false }
        return completedDate >= date
    }

    /// Bytes still needed for the selected files.
    public var remaining: Int64 { max(0, totalWanted - totalWantedDone) }

    /// Seconds until done at the current rate, nil when stalled or done.
    public var eta: Int? {
        guard remaining > 0, downloadRate > 0, activity == .downloading else { return nil }
        return Int(remaining / Int64(downloadRate))
    }

    /// Upload / download, using the selected size when nothing was downloaded
    /// (torrents that were added already complete).
    public var ratio: Double {
        let base = downloaded > 0 ? downloaded : totalWantedDone
        guard base > 0 else { return uploaded > 0 ? .infinity : 0 }
        return Double(uploaded) / Double(base)
    }

    /// Forced torrents run outside the queue.
    public var isForced: Bool { !isPaused && !isAutoManaged }
    public var isActive: Bool { downloadRate > 1024 || uploadRate > 1024 }
}

public struct TorrentFile: Identifiable, Sendable, Hashable {
    public var id: Int { index }
    public let index: Int
    public let path: String
    public let size: Int64
    public let downloaded: Int64
    public let priority: Int
    public var progress: Double { size > 0 ? Double(downloaded) / Double(size) : 1 }
}

public struct TrackerInfo: Identifiable, Sendable, Hashable {
    public enum Status: Int32, Sendable { case notContacted = 0, working, updating, error, skipped }
    /// The result of announcing from one local address (libtorrent announces once per listen socket).
    public struct Endpoint: Sendable, Hashable {
        public let localAddress: String
        public let status: Status
        public let message: String
    }
    public var id: String { url }
    public let url: String
    public let tier: Int
    public let status: Status
    public let message: String
    public let seeds: Int
    public let peers: Int
    public let downloaded: Int
    public let endpoints: [Endpoint]

    public var host: String { URL(string: url)?.host ?? url }

    static func parseEndpoints(_ raw: String) -> [Endpoint] {
        raw.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count >= 2, let code = Int32(parts[1]) else { return nil }
            return Endpoint(localAddress: String(parts[0]), status: Status(rawValue: code) ?? .notContacted,
                            message: parts.count > 2 ? String(parts[2]) : "")
        }
    }
}

public struct PeerInfo: Identifiable, Sendable, Hashable {
    public var id: String { "\(ip):\(port)" }
    public let ip: String
    public let port: Int
    public let client: String
    public let progress: Double
    public let downloadRate: Int
    public let uploadRate: Int
    public let totalDownload: Int64
    public let totalUpload: Int64
    public let isSeed: Bool
    public let isUTP: Bool
    public let isEncrypted: Bool
    public let isIncoming: Bool
}

public struct TorrentFileInfo: Sendable, Hashable {
    public let id: String
    public let name: String
    public let totalSize: Int64
    public let fileCount: Int
    public let isPrivate: Bool
    public let comment: String
}

public enum StartMode: Int32, Sendable {
    case queued = 0, paused = 1, forced = 2
}

public enum EngineEvent: Sendable, Equatable {
    public enum SocketKind: Sendable, Equatable { case tcp, utp, other }
    public enum MappingTransport: String, Sendable, Equatable { case natpmp = "NAT-PMP", upnp = "UPnP" }
    public enum MappingProtocol: String, Sendable, Equatable { case tcp = "TCP", udp = "UDP", none = "" }

    case torrentFinished(id: String)
    case torrentRemoved(id: String)
    case metadataReceived(id: String)
    case torrentError(id: String, message: String)
    case fileError(id: String, message: String)
    /// `message` is the tracker's own reason when it sent one ("Unregistered torrent").
    case trackerError(id: String, url: String, message: String)
    case trackerReply(id: String, url: String)
    case listenSucceeded(address: String, port: Int, socket: SocketKind)
    case listenFailed(address: String, port: Int, socket: SocketKind, errorCode: Int, message: String)
    case portMapped(transport: MappingTransport, protocol: MappingProtocol, externalPort: Int, localAddress: String)
    case portMapFailed(transport: MappingTransport, localAddress: String, message: String)
    case externalAddress(String)
    case storageMoved(id: String, path: String)
    case storageMoveFailed(id: String, message: String)
    case sessionStats(SessionCounters)
}

/// libtorrent session counters, cumulative since the engine started.
public struct SessionCounters: Sendable, Equatable, Codable {
    public var dhtNodes = 0
    public var uploadedPayload: Int64 = 0
    public var downloadedPayload: Int64 = 0
    public var uploadedTotal: Int64 = 0
    public var downloadedTotal: Int64 = 0
    public var connectedPeers = 0
    public init() {}
}

public enum EngineError: Error, LocalizedError, Equatable {
    case message(String)
    public var errorDescription: String? {
        switch self { case .message(let m): m }
    }
}
