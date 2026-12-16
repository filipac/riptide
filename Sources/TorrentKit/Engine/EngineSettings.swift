import Foundation

public enum EncryptionMode: String, Codable, CaseIterable, Sendable {
    case enabled, required, disabled
    public var label: String {
        switch self {
        case .enabled: "Allow encrypted and plain connections"
        case .required: "Require encryption"
        case .disabled: "Disable encryption"
        }
    }
}

public enum IPv6ListenMode: String, Codable, CaseIterable, Sendable {
    case stableOnly, allAddresses, disabled
    public var label: String {
        switch self {
        case .stableOnly: "Stable addresses only (recommended)"
        case .allAddresses: "All addresses, including temporary"
        case .disabled: "Don't use IPv6"
        }
    }
}

public enum PerformanceProfile: String, Codable, CaseIterable, Sendable {
    case maximum, balanced
    public var label: String {
        switch self {
        case .maximum: "Maximum throughput"
        case .balanced: "Balanced (libtorrent defaults)"
        }
    }
}

/// Every user-facing engine preference. Decoding tolerates missing keys so older
/// settings files keep working when fields are added.
public struct EngineSettings: Codable, Equatable, Sendable {
    // Transfers
    public var defaultSavePath: String = EngineSettings.platformDownloads

    /// ~/Downloads on the Mac; the app's Documents folder on iPad (shown in the Files app).
    public static var platformDownloads: String {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
        #else
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
        #endif
    }
    public var startWhenAdded = true
    /// Sidebar "Recently Downloaded": torrents finished within this many hours.
    public var recentDownloadsHours = 24
    /// Pre-check "Public torrent (don't seed)" in the Add sheet for torrents without the private flag.
    public var publicByDefault = false

    // Queue (Transmission-style)
    public var downloadQueueEnabled = true
    public var downloadQueueSize = 3
    public var seedQueueEnabled = false
    public var seedQueueSize = 10
    public var ignoreStalledTorrents = true
    public var stalledMinutes = 30
    public var maxActiveTorrentsEnabled = false
    public var maxActiveTorrents = 50

    // Seeding limits (enforced by the app)
    public var ratioLimitEnabled = false
    public var ratioLimit = 2.0
    public var idleLimitEnabled = false
    public var idleLimitMinutes = 30

    // Bandwidth (KB/s)
    public var downloadLimitEnabled = false
    public var downloadLimitKBps = 5000
    public var uploadLimitEnabled = false
    public var uploadLimitKBps = 5000
    public var altSpeedEnabled = false
    public var altDownloadKBps = 500
    public var altUploadKBps = 250
    /// While something is downloading, cap uploads so a shared/asymmetric line keeps download speed.
    public var prioritizeDownloads = false
    public var prioritizedUploadKBps = 500
    /// Upload budget shared by all other torrents while a priority-upload torrent uploads.
    public var priorityUploadOthersKBps = 500
    /// While anything uploads to a computer on the local network, cap uploads to internet peers. The global limit
    /// never reaches local peers (libtorrent's local peer class), so the LAN transfer keeps full speed.
    public var lanUploadFirst = true
    public var lanInternetUploadKBps = 500

    // Connections (all off = unlimited by default)
    public var globalMaxConnectionsEnabled = false
    public var globalMaxConnections = 2000
    public var perTorrentMaxConnectionsEnabled = false
    public var perTorrentMaxConnections = 200
    public var globalUploadSlotsEnabled = false
    public var globalUploadSlots = 40
    public var perTorrentUploadSlotsEnabled = false
    public var perTorrentUploadSlots = 10

    // Network
    public var peerPort = 15927
    public var portMappingEnabled = true
    public var ipv6Mode: IPv6ListenMode = .stableOnly
    public var utpEnabled = true
    public var dhtEnabled = true
    public var lsdEnabled = true
    public var encryption: EncryptionMode = .enabled

    /// Interface to listen and announce on: nil = automatic (follows the default route),
    /// `allInterfaces` = every interface (libtorrent then announces once per local address).
    public var networkInterface: String?
    public static let allInterfaces = "*"

    // Diagnostics
    public var edgeRouterRuleset = "WAN6_IN"
    public var edgeRouterRuleNumber: Int?
    // Router access over SSH (EdgeOS), for fixing the IPv6 rule / IPv4 forward from the app.
    public var routerHost: String?          // nil = the default gateway
    public var routerUser = "ubnt"
    public var routerPort = 22
    public var routerAutoFixIPv6 = false

    public var performance: PerformanceProfile = .maximum
    public var identity: ClientIdentity = .default
    /// Peers on the local network (your own devices) see "Riptide/<version>" as the client name in the handshake;
    /// trackers and internet peers keep `identity`. The peer ID is per torrent, so it keeps the identity's prefix.
    public var riptideOnLAN = true
    /// iPhone / cellular iPad: peers may use cellular data. Off = Wi-Fi (or wired) only; see `mobileNetworking`.
    public var allowCellular = true

    public init() {}

    /// iOS: listen and outgoing interfaces. With cellular allowed it's the usual automatic choice (Wi-Fi when it
    /// has an address, else all interfaces, cellular included). With cellular off, nothing listens without Wi-Fi
    /// and outgoing TCP is bound to the Wi-Fi interface: libtorrent's outgoing TCP otherwise follows the system's
    /// default route, so restricting the listen addresses alone wouldn't keep it off cellular. Bound to a down
    /// interface, connections fail instead of falling over to cellular.
    public func mobileNetworking(snapshot: NetworkSnapshot) -> (listen: String, outgoing: String, waitingForWiFi: Bool) {
        guard !allowCellular else { return (listenInterfaces(snapshot: snapshot), "", false) }
        let listen = listenInterfaces(snapshot: snapshot, requireInterface: true)
        return (listen, snapshot.primaryInterface ?? "en0", listen.isEmpty)
    }

    /// The client name for local peers (`TorrentSession.setLANClientName`), nil when off.
    public func lanClientName(appVersion: String?) -> String? {
        guard riptideOnLAN else { return nil }
        return appVersion.map { "Riptide/\($0)" } ?? ClientIdentity.riptide.userAgent
    }

    // MARK: libtorrent mapping

    /// - Parameters:
    ///   - listenInterfaces: from `listenInterfaces(snapshot:)` (depends on the Mac's current addresses).
    ///   - openFileLimit: the process's RLIMIT_NOFILE; "unlimited" connections are capped below it.
    ///   - downloadsActive: something is downloading right now (enables the prioritize-downloads cap).
    /// - outgoingInterfaces: interfaces outgoing TCP connections are bound to ("" = the system's choice).
    public func libtorrentSettings(listenInterfaces: String, openFileLimit: Int, downloadsActive: Bool = false,
                                   lanUploadActive: Bool = false, fastStats: Bool = false,
                                   outgoingInterfaces: String = "") -> [String: String] {
        var s: [String: String] = [:]
        func set(_ k: String, _ v: Int) { s[k] = String(v) }
        func set(_ k: String, _ v: Bool) { s[k] = v ? "true" : "false" }
        s["outgoing_interfaces"] = outgoingInterfaces

        // Identity
        s.merge(identity.libtorrentSettings) { $1 }

        // Listening
        s["listen_interfaces"] = listenInterfaces
        set("enable_upnp", portMappingEnabled)
        set("enable_natpmp", portMappingEnabled)
        set("enable_incoming_utp", utpEnabled)
        set("enable_outgoing_utp", utpEnabled)
        set("enable_dht", dhtEnabled)
        set("enable_lsd", lsdEnabled)
        switch encryption {
        case .enabled:
            set("out_enc_policy", 1); set("in_enc_policy", 1); set("allowed_enc_level", 3); set("prefer_rc4", false)
        case .required:
            set("out_enc_policy", 0); set("in_enc_policy", 0); set("allowed_enc_level", 3); set("prefer_rc4", true)
        case .disabled:
            set("out_enc_policy", 2); set("in_enc_policy", 2); set("allowed_enc_level", 1); set("prefer_rc4", false)
        }

        // Bandwidth (bytes/s, 0 = unlimited)
        let down = altSpeedEnabled ? altDownloadKBps : (downloadLimitEnabled ? downloadLimitKBps : 0)
        var up = altSpeedEnabled ? altUploadKBps : (uploadLimitEnabled ? uploadLimitKBps : 0)
        // Automatic caps; the strictest wins. They only reach internet peers: local peers aren't in the global class.
        if prioritizeDownloads && downloadsActive {
            let cap = max(1, prioritizedUploadKBps)
            up = up == 0 ? cap : min(up, cap)
        }
        if lanUploadFirst && lanUploadActive {
            let cap = max(1, lanInternetUploadKBps)
            up = up == 0 ? cap : min(up, cap)
        }
        set("download_rate_limit", SpeedLimits.bytesPerSecond(kbps: down))
        set("upload_rate_limit", SpeedLimits.bytesPerSecond(kbps: up))
        set("rate_limit_ip_overhead", false)
        // libtorrent recomputes rates on its internal tick (500 ms default); the Swarm Map's ¼ s refresh needs 250.
        set("tick_interval", fastStats ? 250 : 500)

        // Queue. Torrents the user force-starts are not auto-managed and bypass all of this.
        let unlimited = 100_000
        set("active_downloads", downloadQueueEnabled ? max(1, downloadQueueSize) : -1)
        set("active_seeds", seedQueueEnabled ? max(1, seedQueueSize) : -1)
        set("active_limit", maxActiveTorrentsEnabled ? max(1, maxActiveTorrents) : unlimited)
        set("dont_count_slow_torrents", ignoreStalledTorrents)
        set("auto_manage_startup", max(60, stalledMinutes * 60))
        // Announce every running torrent; libtorrent's defaults (88 DHT / 60 LSD) starve big seedboxes.
        set("active_tracker_limit", unlimited)
        set("active_dht_limit", unlimited)
        set("active_lsd_limit", unlimited)

        // Connections
        let fdBudget = max(200, openFileLimit * 8 / 10)
        set("connections_limit", globalMaxConnectionsEnabled ? max(2, min(globalMaxConnections, fdBudget)) : fdBudget)
        if globalUploadSlotsEnabled {
            set("choking_algorithm", 0)          // fixed_slots_choker
            set("unchoke_slots_limit", max(1, globalUploadSlots))
        } else {
            set("choking_algorithm", 2)          // rate_based_choker: as many slots as the link can feed
            set("unchoke_slots_limit", -1)
        }

        // Performance
        let cores = ProcessInfo.processInfo.activeProcessorCount
        // qBittorrent's defaults: one tracker per tier (fail over to the next mirror on error), every tier.
        // Announcing to every mirror in a tier would announce to the same private tracker several times.
        set("announce_to_all_trackers", false)
        set("announce_to_all_tiers", true)
        set("seed_choking_algorithm", 1)        // fastest_upload
        switch performance {
        case .maximum:
            set("connection_speed", 200)
            set("smooth_connects", false)
            set("send_buffer_watermark", 8 * 1024 * 1024)
            set("send_buffer_low_watermark", 1024 * 1024)
            set("send_buffer_watermark_factor", 150)
            set("max_queued_disk_bytes", 16 * 1024 * 1024)
            set("aio_threads", max(4, min(cores * 2, 32)))
            set("hashing_threads", max(2, min(cores, 16)))
            set("file_pool_size", min(1000, max(100, openFileLimit / 4)))
            set("max_out_request_queue", 1500)
            set("max_allowed_in_request_queue", 2000)
            set("suggest_mode", 1)              // suggest_read_cache
            set("close_redundant_connections", true)
            set("max_peerlist_size", 8000)
            set("max_paused_peerlist_size", 2000)
        case .balanced:
            set("connection_speed", 30)
            set("smooth_connects", true)
            set("send_buffer_watermark", 500 * 1024)
            set("send_buffer_low_watermark", 10 * 1024)
            set("send_buffer_watermark_factor", 50)
            set("max_queued_disk_bytes", 1024 * 1024)
            set("aio_threads", 10)
            set("hashing_threads", 1)
            set("file_pool_size", 40)
            set("max_out_request_queue", 500)
            set("max_allowed_in_request_queue", 500)
            set("suggest_mode", 0)
            set("close_redundant_connections", true)
            set("max_peerlist_size", 3000)
            set("max_paused_peerlist_size", 1000)
        }
        return s
    }

    /// The interface Riptide listens on, or nil for all interfaces.
    public func resolvedInterface(in snapshot: NetworkSnapshot) -> String? {
        switch networkInterface {
        case nil: return snapshot.primaryInterface
        case Self.allInterfaces?: return nil
        case let name?: return snapshot.candidateInterfaces.contains(name) ? name : snapshot.primaryInterface
        }
    }

    /// libtorrent `listen_interfaces` for the current addresses. Addresses are literal so that
    /// stable-only IPv6 and single-interface binding work; re-evaluate whenever addresses change.
    /// `requireInterface`: never fall back to all interfaces ("" = listen nowhere), for Wi-Fi-only mode on iOS.
    public func listenInterfaces(snapshot: NetworkSnapshot, requireInterface: Bool = false) -> String {
        let port = peerPort
        func v6(_ a: String) -> String { "[\(a)]:\(port)" }
        guard let iface = resolvedInterface(in: snapshot) else {
            if requireInterface { return "" }
            var parts = ["0.0.0.0:\(port)"]
            switch ipv6Mode {
            case .allAddresses: parts.append("[::]:\(port)")
            case .stableOnly: parts += snapshot.allStableIPv6.map(v6)
            case .disabled: break
            }
            return parts.joined(separator: ",")
        }
        var parts = snapshot.addresses.filter { $0.interface == iface && $0.isUsableIPv4 }.map { "\($0.address):\(port)" }
        switch ipv6Mode {
        case .stableOnly:
            if let stable = snapshot.stableIPv6(on: iface) { parts.append(v6(stable.address)) }
        case .allAddresses:
            parts += snapshot.addresses
                .filter { $0.interface == iface && $0.family == .v6 && ($0.isStableIPv6 || $0.isTemporaryIPv6) }
                .map { v6($0.address) }
        case .disabled: break
        }
        // An interface without addresses (just went down): stay reachable until the next change.
        if parts.isEmpty { return requireInterface ? "" : "0.0.0.0:\(port)" }
        return parts.joined(separator: ",")
    }

    /// Per-torrent limits applied through the torrent handle (-1 = unlimited).
    public var perTorrentConnectionLimit: Int { perTorrentMaxConnectionsEnabled ? max(2, perTorrentMaxConnections) : -1 }
    public var perTorrentUploadSlotLimit: Int { perTorrentUploadSlotsEnabled ? max(1, perTorrentUploadSlots) : -1 }

    // MARK: Codable with defaults

    private enum CodingKeys: String, CodingKey {
        case defaultSavePath, startWhenAdded, recentDownloadsHours, publicByDefault
        case downloadQueueEnabled, downloadQueueSize, seedQueueEnabled, seedQueueSize, ignoreStalledTorrents,
             stalledMinutes, maxActiveTorrentsEnabled, maxActiveTorrents
        case ratioLimitEnabled, ratioLimit, idleLimitEnabled, idleLimitMinutes
        case downloadLimitEnabled, downloadLimitKBps, uploadLimitEnabled, uploadLimitKBps, altSpeedEnabled,
             altDownloadKBps, altUploadKBps, prioritizeDownloads, prioritizedUploadKBps, priorityUploadOthersKBps,
             lanUploadFirst, lanInternetUploadKBps
        case globalMaxConnectionsEnabled, globalMaxConnections, perTorrentMaxConnectionsEnabled,
             perTorrentMaxConnections, globalUploadSlotsEnabled, globalUploadSlots, perTorrentUploadSlotsEnabled,
             perTorrentUploadSlots
        case peerPort, portMappingEnabled, ipv6Mode, utpEnabled, dhtEnabled, lsdEnabled, encryption
        case networkInterface, edgeRouterRuleset, edgeRouterRuleNumber, routerHost, routerUser, routerPort, routerAutoFixIPv6
        case performance, identity, riptideOnLAN, allowCellular
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EngineSettings()
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        defaultSavePath = v(.defaultSavePath, d.defaultSavePath)
        startWhenAdded = v(.startWhenAdded, d.startWhenAdded)
        recentDownloadsHours = v(.recentDownloadsHours, d.recentDownloadsHours)
        publicByDefault = v(.publicByDefault, d.publicByDefault)
        downloadQueueEnabled = v(.downloadQueueEnabled, d.downloadQueueEnabled)
        downloadQueueSize = v(.downloadQueueSize, d.downloadQueueSize)
        seedQueueEnabled = v(.seedQueueEnabled, d.seedQueueEnabled)
        seedQueueSize = v(.seedQueueSize, d.seedQueueSize)
        ignoreStalledTorrents = v(.ignoreStalledTorrents, d.ignoreStalledTorrents)
        stalledMinutes = v(.stalledMinutes, d.stalledMinutes)
        maxActiveTorrentsEnabled = v(.maxActiveTorrentsEnabled, d.maxActiveTorrentsEnabled)
        maxActiveTorrents = v(.maxActiveTorrents, d.maxActiveTorrents)
        ratioLimitEnabled = v(.ratioLimitEnabled, d.ratioLimitEnabled)
        ratioLimit = v(.ratioLimit, d.ratioLimit)
        idleLimitEnabled = v(.idleLimitEnabled, d.idleLimitEnabled)
        idleLimitMinutes = v(.idleLimitMinutes, d.idleLimitMinutes)
        downloadLimitEnabled = v(.downloadLimitEnabled, d.downloadLimitEnabled)
        downloadLimitKBps = v(.downloadLimitKBps, d.downloadLimitKBps)
        uploadLimitEnabled = v(.uploadLimitEnabled, d.uploadLimitEnabled)
        uploadLimitKBps = v(.uploadLimitKBps, d.uploadLimitKBps)
        altSpeedEnabled = v(.altSpeedEnabled, d.altSpeedEnabled)
        altDownloadKBps = v(.altDownloadKBps, d.altDownloadKBps)
        altUploadKBps = v(.altUploadKBps, d.altUploadKBps)
        prioritizeDownloads = v(.prioritizeDownloads, d.prioritizeDownloads)
        prioritizedUploadKBps = v(.prioritizedUploadKBps, d.prioritizedUploadKBps)
        priorityUploadOthersKBps = v(.priorityUploadOthersKBps, d.priorityUploadOthersKBps)
        lanUploadFirst = v(.lanUploadFirst, d.lanUploadFirst)
        lanInternetUploadKBps = v(.lanInternetUploadKBps, d.lanInternetUploadKBps)
        globalMaxConnectionsEnabled = v(.globalMaxConnectionsEnabled, d.globalMaxConnectionsEnabled)
        globalMaxConnections = v(.globalMaxConnections, d.globalMaxConnections)
        perTorrentMaxConnectionsEnabled = v(.perTorrentMaxConnectionsEnabled, d.perTorrentMaxConnectionsEnabled)
        perTorrentMaxConnections = v(.perTorrentMaxConnections, d.perTorrentMaxConnections)
        globalUploadSlotsEnabled = v(.globalUploadSlotsEnabled, d.globalUploadSlotsEnabled)
        globalUploadSlots = v(.globalUploadSlots, d.globalUploadSlots)
        perTorrentUploadSlotsEnabled = v(.perTorrentUploadSlotsEnabled, d.perTorrentUploadSlotsEnabled)
        perTorrentUploadSlots = v(.perTorrentUploadSlots, d.perTorrentUploadSlots)
        peerPort = v(.peerPort, d.peerPort)
        portMappingEnabled = v(.portMappingEnabled, d.portMappingEnabled)
        ipv6Mode = v(.ipv6Mode, d.ipv6Mode)
        utpEnabled = v(.utpEnabled, d.utpEnabled)
        dhtEnabled = v(.dhtEnabled, d.dhtEnabled)
        lsdEnabled = v(.lsdEnabled, d.lsdEnabled)
        encryption = v(.encryption, d.encryption)
        networkInterface = v(.networkInterface, d.networkInterface)
        edgeRouterRuleset = v(.edgeRouterRuleset, d.edgeRouterRuleset)
        edgeRouterRuleNumber = v(.edgeRouterRuleNumber, d.edgeRouterRuleNumber)
        routerHost = v(.routerHost, d.routerHost)
        routerUser = v(.routerUser, d.routerUser)
        routerPort = v(.routerPort, d.routerPort)
        routerAutoFixIPv6 = v(.routerAutoFixIPv6, d.routerAutoFixIPv6)
        performance = v(.performance, d.performance)
        identity = v(.identity, d.identity)
        riptideOnLAN = v(.riptideOnLAN, d.riptideOnLAN)
        allowCellular = v(.allowCellular, d.allowCellular)
    }
}

public enum ProcessLimits {
    /// Raises the soft open-file limit (GUI apps start at 256, which caps peers at ~200).
    @discardableResult
    public static func raiseOpenFileLimit(target: Int = 65_536) -> Int {
        var rl = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &rl) == 0 else { return 256 }
        let hard = rl.rlim_max >= rlim_t(Int64.max) ? rlim_t(target) : rl.rlim_max
        for candidate in [min(rlim_t(target), hard), min(rlim_t(OPEN_MAX), hard)] where candidate > rl.rlim_cur {
            var next = rl
            next.rlim_cur = candidate
            if setrlimit(RLIMIT_NOFILE, &next) == 0 { return Int(candidate) }
        }
        return Int(rl.rlim_cur)
    }
}
