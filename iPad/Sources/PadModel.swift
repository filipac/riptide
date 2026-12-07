import Foundation
import Network
import Observation
import SwiftUI
import TorrentKit
import UIKit

/// A torrent waiting in the Add sheet (opened from Files, a magnet link, or sent from a Mac).
struct PadPendingAdd: Identifiable {
    struct Entry: Identifiable {
        enum Source { case file(URL), magnet(String) }
        let id = UUID()
        let source: Source
        let name: String
        let size: Int64?
        /// Info-hash id when known (.torrent files): a torrent already in the list isn't added again.
        var infoHash: String? = nil
        /// Files in the .torrent (index = libtorrent's file index; pad files left out).
        let files: [(index: Int, path: String, size: Int64)]
        let totalFileEntries: Int
    }
    let id = UUID()
    var entries: [Entry]
    var note: String?
    /// Peers to connect to once added (Send to from a Mac that has the data).
    var peers: [PeerAddress] = []
}

struct PadDetails {
    var id: String
    var files: [TorrentFile] = []
    var peers: [PeerInfo] = []
    var trackers: [TrackerInfo] = []
}

/// The iPad app's engine: a libtorrent session polled once a second (like the Mac app's AppModel, much smaller).
/// iPadOS suspends apps soon after they leave the screen, so transfers run while Riptide is open.
@MainActor
@Observable
final class PadModel: SwarmMapSource {
    static let shared = PadModel()

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", downloading = "Downloading", seeding = "Seeding", paused = "Paused"
        var id: String { rawValue }
        /// Segment label: "Downloading" doesn't fit four segments on an iPhone.
        @MainActor var shortTitle: String {
            guard ThisDevice.isPhone else { return rawValue }
            return switch self {
            case .all: "All"
            case .downloading: "Down"
            case .seeding: "Seed"
            case .paused: "Paused"
            }
        }
        func matches(_ t: TorrentStatus) -> Bool {
            switch self {
            case .all: true
            case .downloading: t.activity == .downloading || t.activity == .downloadingMetadata || t.activity == .checking
            case .seeding: t.activity == .seeding
            case .paused: t.activity == .paused || t.activity == .queued
            }
        }
    }
    enum DetailTab: String, CaseIterable, Identifiable {
        case files = "Files", peers = "Peers", trackers = "Trackers", map = "Map", info = "Info"
        var id: String { rawValue }
    }

    private(set) var torrents: [TorrentStatus] = []
    private(set) var details: PadDetails?
    private(set) var engineError: String?
    var selection: String?
    var filter: Filter = .all
    var detailTab: DetailTab = .files
    var pendingAdd: PadPendingAdd?
    var errorMessage: String?
    /// A short confirmation that fades by itself (no OK button for a success).
    private(set) var toast: String?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
    var settings: EngineSettings {
        didSet {
            guard settings != oldValue else { return }
            if settings.riptideOnLAN != oldValue.riptideOnLAN {
                session?.setLANClientName(settings.lanClientName(appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String))
            }
            settingsChanged()
        }
    }
    var keepAwake: Bool = UserDefaults.standard.object(forKey: "keepAwake") as? Bool ?? true {
        didSet { UserDefaults.standard.set(keepAwake, forKey: "keepAwake"); updateIdleTimer() }
    }

    let stateDirectory: URL
    let sharing = PadSharing()
    @ObservationIgnored let continuation = DownloadContinuation()
    @ObservationIgnored let liveActivity = LiveDownloadActivity()
    @ObservationIgnored private(set) var session: TorrentSession?
    @ObservationIgnored private var lastResumeSave = Date()
    @ObservationIgnored private let engineQueue = DispatchQueue(label: "app.riptide.pad.engine", qos: .userInitiated)
    @ObservationIgnored private let settingsStore: JSONStore<EngineSettings>
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var tickInFlight = false
    @ObservationIgnored private var applyTask: Task<Void, Never>?
    /// Cellular data turned off and no Wi-Fi: nothing listens or connects (status bar says so).
    private(set) var waitingForWiFi = false
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var networkTask: Task<Void, Never>?
    /// listen_interfaces + outgoing_interfaces last given to libtorrent.
    @ObservationIgnored private var appliedNetworking = ""
    @ObservationIgnored private var openFileLimit = 256
    /// Peers from Send to, per torrent: connected once it's added, retried while it has none. Saved in peers.json:
    /// the app is often relaunched (reinstalls, iPadOS ending it), and without them a private torrent (no DHT /
    /// PEX / LSD) never finds the Mac again.
    @ObservationIgnored private var manualPeers: [String: [PeerAddress]] = [:] {
        didSet { if manualPeers != oldValue { saveManualPeers() } }
    }
    @ObservationIgnored private var lastPeerRetry = Date.distantPast

    var visible: [TorrentStatus] {
        torrents.filter(filter.matches).sorted { $0.addedDate > $1.addedDate }
    }
    var totalDownloadRate: Int { torrents.reduce(0) { $0 + $1.downloadRate } }
    var totalUploadRate: Int { torrents.reduce(0) { $0 + $1.uploadRate } }
    /// The Swarm Map instead of a torrent's detail.
    var showingMap = false
    var downloadsFolder: URL { customFolder ?? URL(fileURLWithPath: EngineSettings.platformDownloads) }

    // MARK: Download folders

    /// A folder picked in Files: a security-scoped bookmark plus the path it resolved to last time.
    struct SavedFolder: Codable { var bookmark: Data; var path: String }
    private static let foldersKey = "downloadFolders", currentFolderKey = "currentDownloadFolder"

    /// Where new torrents download (nil: Riptide's own folder, Files ▸ On My iPad ▸ Riptide).
    private(set) var customFolder: URL?
    /// Every folder a torrent may live in stays open for the app's lifetime: iPadOS only lets the app touch it
    /// while the security-scoped access is held.
    @ObservationIgnored private var openFolders: [URL] = []

    var downloadLocationName: String {
        guard let customFolder else { return "On My \(ThisDevice.model) ▸ Riptide" }
        let volume = (try? customFolder.resourceValues(forKeys: [.volumeNameKey]))?.volumeName
        return customFolder.lastPathComponent + (volume.map { " · \($0)" } ?? "")
    }

    private func loadFolders() -> [SavedFolder] {
        UserDefaults.standard.data(forKey: Self.foldersKey).flatMap { try? JSONDecoder().decode([SavedFolder].self, from: $0) } ?? []
    }

    private func storeFolders(_ folders: [SavedFolder]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(folders), forKey: Self.foldersKey)
    }

    /// Re-opens every saved folder; returns the ones whose path changed (a drive mounted elsewhere, a reinstall).
    private func restoreFolders() -> [(old: String, new: String)] {
        var saved = loadFolders()
        var moved: [(old: String, new: String)] = []
        var current = UserDefaults.standard.string(forKey: Self.currentFolderKey)
        for i in saved.indices {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: saved[i].bookmark, options: [], relativeTo: nil,
                                     bookmarkDataIsStale: &stale),
                  url.startAccessingSecurityScopedResource() else { continue }
            openFolders.append(url)
            if stale, let fresh = try? url.bookmarkData() { saved[i].bookmark = fresh }
            if url.path != saved[i].path {
                moved.append((saved[i].path, url.path))
                if current == saved[i].path { current = url.path }
                saved[i].path = url.path
            }
        }
        storeFolders(saved)
        UserDefaults.standard.set(current, forKey: Self.currentFolderKey)
        customFolder = current.flatMap { path in openFolders.first { $0.path == path } }
        return moved
    }

    /// A folder picked in Files becomes where new torrents download.
    func chooseDownloadFolder(_ url: URL) {
        guard url.startAccessingSecurityScopedResource() else {
            errorMessage = "Riptide can't use that folder."
            return
        }
        // Writable? (isWritableFile isn't reliable for other providers' folders: try it.)
        let probe = url.appendingPathComponent(".riptide-write-test")
        guard FileManager.default.createFile(atPath: probe.path, contents: Data()) else {
            url.stopAccessingSecurityScopedResource()
            errorMessage = "Riptide can't write to \(url.lastPathComponent)."
            return
        }
        try? FileManager.default.removeItem(at: probe)
        guard let bookmark = try? url.bookmarkData() else {
            url.stopAccessingSecurityScopedResource()
            errorMessage = "Couldn't remember \(url.lastPathComponent)."
            return
        }
        var saved = loadFolders()
        if saved.contains(where: { $0.path == url.path }) {
            url.stopAccessingSecurityScopedResource()  // already open from launch
        } else {
            saved.append(SavedFolder(bookmark: bookmark, path: url.path))
            openFolders.append(url)
            storeFolders(saved)
        }
        UserDefaults.standard.set(url.path, forKey: Self.currentFolderKey)
        customFolder = openFolders.first { $0.path == url.path } ?? url
        settings.defaultSavePath = url.path
    }

    func useAppFolder() {
        UserDefaults.standard.removeObject(forKey: Self.currentFolderKey)
        customFolder = nil
        settings.defaultSavePath = EngineSettings.platformDownloads
    }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        stateDirectory = support.appendingPathComponent("Riptide", isDirectory: true)
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        settingsStore = JSONStore(url: stateDirectory.appendingPathComponent("settings.json"))
        var loaded = settingsStore.load() ?? EngineSettings()
        // The sandbox path can change between installs: always download into this install's Documents.
        loaded.defaultSavePath = EngineSettings.platformDownloads
        settings = loaded
    }

    // MARK: Engine

    func start() {
        guard session == nil else { return }
        openFileLimit = ProcessLimits.raiseOpenFileLimit()
        let movedFolders = restoreFolders()  // before libtorrent opens any files
        settings.defaultSavePath = customFolder?.path ?? EngineSettings.platformDownloads
        do {
            let s = try TorrentSession(stateDirectory: stateDirectory.appendingPathComponent("engine", isDirectory: true),
                                       settings: libtorrentSettings())
            session = s
            let docs = EngineSettings.platformDownloads
            let picked = openFolders.map(\.path)
            s.setLANClientName(settings.lanClientName(appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String))
            let restored = s.restoreSavedTorrents { Self.currentPath(of: $0, documents: docs, picked: picked, moved: movedFolders) }
            loadManualPeers()
            #if DEBUG
            // Simulator screenshots: `xcrun simctl launch <sim> app.riptide.RiptidePad -DebugMagnet "magnet:?…"`
            // adds that magnet paused (nothing is fetched) and opens it.
            if let link = UserDefaults.standard.string(forKey: "DebugMagnet"), link.hasPrefix("magnet:") {
                add(PadPendingAdd(entries: [magnetEntry(link)]), start: false, skipped: [:])
            }
            #endif
            PadLog.write("engine started: \(restored.restored.count) torrents restored"
                + restored.failed.map { ", couldn't restore \($0.file): \($0.error)" }.joined())
        } catch {
            engineError = error.localizedDescription
            return
        }
        sharing.start(model: self)
        watchNetwork()
        continuation.attach(model: self)
        liveActivity.cleanUpLeftovers()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { PadModel.shared.tick() }
        }
        tick()
    }

    private func libtorrentSettings() -> [String: String] {
        let snapshot = NetworkInspector.snapshot()
        ownAddresses = snapshot.addresses
        let net = settings.mobileNetworking(snapshot: snapshot)
        waitingForWiFi = net.waitingForWiFi
        appliedNetworking = net.listen + "|" + net.outgoing
        return settings.libtorrentSettings(listenInterfaces: net.listen, openFileLimit: openFileLimit,
                                           fastStats: mapViews > 0 && mapRefreshInterval < 0.5,
                                           outgoingInterfaces: net.outgoing)
    }

    /// Wi-Fi joined or left, addresses changed: listen on the current addresses (and, with cellular off, stop
    /// or resume). Before this the engine kept the addresses it started with until the app was relaunched.
    private func watchNetwork() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in Task { @MainActor in PadModel.shared.networkChanged() } }
        monitor.start(queue: DispatchQueue(label: "app.riptide.pad.path"))
        pathMonitor = monitor
    }

    private func networkChanged() {
        networkTask?.cancel()
        networkTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))  // addresses settle after the path update
            guard let self, !Task.isCancelled, let session = self.session else { return }
            let net = self.settings.mobileNetworking(snapshot: NetworkInspector.snapshot())
            guard net.listen + "|" + net.outgoing != self.appliedNetworking else { return }
            PadLog.write("network changed: listening on \(net.listen.isEmpty ? "nothing (waiting for Wi-Fi)" : net.listen)"
                + (net.outgoing.isEmpty ? "" : ", outgoing bound to \(net.outgoing)"))
            try? session.apply(settings: self.libtorrentSettings())
        }
    }

    private func settingsChanged() {
        try? settingsStore.save(settings)
        applyTask?.cancel()
        applyTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            try? self.session?.apply(settings: self.libtorrentSettings())
        }
    }

    /// Where a torrent saved in `saved` is now, or nil if that folder didn't move. iPadOS may give the app a new
    /// sandbox path on reinstall (weekly with a free developer account) and the downloads move with it; a folder
    /// picked in Files may resolve somewhere else. Applied before restoring, so the saved progress still counts.
    nonisolated static func currentPath(of saved: String, documents docs: String, picked: [String],
                                        moved: [(old: String, new: String)]) -> String? {
        if let move = moved.first(where: { saved.hasPrefix($0.old) }) { return move.new + saved.dropFirst(move.old.count) }
        if saved.hasPrefix(docs) || picked.contains(where: { saved.hasPrefix($0) }) { return nil }
        guard let range = saved.range(of: "/Documents") else { return nil }
        return docs + saved[range.upperBound...]
    }

    private func tick() {
        guard let session, !tickInFlight else { return }
        tickInFlight = true
        let inspected = selection
        let tab = detailTab
        let saveResume = Date().timeIntervalSince(lastResumeSave) > 30
        if saveResume { lastResumeSave = Date() }
        engineQueue.async {
            // Progress survives a crash or a forced relaunch (build-ipad.sh, iPadOS killing a suspended app):
            // libtorrent writes resume files only for torrents that changed.
            if saveResume { session.saveResumeData(onlyIfModified: true) }
            let statuses = session.statuses()
            _ = session.pollEvents()
            var details: PadDetails?
            if let inspected {
                var d = PadDetails(id: inspected)
                switch tab {
                case .files: d.files = session.files(inspected)
                case .peers, .map: d.peers = session.peers(inspected)
                case .trackers: d.trackers = session.trackers(inspected)
                case .info: break
                }
                details = d
            }
            Task { @MainActor in
                let model = PadModel.shared
                model.tickInFlight = false
                model.torrents = statuses
                model.details = details
                model.updateTransferring()
                model.retryManualPeers()
                model.updateIdleTimer()
                model.logProgress()
                model.continuation.tick()
                model.liveActivity.tick(model: model)
            }
        }
    }

    /// Before iPadOS suspends the app: save resume data so nothing is lost.
    func enteredBackground() {
        guard let session else { return }
        let task = UIApplication.shared.beginBackgroundTask(expirationHandler: nil)
        engineQueue.async {
            session.saveResumeData(onlyIfModified: true)
            Thread.sleep(forTimeInterval: 1.5)  // let libtorrent write the files
            DispatchQueue.main.async { MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(task) } }
        }
    }

    private func updateIdleTimer() {
        let downloading = torrents.contains { $0.activity == .downloading && !$0.isPaused }
        UIApplication.shared.isIdleTimerDisabled = keepAwake && downloading
    }

    // MARK: Adding

    /// A .torrent from Files / another app, or a magnet link.
    func open(_ url: URL) {
        if url.scheme == "magnet" {
            queueAdd([magnetEntry(url.absoluteString)])
            return
        }
        guard url.isFileURL else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Keep a private copy: the original may be in another app's sandbox or the Inbox.
        let inbox = stateDirectory.appendingPathComponent("Incoming", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let copy = inbox.appendingPathComponent(UUID().uuidString + ".torrent")
        do {
            try FileManager.default.copyItem(at: url, to: copy)
            if url.path.contains("/Documents/Inbox/") { try? FileManager.default.removeItem(at: url) }
            queueAdd([try fileEntry(copy)])
        } catch {
            errorMessage = "Couldn't open \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    func fileEntry(_ url: URL) throws -> PadPendingAdd.Entry {
        let info = try TorrentSession.readTorrentInfo(url)
        let raw = (try? TorrentSession.readTorrentFiles(url)) ?? []
        let files = raw.enumerated().compactMap { i, f in f.size < 0 ? nil : (index: i, path: f.path, size: f.size) }
        return .init(source: .file(url), name: info.name, size: info.totalSize, infoHash: info.id, files: files,
                     totalFileEntries: raw.count)
    }

    func magnetEntry(_ link: String) -> PadPendingAdd.Entry {
        let name = URLComponents(string: link)?.queryItems?.first { $0.name == "dn" }?.value ?? "Magnet link"
        return .init(source: .magnet(link), name: name, size: nil, files: [], totalFileEntries: 0)
    }

    func queueAdd(_ entries: [PadPendingAdd.Entry], note: String? = nil, peers: [PeerAddress] = [], from sender: String? = nil) {
        var entries = entries
        // Sent again for a torrent that's already here (e.g. it lost its peer): just connect, no Add sheet.
        if !peers.isEmpty, let session {
            let known = entries.filter { e in e.infoHash.map { id in torrents.contains { $0.id == id } } ?? false }
            for e in known {
                guard let id = e.infoHash else { continue }
                manualPeers[id] = peers
                if torrents.first(where: { $0.id == id })?.isPaused == false {
                    for p in peers { session.connectPeer(id, ip: p.host, port: p.port) }
                }
            }
            if !known.isEmpty {
                showToast(known.count == 1 ? "Connecting to \(sender ?? "the sender") for \(known[0].name)"
                                           : "Connecting to \(sender ?? "the sender") for \(known.count) torrents")
                let ids = Set(known.map(\.id))
                entries.removeAll { ids.contains($0.id) }
            }
        }
        guard !entries.isEmpty else { return }
        if var existing = pendingAdd {
            existing.entries += entries
            existing.peers += peers
            if let note { existing.note = note }
            pendingAdd = existing
        } else {
            pendingAdd = PadPendingAdd(entries: entries, note: note, peers: peers)
        }
    }

    /// `skipped`: per entry, libtorrent file indices not to download.
    func add(_ pending: PadPendingAdd, start: Bool, skipped: [UUID: Set<Int>]) {
        guard let session else { return }
        for e in pending.entries {
            let source: TorrentSession.AddRequest.Source = switch e.source {
            case .file(let url): .torrentFile(url)
            case .magnet(let link): .magnet(link)
            }
            var request = TorrentSession.AddRequest(source: source, savePath: settings.defaultSavePath)
            request.startMode = start ? .queued : .paused
            if let skip = skipped[e.id], !skip.isEmpty {
                request.filePriorities = (0..<max(e.totalFileEntries, e.files.count)).map { skip.contains($0) ? 0 : 4 }
            }
            do {
                let result = try session.add(request)
                if !pending.peers.isEmpty { manualPeers[result.id] = pending.peers; lastPeerRetry = .distantPast }
                selection = result.id
            } catch {
                errorMessage = "Couldn't add \(e.name): \(error.localizedDescription)"
            }
        }
        if start { continueInBackgroundSoon() }
    }

    /// Ask for background time once the new downloads show up in the next poll.
    private func continueInBackgroundSoon() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.continuation.beginIfNeeded("started downloads")
        }
    }

    private var peersURL: URL { stateDirectory.appendingPathComponent("peers.json") }

    private func saveManualPeers() {
        let plain = manualPeers.mapValues { $0.map { PeerAddress.format(ip: $0.host, port: $0.port) } }
        if let data = try? JSONEncoder().encode(plain) { try? data.write(to: peersURL, options: .atomic) }
    }

    private func loadManualPeers() {
        guard let data = try? Data(contentsOf: peersURL),
              let plain = try? JSONDecoder().decode([String: [String]].self, from: data) else { return }
        let port = settings.peerPort
        manualPeers = plain.mapValues { $0.compactMap { PeerAddress($0, defaultPort: port) } }.filter { !$0.value.isEmpty }
    }

    @ObservationIgnored private var lastProgressLog = Date.distantPast

    /// Every 30 s while something downloads: how it's doing, in the foreground vs. in the background (iPadOS gives
    /// background work a lower priority), so slowdowns can be measured from the log.
    private func logProgress() {
        let active = DownloadContinuation.downloading(self)
        guard !active.isEmpty, Date().timeIntervalSince(lastProgressLog) >= 30 else { return }
        lastProgressLog = Date()
        let state = switch UIApplication.shared.applicationState {
        case .active: "foreground"
        case .inactive: "inactive"
        case .background: continuation.isRunning ? "background (task running)" : "background (no task)"
        @unknown default: "unknown"
        }
        let wanted = active.reduce(Int64(0)) { $0 + $1.totalWanted }
        let done = active.reduce(Int64(0)) { $0 + $1.totalWantedDone }
        let rate = active.reduce(0) { $0 + $1.downloadRate }
        let peers = active.reduce(0) { $0 + $1.connectedPeers }
        PadLog.write("progress [\(state)]: \(Fmt.percent(wanted > 0 ? Double(done) / Double(wanted) : 0)) "
            + "(\(Fmt.bytes(done)) of \(Fmt.bytes(wanted))), ↓ \(Fmt.speedAlways(rate)), \(peers) peers")
    }

    private func retryManualPeers() {
        let now = Date()
        guard !manualPeers.isEmpty, now.timeIntervalSince(lastPeerRetry) >= 20, let session else { return }
        lastPeerRetry = now
        for (id, peers) in manualPeers {
            guard let t = torrents.first(where: { $0.id == id }) else { continue }
            if t.hasMetadata && t.remaining == 0 { manualPeers[id] = nil; continue }
            guard !t.isPaused, t.connectedPeers == 0 else { continue }
            for p in peers { session.connectPeer(id, ip: p.host, port: p.port) }
        }
    }

    // MARK: Swarm Map (SwarmMapSource; the map view is shared with the Mac app)

    private(set) var transferring: Set<String> = []
    @ObservationIgnored private var lastTransfer: [String: Date] = [:]
    @ObservationIgnored private(set) var ownAddresses: [InterfaceAddress] = []
    private(set) var mapPeers: [String: [PeerInfo]] = [:]
    private(set) var mapStatuses: [String: TorrentStatus] = [:]
    private(set) var mapRefreshInterval: TimeInterval = {
        let saved = UserDefaults.standard.double(forKey: "mapRefresh")
        return saved > 0 ? saved : 1
    }()
    @ObservationIgnored private var mapViews = 0
    @ObservationIgnored private var overviewMaps = 0
    @ObservationIgnored private var mapFocus: Set<String> = []
    @ObservationIgnored private var mapTimer: Timer?
    @ObservationIgnored private var mapPollInFlight = false

    /// Traffic in the last 10 s (like the Mac's Active filter), so torrents don't flicker on and off the map.
    private func updateTransferring() {
        let now = Date()
        for t in torrents where t.downloadRate > 0 || t.uploadRate > 0 { lastTransfer[t.id] = now }
        lastTransfer = lastTransfer.filter { now.timeIntervalSince($0.value) < 10 }
        let next = Set(lastTransfer.keys)
        if next != transferring { transferring = next }
    }

    func mapAppeared(focus: String?) {
        mapViews += 1
        if let focus { mapFocus.insert(focus) } else { overviewMaps += 1 }
        restartMapTimer(reapply: mapViews == 1)
    }

    func mapDisappeared(focus: String?) {
        mapViews = max(0, mapViews - 1)
        if let focus { mapFocus.remove(focus) } else { overviewMaps = max(0, overviewMaps - 1) }
        restartMapTimer(reapply: mapViews == 0)
    }

    func setMapRefresh(_ interval: TimeInterval) {
        guard interval != mapRefreshInterval else { return }
        let wasFast = mapRefreshInterval < 0.5
        mapRefreshInterval = interval
        UserDefaults.standard.set(interval, forKey: "mapRefresh")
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
            MainActor.assumeIsolated { PadModel.shared.pollMap() }
        }
    }

    private func pollMap() {
        guard let session, !mapPollInFlight else { return }
        mapPollInFlight = true
        let busiest = overviewMaps > 0
            ? torrents.filter { transferring.contains($0.id) }
                .sorted { $0.downloadRate + $0.uploadRate > $1.downloadRate + $1.uploadRate }
                .prefix(SwarmMapView.maxTorrents + 4).map(\.id)
            : []
        let ids = mapFocus.union(busiest)
        engineQueue.async {
            let statuses = session.statuses()
            var peers: [String: [PeerInfo]] = [:]
            for id in ids { peers[id] = session.peers(id) }
            Task { @MainActor in
                let model = PadModel.shared
                model.mapPollInFlight = false
                guard model.mapViews > 0 else { return }
                model.mapPeers = peers
                model.mapStatuses = Dictionary(statuses.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            }
        }
    }

    func focusPeers(_ id: String) -> [PeerInfo] { details?.id == id ? details?.peers ?? [] : [] }
    func openTorrent(_ id: String) { showingMap = false; selection = id; detailTab = .files }
    func country(for ip: String) -> String? { nil }

    // MARK: Actions

    func pause(_ id: String) { session?.pause(id) }
    func resume(_ id: String) { session?.resume(id); continueInBackgroundSoon() }
    func remove(_ id: String, deleteData: Bool) {
        session?.remove(id, deleteFiles: deleteData)
        if selection == id { selection = nil }
        manualPeers[id] = nil
    }
    func pauseAll() { torrents.forEach { session?.pause($0.id) } }
    func resumeAll() { torrents.forEach { session?.resume($0.id) }; continueInBackgroundSoon() }
    func setFilePriority(_ id: String, file: Int, priority: Int) { session?.setFilePriority(id, file: file, priority: priority) }
    func status(_ id: String) -> TorrentStatus? { torrents.first { $0.id == id } }
    func magnet(_ id: String) -> String? { session?.magnetURI(id) }
}
