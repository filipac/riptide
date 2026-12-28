import AppKit
import Foundation
import Observation
import TorrentKit

final class LogFile {
    private let url: URL
    private var handle: FileHandle?

    init(url: URL) {
        self.url = url
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 2_000_000 {
            try? FileManager.default.removeItem(at: url.appendingPathExtension("1"))
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("1"))
        }
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    func append(_ s: String) { try? handle?.write(contentsOf: Data(s.utf8)) }
}

enum StatusFilter: String, CaseIterable, Hashable {
    case all, active, recent, downloading, seeding, completed, paused, queued, checking, errors, trackerErrors,
         privateTorrents, publicTorrents

    /// Shown in their own sidebar section rather than under Transfers.
    static let kinds: [StatusFilter] = [.privateTorrents, .publicTorrents]

    var label: String {
        switch self {
        case .all: "All"
        case .downloading: "Downloading"
        case .seeding: "Seeding"
        case .completed: "Completed"
        case .paused: "Paused"
        case .queued: "Queued"
        case .active: "Active"
        case .checking: "Checking"
        case .errors: "Errors"
        case .recent: "Recently Downloaded"
        case .privateTorrents: "Private"
        case .publicTorrents: "Public"
        case .trackerErrors: "Tracker errors"
        }
    }

    var symbol: String {
        switch self {
        case .all: "tray.full"
        case .downloading: "arrow.down.circle"
        case .seeding: "arrow.up.circle"
        case .completed: "checkmark.circle"
        case .paused: "pause.circle"
        case .queued: "list.number"
        case .active: "bolt.horizontal.circle"
        case .checking: "magnifyingglass.circle"
        case .errors: "exclamationmark.triangle"
        case .recent: "clock.arrow.circlepath"
        case .privateTorrents: "lock"
        case .publicTorrents: "globe"
        case .trackerErrors: "antenna.radiowaves.left.and.right.slash"
        }
    }

    /// `recentlyActive`: torrents that moved data in the last few seconds; `trackerErrors`: torrents
    /// whose last announce was rejected (both tracked by AppModel from engine events).
    func matches(_ t: TorrentStatus, recentlyActive: Set<String> = [], trackerErrors: Set<String> = [],
                 recentSince: Date = .distantFuture) -> Bool {
        switch self {
        case .all: true
        case .downloading: t.activity == .downloading || t.activity == .downloadingMetadata
        case .seeding: t.activity == .seeding
        case .completed: t.remaining == 0 && t.hasMetadata
        case .paused: t.activity == .paused
        case .queued: t.activity == .queued
        case .active: recentlyActive.contains(t.id)
        case .checking: t.activity == .checking
        case .errors: t.activity == .error
        case .trackerErrors: trackerErrors.contains(t.id)
        case .recent: t.completed(since: recentSince)
        case .privateTorrents: t.isPrivate
        case .publicTorrents: !t.isPrivate
        }
    }
}

enum SidebarItem: Hashable {
    case status(StatusFilter)
    case group(UUID)
    case ungrouped
    /// Torrents announcing to a tracker host (Features/Trackers).
    case tracker(String)
    /// A filter contributed by a feature module (`AppFeature.sidebarFilter`).
    case feature(String)
    /// The live Swarm Map of active torrents and their peers (Features/Swarm).
    case swarmMap
    /// A TV show, one of its seasons, or a movie collection detected from names (`MediaCatalog`).
    case show(String)
    case season(String, Int)
    case collection(String)
}

/// One table row: only what the table shows, rounded to what's visible. Rows whose visible
/// values didn't change compare equal, so the table doesn't reload them every second (reloading
/// all rows while scrolling made the list flicker).
struct TorrentRow: Identifiable, Hashable {
    let id: String
    let name: String
    let size: Int64
    let progress: Double          // rounded to 0.1 %
    let activity: TorrentActivity
    let statusText: String
    let error: String
    let downloadRate: Int         // rounded to 1 KB/s
    let uploadRate: Int
    let eta: Int                  // Int.max when unknown, for sorting
    let ratio: Double             // rounded to 0.01
    let seeds: Int
    let peers: Int
    let swarmSeeds: Int
    let swarmPeers: Int
    let groupName: String
    let groupColor: String?
    let queuePosition: Int        // Int.max when not queued, for sorting
    let added: Date
    let savePath: String
    let trackerError: String
    let isComplete: Bool
    let uploaded: Int64           // rounded to 1 MB
    let sessionUploaded: Int64    // since Riptide started, rounded to 1 MB
    let sessionDownloaded: Int64
    let completed: Date           // .distantPast when not finished, for sorting

    var stateLabel: String { statusText }

    let noSeeding: Bool

    init(_ t: TorrentStatus, group: TorrentGroup?, stoppedBySeedLimit: Bool, trackerError: String? = nil,
         noSeeding: Bool = false, priorityUpload: Bool = false, lanUpload: Bool = false,
         session: (up: Int64, down: Int64) = (0, 0)) {
        self.noSeeding = noSeeding
        sessionUploaded = session.up / 1_048_576 * 1_048_576
        sessionDownloaded = session.down / 1_048_576 * 1_048_576
        id = t.id
        name = t.name
        size = t.totalWanted
        progress = (t.progress * 1000).rounded() / 1000
        activity = t.activity
        statusText = switch t.activity {
        case .seeding where priorityUpload || lanUpload:
            "Seeding (" + [t.isForced ? "forced" : nil, priorityUpload ? "priority" : nil, lanUpload ? "local network" : nil]
                .compactMap { $0 }.joined(separator: ", ") + ")"
        case .downloading where t.isForced: "Downloading (forced)"
        case .seeding where t.isForced: "Seeding (forced)"
        case .paused where noSeeding && t.remaining == 0 && t.hasMetadata: "Finished · not seeding"
        case .paused where stoppedBySeedLimit: "Finished seeding"
        case .seeding where trackerError != nil, .downloading where trackerError != nil:
            "\(t.activity.label) · tracker error"
        default: t.activity.label
        }
        error = t.error
        self.trackerError = trackerError ?? ""
        isComplete = t.hasMetadata && t.remaining == 0
        uploaded = t.uploaded / 1_048_576 * 1_048_576
        completed = t.remaining == 0 ? (t.completedDate ?? .distantPast) : .distantPast
        downloadRate = t.downloadRate / 1024 * 1024
        uploadRate = t.uploadRate / 1024 * 1024
        eta = t.eta ?? Int.max
        ratio = t.ratio.isFinite ? (t.ratio * 100).rounded() / 100 : t.ratio
        seeds = t.connectedSeeds
        peers = max(0, t.connectedPeers - t.connectedSeeds)
        swarmSeeds = t.scrapeComplete
        swarmPeers = t.scrapeIncomplete
        groupName = group?.name ?? ""
        groupColor = group?.colorHex
        queuePosition = t.queuePosition < 0 ? Int.max : t.queuePosition
        added = t.addedDate
        savePath = t.savePath
    }
}

struct TorrentDetails: Sendable {
    var id: String
    var files: [TorrentFile] = []
    var trackers: [TrackerInfo] = []
    var peers: [PeerInfo] = []
}

struct ListenFailure: Identifiable, Hashable {
    var id: String { "\(address)|\(socket)" }
    let address: String
    let socket: String
    let errorCode: Int
    let message: String
}

struct PendingAdd: Identifiable {
    enum Source: Hashable { case file(URL), magnet(String) }
    /// One file inside a .torrent (pad files are left out; `index` is libtorrent's file index).
    struct FileChoice: Identifiable, Hashable {
        var id: Int { index }
        let index: Int
        let path: String
        let size: Int64
    }
    struct Entry: Identifiable, Hashable {
        let id = UUID()
        let source: Source
        let name: String
        let size: Int64?
        let error: String?
        /// Files in the .torrent (empty for magnets until their metadata arrives).
        var files: [FileChoice] = []
        /// libtorrent file count including pad files (length of a file-priority array).
        var totalFileEntries = 0
        /// The .torrent has the private flag (private trackers expect seeding).
        var isPrivate = false
    }
    let id = UUID()
    var entries: [Entry]
    /// Shown above the list, e.g. which Mac sent these (Features/Sharing).
    var note: String?
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    // Persistent state
    var settings: EngineSettings { didSet { settingsDidChange(from: oldValue) } }
    var library: LibraryState { didSet { saveLibrary() } }

    // Engine state
    private(set) var session: TorrentSession?
    private(set) var torrents: [TorrentStatus] = []
    /// TV shows and movie collections detected from torrent names; rebuilt only when names change.
    private(set) var catalog = MediaCatalog.empty
    @ObservationIgnored private var catalogSignature = 0
    /// Lifetime counters when each torrent was first seen this run; the difference is "this session"
    /// (libtorrent's own session counters reset whenever a torrent is paused).
    @ObservationIgnored private var sessionBaseline: [String: (up: Int64, down: Int64)] = [:]
    private(set) var dhtNodes = 0
    private(set) var sessionCounters = SessionCounters()
    let sessionStart = Date()
    private(set) var allTime: AllTimeStats
    let transmissionHistory = TransferHistory.transmission()
    @ObservationIgnored private let statsStore: JSONStore<AllTimeStats>
    @ObservationIgnored private var lastActiveAccounting = Date()
    @ObservationIgnored private var lastStatsSave = Date()
    private(set) var listenFailures: [ListenFailure] = []
    private(set) var mapping: MappingStatus
    private(set) var externalIPv4: String?
    private(set) var engineError: String?
    private(set) var eventLog: [String] = []
    /// The libtorrent listen_interfaces currently applied, and the addresses it was computed from.
    private(set) var appliedListen = ""
    private var lastSnapshot = NetworkSnapshot(addresses: [], primaryInterface: nil)
    let openFileLimit: Int

    // UI state
    var sidebarSelection: SidebarItem? = .status(.all)
    var selection: Set<String> = []
    var searchText = ""
    @ObservationIgnored private var searchCache = SearchQuery.Cache()
    /// Shared by all list modes and remembered across launches.
    var sortOrder: [KeyPathComparator<TorrentRow>] = SortKey.loadOrder() { didSet { SortKey.save(sortOrder) } }
    var listLayout = TorrentListLayout(preferred: ListMode(rawValue: UserDefaults.standard.string(forKey: "listMode") ?? "") ?? .compact)
    var listMode: ListMode {
        get { listLayout.mode }
        set {
            listLayout.mode = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: "listMode")
        }
    }
    var showInspector = false   // hidden at launch; double-click a torrent or the toolbar button shows it
    var inspectorTab: InspectorTab = .general
    private(set) var details: TorrentDetails?
    var pendingAdd: PendingAdd?
    var showTransmissionImport = false
    var editingGroup: TorrentGroup?
    var errorMessage: String?
    /// Torrents the Add Peer prompt is for (context menu, inspector Peers tab).
    var addPeerTargets: Set<String>?
    var editingSpeedLimits: SpeedLimitSelection?

    let connectivity = ConnectivityMonitor()
    /// Feature modules (Features/*). They get lifecycle, tick and event hooks from here.
    let features = FeatureHub()
    /// EdgeRouter access over SSH (IPv6 rule / IPv4 forward).
    let router = RouterManager()
    /// SwiftUI's openSettings, handed over by the main window (AppKit's showSettingsWindow: doesn't reach the Settings scene).
    @ObservationIgnored var openSettingsAction: (() -> Void)?
    @ObservationIgnored var openStatsAction: (() -> Void)?
    @ObservationIgnored var openMainWindowAction: (() -> Void)?
    let stateDirectory: URL
    private let settingsStore: JSONStore<EngineSettings>
    private let libraryStore: JSONStore<LibraryState>
    private let engineQueue = DispatchQueue(label: "riptide.engine", qos: .userInitiated)
    private var timer: Timer?
    private var tickInFlight = false
    @ObservationIgnored private var removedDuringPoll: Set<String> = []
    private var applyTask: Task<Void, Never>?
    private var lastUploadActivity: [String: Date] = [:]
    private var lastResumeSave = Date()

    enum InspectorTab: String, CaseIterable { case general = "General", files = "Files", trackers = "Trackers", peers = "Peers", map = "Map" }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        stateDirectory = ProcessInfo.processInfo.environment["RIPTIDE_STATE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? support.appendingPathComponent("Riptide", isDirectory: true)
        settingsStore = JSONStore(url: stateDirectory.appendingPathComponent("settings.json"))
        libraryStore = JSONStore(url: stateDirectory.appendingPathComponent("library.json"))
        statsStore = JSONStore(url: stateDirectory.appendingPathComponent("stats.json"))
        allTime = statsStore.load() ?? AllTimeStats()
        settings = settingsStore.load() ?? EngineSettings()
        library = libraryStore.load() ?? LibraryState()
        mapping = MappingStatus(enabled: false)
        openFileLimit = ProcessLimits.raiseOpenFileLimit()
        mapping = MappingStatus(enabled: settings.portMappingEnabled)
        try? settingsStore.save(settings)
        startEngine()
    }

    // MARK: Engine lifecycle

    /// CFBundleShortVersionString (nil for a debug binary outside the bundle).
    static let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String

    private func startEngine() {
        lastSnapshot = NetworkInspector.snapshot()
        do {
            let s = try TorrentSession(stateDirectory: stateDirectory.appendingPathComponent("engine", isDirectory: true),
                                       settings: libtorrentSettings())
            session = s
            updateLocalNetworks()
            s.setLANClientName(settings.lanClientName(appVersion: Self.appVersion))
            allTime.beginSession()
            saveStats()
            let restored = s.restoreSavedTorrents()
            for failure in restored.failed { log("Couldn't restore \(failure.file): \(failure.error)") }
            for id in restored.restored { applyPeerLimits(to: id) }
            log("Engine started (libtorrent \(TorrentSession.libtorrentVersion)), \(restored.restored.count) torrents restored")
        } catch {
            engineError = error.localizedDescription
            log("Engine failed to start: \(error.localizedDescription)")
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { AppModel.shared.tick() }
        }
        connectivity.start(model: self)
        // After init finishes (features may touch AppModel.shared).
        Task { @MainActor in
            for f in AppModel.shared.features.all { f.start(model: AppModel.shared) }
        }
    }

    func shutdown() {
        log("Shutting down (\(torrents.count) torrents, saving resume data)")
        timer?.invalidate()
        for f in features.all { f.stop(model: self) }
        applyTask?.cancel()
        flushPendingSettings()
        allTime.activeSeconds += Date().timeIntervalSince(lastActiveAccounting)
        saveStats()
        saveLibrary()
        for id in priorityCaps.keys { applyLimits(id, cap: nil) }  // before resume data is written
        session?.close()
    }

    func libtorrentSettings() -> [String: String] {
        appliedListen = settings.listenInterfaces(snapshot: lastSnapshot)
        // Priority upload outranks prioritize-downloads: the others are capped per torrent instead.
        return settings.libtorrentSettings(listenInterfaces: appliedListen, openFileLimit: openFileLimit,
                                           downloadsActive: downloadPriorityActive && !uploadPriorityActive,
                                           lanUploadActive: lanUploadActive,
                                           fastStats: mapViews > 0 && mapRefreshInterval < 0.5)
    }

    private func settingsDidChange(from old: EngineSettings) {
        guard old != settings else { return }
        try? settingsStore.save(settings)
        if old.riptideOnLAN != settings.riptideOnLAN {
            session?.setLANClientName(settings.lanClientName(appVersion: Self.appVersion))
        }
        let listenChanged = old.peerPort != settings.peerPort || old.ipv6Mode != settings.ipv6Mode
            || old.portMappingEnabled != settings.portMappingEnabled || old.networkInterface != settings.networkInterface
        if old.perTorrentConnectionLimit != settings.perTorrentConnectionLimit
            || old.perTorrentUploadSlotLimit != settings.perTorrentUploadSlotLimit {
            torrents.forEach { applyPeerLimits(to: $0.id) }
        }
        // Coalesce bursts of edits (steppers, toggles) into one libtorrent reconfiguration.
        applyTask?.cancel()
        applyTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(listenChanged ? 50 : 400))
            guard !Task.isCancelled else { return }
            self?.applyEngineSettings(listenChanged: listenChanged)
        }
    }

    private func flushPendingSettings() {
        if applyTask != nil { applyEngineSettings(listenChanged: false) }
    }

    private func applyEngineSettings(listenChanged: Bool) {
        applyTask = nil
        guard let session else { return }
        do {
            try session.apply(settings: libtorrentSettings())
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if listenChanged {
            listenFailures = []
            mapping = MappingStatus(enabled: settings.portMappingEnabled)
            log("Listen addresses: \(appliedListen)")
            connectivity.schedule(.portChange, after: 3)
        }
    }

    /// Called on network changes: follow the interface's addresses (DHCP, ISP prefix changes,
    /// Wi-Fi rejoin, default route moving to another interface).
    func networkChanged(_ snapshot: NetworkSnapshot) {
        lastSnapshot = snapshot
        updateLocalNetworks()
        let listen = settings.listenInterfaces(snapshot: snapshot)
        guard listen != appliedListen, let session else { return }
        log("Listen addresses changed: \(appliedListen) → \(listen)")
        try? session.apply(settings: libtorrentSettings())
        listenFailures.removeAll()
        // A new prefix or link usually means the router restarted and forgot its mappings; libtorrent only
        // remaps sockets it re-created, so reopen all of them to ask again for every address.
        remapPorts(reason: "network changed")
    }

    /// Our own subnets (e.g. the ISP's IPv6 /64 every device at home shares) join libtorrent's local peer class,
    /// so a computer on the LAN reached over a public address isn't rate limited or counted as an internet peer.
    @ObservationIgnored private var appliedLocalRanges: [String] = []
    @ObservationIgnored private(set) var ownAddresses: [InterfaceAddress] = []

    private func updateLocalNetworks() {
        ownAddresses = lastSnapshot.addresses
        let ranges = LocalNetwork.subnetRanges(lastSnapshot.addresses)
        let key = ranges.map { "\($0.first)-\($0.last)" }
        guard key != appliedLocalRanges, let session else { return }
        appliedLocalRanges = key
        session.setLocalNetworks(ranges)
        if !key.isEmpty { log("Local network also includes \(key.joined(separator: ", "))") }
    }

    /// When the router mappings were last (re)requested; the monitor retries if nothing came back.
    private(set) var mappingRequestedAt = Date()

    /// Reopens listen sockets, which makes libtorrent request UPnP / NAT-PMP mappings again.
    func remapPorts(reason: String) {
        mapping = MappingStatus(enabled: settings.portMappingEnabled)
        mappingRequestedAt = Date()
        session?.reopenSockets()
        log("Requesting router port mappings again (\(reason))")
    }

    /// Retry binding the peer port (e.g. after another app released it).
    func retryListening() {
        listenFailures = []
        mapping = MappingStatus(enabled: settings.portMappingEnabled)
        mappingRequestedAt = Date()
        session?.reopenSockets()
        log("Reopening listen sockets on port \(settings.peerPort)")
        connectivity.schedule(.portChange, after: 3)
    }

    // MARK: Polling

    private func tick() {
        guard let session, !tickInFlight else { return }
        tickInFlight = true
        let inspected = showInspector && selection.count == 1 ? selection.first : nil
        let tab = inspectorTab
        let wantStats = Int(Date().timeIntervalSince1970) % 2 == 0
        let saveResume = Date().timeIntervalSince(lastResumeSave) > 300
        if saveResume { lastResumeSave = Date() }
        let watchLAN = settings.lanUploadFirst
        let own = ownAddresses
        engineQueue.async {
            if wantStats { session.requestStats() }
            let (statuses, events) = session.pollSnapshot(savingResumeData: saveResume)
            var details: TorrentDetails?
            if let inspected {
                var d = TorrentDetails(id: inspected)
                switch tab {
                case .files: d.files = session.files(inspected)
                case .trackers: d.trackers = session.trackers(inspected)
                case .peers, .map: d.peers = session.peers(inspected)
                case .general: break
                }
                details = d
            }
            // Reuse inspector results and inspect one peer list at a time.
            var lanUploads = Set<String>()
            if watchLAN {
                let inspectedPeers = tab == .peers || tab == .map ? details?.peers : nil
                for t in statuses where t.uploadRate > 0 {
                    let peers = (t.id == inspected ? inspectedPeers : nil) ?? session.peers(t.id)
                    if peers.contains(where: { $0.uploadRate > 0 && LocalNetwork.isOnLink($0.ip, addresses: own) }) {
                        lanUploads.insert(t.id)
                    }
                }
            }
            Task { @MainActor in
                AppModel.shared.apply(statuses: statuses, events: events, details: details, lanUploads: lanUploads)
            }
        }
    }

    private func apply(statuses: [TorrentStatus], events: [EngineEvent], details: TorrentDetails?, lanUploads: Set<String>) {
        tickInFlight = false
        // libtorrent returns torrents in hash order, which varies between calls.
        // A background snapshot may have been taken just before a removal on the main actor.
        let removed = removedDuringPoll
        removedDuringPoll.removeAll()
        let current = removed.isEmpty ? statuses : statuses.filter { !removed.contains($0.id) }
        let sorted = current.sorted { $0.id < $1.id }
        if debugRowChurn { measureRowChurn(old: torrents, new: sorted) }
        let previous = Dictionary(uniqueKeysWithValues: torrents.map { ($0.id, $0.activity) })
        torrents = sorted
        var names = Hasher()
        for t in sorted { names.combine(t.id); names.combine(t.name) }
        let signature = names.finalize()
        if signature != catalogSignature {
            catalogSignature = signature
            catalog = MediaCatalog(names: Dictionary(uniqueKeysWithValues: sorted.map { ($0.id, $0.name) }))
        }
        for t in sorted where sessionBaseline[t.id] == nil { sessionBaseline[t.id] = (t.uploaded, t.downloaded) }
        if sessionBaseline.count > sorted.count {  // removed torrents start over if added again
            let ids = Set(sorted.map(\.id))
            sessionBaseline = sessionBaseline.filter { ids.contains($0.key) }
        }
        updateTransferring()
        if !limitsReset, !sorted.isEmpty { resetPerTorrentLimits() }
        updateDownloadPriority()
        updateUploadPriority()
        updateLANUpload(lanUploads.subtracting(removed))
        retryManualPeers()
        self.details = details.flatMap { removed.contains($0.id) ? nil : $0 }
        for event in events {
            // libtorrent reports "finished" for every complete torrent as it loads; only log real completions.
            if case .torrentFinished(let id) = event, previous[id] != .downloading { continue }
            handle(event)
        }
        for f in features.all {
            for event in events { f.handle(event, model: self) }
            f.tick(model: self)
        }
        enforceSeedLimits()
        enforcePublicTorrents()
    }

    // RIPTIDE_DEBUG_ROWS=1: log how many table rows really change per update vs. how many
    // statuses change (what the table reloaded before rows carried only visible values).
    @ObservationIgnored private let debugRowChurn = ProcessInfo.processInfo.environment["RIPTIDE_DEBUG_ROWS"] != nil
    @ObservationIgnored private var churnSamples: [(rows: Int, statuses: Int)] = []

    private func measureRowChurn(old: [TorrentStatus], new: [TorrentStatus]) {
        let before = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        var rows = 0, statuses = 0
        for t in new {
            guard let o = before[t.id] else { continue }
            if o != t { statuses += 1 }
            if TorrentRow(o, group: nil, stoppedBySeedLimit: false) != TorrentRow(t, group: nil, stoppedBySeedLimit: false) { rows += 1 }
        }
        churnSamples.append((rows, statuses))
        guard churnSamples.count == 30 else { return }
        let avgRows = Double(churnSamples.map(\.rows).reduce(0, +)) / 30
        let avgStatuses = Double(churnSamples.map(\.statuses).reduce(0, +)) / 30
        log(String(format: "Row churn over 30 updates: %.1f of %d rows changed per update (statuses changed: %.1f)",
                   avgRows, new.count, avgStatuses))
        churnSamples = []
    }

    private func handle(_ event: EngineEvent) {
        switch event {
        case .torrentFinished(let id):
            log("Finished: \(name(of: id))")
        case .torrentError(let id, let message):
            log("Error in \(name(of: id)): \(message)")
        case .fileError(let id, let message):
            log("File error in \(name(of: id)): \(message)")
        case .trackerError(let id, let url, let message):
            // Sockets that can't reach a tracker (e.g. IPv6 to an IPv4-only tracker) aren't failures.
            // Mirrors report the same reason; log each torrent once per reason.
            guard !message.contains("unreachable"), trackerErrors[id] != message else { break }
            trackerErrors[id] = message
            log("Tracker error for \(name(of: id)): \(message) (\(URL(string: url)?.host ?? url))")
        case .trackerReply(let id, _):
            if trackerErrors.removeValue(forKey: id) != nil { log("Tracker accepted \(name(of: id)) again") }
        case .torrentRemoved(let id):
            trackerErrors[id] = nil
        case .metadataReceived:
            break
        case .listenSucceeded(let address, let port, let socket):
            listenFailures.removeAll { $0.address == address && $0.socket == "\(socket)" }
            log("Listening on \(address):\(port) (\(socket))")
        case .listenFailed(let address, let port, let socket, let code, let message):
            let failure = ListenFailure(address: address, socket: "\(socket)", errorCode: code, message: message)
            listenFailures.removeAll { $0.id == failure.id }
            listenFailures.append(failure)
            log("Couldn't listen on \(address):\(port) (\(socket)): \(message)")
            connectivity.schedule(.listenFailure, after: 1)
        case .portMapped(let transport, let proto, let externalPort, let local):
            updateMapping(.init(transport: transport.rawValue, proto: proto.rawValue, externalPort: externalPort,
                                error: nil, date: Date(), localAddress: local))
            log("\(transport.rawValue) mapped \(proto.rawValue) port → external \(externalPort) (local \(local))")
        case .portMapFailed(let transport, let local, let message):
            updateMapping(.init(transport: transport.rawValue, proto: "TCP", externalPort: nil, error: message, date: Date(),
                                localAddress: local))
            log("\(transport.rawValue) mapping failed (local \(local)): \(message)")
        case .externalAddress(let address):
            if address.contains(".") && address != externalIPv4 {
                externalIPv4 = address
                log("External IPv4 address: \(address)")
            }
        case .storageMoved(let id, let path):
            log("Moved \(name(of: id)) to \(path)")
        case .storageMoveFailed(let id, let message):
            errorMessage = "Couldn't move \(name(of: id)): \(message)"
        case .sessionStats(let c):
            dhtNodes = c.dhtNodes
            sessionCounters = c
            allTime.absorb(c)
            let now = Date()
            allTime.activeSeconds += now.timeIntervalSince(lastActiveAccounting)
            lastActiveAccounting = now
            if now.timeIntervalSince(lastStatsSave) > 60 { saveStats() }
        }
    }

    private func updateMapping(_ entry: MappingStatus.Entry) {
        var m = mapping
        m.enabled = settings.portMappingEnabled
        // One entry per transport + protocol + LAN address; a success replaces earlier errors for that address.
        m.entries.removeAll {
            $0.transport == entry.transport && $0.localAddress == entry.localAddress
                && ($0.proto == entry.proto || (entry.error == nil && $0.error != nil))
        }
        m.entries.append(entry)
        let before = mapping.entries.compactMap(\.externalPort).sorted()
        mapping = m
        if m.entries.compactMap(\.externalPort).sorted() != before { connectivity.schedule(.mappingChanged, after: 2) }
    }

    /// "Public torrent" mode: a finished torrent marked not to seed is stopped right away (and again if
    /// something restarts it), until the user turns the option off.
    private func enforcePublicTorrents() {
        for t in torrents where !t.isPaused && t.hasMetadata && t.remaining == 0 && t.activity != .checking {
            guard library.torrents[t.id]?.noSeeding == true else { continue }
            session?.pause(t.id)
            log("Finished \(t.name): stopped, not seeding (public torrent)")
        }
    }

    /// Marks torrents as public (stop when finished) or allows seeding again.
    func setNoSeeding(_ ids: Set<String>, _ on: Bool) {
        var lib = library
        for id in ids { lib.torrents[id, default: TorrentMeta()].noSeeding = on }
        library = lib
        log(on ? "Marked \(ids.count) torrent(s) public: they stop when finished"
               : "\(ids.count) torrent(s) may seed again")
    }

    private func enforceSeedLimits() {
        let now = Date()
        var updated = library
        var changed = false
        for t in torrents where t.activity == .seeding {
            if t.uploadRate > 0 || lastUploadActivity[t.id] == nil { lastUploadActivity[t.id] = now }
            // A tracker's seeding goal (hit-and-run rule) outranks ratio/idle limits.
            guard features.seedGoals.allowsStopping(t, model: self) else { continue }
            let meta = library.torrents[t.id] ?? TorrentMeta()
            let ratioLimit: Double? = switch meta.ratioMode {
            case .custom: meta.ratioLimit
            case .unlimited: nil
            case .global: settings.ratioLimitEnabled ? settings.ratioLimit : nil
            }
            let idleLimit: Int? = switch meta.idleMode {
            case .custom: meta.idleMinutes
            case .unlimited: nil
            case .global: settings.idleLimitEnabled ? settings.idleLimitMinutes : nil
            }
            var reason: String?
            if let ratioLimit, t.ratio >= ratioLimit { reason = "ratio \(String(format: "%.2f", t.ratio)) reached \(ratioLimit)" }
            if reason == nil, let idleLimit, let last = lastUploadActivity[t.id],
               now.timeIntervalSince(last) >= Double(idleLimit) * 60 { reason = "idle for \(idleLimit) min" }
            if let reason {
                session?.pause(t.id)
                updated.torrents[t.id, default: TorrentMeta()].stoppedBySeedLimit = true
                changed = true
                log("Stopped seeding \(t.name): \(reason)")
            }
        }
        if changed { library = updated }
    }

    // MARK: Derived data

    var rows: [TorrentRow] {
        // Resolve the sidebar filter once per refresh. In particular, building a set of
        // tracker errors or looking up a collection inside the filter scales quadratically.
        let inView: [TorrentStatus]
        switch sidebarSelection {
        case .status(.all), nil: inView = torrents
        case .status(let filter):
            let active = transferring, failing = Set(trackerErrors.keys), since = recentSince
            inView = torrents.filter { filter.matches($0, recentlyActive: active, trackerErrors: failing, recentSince: since) }
        case .group(let g): inView = torrents.filter { library.groupID(of: $0.id) == g }
        case .ungrouped: inView = torrents.filter { library.groupID(of: $0.id) == nil }
        case .tracker(let host): inView = torrents.filter { features.trackers.matches($0, host: host, model: self) }
        case .feature(let key): inView = torrents.filter { features.matches(key, $0, model: self) }
        case .show(let key):
            let ids = catalog.show(key)?.torrentIDs ?? []
            inView = torrents.filter { ids.contains($0.id) }
        case .season(let key, let number):
            let ids = catalog.show(key)?.seasons.first(where: { $0.number == number })?.torrentIDs ?? []
            inView = torrents.filter { ids.contains($0.id) }
        case .collection(let key):
            let ids = catalog.collection(key)?.torrentIDs ?? []
            inView = torrents.filter { ids.contains($0.id) }
        case .swarmMap: inView = torrents.filter { transferring.contains($0.id) }
        }
        let filtered = searchCache.filter(inView, query: SearchQuery(searchText)) { $0.name }
        // Tie-break on id so equal keys (e.g. many "Seeding" rows) never swap places between updates.
        return makeRows(filtered).sorted(using: sortOrder + [KeyPathComparator(\TorrentRow.id)])
    }

    func makeRows(_ statuses: [TorrentStatus]) -> [TorrentRow] {
        let groups = Dictionary(uniqueKeysWithValues: library.groups.map { ($0.id, $0) })
        let metadata = library.torrents
        return statuses.map { t in
            let meta = metadata[t.id]
            return TorrentRow(t, group: meta?.groupID.flatMap { groups[$0] },
                              stoppedBySeedLimit: meta?.stoppedBySeedLimit == true,
                              trackerError: trackerErrors[t.id],
                              noSeeding: meta?.noSeeding == true,
                              priorityUpload: meta?.priorityUpload == true,
                              lanUpload: lanUploads.contains(t.id),
                              session: sessionBaseline[t.id].map { (max(0, t.uploaded - $0.up), max(0, t.downloaded - $0.down)) } ?? (0, 0))
        }
    }

    func count(_ filter: StatusFilter) -> Int {
        let active = transferring
        let failing = Set(trackerErrors.keys)
        let since = recentSince
        return torrents.lazy.filter { filter.matches($0, recentlyActive: active, trackerErrors: failing, recentSince: since) }.count
    }

    /// Start of the "Recently Downloaded" window (Settings ▸ Transfers).
    var recentSince: Date { Date().addingTimeInterval(-Double(max(1, settings.recentDownloadsHours)) * 3600) }

    /// Torrents uploading or downloading now, held for a few seconds after traffic stops so the
    /// Active list doesn't flap as rates dip to zero between pieces.
    private(set) var transferring: Set<String> = []
    /// Prioritize-downloads mode is currently capping uploads.
    private(set) var downloadPriorityActive = false
    @ObservationIgnored private var lastDownloadTraffic: Date?
    /// A priority-upload torrent is uploading: the others share `priorityUploadOthersKBps`, and the
    /// prioritize-downloads cap is lifted so it doesn't slow the priority torrent.
    private(set) var uploadPriorityActive = false
    @ObservationIgnored private var lastPriorityUpload: Date?
    /// Per-torrent upload caps currently applied for priority upload (id → bytes/s).
    private(set) var priorityCaps: [String: Int] = [:]
    @ObservationIgnored private var limitsReset = false
    /// Torrent id → the tracker's last rejection ("Unregistered torrent", …); cleared by a successful announce.
    private(set) var trackerErrors: [String: String] = [:]
    @ObservationIgnored private var lastTransfer: [String: Date] = [:]
    private static let activeHold: TimeInterval = 10

    /// Caps uploads while a download is actually moving data (or did in the last 30 s), so a stalled
    /// download doesn't hold the cap forever.
    // MARK: Swarm Map polling

    /// Peers and fresh statuses for the Swarm Map, polled at `mapRefreshInterval` while a map is visible
    /// (its own timer, so the rest of the app keeps its 1 s tick).
    private(set) var mapPeers: [String: [PeerInfo]] = [:]
    private(set) var mapStatuses: [String: TorrentStatus] = [:]
    static let mapRefreshKey = "mapRefresh"
    private(set) var mapRefreshInterval: TimeInterval = {
        let saved = UserDefaults.standard.double(forKey: AppModel.mapRefreshKey)
        return saved > 0 ? saved : 1
    }()
    @ObservationIgnored private var mapViews = 0
    @ObservationIgnored private var mapFocus: Set<String> = []
    @ObservationIgnored private var mapTimer: Timer?
    @ObservationIgnored private var mapPollInFlight = false

    /// A map appeared (`focus`: the inspector's Map tab for that torrent) or disappeared.
    func mapAppeared(focus: String?) {
        mapViews += 1
        if let focus { mapFocus.insert(focus) }
        restartMapTimer(reapply: mapViews == 1)
    }

    func mapDisappeared(focus: String?) {
        mapViews = max(0, mapViews - 1)
        if let focus { mapFocus.remove(focus) }
        restartMapTimer(reapply: mapViews == 0)
    }

    func setMapRefresh(_ interval: TimeInterval) {
        guard interval != mapRefreshInterval else { return }
        let wasFast = mapRefreshInterval < 0.5
        mapRefreshInterval = interval
        UserDefaults.standard.set(interval, forKey: Self.mapRefreshKey)
        restartMapTimer(reapply: wasFast != (interval < 0.5))
    }

    private func restartMapTimer(reapply: Bool) {
        mapTimer?.invalidate()
        mapTimer = nil
        if reapply { try? session?.apply(settings: libtorrentSettings()) }  // libtorrent's tick for ¼ s
        guard mapViews > 0 else {
            mapPeers = [:]
            mapStatuses = [:]
            return
        }
        pollMap()
        mapTimer = Timer.scheduledTimer(withTimeInterval: mapRefreshInterval, repeats: true) { _ in
            MainActor.assumeIsolated { AppModel.shared.pollMap() }
        }
    }

    private func pollMap() {
        guard let session, !mapPollInFlight else { return }
        mapPollInFlight = true
        let focus = mapFocus
        let overview = sidebarSelection == .swarmMap
        let busiest = torrents.filter { transferring.contains($0.id) }
            .sorted { $0.downloadRate + $0.uploadRate > $1.downloadRate + $1.uploadRate }
            .prefix(SwarmMapView.maxTorrents + 4).map(\.id)
        let ids = Set(focus).union(overview ? busiest : [])
        engineQueue.async {
            let statuses = session.statuses()
            var peers: [String: [PeerInfo]] = [:]
            for id in ids { peers[id] = session.peers(id) }
            Task { @MainActor in
                let model = AppModel.shared
                model.mapPollInFlight = false
                guard model.mapViews > 0 else { return }
                model.mapPeers = peers
                model.mapStatuses = Dictionary(statuses.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            }
        }
    }
    /// Torrents uploading to a computer on the local network (last tick).
    private(set) var lanUploads: Set<String> = []
    /// Internet uploads are capped because something uploads on the LAN (held 30 s like the other modes).
    private(set) var lanUploadActive = false
    @ObservationIgnored private var lastLANUpload: Date?

    private func updateLANUpload(_ ids: Set<String>) {
        if lanUploads != ids { lanUploads = ids }
        let now = Date()
        if !ids.isEmpty { lastLANUpload = now }
        let active = settings.lanUploadFirst && (lastLANUpload.map { now.timeIntervalSince($0) < 30 } ?? false)
        guard active != lanUploadActive else { return }
        lanUploadActive = active
        try? session?.apply(settings: libtorrentSettings())
        log(active ? "Uploading to a computer on the local network (\(ids.map(name(of:)).joined(separator: ", "))): internet uploads capped at \(settings.lanInternetUploadKBps) KB/s"
                   : "Local network upload finished: internet upload cap lifted")
    }

    private func updateUploadPriority() {
        let now = Date()
        let priority = torrents.filter { library.torrents[$0.id]?.priorityUpload == true && !$0.isPaused }
        if priority.contains(where: { $0.uploadRate > 0 }) { lastPriorityUpload = now }
        let active = !priority.isEmpty && (lastPriorityUpload.map { now.timeIntervalSince($0) < 30 } ?? false)
        if active != uploadPriorityActive {
            uploadPriorityActive = active
            if downloadPriorityActive { try? session?.apply(settings: libtorrentSettings()) }  // lift/restore that cap
            log(active ? "Priority upload: \(priority.map(\.name).joined(separator: ", ")) uploading; other torrents share \(othersBudgetKBps) KB/s"
                       : "Priority upload idle: other torrents' upload caps lifted")
        }
        var caps: [String: Int] = [:]
        if active {
            let priorityIDs = Set(priority.map(\.id))
            let others = torrents.filter { !priorityIDs.contains($0.id) }
            let busy = others.filter { transferring.contains($0.id) }.count
            let cap = UploadPriority.perTorrentCap(budgetBps: SpeedLimits.bytesPerSecond(kbps: othersBudgetKBps), activeOthers: busy)
            for t in others { caps[t.id] = cap }
        }
        guard caps != priorityCaps else { return }
        for id in Set(priorityCaps.keys).union(caps.keys) where caps[id] != priorityCaps[id] { applyLimits(id, cap: caps[id]) }
        priorityCaps = caps
    }

    /// The others' budget; with prioritize-downloads also capping, the stricter of the two.
    var othersBudgetKBps: Int {
        let budget = max(1, settings.priorityUploadOthersKBps)
        return downloadPriorityActive ? min(budget, max(1, settings.prioritizedUploadKBps)) : budget
    }

    /// UI and remote edits must both respect any priority cap already in effect.
    func setSpeedLimits(_ ids: Set<String>, download: Int?, upload: Int?) {
        features.webAPI.storeSpeedLimits(ids, download: download, upload: upload)
        for id in ids { applyLimits(id, cap: priorityCaps[id]) }
    }

    private func applyLimits(_ id: String, cap: Int?) {
        let limits = (features.webAPI.speedLimits[id] ?? SpeedLimits()).applying(uploadCap: cap)
        session?.setLimits(id, downloadBps: limits.download, uploadBps: limits.upload)
    }

    /// libtorrent saves per-torrent limits in resume data, so caps left by a crash would come back: once per
    /// launch, put every torrent back to its own limits.
    private func resetPerTorrentLimits() {
        limitsReset = true
        for t in torrents { applyLimits(t.id, cap: nil) }
    }

    /// Where other computers on the LAN reach our peer port, best first: IPv4, then stable IPv6, on the
    /// interfaces we listen on (for "Send to", so the receiver can connect straight back).
    func localPeerAddresses() -> [String] {
        let port = String(settings.peerPort)
        let interfaces: [String] = switch settings.networkInterface {
        case nil: lastSnapshot.primaryInterface.map { [$0] } ?? []
        case "*": lastSnapshot.candidateInterfaces
        case let name?: [name]
        }
        var v4: [String] = [], v6: [String] = []
        for i in interfaces {
            if let a = lastSnapshot.ipv4(on: i) { v4.append("\(a.address):\(port)") }
            if settings.ipv6Mode != .disabled, let a = lastSnapshot.stableIPv6(on: i) { v6.append("[\(a.address)]:\(port)") }
        }
        // One path per peer: the receiver connected over both and split the copy across them. IPv6 only as a
        // fallback when there's no IPv4.
        return v4.isEmpty ? v6 : v4
    }

    /// Connects the torrents to a peer typed by hand: the way to reach another computer on the LAN for private
    /// torrents, which never use local discovery (or DHT/PEX).
    func addPeer(_ text: String, to ids: Set<String>) {
        guard let address = PeerAddress(text, defaultPort: settings.peerPort) else {
            errorMessage = "“\(text)” isn't an IP address or host name (optionally followed by :port)."
            return
        }
        Task {
            let ips = await address.resolve()
            guard !ips.isEmpty else {
                errorMessage = "Couldn't find \(address.host) on the network."
                return
            }
            var connected = 0
            for id in ids {
                var any = false
                for ip in ips where session?.connectPeer(id, ip: ip, port: address.port) == true { any = true }
                if any { connected += 1 }
            }
            rememberPeers(ips.map { PeerAddress.format(ip: $0, port: address.port) }, for: ids)
            log("Added peer \(address.host) (\(ips.joined(separator: ", ")), port \(String(address.port))) to \(connected) torrent(s)")
        }
    }

    /// Peers added by hand or with Send to are kept with the torrent and retried while it's unfinished, running
    /// and has no peers. Without a tracker, DHT or peer exchange (private torrents, LAN copies) nothing else would
    /// find them again once libtorrent gave up on them, e.g. after the sender restarted a few times.
    func rememberPeers(_ peers: [String], for ids: Set<String>) {
        guard !peers.isEmpty else { return }
        var lib = library
        for id in ids {
            var meta = lib.torrents[id, default: TorrentMeta()]
            for p in peers where !meta.manualPeers.contains(p) { meta.manualPeers.append(p) }
            meta.manualPeers = Array(meta.manualPeers.suffix(8))
            lib.torrents[id] = meta
        }
        if lib != library { library = lib }
    }

    @ObservationIgnored private var lastManualPeerRetry = Date.distantPast

    private func retryManualPeers() {
        let now = Date()
        guard now.timeIntervalSince(lastManualPeerRetry) >= 20, let session else { return }
        lastManualPeerRetry = now
        var finished: [String] = []
        for t in torrents {
            guard let peers = library.torrents[t.id]?.manualPeers, !peers.isEmpty else { continue }
            if t.hasMetadata && t.remaining == 0 { finished.append(t.id); continue }
            guard !t.isPaused, t.connectedPeers == 0 else { continue }
            for text in peers {
                if let p = PeerAddress(text, defaultPort: settings.peerPort), p.isIP { session.connectPeer(t.id, ip: p.host, port: p.port) }
            }
        }
        // Done downloading: the remembered peers have served their purpose.
        if !finished.isEmpty {
            var lib = library
            for id in finished { lib.torrents[id]?.manualPeers = [] }
            library = lib
        }
    }

    func setPriorityUpload(_ ids: Set<String>, _ on: Bool) {
        var lib = library
        for id in ids { lib.torrents[id, default: TorrentMeta()].priorityUpload = on }
        library = lib
        log(on ? "Priority upload on for \(ids.count) torrent(s)" : "Priority upload off for \(ids.count) torrent(s)")
    }

    private func updateDownloadPriority() {
        let now = Date()
        // Downloads that still need data and aren't paused; the cap lifts as soon as there are none left.
        let unfinished = torrents.filter {
            $0.remaining > 0 && !$0.isPaused && ($0.activity == .downloading || $0.activity == .downloadingMetadata)
        }
        if unfinished.contains(where: { $0.downloadRate > 0 }) { lastDownloadTraffic = now }
        // The 30 s hold only bridges short stalls of a download that's still unfinished.
        let recentTraffic = lastDownloadTraffic.map { now.timeIntervalSince($0) < 30 } ?? false
        let active = settings.prioritizeDownloads && !unfinished.isEmpty && recentTraffic
        guard active != downloadPriorityActive else { return }
        downloadPriorityActive = active
        try? session?.apply(settings: libtorrentSettings())
        log(active ? "Downloads in progress: uploads capped at \(settings.prioritizedUploadKBps) KB/s"
                   : "Downloads finished: upload cap lifted")
    }

    private func updateTransferring() {
        let now = Date()
        for t in torrents where t.downloadRate > 0 || t.uploadRate > 0 { lastTransfer[t.id] = now }
        let ids = Set(torrents.map(\.id))
        lastTransfer = lastTransfer.filter { ids.contains($0.key) && now.timeIntervalSince($0.value) < Self.activeHold }
        let next = Set(lastTransfer.keys)
        if next != transferring { transferring = next }
    }
    var groupCounts: [UUID?: Int] {
        let metadata = library.torrents
        return torrents.reduce(into: [:]) { $0[metadata[$1.id]?.groupID, default: 0] += 1 }
    }

    var totalDownloadRate: Int { torrents.reduce(0) { $0 + $1.downloadRate } }
    var totalUploadRate: Int { torrents.reduce(0) { $0 + $1.uploadRate } }

    func status(_ id: String) -> TorrentStatus? { torrents.first { $0.id == id } }
    private func name(of id: String) -> String { status(id)?.name ?? String(id.prefix(8)) }

    // MARK: Actions

    func start(_ ids: Set<String>, force: Bool = false) {
        let now = Date()
        for id in ids {
            session?.resume(id, force: force)
            lastUploadActivity[id] = now
        }
        if ids.contains(where: { library.torrents[$0]?.stoppedBySeedLimit == true }) {
            library.clearSeedStops(ids)
        }
    }

    func pause(_ ids: Set<String>) { ids.forEach { session?.pause($0) } }

    /// Double-click on a torrent: select it and show its details.
    func openInspector(for ids: Set<String>) {
        guard !ids.isEmpty else { return }
        selection = ids
        inspectorTab = .general
        showInspector = true
    }
    func recheck(_ ids: Set<String>) { ids.forEach { session?.recheck($0) } }
    func reannounce(_ ids: Set<String>) { ids.forEach { session?.reannounce($0) } }
    func moveInQueue(_ ids: Set<String>, _ move: TorrentSession.QueueMove) { session?.moveInQueue(ids, move) }

    func remove(_ ids: Set<String>, deleteData: Bool) {
        guard let session else { return }
        let removed = ids.filter { session.remove($0, deleteFiles: deleteData) }
        guard !removed.isEmpty else { return }
        if tickInFlight { removedDuringPoll.formUnion(removed) }
        transferring.subtract(removed)
        lanUploads.subtract(removed)
        for id in removed {
            sessionBaseline[id] = nil
            lastUploadActivity[id] = nil
            lastTransfer[id] = nil
            if priorityCaps[id] != nil { priorityCaps[id] = nil }
            if trackerErrors[id] != nil { trackerErrors[id] = nil }
        }
        library.removeTorrents(removed)
        features.webAPI.forget(removed)
        selection.subtract(removed)
        torrents.removeAll { removed.contains($0.id) }
    }

    func assign(_ ids: Set<String>, to group: UUID?) { library.assign(ids, to: group) }

    func setLocation(_ ids: Set<String>, to url: URL) {
        ids.forEach { session?.moveStorage($0, to: url.path) }
    }

    func setSequential(_ ids: Set<String>, _ on: Bool) { ids.forEach { session?.setSequential($0, on) } }
    func setFilePriority(_ id: String, file: Int, priority: Int) { session?.setFilePriority(id, file: file, priority: priority) }

    func setSeedLimits(_ id: String, ratioMode: SeedLimitMode, ratio: Double) {
        guard ratio.isFinite, ratio >= 0 else { return }
        var meta = library.torrents[id] ?? TorrentMeta()
        meta.ratioMode = ratioMode
        meta.ratioLimit = ratio
        library.torrents[id] = meta
    }

    func startAll(in group: UUID?) { start(Set(torrents.filter { library.groupID(of: $0.id) == group }.map(\.id))) }
    func pauseAll(in group: UUID?) { pause(Set(torrents.filter { library.groupID(of: $0.id) == group }.map(\.id))) }

    private func applyPeerLimits(to id: String) {
        session?.setPeerLimits(id, maxConnections: settings.perTorrentConnectionLimit, maxUploads: settings.perTorrentUploadSlotLimit)
    }

    // MARK: Adding

    func open(_ urls: [URL], note: String? = nil) {
        var entries: [PendingAdd.Entry] = []
        for url in urls {
            if url.scheme == "magnet" {
                entries.append(magnetEntry(url.absoluteString))
            } else if url.scheme == "riptide" {
                handleCommand(url)
            } else if url.isFileURL {
                do {
                    let info = try TorrentSession.readTorrentInfo(url)
                    let raw = (try? TorrentSession.readTorrentFiles(url)) ?? []
                    let files = raw.enumerated().compactMap { i, f in
                        f.size < 0 ? nil : PendingAdd.FileChoice(index: i, path: f.path, size: f.size)
                    }
                    entries.append(.init(source: .file(url), name: info.name, size: info.totalSize, error: nil,
                                         files: files, totalFileEntries: raw.count, isPrivate: info.isPrivate))
                } catch {
                    entries.append(.init(source: .file(url), name: url.lastPathComponent, size: nil, error: error.localizedDescription))
                }
            }
        }
        guard !entries.isEmpty else { return }
        if var existing = pendingAdd {
            existing.entries += entries
            if let note { existing.note = existing.note.map { $0 + "\n" + note } ?? note }
            pendingAdd = existing
        } else {
            pendingAdd = PendingAdd(entries: entries, note: note)
        }
        NSApp.activate()
    }

    func magnetEntry(_ link: String) -> PendingAdd.Entry {
        let name = URLComponents(string: link)?.queryItems?.first { $0.name == "dn" }?.value ?? "Magnet link"
        return .init(source: .magnet(link), name: name, size: nil, error: nil)
    }

    /// riptide://connectivity/test, riptide://connectivity/retry, riptide://settings/<tab>, riptide://stats,
    /// riptide://window/open, riptide://window/close, riptide://window/mini (toggles the mini window), riptide://map
    /// — for scripting and verification.
    private func handleCommand(_ url: URL) {
        switch (url.host, url.path) {
        case ("connectivity", "/test"): connectivity.schedule(.manual, after: 0)
        case ("connectivity", "/retry"): retryListening()
        case ("window", "/close"):
            NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) }.forEach { $0.performClose(nil) }
        case ("window", "/open"):
            openMainWindowAction?()
        case ("window", "/mini"):
            toggleMiniWindow()
        case ("map", let path):
            // riptide://map: the Swarm Map; riptide://map/<id> (or /busiest): that torrent in the inspector's Map tab.
            var id = String(path.dropFirst())
            if id == "busiest" {
                id = torrents.max { $0.downloadRate + $0.uploadRate < $1.downloadRate + $1.uploadRate }?.id ?? ""
            }
            if !id.isEmpty, status(id) != nil {
                sidebarSelection = .status(.all)
                openInspector(for: [id])
                inspectorTab = .map
            } else {
                sidebarSelection = .swarmMap
            }
            openMainWindowAction?()
        case ("debug", "/windows"):
            // Verification hook: every window's class, visibility, level and frame, into riptide.log.
            for w in NSApp.windows {
                log("window \(String(describing: type(of: w))) visible=\(w.isVisible) key=\(w.isKeyWindow) level=\(w.level.rawValue) frame=\(w.frame) title=\(w.title)")
            }
        case ("stats", _):
            NSApp.activate()
            openStatsAction?()
        case ("settings", let path):
            UserDefaults.standard.set(path.isEmpty ? "general" : String(path.dropFirst()), forKey: "settingsTab")
            NSApp.activate()
            openSettingsAction?()
        default: if !URLCommands.handle(url, model: self) { log("Unknown command \(url.absoluteString)") }
        }
    }

    func savePath(for group: UUID?) -> String {
        library.group(group)?.savePath ?? settings.defaultSavePath
    }

    /// From the Add sheet. `filePriorities[entry.id]`: libtorrent priorities per file index (0 = skip).
    func add(_ entries: [PendingAdd.Entry], group: UUID?, savePath: String, start: Bool,
             filePriorities: [UUID: [Int]] = [:], noSeeding: Bool = false) {
        var added: [String] = []
        for entry in entries where entry.error == nil {
            let source: TorrentSession.AddRequest.Source = switch entry.source {
            case .file(let url): .torrentFile(url)
            case .magnet(let link): .magnet(link)
            }
            do {
                let r = try addTorrent(source, group: group, savePath: savePath, start: start,
                                       filePriorities: filePriorities[entry.id] ?? [], select: false,
                                       noSeeding: noSeeding)
                if r.duplicate { log("Already added: \(entry.name)") } else { added.append(r.id) }
            } catch {
                errorMessage = "Couldn't add \(entry.name): \(error.localizedDescription)"
            }
        }
        if !added.isEmpty { selection = Set(added) }
    }

    /// Adds one torrent programmatically (watch folder, RSS, Web API, Add sheet).
    /// - savePath: nil = the group's folder or the default download folder.
    /// - filePriorities: libtorrent priority per file index (0 = don't download); empty = everything.
    @discardableResult
    func addTorrent(_ source: TorrentSession.AddRequest.Source, group: UUID?, savePath: String? = nil,
                    start: Bool? = nil, filePriorities: [Int] = [], select: Bool = false,
                    noSeeding: Bool = false) throws -> TorrentSession.AddResult {
        guard let session else { throw EngineError.message("The torrent engine isn't running.") }
        // No group given: group rules (Features/Automation) may pick one, and with it the group's folder.
        let group = group ?? features.automation.suggestedGroup(for: source, model: self)
        var req = TorrentSession.AddRequest(source: source, savePath: savePath ?? self.savePath(for: group))
        req.startMode = (start ?? settings.startWhenAdded) ? .queued : .paused
        req.filePriorities = filePriorities
        let r = try session.add(req)
        guard !r.duplicate else { return r }
        applyPeerLimits(to: r.id)
        var lib = library
        lib.assign([r.id], to: group)
        if noSeeding { lib.torrents[r.id, default: TorrentMeta()].noSeeding = true }
        library = lib
        if select { selection = [r.id] }
        return r
    }

    // MARK: Transmission import

    func importFromTransmission(_ plan: TransmissionImporter.Plan, options: TransmissionImporter.Options,
                                progress: @escaping @MainActor (Int, Int) -> Void) async -> TransmissionImporter.Report {
        guard let session else { return TransmissionImporter.Report() }
        if options.importPreferences {
            var s = settings
            plan.preferences.apply(to: &s)
            settings = s
        }
        let lib = library
        let (report, newLibrary) = await withCheckedContinuation { cont in
            engineQueue.async {
                var l = lib
                let r = TransmissionImporter.apply(plan, options: options, session: session, library: &l) { done, total in
                    Task { @MainActor in progress(done, total) }
                }
                cont.resume(returning: (r, l))
            }
        }
        library = newLibrary
        torrents.forEach { applyPeerLimits(to: $0.id) }
        log("Transmission import: \(report.imported) imported, \(report.seedingImmediately) seeding without a hash check, \(report.needsCheck) checking, \(report.alreadyPresent) already present, \(report.failures.count) failed")
        return report
    }

    // MARK: Library

    func saveStats() {
        lastStatsSave = Date()
        try? statsStore.save(allTime)
    }

    func saveLibrary() {
        do { try libraryStore.save(library) } catch { log("Couldn't save library: \(error.localizedDescription)") }
    }

    func log(_ line: String) {
        let stamp = Date().formatted(date: .omitted, time: .standard)
        eventLog.append("\(stamp)  \(line)")
        if eventLog.count > 500 { eventLog.removeFirst(eventLog.count - 500) }
        logFile.append("\(Date().ISO8601Format())  \(line)\n")
    }

    /// riptide.log in the state folder (rotated at 2 MB) so behaviour can be checked from outside the app.
    @ObservationIgnored private lazy var logFile = LogFile(url: stateDirectory.appendingPathComponent("riptide.log"))
}
