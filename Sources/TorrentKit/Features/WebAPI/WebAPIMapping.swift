import Foundation

/// qBittorrent's torrent states (TorrentState in its source), derived the way qBittorrent's
/// TorrentImpl::updateState does from the same libtorrent flags.
public enum QBTorrentState: String, Sendable, CaseIterable {
    case error, missingFiles
    case uploading, stoppedUP, queuedUP, stalledUP, checkingUP, forcedUP
    case downloading, metaDL, forcedMetaDL, stoppedDL, queuedDL, stalledDL, checkingDL, forcedDL
    case checkingResumeData, moving

    public init(_ t: TorrentStatus) {
        // libtorrent: paused + auto-managed = waiting in the queue; paused alone = stopped by the user.
        let stopped = t.isPaused && !t.isAutoManaged
        let queued = t.isPaused && t.isAutoManaged
        let finished = t.hasMetadata && (t.isFinished || t.isSeeding || t.rawState == 4 || t.rawState == 5)
        if t.rawState == 7 { self = .checkingResumeData; return }
        if t.isMovingStorage { self = .moving; return }
        if !t.error.isEmpty { self = Self.isMissingFiles(t.error) ? .missingFiles : .error; return }
        if !t.hasMetadata {
            self = stopped ? .stoppedDL : queued ? .queuedDL : t.isForced ? .forcedMetaDL : .metaDL
            return
        }
        if t.rawState == 1 && !stopped { self = finished ? .checkingUP : .checkingDL; return }
        if finished {
            self = stopped ? .stoppedUP : queued ? .queuedUP : t.isForced ? .forcedUP : t.uploadRate > 0 ? .uploading : .stalledUP
        } else {
            self = stopped ? .stoppedDL : queued ? .queuedDL : t.isForced ? .forcedDL : t.downloadRate > 0 ? .downloading : .stalledDL
        }
    }

    static func isMissingFiles(_ error: String) -> Bool {
        let e = error.lowercased()
        return e.contains("no such file") || e.contains("missing")
    }

    /// WebAPI < 2.11 (qBittorrent 4.x) called the stopped states "paused".
    public func name(legacy: Bool) -> String {
        guard legacy else { return rawValue }
        switch self {
        case .stoppedUP: return "pausedUP"
        case .stoppedDL: return "pausedDL"
        default: return rawValue
        }
    }

    public var isDownloading: Bool {
        [.downloading, .metaDL, .forcedMetaDL, .stalledDL, .checkingDL, .stoppedDL, .queuedDL, .forcedDL].contains(self)
    }
    public var isUploading: Bool { [.uploading, .stalledUP, .checkingUP, .queuedUP, .forcedUP].contains(self) }
    public var isCompleted: Bool { [.uploading, .stalledUP, .checkingUP, .stoppedUP, .queuedUP, .forcedUP].contains(self) }
    public var isStopped: Bool { self == .stoppedUP || self == .stoppedDL }
    public var isChecking: Bool { [.checkingUP, .checkingDL, .checkingResumeData].contains(self) }
    public var isErrored: Bool { self == .error || self == .missingFiles }
    public var isStalled: Bool { self == .stalledUP || self == .stalledDL }

    func isActive(uploadRate: Int) -> Bool {
        switch self {
        case .stalledDL: uploadRate > 0
        case .metaDL, .forcedMetaDL, .downloading, .forcedDL, .uploading, .forcedUP, .moving: true
        default: false
        }
    }

    /// torrents/info `filter=`.
    public func matches(filter: String, uploadRate: Int) -> Bool {
        switch filter {
        case "downloading": isDownloading
        case "seeding": isUploading
        case "completed": isCompleted
        case "paused", "stopped": isStopped
        case "resumed", "running": !isStopped
        case "active": isActive(uploadRate: uploadRate)
        case "inactive": !isActive(uploadRate: uploadRate)
        case "stalled": isStalled
        case "stalled_uploading": self == .stalledUP
        case "stalled_downloading": self == .stalledDL
        case "checking": isChecking
        case "moving": self == .moving
        case "errored": isErrored
        default: true
        }
    }
}

/// What Riptide reports as its qBittorrent version: the identity's when it is a qBittorrent preset,
/// otherwise the default preset's (clients gate features on these numbers).
public struct WebAPIVersion: Sendable, Equatable {
    public let major: Int, minor: Int, patch: Int

    public init(identity: ClientIdentity) {
        let parsed = Self.parse(identity.userAgent) ?? Self.parse(ClientIdentity.default.userAgent) ?? (5, 3, 1)
        (major, minor, patch) = parsed
    }

    static func parse(_ userAgent: String) -> (Int, Int, Int)? {
        guard userAgent.hasPrefix("qBittorrent/") else { return nil }
        let nums = userAgent.dropFirst("qBittorrent/".count).split(separator: ".").compactMap { Int($0) }
        guard nums.count == 3 else { return nil }
        return (nums[0], nums[1], nums[2])
    }

    /// app/version, e.g. "v5.3.1".
    public var app: String { "v\(major).\(minor).\(patch)" }

    /// app/webapiVersion as the matching qBittorrent series reports it.
    public var webAPI: String {
        switch (major, minor) {
        case (5..., _): "2.11.4"
        case (4, 6): "2.9.3"
        case (4, 5): "2.8.19"
        case (4, 4): "2.8.5"
        default: "2.8.3"
        }
    }

    /// qBittorrent 4.x said "paused" where 5.x says "stopped".
    public var legacyStateNames: Bool { major < 5 }
}

/// Riptide values → qBittorrent's JSON shapes (field names and types as qBittorrent 5.x sends them).
public enum WebAPIMapping {
    /// qBittorrent's eta for "unknown/infinite" (100 days).
    static let maxETA = 8_640_000
    /// qBittorrent caps ratios here instead of sending infinity.
    static let maxRatio = 9999.0

    /// qBittorrent's torrent id: the v1 hash, or the v2 hash truncated to 40 characters.
    public static func hash(_ id: String) -> String { String(id.lowercased().prefix(40)) }

    static func timestamp(_ date: Date?) -> Int { date.map { Int($0.timeIntervalSince1970) } ?? -1 }

    static func contentPath(_ t: TorrentStatus) -> String {
        guard !t.name.isEmpty else { return t.savePath }
        return (t.savePath as NSString).appendingPathComponent(t.name)
    }

    static func magnetURI(_ t: TorrentStatus) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let xt = t.id.count == 64 ? "urn:btmh:1220\(t.id)" : "urn:btih:\(t.id)"
        var s = "magnet:?xt=\(xt)"
        if !t.name.isEmpty { s += "&dn=\(t.name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
        if !t.currentTracker.isEmpty { s += "&tr=\(t.currentTracker.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
        return s
    }

    static func ratio(_ t: TorrentStatus) -> Double { t.ratio.isFinite ? min(t.ratio, maxRatio) : maxRatio }

    static func effectiveRatioLimit(_ t: WebAPITorrent, _ s: EngineSettings) -> Double {
        if t.ratioLimit >= 0 { return t.ratioLimit }
        return t.ratioLimit == -2 && s.ratioLimitEnabled ? s.ratioLimit : -1
    }

    static func effectiveInactiveLimit(_ t: WebAPITorrent, _ s: EngineSettings) -> Int {
        if t.inactiveSeedingTimeLimit >= 0 { return t.inactiveSeedingTimeLimit }
        return t.inactiveSeedingTimeLimit == -2 && s.idleLimitEnabled ? s.idleLimitMinutes : -1
    }

    static func lastActivity(_ t: WebAPITorrent) -> Int {
        timestamp(t.lastActivity ?? t.status.completedDate ?? t.status.addedDate)
    }

    /// One entry of torrents/info and sync/maindata.
    public static func torrentInfo(_ wt: WebAPITorrent, settings: EngineSettings, legacy: Bool) -> [String: WebAPIJSON] {
        let t = wt.status
        let state = QBTorrentState(t)
        let content = contentPath(t)
        return [
            "added_on": .int(timestamp(t.addedDate)),
            "amount_left": .int64(t.remaining),
            "auto_tmm": false,
            "availability": -1.0,
            "category": .string(wt.category),
            "comment": "",
            "completed": .int64(t.totalWantedDone),
            "completion_on": .int(timestamp(t.completedDate)),
            "content_path": .string(content),
            "dl_limit": .int(wt.downloadLimit),
            "dlspeed": .int(t.downloadRate),
            "download_path": "",
            "downloaded": .int64(t.downloaded),
            "downloaded_session": 0,
            "eta": .int(t.eta.map { min($0, maxETA) } ?? maxETA),
            "f_l_piece_prio": false,
            "force_start": .bool(t.isForced),
            "has_metadata": .bool(t.hasMetadata),
            "hash": .string(hash(t.id)),
            "inactive_seeding_time_limit": .int(wt.inactiveSeedingTimeLimit),
            "infohash_v1": .string(t.id.count == 40 ? t.id : ""),
            "infohash_v2": .string(t.id.count == 64 ? t.id : ""),
            "last_activity": .int(lastActivity(wt)),
            "magnet_uri": .string(magnetURI(t)),
            "max_inactive_seeding_time": .int(effectiveInactiveLimit(wt, settings)),
            "max_ratio": .double(effectiveRatioLimit(wt, settings)),
            "max_seeding_time": -1,
            "name": .string(t.name),
            "num_complete": .int(t.scrapeComplete >= 0 ? t.scrapeComplete : t.swarmSeeds),
            "num_incomplete": .int(t.scrapeIncomplete >= 0 ? t.scrapeIncomplete : t.swarmPeers),
            "num_leechs": .int(max(0, t.connectedPeers - t.connectedSeeds)),
            "num_seeds": .int(t.connectedSeeds),
            "popularity": 0.0,
            // qBittorrent: 1-based queue position for queued downloads, 0 otherwise.
            "priority": .int(t.queuePosition >= 0 ? t.queuePosition + 1 : 0),
            "private": false,
            "progress": .double(t.progress),
            "ratio": .double(ratio(t)),
            "ratio_limit": .double(wt.ratioLimit),
            "reannounce": 0,
            "root_path": .string(t.fileCount > 1 ? content : ""),
            "save_path": .string(t.savePath),
            "seeding_time": .int64(t.seedingSeconds),
            "seeding_time_limit": -2,
            "seen_complete": .int(t.completedDate.map { Int($0.timeIntervalSince1970) } ?? 0),
            "seq_dl": .bool(t.isSequential),
            "size": .int64(t.totalWanted),
            "state": .string(state.name(legacy: legacy)),
            "super_seeding": false,
            "tags": "",
            "time_active": .int64(t.activeSeconds),
            "total_size": .int64(t.totalSize),
            "tracker": .string(t.currentTracker),
            "trackers_count": .int(t.currentTracker.isEmpty ? 0 : 1),
            "up_limit": .int(wt.uploadLimit),
            "uploaded": .int64(t.uploaded),
            "uploaded_session": 0,
            "upspeed": .int(t.uploadRate),
        ]
    }

    public static func properties(_ wt: WebAPITorrent, settings: EngineSettings) -> WebAPIJSON {
        let t = wt.status
        let elapsed = max(1, t.activeSeconds)
        return .object([
            "addition_date": .int(timestamp(t.addedDate)),
            "comment": "",
            "completion_date": .int(timestamp(t.completedDate)),
            "created_by": "",
            "creation_date": -1,
            "dl_limit": .int(wt.downloadLimit),
            "dl_speed": .int(t.downloadRate),
            "dl_speed_avg": .int64(t.downloaded / elapsed),
            "download_path": "",
            "eta": .int(t.eta.map { min($0, maxETA) } ?? maxETA),
            "has_metadata": .bool(t.hasMetadata),
            "hash": .string(hash(t.id)),
            "infohash_v1": .string(t.id.count == 40 ? t.id : ""),
            "infohash_v2": .string(t.id.count == 64 ? t.id : ""),
            "is_private": false,
            "isPrivate": false,
            "last_seen": .int(t.isSeeding ? Int(Date().timeIntervalSince1970) : -1),
            "name": .string(t.name),
            "nb_connections": .int(t.connectedPeers),
            "nb_connections_limit": .int(settings.perTorrentMaxConnectionsEnabled ? settings.perTorrentMaxConnections : -1),
            "peers": .int(max(0, t.connectedPeers - t.connectedSeeds)),
            "peers_total": .int(t.scrapeIncomplete >= 0 ? t.scrapeIncomplete : t.swarmPeers),
            "piece_size": -1,
            "pieces_have": -1,
            "pieces_num": -1,
            "popularity": 0.0,
            "progress": .double(t.progress),
            "reannounce": 0,
            "save_path": .string(t.savePath),
            "seeding_time": .int64(t.seedingSeconds),
            "seeds": .int(t.connectedSeeds),
            "seeds_total": .int(t.scrapeComplete >= 0 ? t.scrapeComplete : t.swarmSeeds),
            "share_ratio": .double(ratio(t)),
            "time_elapsed": .int64(t.activeSeconds),
            "total_downloaded": .int64(t.downloaded),
            "total_downloaded_session": 0,
            "total_size": .int64(t.totalSize),
            "total_uploaded": .int64(t.uploaded),
            "total_uploaded_session": 0,
            "total_wasted": 0,
            "up_limit": .int(wt.uploadLimit),
            "up_speed": .int(t.uploadRate),
            "up_speed_avg": .int64(t.uploaded / elapsed),
        ])
    }

    /// qBittorrent priorities: 0 skip, 1 normal, 6 high, 7 maximum. Riptide uses libtorrent's 0–7 (4 = normal).
    public static func qbFilePriority(libtorrent p: Int) -> Int {
        switch p {
        case 0: 0
        case 6: 6
        case 7: 7
        default: 1
        }
    }

    public static func libtorrentFilePriority(qb p: Int) -> Int? {
        switch p {
        case 0: 0
        case 1: 4
        case 6: 6
        case 7: 7
        default: nil
        }
    }

    /// torrents/files. qBittorrent indexes skip pad files, which is the order the bridge lists files in.
    public static func files(_ files: [TorrentFile], only indexes: Set<Int>? = nil) -> WebAPIJSON {
        .array(files.enumerated().compactMap { i, f in
            if let indexes, !indexes.contains(i) { return nil }
            return .object([
                "availability": .double(f.progress),
                "index": .int(i),
                "is_seed": .bool(f.progress >= 1),
                "name": .string(f.path),
                "piece_range": [0, 0],
                "priority": .int(qbFilePriority(libtorrent: f.priority)),
                "progress": .double(f.progress),
                "size": .int64(f.size),
            ])
        })
    }

    /// torrents/trackers, with qBittorrent's DHT/PeX/LSD pseudo-entries first.
    public static func trackers(_ list: [TrackerInfo], settings: EngineSettings) -> WebAPIJSON {
        func pseudo(_ name: String, enabled: Bool) -> WebAPIJSON {
            .object(["msg": enabled ? "" : "This torrent is private", "num_downloaded": 0, "num_leeches": 0,
                     "num_peers": 0, "num_seeds": 0, "status": .int(enabled ? 2 : 0), "tier": -1,
                     "url": .string(name)])
        }
        var out: [WebAPIJSON] = [
            pseudo("** [DHT] **", enabled: settings.dhtEnabled),
            pseudo("** [PeX] **", enabled: true),
            pseudo("** [LSD] **", enabled: settings.lsdEnabled),
        ]
        for tr in list {
            // qBittorrent: 0 disabled, 1 not contacted, 2 working, 3 updating, 4 not working.
            let status: Int = switch tr.status {
            case .working: 2
            case .updating: 3
            case .error: 4
            case .notContacted, .skipped: 1
            }
            out.append(.object([
                "msg": .string(tr.message), "num_downloaded": .int(tr.downloaded), "num_leeches": .int(tr.peers),
                "num_peers": .int(tr.peers), "num_seeds": .int(tr.seeds), "status": .int(status),
                "tier": .int(tr.tier), "url": .string(tr.url),
            ]))
        }
        return .array(out)
    }

    public static func categories(_ list: [WebAPICategory]) -> WebAPIJSON {
        .object(Dictionary(list.map { ($0.name, WebAPIJSON.object(["name": .string($0.name), "savePath": .string($0.savePath)])) },
                           uniquingKeysWith: { a, _ in a }))
    }

    static func globalLimits(_ s: EngineSettings) -> (down: Int, up: Int) {
        if s.altSpeedEnabled {
            return (SpeedLimits.bytesPerSecond(kbps: s.altDownloadKBps), SpeedLimits.bytesPerSecond(kbps: s.altUploadKBps))
        }
        return (s.downloadLimitEnabled ? SpeedLimits.bytesPerSecond(kbps: s.downloadLimitKBps) : 0,
                s.uploadLimitEnabled ? SpeedLimits.bytesPerSecond(kbps: s.uploadLimitKBps) : 0)
    }

    public static func transferInfo(_ state: WebAPIState) -> [String: WebAPIJSON] {
        let limits = globalLimits(state.settings)
        return [
            "connection_status": .string(state.connectionStatus),
            "dht_nodes": .int(state.counters.dhtNodes),
            "dl_info_data": .int64(state.counters.downloadedPayload),
            "dl_info_speed": .int(state.torrents.reduce(0) { $0 + $1.status.downloadRate }),
            "dl_rate_limit": .int(limits.down),
            "last_external_address_v4": .string(state.externalIPv4),
            "last_external_address_v6": "",
            "up_info_data": .int64(state.counters.uploadedPayload),
            "up_info_speed": .int(state.torrents.reduce(0) { $0 + $1.status.uploadRate }),
            "up_rate_limit": .int(limits.up),
        ]
    }

    /// sync/maindata `server_state`.
    public static func serverState(_ state: WebAPIState) -> WebAPIJSON {
        var s = transferInfo(state)
        let ratio = Statistics.ratio(uploaded: state.allTimeUploaded, downloaded: state.allTimeDownloaded)
        s.merge([
            "alltime_dl": .int64(state.allTimeDownloaded),
            "alltime_ul": .int64(state.allTimeUploaded),
            "average_time_queue": 0,
            "free_space_on_disk": .int64(state.freeSpace),
            "global_ratio": .string(String(format: "%.2f", ratio.isFinite ? ratio : maxRatio)),
            "queued_io_jobs": 0,
            "queueing": .bool(state.settings.downloadQueueEnabled),
            "read_cache_hits": "0",
            "read_cache_overload": "0",
            "refresh_interval": 1500,
            "total_buffers_size": 0,
            "total_peer_connections": .int(state.counters.connectedPeers),
            "total_queued_size": 0,
            "total_wasted_session": 0,
            "use_alt_speed_limits": .bool(state.settings.altSpeedEnabled),
            "use_subcategories": false,
            "write_cache_overload": "0",
        ]) { a, _ in a }
        return .object(s)
    }

    /// app/preferences: the subset clients read (Sonarr/Radarr check save_path, ratio limits, queueing, dht).
    public static func preferences(_ s: EngineSettings, config: WebAPIConfig) -> WebAPIJSON {
        let limits = (down: s.downloadLimitEnabled ? SpeedLimits.bytesPerSecond(kbps: s.downloadLimitKBps) : 0,
                      up: s.uploadLimitEnabled ? SpeedLimits.bytesPerSecond(kbps: s.uploadLimitKBps) : 0)
        let encryption = switch s.encryption {
        case .enabled: 0
        case .required: 1
        case .disabled: 2
        }
        return .object([
            "add_stopped_enabled": .bool(!s.startWhenAdded),
            "add_to_top_of_queue": false,
            "alt_dl_limit": .int(SpeedLimits.bytesPerSecond(kbps: s.altDownloadKBps)),
            "alt_up_limit": .int(SpeedLimits.bytesPerSecond(kbps: s.altUploadKBps)),
            "announce_to_all_tiers": true,
            "announce_to_all_trackers": false,
            "anonymous_mode": false,
            "auto_delete_mode": 0,
            "auto_tmm_enabled": false,
            "autorun_enabled": false,
            "bittorrent_protocol": .int(s.utpEnabled ? 0 : 1),
            "bypass_auth_subnet_whitelist_enabled": false,
            "bypass_local_auth": .bool(config.bypassLocalhost),
            "category_changed_tmm_enabled": false,
            "create_subfolder_enabled": true,
            "current_network_interface": .string(s.networkInterface == EngineSettings.allInterfaces ? "" : s.networkInterface ?? ""),
            "dht": .bool(s.dhtEnabled),
            "dl_limit": .int(limits.down),
            "dont_count_slow_torrents": .bool(s.ignoreStalledTorrents),
            "encryption": .int(encryption),
            "excluded_file_names_enabled": false,
            "export_dir": "",
            "export_dir_fin": "",
            "incomplete_files_ext": false,
            "listen_port": .int(s.peerPort),
            "locale": "en",
            "lsd": .bool(s.lsdEnabled),
            "max_active_downloads": .int(s.downloadQueueEnabled ? s.downloadQueueSize : -1),
            "max_active_torrents": .int(s.maxActiveTorrentsEnabled ? s.maxActiveTorrents : -1),
            "max_active_uploads": .int(s.seedQueueEnabled ? s.seedQueueSize : -1),
            "max_connec": .int(s.globalMaxConnectionsEnabled ? s.globalMaxConnections : -1),
            "max_connec_per_torrent": .int(s.perTorrentMaxConnectionsEnabled ? s.perTorrentMaxConnections : -1),
            // qBittorrent reports -1 when a limit is off; Riptide only stops (action 0), never removes.
            "max_inactive_seeding_time": .int(s.idleLimitEnabled ? s.idleLimitMinutes : -1),
            "max_inactive_seeding_time_enabled": .bool(s.idleLimitEnabled),
            "max_ratio": .double(s.ratioLimitEnabled ? s.ratioLimit : -1),
            "max_ratio_act": 0,
            "max_ratio_enabled": .bool(s.ratioLimitEnabled),
            "max_seeding_time": -1,
            "max_seeding_time_enabled": false,
            "max_uploads": .int(s.globalUploadSlotsEnabled ? s.globalUploadSlots : -1),
            "max_uploads_per_torrent": .int(s.perTorrentUploadSlotsEnabled ? s.perTorrentUploadSlots : -1),
            "pex": true,
            "preallocate_all": false,
            "queueing_enabled": .bool(s.downloadQueueEnabled),
            "random_port": false,
            "save_path": .string(s.defaultSavePath),
            "scheduler_enabled": false,
            "slow_torrent_inactive_timer": .int(s.stalledMinutes * 60),
            "start_paused_enabled": .bool(!s.startWhenAdded),
            "temp_path": "",
            "temp_path_enabled": false,
            "torrent_content_layout": "Original",
            "up_limit": .int(limits.up),
            "upnp": .bool(s.portMappingEnabled),
            "use_subcategories": false,
            "web_ui_address": .string(config.bindAllInterfaces ? "*" : "127.0.0.1"),
            "web_ui_ban_duration": 600,
            "web_ui_clickjacking_protection_enabled": true,
            "web_ui_csrf_protection_enabled": true,
            "web_ui_host_header_validation_enabled": false,
            "web_ui_max_auth_fail_count": 5,
            "web_ui_port": .int(config.port),
            "web_ui_session_timeout": 3600,
            "web_ui_upnp": false,
            "web_ui_username": .string(config.username),
        ])
    }
}
