import Foundation

/// What the Web API needs from the app. The app implements it against AppModel; tests use a fake.
public protocol WebAPIBackend: Sendable {
    /// Everything list/sync endpoints show, taken at one moment.
    func state() async -> WebAPIState
    /// nil when the torrent doesn't exist.
    func files(_ id: String) async -> [TorrentFile]?
    func trackers(_ id: String) async -> [TrackerInfo]?
    func add(_ request: WebAPIAddRequest) async -> WebAPIAddResult
    /// Ids are already resolved and exist; categories were validated by the router.
    func perform(_ command: WebAPICommand) async throws
    func log(_ message: String) async
}

/// One torrent plus the app-level settings qBittorrent reports alongside it.
public struct WebAPITorrent: Sendable, Equatable {
    public var status: TorrentStatus
    /// Riptide group name ("" = none).
    public var category: String
    /// -2 = use the global limit, -1 = unlimited.
    public var ratioLimit: Double
    /// Minutes without upload before seeding stops; -2 = global, -1 = unlimited.
    public var inactiveSeedingTimeLimit: Int
    /// Bytes/s, 0 = unlimited.
    public var downloadLimit: Int
    public var uploadLimit: Int
    public var lastActivity: Date?

    public init(status: TorrentStatus, category: String = "", ratioLimit: Double = -2, inactiveSeedingTimeLimit: Int = -2,
                downloadLimit: Int = 0, uploadLimit: Int = 0, lastActivity: Date? = nil) {
        self.status = status
        self.category = category
        self.ratioLimit = ratioLimit
        self.inactiveSeedingTimeLimit = inactiveSeedingTimeLimit
        self.downloadLimit = downloadLimit
        self.uploadLimit = uploadLimit
        self.lastActivity = lastActivity
    }
}

/// qBittorrent category ⇄ Riptide group.
public struct WebAPICategory: Sendable, Equatable {
    public var name: String
    public var savePath: String
    public init(name: String, savePath: String = "") {
        self.name = name
        self.savePath = savePath
    }
}

public struct WebAPIState: Sendable {
    public var torrents: [WebAPITorrent]
    public var categories: [WebAPICategory]
    public var settings: EngineSettings
    public var counters: SessionCounters
    public var allTimeDownloaded: Int64
    public var allTimeUploaded: Int64
    /// Bytes free on the default download volume, -1 when unknown.
    public var freeSpace: Int64
    /// "connected", "firewalled" or "disconnected".
    public var connectionStatus: String
    public var externalIPv4: String
    public var libtorrentVersion: String

    public init(torrents: [WebAPITorrent] = [], categories: [WebAPICategory] = [], settings: EngineSettings = EngineSettings(),
                counters: SessionCounters = SessionCounters(), allTimeDownloaded: Int64 = 0, allTimeUploaded: Int64 = 0,
                freeSpace: Int64 = -1, connectionStatus: String = "connected", externalIPv4: String = "",
                libtorrentVersion: String = "2.1.0.0") {
        self.torrents = torrents
        self.categories = categories
        self.settings = settings
        self.counters = counters
        self.allTimeDownloaded = allTimeDownloaded
        self.allTimeUploaded = allTimeUploaded
        self.freeSpace = freeSpace
        self.connectionStatus = connectionStatus
        self.externalIPv4 = externalIPv4
        self.libtorrentVersion = libtorrentVersion
    }

    /// Case-insensitive, like Riptide's group names.
    public func category(named name: String) -> WebAPICategory? {
        categories.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }
}

public struct WebAPIAddRequest: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        case magnet(String)
        case torrentFile(Data, name: String)
    }
    public var sources: [Source]
    /// nil = the category's folder or the default folder.
    public var savePath: String?
    /// Created when missing, like qBittorrent does.
    public var category: String?
    /// nil = Riptide's "start when added" setting.
    public var start: Bool?
    public var ratioLimit: Double?
    public var inactiveSeedingTimeLimit: Int?
    public var downloadLimit: Int?
    public var uploadLimit: Int?
    public var sequential = false
    public var addToTopOfQueue = false

    public init(sources: [Source], savePath: String? = nil, category: String? = nil, start: Bool? = nil) {
        self.sources = sources
        self.savePath = savePath
        self.category = category
        self.start = start
    }
}

public struct WebAPIAddResult: Sendable, Equatable {
    /// Ids of added torrents (duplicates count as added: the torrent is there).
    public var added: [String]
    public var failures: [String]
    public init(added: [String] = [], failures: [String] = []) {
        self.added = added
        self.failures = failures
    }
}

public enum WebAPICommand: Sendable, Equatable {
    case start([String])
    case stop([String])
    case setForceStart([String], Bool)
    case delete([String], deleteFiles: Bool)
    case recheck([String])
    case reannounce([String])
    case queue([String], TorrentSession.QueueMove)
    /// "" removes the category.
    case setCategory([String], String)
    case createCategory(name: String, savePath: String)
    case editCategory(name: String, savePath: String)
    case removeCategories([String])
    case setLocation([String], String)
    /// ratio: -2 global, -1 unlimited; minutes likewise. nil = leave unchanged.
    case setShareLimits([String], ratio: Double?, inactiveMinutes: Int?)
    /// libtorrent file indexes and priority (0 = skip, 4 = normal, 6 high, 7 maximum).
    case setFilePriority(String, files: [Int], priority: Int)
    /// Bytes/s, 0 = unlimited; nil = leave unchanged.
    case setSpeedLimits([String], download: Int?, upload: Int?)
    case updateSettings(WebAPISettingsUpdate)
}

/// Failures with qBittorrent's status codes.
public enum WebAPIError: Error, Equatable, Sendable {
    case badRequest(String)
    case forbidden(String)
    case notFound(String)
    case methodNotAllowed
    case conflict(String)
    case unsupportedMediaType(String)

    public var response: WebAPIResponse {
        switch self {
        case .badRequest(let m): .text(m, status: 400)
        case .forbidden(let m): .text(m, status: 403)
        case .notFound(let m): .text(m, status: 404)
        case .methodNotAllowed: .text("Method Not Allowed", status: 405)
        case .conflict(let m): .text(m, status: 409)
        case .unsupportedMediaType(let m): .text(m, status: 415)
        }
    }
}

/// The preferences remote apps may change (app/setPreferences, transfer/set*Limit, alt speed toggle).
/// Peer port and network settings are deliberately not remotely editable.
public struct WebAPISettingsUpdate: Sendable, Equatable {
    public var savePath: String?
    public var startPaused: Bool?
    /// Bytes/s, 0 or less = unlimited.
    public var downloadLimit: Int?
    public var uploadLimit: Int?
    public var altDownloadLimit: Int?
    public var altUploadLimit: Int?
    public var altSpeedEnabled: Bool?
    public var queueingEnabled: Bool?
    public var maxActiveDownloads: Int?
    public var maxActiveUploads: Int?
    public var maxActiveTorrents: Int?
    public var maxRatioEnabled: Bool?
    public var maxRatio: Double?
    public var maxInactiveSeedingTimeEnabled: Bool?
    public var maxInactiveSeedingTime: Int?
    public var dht: Bool?
    public var lsd: Bool?

    public init() {}

    public var isEmpty: Bool { self == WebAPISettingsUpdate() }

    /// From app/setPreferences' `json` object; unknown keys are ignored.
    public init(preferences json: [String: Any]) {
        func int(_ k: String) -> Int? { (json[k] as? NSNumber)?.intValue }
        func double(_ k: String) -> Double? { (json[k] as? NSNumber)?.doubleValue }
        func bool(_ k: String) -> Bool? { (json[k] as? NSNumber)?.boolValue }
        savePath = (json["save_path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        startPaused = bool("add_stopped_enabled") ?? bool("start_paused_enabled")
        downloadLimit = int("dl_limit")
        uploadLimit = int("up_limit")
        altDownloadLimit = int("alt_dl_limit")
        altUploadLimit = int("alt_up_limit")
        queueingEnabled = bool("queueing_enabled")
        maxActiveDownloads = int("max_active_downloads")
        maxActiveUploads = int("max_active_uploads")
        maxActiveTorrents = int("max_active_torrents")
        maxRatioEnabled = bool("max_ratio_enabled")
        maxRatio = double("max_ratio")
        maxInactiveSeedingTimeEnabled = bool("max_inactive_seeding_time_enabled")
        maxInactiveSeedingTime = int("max_inactive_seeding_time")
        dht = bool("dht")
        lsd = bool("lsd")
    }

    public func apply(to s: inout EngineSettings) {
        func kbps(_ bytes: Int) -> Int { max(1, bytes / 1024) }
        if let savePath { s.defaultSavePath = savePath }
        if let startPaused { s.startWhenAdded = !startPaused }
        if let v = downloadLimit {
            s.downloadLimitEnabled = v > 0
            if v > 0 { s.downloadLimitKBps = kbps(v) }
        }
        if let v = uploadLimit {
            s.uploadLimitEnabled = v > 0
            if v > 0 { s.uploadLimitKBps = kbps(v) }
        }
        // Riptide's alternative limits are always finite; "unlimited" keeps the current value.
        if let v = altDownloadLimit, v > 0 { s.altDownloadKBps = kbps(v) }
        if let v = altUploadLimit, v > 0 { s.altUploadKBps = kbps(v) }
        if let altSpeedEnabled { s.altSpeedEnabled = altSpeedEnabled }
        if let queueingEnabled { s.downloadQueueEnabled = queueingEnabled }
        if let v = maxActiveDownloads {
            if v < 0 { s.downloadQueueEnabled = false } else { s.downloadQueueSize = max(1, v) }
        }
        if let v = maxActiveUploads {
            s.seedQueueEnabled = v >= 0
            if v >= 0 { s.seedQueueSize = max(1, v) }
        }
        if let v = maxActiveTorrents {
            s.maxActiveTorrentsEnabled = v >= 0
            if v >= 0 { s.maxActiveTorrents = max(1, v) }
        }
        if let maxRatioEnabled { s.ratioLimitEnabled = maxRatioEnabled }
        if let v = maxRatio {
            if v >= 0 { s.ratioLimit = v } else if maxRatioEnabled == nil { s.ratioLimitEnabled = false }
        }
        if let maxInactiveSeedingTimeEnabled { s.idleLimitEnabled = maxInactiveSeedingTimeEnabled }
        if let v = maxInactiveSeedingTime {
            if v >= 0 { s.idleLimitMinutes = max(1, v) } else if maxInactiveSeedingTimeEnabled == nil { s.idleLimitEnabled = false }
        }
        if let dht { s.dhtEnabled = dht }
        if let lsd { s.lsdEnabled = lsd }
    }
}
