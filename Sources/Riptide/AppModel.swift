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
    case all, downloading, seeding, completed, paused, queued, active, checking, errors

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
        }
    }

    func matches(_ t: TorrentStatus) -> Bool {
        switch self {
        case .all: true
        case .downloading: t.activity == .downloading || t.activity == .downloadingMetadata
        case .seeding: t.activity == .seeding
        case .completed: t.remaining == 0 && t.hasMetadata
        case .paused: t.activity == .paused
        case .queued: t.activity == .queued
        case .active: t.isActive
        case .checking: t.activity == .checking
        case .errors: t.activity == .error
        }
    }
}

enum SidebarItem: Hashable {
    case status(StatusFilter)
    case group(UUID)
    case ungrouped
}

/// One table row: the engine status plus app-level data (group).
struct TorrentRow: Identifiable, Hashable {
    let status: TorrentStatus
    let groupName: String
    let groupColor: String?
    var id: String { status.id }
    var name: String { status.name }
    var size: Int64 { status.totalWanted }
    var progress: Double { status.progress }
    var stateLabel: String { status.activity.label }
    var downloadRate: Int { status.downloadRate }
    var uploadRate: Int { status.uploadRate }
    var eta: Int { status.eta ?? Int.max }
    var ratio: Double { status.ratio }
    var seeds: Int { status.connectedSeeds }
    var peers: Int { status.connectedPeers - status.connectedSeeds }
    var added: Date { status.addedDate }
    var queuePosition: Int { status.queuePosition < 0 ? Int.max : status.queuePosition }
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
    struct Entry: Identifiable, Hashable {
        let id = UUID()
        let source: Source
        let name: String
        let size: Int64?
        let error: String?
    }
    let id = UUID()
    var entries: [Entry]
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
    private(set) var dhtNodes = 0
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
    var sortOrder: [KeyPathComparator<TorrentRow>] = [KeyPathComparator(\.added, order: .reverse)]
    var showInspector = true
    var inspectorTab: InspectorTab = .general
    private(set) var details: TorrentDetails?
    var pendingAdd: PendingAdd?
    var showTransmissionImport = false
    var editingGroup: TorrentGroup?
    var errorMessage: String?

    let connectivity = ConnectivityMonitor()
    /// SwiftUI's openSettings, handed over by the main window (AppKit's showSettingsWindow: doesn't reach the Settings scene).
    @ObservationIgnored var openSettingsAction: (() -> Void)?
    let stateDirectory: URL
    private let settingsStore: JSONStore<EngineSettings>
    private let libraryStore: JSONStore<LibraryState>
    private let engineQueue = DispatchQueue(label: "riptide.engine", qos: .userInitiated)
    private var timer: Timer?
    private var tickInFlight = false
    private var applyTask: Task<Void, Never>?
    private var lastUploadActivity: [String: Date] = [:]
    private var lastResumeSave = Date()

    enum InspectorTab: String, CaseIterable { case general = "General", files = "Files", trackers = "Trackers", peers = "Peers" }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        stateDirectory = ProcessInfo.processInfo.environment["RIPTIDE_STATE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? support.appendingPathComponent("Riptide", isDirectory: true)
        settingsStore = JSONStore(url: stateDirectory.appendingPathComponent("settings.json"))
        libraryStore = JSONStore(url: stateDirectory.appendingPathComponent("library.json"))
        settings = settingsStore.load() ?? EngineSettings()
        library = libraryStore.load() ?? LibraryState()
        mapping = MappingStatus(enabled: false)
        openFileLimit = ProcessLimits.raiseOpenFileLimit()
        mapping = MappingStatus(enabled: settings.portMappingEnabled)
        try? settingsStore.save(settings)
        startEngine()
    }

    // MARK: Engine lifecycle

    private func startEngine() {
        lastSnapshot = NetworkInspector.snapshot()
        do {
            let s = try TorrentSession(stateDirectory: stateDirectory.appendingPathComponent("engine", isDirectory: true),
                                       settings: libtorrentSettings())
            session = s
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
    }

    func shutdown() {
        log("Shutting down (\(torrents.count) torrents, saving resume data)")
        timer?.invalidate()
        applyTask?.cancel()
        flushPendingSettings()
        saveLibrary()
        session?.close()
    }

    func libtorrentSettings() -> [String: String] {
        appliedListen = settings.listenInterfaces(snapshot: lastSnapshot)
        return settings.libtorrentSettings(listenInterfaces: appliedListen, openFileLimit: openFileLimit)
    }

    private func settingsDidChange(from old: EngineSettings) {
        guard old != settings else { return }
        try? settingsStore.save(settings)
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
        let listen = settings.listenInterfaces(snapshot: snapshot)
        guard listen != appliedListen, let session else { return }
        log("Listen addresses changed: \(appliedListen) → \(listen)")
        try? session.apply(settings: libtorrentSettings())
        listenFailures.removeAll()
        mapping = MappingStatus(enabled: settings.portMappingEnabled)
    }

    /// Retry binding the peer port (e.g. after another app released it).
    func retryListening() {
        listenFailures = []
        mapping = MappingStatus(enabled: settings.portMappingEnabled)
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
        let wantStats = Int(Date().timeIntervalSince1970) % 5 == 0
        engineQueue.async {
            if wantStats { session.requestStats() }
            let statuses = session.statuses()
            let events = session.pollEvents()
            var details: TorrentDetails?
            if let inspected {
                var d = TorrentDetails(id: inspected)
                switch tab {
                case .files: d.files = session.files(inspected)
                case .trackers: d.trackers = session.trackers(inspected)
                case .peers: d.peers = session.peers(inspected)
                case .general: break
                }
                details = d
            }
            Task { @MainActor in
                AppModel.shared.apply(statuses: statuses, events: events, details: details)
            }
        }
    }

    private func apply(statuses: [TorrentStatus], events: [EngineEvent], details: TorrentDetails?) {
        tickInFlight = false
        torrents = statuses
        self.details = details
        events.forEach(handle)
        enforceSeedLimits()
        if Date().timeIntervalSince(lastResumeSave) > 300 {
            lastResumeSave = Date()
            session?.saveResumeData(onlyIfModified: true)
        }
    }

    private func handle(_ event: EngineEvent) {
        switch event {
        case .torrentFinished(let id):
            log("Finished: \(name(of: id))")
        case .torrentError(let id, let message):
            log("Error in \(name(of: id)): \(message)")
        case .fileError(let id, let message):
            log("File error in \(name(of: id)): \(message)")
        case .trackerError, .metadataReceived, .torrentRemoved:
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
        case .sessionStats(let nodes):
            dhtNodes = nodes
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

    private func enforceSeedLimits() {
        let now = Date()
        for t in torrents where t.activity == .seeding {
            if t.uploadRate > 0 || lastUploadActivity[t.id] == nil { lastUploadActivity[t.id] = now }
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
               now.timeIntervalSince(last) >= Double(idleLimit * 60) { reason = "idle for \(idleLimit) min" }
            if let reason {
                session?.pause(t.id)
                library.torrents[t.id, default: TorrentMeta()].stoppedBySeedLimit = true
                log("Stopped seeding \(t.name): \(reason)")
            }
        }
    }

    // MARK: Derived data

    var rows: [TorrentRow] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        let filtered = torrents.filter { t in
            switch sidebarSelection {
            case .status(let f): if !f.matches(t) { return false }
            case .group(let g): if library.groupID(of: t.id) != g { return false }
            case .ungrouped: if library.groupID(of: t.id) != nil { return false }
            case nil: break
            }
            return query.isEmpty || t.name.lowercased().contains(query)
        }
        let groups = Dictionary(uniqueKeysWithValues: library.groups.map { ($0.id, $0) })
        let rows = filtered.map { t -> TorrentRow in
            let g = library.groupID(of: t.id).flatMap { groups[$0] }
            return TorrentRow(status: t, groupName: g?.name ?? "", groupColor: g?.colorHex)
        }
        return rows.sorted(using: sortOrder)
    }

    func count(_ filter: StatusFilter) -> Int { torrents.lazy.filter(filter.matches).count }
    func count(group: UUID?) -> Int { torrents.lazy.filter { self.library.groupID(of: $0.id) == group }.count }

    var totalDownloadRate: Int { torrents.reduce(0) { $0 + $1.downloadRate } }
    var totalUploadRate: Int { torrents.reduce(0) { $0 + $1.uploadRate } }

    func status(_ id: String) -> TorrentStatus? { torrents.first { $0.id == id } }
    private func name(of id: String) -> String { status(id)?.name ?? String(id.prefix(8)) }

    // MARK: Actions

    func start(_ ids: Set<String>, force: Bool = false) {
        for id in ids {
            session?.resume(id, force: force)
            library.torrents[id]?.stoppedBySeedLimit = false
            lastUploadActivity[id] = Date()
        }
    }

    func pause(_ ids: Set<String>) { ids.forEach { session?.pause($0) } }
    func recheck(_ ids: Set<String>) { ids.forEach { session?.recheck($0) } }
    func reannounce(_ ids: Set<String>) { ids.forEach { session?.reannounce($0) } }
    func moveInQueue(_ ids: Set<String>, _ move: TorrentSession.QueueMove) { ids.forEach { session?.moveInQueue($0, move) } }

    func remove(_ ids: Set<String>, deleteData: Bool) {
        for id in ids {
            session?.remove(id, deleteFiles: deleteData)
            library.torrents[id] = nil
        }
        selection.subtract(ids)
        torrents.removeAll { ids.contains($0.id) }
    }

    func assign(_ ids: Set<String>, to group: UUID?) { library.assign(ids, to: group) }

    func setLocation(_ ids: Set<String>, to url: URL) {
        ids.forEach { session?.moveStorage($0, to: url.path) }
    }

    func setSequential(_ ids: Set<String>, _ on: Bool) { ids.forEach { session?.setSequential($0, on) } }
    func setFilePriority(_ id: String, file: Int, priority: Int) { session?.setFilePriority(id, file: file, priority: priority) }

    func setSeedLimits(_ id: String, ratioMode: SeedLimitMode, ratio: Double) {
        library.torrents[id, default: TorrentMeta()].ratioMode = ratioMode
        library.torrents[id, default: TorrentMeta()].ratioLimit = ratio
    }

    func startAll(in group: UUID?) { start(Set(torrents.filter { library.groupID(of: $0.id) == group }.map(\.id))) }
    func pauseAll(in group: UUID?) { pause(Set(torrents.filter { library.groupID(of: $0.id) == group }.map(\.id))) }

    private func applyPeerLimits(to id: String) {
        session?.setPeerLimits(id, maxConnections: settings.perTorrentConnectionLimit, maxUploads: settings.perTorrentUploadSlotLimit)
    }

    // MARK: Adding

    func open(_ urls: [URL]) {
        var entries: [PendingAdd.Entry] = []
        for url in urls {
            if url.scheme == "magnet" {
                entries.append(magnetEntry(url.absoluteString))
            } else if url.scheme == "riptide" {
                handleCommand(url)
            } else if url.isFileURL {
                do {
                    let info = try TorrentSession.readTorrentInfo(url)
                    entries.append(.init(source: .file(url), name: info.name, size: info.totalSize, error: nil))
                } catch {
                    entries.append(.init(source: .file(url), name: url.lastPathComponent, size: nil, error: error.localizedDescription))
                }
            }
        }
        guard !entries.isEmpty else { return }
        if var existing = pendingAdd {
            existing.entries += entries
            pendingAdd = existing
        } else {
            pendingAdd = PendingAdd(entries: entries)
        }
        NSApp.activate()
    }

    func magnetEntry(_ link: String) -> PendingAdd.Entry {
        let name = URLComponents(string: link)?.queryItems?.first { $0.name == "dn" }?.value ?? "Magnet link"
        return .init(source: .magnet(link), name: name, size: nil, error: nil)
    }

    /// riptide://connectivity/test, riptide://connectivity/retry, riptide://settings/<tab> — for scripting and verification.
    private func handleCommand(_ url: URL) {
        switch (url.host, url.path) {
        case ("connectivity", "/test"): connectivity.schedule(.manual, after: 0)
        case ("connectivity", "/retry"): retryListening()
        case ("settings", let path):
            UserDefaults.standard.set(path.isEmpty ? "general" : String(path.dropFirst()), forKey: "settingsTab")
            NSApp.activate()
            openSettingsAction?()
        default: log("Unknown command \(url.absoluteString)")
        }
    }

    func savePath(for group: UUID?) -> String {
        library.group(group)?.savePath ?? settings.defaultSavePath
    }

    func add(_ entries: [PendingAdd.Entry], group: UUID?, savePath: String, start: Bool) {
        var added: [String] = []
        for entry in entries where entry.error == nil {
            let source: TorrentSession.AddRequest.Source = switch entry.source {
            case .file(let url): .torrentFile(url)
            case .magnet(let link): .magnet(link)
            }
            var req = TorrentSession.AddRequest(source: source, savePath: savePath)
            req.startMode = start ? .queued : .paused
            do {
                guard let r = try session?.add(req) else { continue }
                if r.duplicate { log("Already added: \(entry.name)"); continue }
                added.append(r.id)
                applyPeerLimits(to: r.id)
            } catch {
                errorMessage = "Couldn't add \(entry.name): \(error.localizedDescription)"
            }
        }
        if !added.isEmpty {
            var lib = library
            lib.assign(added, to: group)
            library = lib
            selection = Set(added)
        }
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
