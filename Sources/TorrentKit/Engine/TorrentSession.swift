import CRiptideBridge
import Foundation

/// Swift face of the libtorrent session. libtorrent's session API is thread-safe
/// (calls are posted to its network thread), so this type is Sendable.
public final class TorrentSession: @unchecked Sendable {
    private let lifecycle = NSCondition()
    private var rawHandle: OpaquePointer?
    private var closing = false
    private var activeCalls = 0
    private let pollLock = NSLock()
    public let stateDirectory: URL

    public static var libtorrentVersion: String { String(cString: rt_libtorrent_version()) }

    public init(stateDirectory: URL, settings: [String: String]) throws {
        self.stateDirectory = stateDirectory
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let pack = try SettingsPack(settings)
        var err = [CChar](repeating: 0, count: 1024)
        guard let h = rt_session_create(stateDirectory.path, pack.pointer, &err, err.count) else {
            throw EngineError.message(cstr(err))
        }
        rawHandle = h
    }

    deinit { close() }

    /// Keep the native session alive for the entire call, including any C callbacks. Reads, writes
    /// and background polling can still overlap. Once shutdown starts, no new calls can enter.
    @discardableResult
    private func withHandle<T>(_ body: (OpaquePointer) -> T) -> T? {
        lifecycle.lock()
        guard !closing, let handle = rawHandle else {
            lifecycle.unlock()
            return nil
        }
        activeCalls += 1
        lifecycle.unlock()
        defer {
            lifecycle.lock()
            activeCalls -= 1
            if closing && activeCalls == 0 { lifecycle.broadcast() }
            lifecycle.unlock()
        }
        return body(handle)
    }

    private func requireHandle<T>(_ body: (OpaquePointer) -> T) throws -> T {
        guard let result = withHandle(body) else { throw EngineError.message("The torrent session is closed.") }
        return result
    }

    /// Waits for current calls, writes resume data for every torrent and shuts libtorrent down.
    public func close() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        while closing { lifecycle.wait() }
        guard let handle = rawHandle else { return }
        closing = true
        while activeCalls > 0 { lifecycle.wait() }
        rawHandle = nil
        lifecycle.unlock()
        rt_session_destroy(handle)
        lifecycle.lock()
        closing = false
        lifecycle.broadcast()
    }

    public var resumeDirectory: URL { stateDirectory.appendingPathComponent("resume", isDirectory: true) }

    public func apply(settings: [String: String]) throws {
        let pack = try SettingsPack(settings)
        try requireHandle { rt_session_apply_settings($0, pack.pointer) }
    }

    public func reopenSockets() { withHandle { rt_session_reopen_sockets($0) } }
    public var listenPort: Int { withHandle { Int(rt_session_listen_port($0)) } ?? 0 }
    public var isListening: Bool { withHandle { rt_session_is_listening($0) } ?? false }
    public func requestStats() { withHandle { rt_session_request_stats($0) } }
    public func saveResumeData(onlyIfModified: Bool = true) { withHandle { rt_session_save_resume_data($0, onlyIfModified) } }

    // MARK: Adding

    public struct AddRequest: Sendable {
        public enum Source: Sendable { case torrentFile(URL), magnet(String), resumeFile(URL) }
        public var source: Source
        public var savePath: String
        public var startMode: StartMode = .queued
        public var sequential = false
        public var seedModeIfComplete = false
        public var uploaded: Int64 = 0
        public var downloaded: Int64 = 0
        public var addedDate: Date?
        public var completedDate: Date?
        public var seedingSeconds: Int64 = 0
        public var activeSeconds: Int64 = 0
        public var filePriorities: [Int] = []
        public var fileNames: [String?] = []

        public init(source: Source, savePath: String) {
            self.source = source
            self.savePath = savePath
        }
    }

    public struct AddResult: Sendable, Equatable {
        public let id: String
        public let duplicate: Bool
        public let usedSeedMode: Bool
    }

    @discardableResult
    public func add(_ request: AddRequest) throws -> AddResult {
        guard let result = try add(request, restoringLibrary: false) else {
            throw EngineError.message("The torrent could not be added.")
        }
        return result
    }

    private func add(_ request: AddRequest, restoringLibrary: Bool) throws -> AddResult? {
        var idBuf = [CChar](repeating: 0, count: 64)
        var err = [CChar](repeating: 0, count: 1024)
        var seedMode = false
        var torrentFile: String?
        var magnet: String?
        var resume: String?
        switch request.source {
        case .torrentFile(let url): torrentFile = url.path
        case .magnet(let m): magnet = m
        case .resumeFile(let url): resume = url.path
        }
        let priorities = request.filePriorities.map { Int32(clamping: $0) }
        let code: Int32 = try requireHandle { handle in
            withOptionalCString(torrentFile) { tf in
                withOptionalCString(magnet) { mg in
                    withOptionalCString(resume) { rs in
                        request.savePath.withCString { sp in
                            withCStringArray(request.fileNames) { names in
                                priorities.withUnsafeBufferPointer { prio in
                                    var p = rt_add_params()
                                    p.torrent_file = tf
                                    p.magnet_uri = mg
                                    p.resume_file = rs
                                    p.restoring_library = restoringLibrary
                                    p.save_path = sp
                                    p.start_mode = request.startMode.rawValue
                                    p.sequential = request.sequential
                                    p.seed_mode_if_complete = request.seedModeIfComplete
                                    p.uploaded = request.uploaded
                                    p.downloaded = request.downloaded
                                    p.added_time = Int64(request.addedDate?.timeIntervalSince1970 ?? 0)
                                    p.completed_time = Int64(request.completedDate?.timeIntervalSince1970 ?? 0)
                                    p.seeding_seconds = request.seedingSeconds
                                    p.active_seconds = request.activeSeconds
                                    p.file_priorities = prio.isEmpty ? nil : prio.baseAddress
                                    p.file_priorities_count = Int32(prio.count)
                                    p.file_names = names
                                    p.file_names_count = Int32(request.fileNames.count)
                                    return rt_session_add_torrent(handle, &p, &idBuf, &seedMode, &err, err.count)
                                }
                            }
                        }
                    }
                }
            }
        }
        if code == Int32(RT_ADD_ERROR) { throw EngineError.message(cstr(err)) }
        if code == Int32(RT_ADD_DEFERRED) { return nil }
        return AddResult(id: cstr(idBuf), duplicate: code == Int32(RT_ADD_DUPLICATE), usedSeedMode: seedMode)
    }

    /// Re-adds every torrent saved in the resume directory. Returns ids and failures.
    /// `movedPath` maps a torrent's saved folder to where it is now (nil = unchanged). Changing it here, before
    /// libtorrent looks for the files, keeps the saved progress without hashing everything again.
    public func restoreSavedTorrents(movedPath: ((String) -> String?)? = nil) -> (restored: [String], failed: [(file: String, error: String)]) {
        let files = (try? FileManager.default.contentsOfDirectory(at: resumeDirectory, includingPropertiesForKeys: nil)) ?? []
        // Left by a write that failed (e.g. a full disk) in older versions; the .fastresume next to it is intact.
        for url in files where url.pathExtension == "tmp" { try? FileManager.default.removeItem(at: url) }
        var restored: [String] = []
        var failed: [(String, String)] = []
        // A v1 magnet may have a second record with hybrid metadata in an older library.
        // Let the bridge restore that record first, regardless of directory enumeration order.
        let resumes = files.filter { $0.pathExtension == "fastresume" }
        var deferred: [(URL, String)] = []
        func restore(_ url: URL, path: String, firstPass: Bool) {
            do {
                guard let r = try add(AddRequest(source: .resumeFile(url), savePath: path), restoringLibrary: firstPass) else {
                    deferred.append((url, path))
                    return
                }
                if !r.duplicate { restored.append(r.id) }
            } catch {
                failed.append((url.lastPathComponent, error.localizedDescription))
            }
        }
        for url in resumes {
            var path = ""
            if let movedPath, let data = try? Data(contentsOf: url),
               let saved = (try? Bencode.decode(data))?["save_path"]?.string, let now = movedPath(saved), now != saved {
                path = now
            }
            restore(url, path: path, firstPass: resumes.count > 1)
        }
        for (url, path) in deferred { restore(url, path: path, firstPass: false) }
        return (restored, failed)
    }

    // MARK: Status

    /// Also used for the last poll before iOS suspends the app. In libtorrent 2.1 the
    /// save requests post their alerts on the network thread. The synchronous status
    /// query waits for those requests, then pollEvents writes the files to disk.
    public func pollSnapshot(savingResumeData: Bool = false) -> (statuses: [TorrentStatus], events: [EngineEvent]) {
        if savingResumeData { saveResumeData(onlyIfModified: true) }
        let current = statuses()
        return (current, pollEvents())
    }

    public func statuses() -> [TorrentStatus] {
        let box = Box<[TorrentStatus]>([])
        withHandle { handle in
            rt_session_get_status(handle, Unmanaged.passUnretained(box).toOpaque()) { ctx, st in
                guard let ctx, let st else { return }
                Unmanaged<Box<[TorrentStatus]>>.fromOpaque(ctx).takeUnretainedValue().value.append(TorrentStatus(st.pointee))
            }
        }
        return box.value
    }

    public func pollEvents() -> [EngineEvent] {
        let box = Box<[EngineEvent]>([])
        // libtorrent invalidates the previous batch of alert pointers on the next pop_alerts.
        _ = pollLock.withLock {
            withHandle { handle in
                rt_session_poll_events(handle, Unmanaged.passUnretained(box).toOpaque()) { ctx, ev in
                    guard let ctx, let ev, let event = EngineEvent(ev.pointee) else { return }
                    Unmanaged<Box<[EngineEvent]>>.fromOpaque(ctx).takeUnretainedValue().value.append(event)
                }
            }
        }
        return box.value
    }

    // MARK: Actions

    @discardableResult public func pause(_ id: String) -> Bool { withHandle { rt_torrent_pause($0, id) } ?? false }
    @discardableResult public func resume(_ id: String, force: Bool = false) -> Bool { withHandle { rt_torrent_resume($0, id, force) } ?? false }
    @discardableResult public func recheck(_ id: String) -> Bool { withHandle { rt_torrent_recheck($0, id) } ?? false }
    @discardableResult public func reannounce(_ id: String) -> Bool { withHandle { rt_torrent_reannounce($0, id) } ?? false }
    @discardableResult public func remove(_ id: String, deleteFiles: Bool) -> Bool { withHandle { rt_torrent_remove($0, id, deleteFiles) } ?? false }
    @discardableResult public func setSequential(_ id: String, _ on: Bool) -> Bool { withHandle { rt_torrent_set_sequential($0, id, on) } ?? false }
    @discardableResult public func moveStorage(_ id: String, to path: String) -> Bool { withHandle { rt_torrent_move_storage($0, id, path) } ?? false }
    /// Points a torrent at a folder that already holds its files (nothing is moved), e.g. after iPadOS moved the
    /// app's sandbox.
    @discardableResult public func resetSavePath(_ id: String, to path: String) -> Bool { withHandle { rt_torrent_reset_save_path($0, id, path) } ?? false }
    @discardableResult public func setLimits(_ id: String, downloadBps: Int, uploadBps: Int) -> Bool {
        let limits = SpeedLimits(download: downloadBps, upload: uploadBps)
        return withHandle { rt_torrent_set_limits($0, id, Int32(limits.download), Int32(limits.upload)) } ?? false
    }
    @discardableResult public func setPeerLimits(_ id: String, maxConnections: Int, maxUploads: Int) -> Bool {
        withHandle { rt_torrent_set_peer_limits($0, id, Int32(clamping: maxConnections), Int32(clamping: maxUploads)) } ?? false
    }
    @discardableResult public func setFilePriority(_ id: String, file: Int, priority: Int) -> Bool {
        withHandle { rt_torrent_set_file_priority($0, id, Int32(clamping: file), Int32(clamping: priority)) } ?? false
    }
    @discardableResult public func connectPeer(_ id: String, ip: String, port: Int) -> Bool {
        guard (1...65535).contains(port) else { return false }
        return withHandle { rt_torrent_connect_peer($0, id, ip, Int32(port)) } ?? false
    }

    public enum QueueMove: Int32, Sendable { case up = 0, down, top, bottom }
    @discardableResult public func moveInQueue(_ id: String, _ move: QueueMove) -> Bool {
        withHandle { rt_torrent_queue_move($0, id, move.rawValue) } ?? false
    }

    /// Apply a selection in queue order, regardless of the visible table sort. Take a fresh
    /// snapshot for multi-row moves so repeated clicks don't depend on the next polling tick.
    public func moveInQueue(_ ids: Set<String>, _ move: QueueMove) {
        guard !ids.isEmpty else { return }
        if ids.count == 1, let id = ids.first {
            moveInQueue(id, move)
            return
        }
        var queue = statuses().filter { $0.queuePosition >= 0 }.sorted { $0.queuePosition < $1.queuePosition }.map(\.id)
        if move == .top || move == .down { queue.reverse() }
        // Moving up/down within a block already at its boundary would swap selected neighbors.
        let step = move == .up || move == .down
        for id in queue.drop(while: { step && ids.contains($0) }) where ids.contains(id) {
            moveInQueue(id, move)
        }
    }

    // MARK: Details

    public func files(_ id: String) -> [TorrentFile] {
        let box = Box<[TorrentFile]>([])
        withHandle { handle in
            _ = rt_torrent_get_files(handle, id, Unmanaged.passUnretained(box).toOpaque()) { ctx, f in
                guard let ctx, let f else { return }
                let e = f.pointee
                Unmanaged<Box<[TorrentFile]>>.fromOpaque(ctx).takeUnretainedValue().value.append(
                    TorrentFile(index: Int(e.index), path: cstr(e.path), size: e.size, downloaded: e.downloaded,
                                priority: Int(e.priority)))
            }
        }
        return box.value
    }

    public func trackers(_ id: String) -> [TrackerInfo] {
        let box = Box<[TrackerInfo]>([])
        withHandle { handle in
            _ = rt_torrent_get_trackers(handle, id, Unmanaged.passUnretained(box).toOpaque()) { ctx, t in
                guard let ctx, let t else { return }
                let e = t.pointee
                Unmanaged<Box<[TrackerInfo]>>.fromOpaque(ctx).takeUnretainedValue().value.append(
                    TrackerInfo(url: cstr(e.url), tier: Int(e.tier),
                                status: TrackerInfo.Status(rawValue: e.status) ?? .notContacted,
                                message: cstr(e.message), seeds: Int(e.seeds), peers: Int(e.peers),
                                downloaded: Int(e.downloaded), endpoints: TrackerInfo.parseEndpoints(cstr(e.endpoints))))
            }
        }
        return box.value
    }

    public func peers(_ id: String) -> [PeerInfo] {
        let box = Box<[PeerInfo]>([])
        withHandle { handle in
            _ = rt_torrent_get_peers(handle, id, Unmanaged.passUnretained(box).toOpaque()) { ctx, p in
                guard let ctx, let p else { return }
                let e = p.pointee
                Unmanaged<Box<[PeerInfo]>>.fromOpaque(ctx).takeUnretainedValue().value.append(
                    PeerInfo(ip: cstr(e.ip), port: Int(e.port), client: cstr(e.client), progress: Double(e.progress),
                             downloadRate: Int(e.download_rate), uploadRate: Int(e.upload_rate),
                             totalDownload: e.total_download, totalUpload: e.total_upload, isSeed: e.is_seed,
                             isUTP: e.is_utp, isEncrypted: e.is_encrypted, isIncoming: e.is_incoming))
            }
        }
        return box.value
    }

    // MARK: More operations

    /// Magnet link (also works before metadata is known).
    public func magnetURI(_ id: String) -> String? {
        let box = Box<String?>(nil)
        withHandle { handle in
            _ = rt_torrent_magnet_uri(handle, id, Unmanaged.passUnretained(box).toOpaque()) { ctx, s in
                guard let ctx else { return }
                Unmanaged<Box<String?>>.fromOpaque(ctx).takeUnretainedValue().value = cstr(s)
            }
        }
        return box.value
    }

    /// Writes the torrent (metadata + current trackers) as a .torrent file.
    public func saveTorrentFile(_ id: String, to url: URL) throws {
        var err = [CChar](repeating: 0, count: 1024)
        let saved = try requireHandle { rt_torrent_save_torrent_file($0, id, url.path, &err, err.count) }
        if !saved { throw EngineError.message(cstr(err)) }
    }

    /// Replaces the tracker list and re-announces.
    @discardableResult
    public func replaceTrackers(_ id: String, _ trackers: [(url: String, tier: Int)]) -> Bool {
        let tiers = trackers.map { Int32($0.tier) }
        return withCStringArray(trackers.map { Optional($0.url) }) { urls in
            tiers.withUnsafeBufferPointer { t in
                withHandle { rt_torrent_replace_trackers($0, id, urls, t.baseAddress, Int32(trackers.count)) } ?? false
            }
        }
    }

    /// Blocks the given address ranges session-wide (replacing the previous filter). Returns ranges applied.
    @discardableResult
    public func setIPFilter(_ ranges: [(first: String, last: String)]) -> Int {
        guard !ranges.isEmpty else { return withHandle { Int(rt_session_set_ip_filter($0, nil, nil, 0)) } ?? 0 }
        return withCStringArray(ranges.map { Optional($0.first) }) { firsts in
            withCStringArray(ranges.map { Optional($0.last) }) { lasts in
                withHandle { Int(rt_session_set_ip_filter($0, firsts, lasts, Int32(ranges.count))) } ?? 0
            }
        }
    }

    /// The client name peers on the local network see (extension handshake), instead of the identity's user agent;
    /// nil = the same for everyone. Trackers and internet peers are unaffected; the peer ID doesn't change.
    public func setLANClientName(_ name: String?) { withHandle { rt_session_set_lan_client_name($0, name) } }

    /// Address ranges to treat as the local network (see `LocalNetwork.subnetRanges`), besides libtorrent's
    /// private / link-local / loopback defaults.
    @discardableResult
    public func setLocalNetworks(_ ranges: [(first: String, last: String)]) -> Int {
        guard !ranges.isEmpty else { return withHandle { Int(rt_session_set_local_networks($0, nil, nil, 0)) } ?? 0 }
        return withCStringArray(ranges.map { Optional($0.first) }) { firsts in
            withCStringArray(ranges.map { Optional($0.last) }) { lasts in
                withHandle { Int(rt_session_set_local_networks($0, firsts, lasts, Int32(ranges.count))) } ?? 0
            }
        }
    }

    // MARK: .torrent files

    public static func readTorrentInfo(_ url: URL) throws -> TorrentFileInfo {
        let box = Box<TorrentFileInfo?>(nil)
        var err = [CChar](repeating: 0, count: 1024)
        let ok = withExtendedLifetime(box) {
            rt_read_torrent_info(url.path, Unmanaged.passUnretained(box).toOpaque(), { ctx, info in
                guard let ctx, let info else { return }
                let i = info.pointee
                Unmanaged<Box<TorrentFileInfo?>>.fromOpaque(ctx).takeUnretainedValue().value = TorrentFileInfo(
                    id: cstr(i.id), name: cstr(i.name), totalSize: i.total_size, fileCount: Int(i.num_files),
                    isPrivate: i.is_private, comment: cstr(i.comment))
            }, &err, err.count)
        }
        guard ok, let info = box.value else { throw EngineError.message(cstr(err)) }
        return info
    }

    /// File paths as stored in the .torrent (index order). Pad files are reported with size -1.
    public static func readTorrentFiles(_ url: URL) throws -> [(path: String, size: Int64)] {
        let box = Box<[(String, Int64)]>([])
        var err = [CChar](repeating: 0, count: 1024)
        let ok = withExtendedLifetime(box) {
            rt_read_torrent_files(url.path, Unmanaged.passUnretained(box).toOpaque(), { ctx, _, path, size in
                guard let ctx else { return }
                Unmanaged<Box<[(String, Int64)]>>.fromOpaque(ctx).takeUnretainedValue().value.append((cstr(path), size))
            }, &err, err.count)
        }
        guard ok else { throw EngineError.message(cstr(err)) }
        return box.value
    }

    public struct CreateOptions: Sendable {
        public enum Format: Int32, Sendable { case hybrid = 0, v1 = 1, v2 = 2 }
        public var source: URL
        public var output: URL
        /// Outer array = tiers.
        public var trackers: [[String]] = []
        public var webSeeds: [String] = []
        public var comment = ""
        public var creator = "Riptide"
        /// Private trackers often require a "source" tag so the info-hash is unique to them.
        public var sourceTag = ""
        public var pieceSize = 0
        public var isPrivate = false
        public var format: Format = .hybrid
        /// Leave out .DS_Store and other dot-files/folders (private trackers often reject them).
        public var skipHiddenFiles = true
        public init(source: URL, output: URL) {
            self.source = source
            self.output = output
        }
    }

    /// Creates a .torrent, reporting (piecesDone, totalPieces) on the calling thread. Returns its id.
    @discardableResult
    public static func createTorrent(_ o: CreateOptions, progress: ((Int, Int) -> Void)? = nil) throws -> String {
        let flat = o.trackers.enumerated().flatMap { tier, urls in urls.map { ($0, Int32(tier)) } }
        let box = Box<((Int, Int) -> Void)?>(progress)
        var err = [CChar](repeating: 0, count: 1024)
        var idBuf = [CChar](repeating: 0, count: 64)
        let ok: Bool = withExtendedLifetime(box) {
            withCStringArray(flat.map { Optional($0.0) }) { trackers in
                withCStringArray(o.webSeeds.map { Optional($0) }) { seeds in
                    flat.map(\.1).withUnsafeBufferPointer { tiers in
                        o.source.path.withCString { src in
                            o.output.path.withCString { out in
                                o.comment.withCString { comment in
                                    o.creator.withCString { creator in
                                        o.sourceTag.withCString { tag in
                                            var p = rt_create_params()
                                            p.source_path = src
                                            p.output_path = out
                                            p.trackers = trackers
                                            p.tracker_tiers = tiers.baseAddress
                                            p.tracker_count = Int32(flat.count)
                                            p.web_seeds = seeds
                                            p.web_seed_count = Int32(o.webSeeds.count)
                                            p.comment = comment
                                            p.creator = creator
                                            p.source_tag = tag
                                            p.piece_size = Int32(o.pieceSize)
                                            p.is_private = o.isPrivate
                                            p.format = o.format.rawValue
                                            p.skip_hidden = o.skipHiddenFiles
                                            return rt_create_torrent_ex(&p, Unmanaged.passUnretained(box).toOpaque(), { ctx, done, total in
                                                guard let ctx else { return }
                                                Unmanaged<Box<((Int, Int) -> Void)?>>.fromOpaque(ctx).takeUnretainedValue()
                                                    .value?(Int(done), Int(total))
                                            }, &idBuf, &err, err.count)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if !ok { throw EngineError.message(cstr(err)) }
        return cstr(idBuf)
    }

    public static func createTorrent(from source: URL, to output: URL, tracker: String?, pieceSize: Int = 0,
                                     isPrivate: Bool = false) throws {
        var err = [CChar](repeating: 0, count: 1024)
        let ok = withOptionalCString(tracker) { tr in
            rt_create_torrent(source.path, output.path, tr, Int32(pieceSize), isPrivate, &err, err.count)
        }
        if !ok { throw EngineError.message(cstr(err)) }
    }
}

// MARK: - Helpers

final class Box<T> {
    var value: T
    init(_ value: T) { self.value = value }
}

func cstr(_ p: UnsafePointer<CChar>?) -> String { p.map { String(cString: $0) } ?? "" }

func withOptionalCString<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) throws -> R) rethrows -> R {
    guard let s else { return try body(nil) }
    return try s.withCString { try body($0) }
}

/// Passes `[String?]` as `const char *const *` (nil entries become NULL).
func withCStringArray<R>(_ strings: [String?], _ body: (UnsafePointer<UnsafePointer<CChar>?>?) throws -> R) rethrows -> R {
    if strings.isEmpty { return try body(nil) }
    let copies: [UnsafeMutablePointer<CChar>?] = strings.map { $0.map { strdup($0) } }
    defer { copies.forEach { free($0) } }
    let pointers: [UnsafePointer<CChar>?] = copies.map { $0.map { UnsafePointer($0) } }
    return try pointers.withUnsafeBufferPointer { try body($0.baseAddress) }
}

final class SettingsPack {
    let pointer: OpaquePointer
    init(_ settings: [String: String]) throws {
        let pointer = rt_settings_create()!
        var bad: [String] = []
        for (k, v) in settings where !rt_settings_set(pointer, k, v) { bad.append("\(k)=\(v)") }
        if !bad.isEmpty {
            rt_settings_destroy(pointer)
            throw EngineError.message("Invalid libtorrent settings: \(bad.sorted().joined(separator: ", "))")
        }
        self.pointer = pointer
    }
    deinit { rt_settings_destroy(pointer) }
}

extension TorrentStatus {
    init(_ s: rt_torrent_status) {
        self.init(
            id: cstr(s.id), name: cstr(s.name), savePath: cstr(s.save_path), error: cstr(s.error),
            currentTracker: cstr(s.current_tracker), rawState: s.state, isPaused: s.paused,
            isAutoManaged: s.auto_managed, isSequential: s.sequential, hasMetadata: s.has_metadata,
            isSeeding: s.is_seeding, isFinished: s.is_finished, isMovingStorage: s.moving_storage,
            isSeedMode: s.seed_mode, progress: Double(s.progress), totalSize: s.total_size,
            totalWanted: s.total_wanted, totalWantedDone: s.total_wanted_done, totalDone: s.total_done,
            uploaded: s.all_time_upload, downloaded: s.all_time_download,
            downloadRate: TorrentStatus.shownRate(Int(s.download_rate), paused: s.paused,
                                                  nothingLeft: s.has_metadata && s.total_wanted_done >= s.total_wanted),
            uploadRate: TorrentStatus.shownRate(Int(s.upload_rate), paused: s.paused, nothingLeft: false),
            connectedSeeds: Int(s.num_seeds), connectedPeers: Int(s.num_peers),
            swarmSeeds: Int(s.list_seeds), swarmPeers: Int(s.list_peers), scrapeComplete: Int(s.num_complete),
            scrapeIncomplete: Int(s.num_incomplete), addedDate: Date(timeIntervalSince1970: TimeInterval(s.added_time)),
            completedDate: s.completed_time > 0 ? Date(timeIntervalSince1970: TimeInterval(s.completed_time)) : nil,
            seedingSeconds: s.seeding_seconds, activeSeconds: s.active_seconds, fileCount: Int(s.num_files),
            queuePosition: Int(s.queue_position), isPrivate: s.is_private)
    }
}

extension EngineEvent {
    init?(_ e: rt_event) {
        let id = cstr(e.id)
        let message = cstr(e.message)
        let address = cstr(e.address)
        let socket: SocketKind = e.socket_type == Int32(RT_SOCKET_TCP) ? .tcp : e.socket_type == Int32(RT_SOCKET_UTP) ? .utp : .other
        let transport: MappingTransport = e.socket_type == Int32(RT_PORTMAP_UPNP) ? .upnp : .natpmp
        switch e.type {
        case Int32(RT_EVENT_TORRENT_FINISHED): self = .torrentFinished(id: id)
        case Int32(RT_EVENT_TORRENT_REMOVED): self = .torrentRemoved(id: id)
        case Int32(RT_EVENT_METADATA_RECEIVED): self = .metadataReceived(id: id)
        case Int32(RT_EVENT_TORRENT_ERROR): self = .torrentError(id: id, message: message)
        case Int32(RT_EVENT_FILE_ERROR): self = .fileError(id: id, message: message)
        case Int32(RT_EVENT_TRACKER_ERROR): self = .trackerError(id: id, url: address, message: message)
        case Int32(RT_EVENT_TRACKER_REPLY): self = .trackerReply(id: id, url: message)
        case Int32(RT_EVENT_LISTEN_SUCCEEDED): self = .listenSucceeded(address: address, port: Int(e.port), socket: socket)
        case Int32(RT_EVENT_LISTEN_FAILED):
            self = .listenFailed(address: address, port: Int(e.port), socket: socket, errorCode: Int(e.error_code), message: message)
        case Int32(RT_EVENT_PORTMAP_SUCCEEDED):
            let proto: MappingProtocol = e.protocol == Int32(RT_PROTO_TCP) ? .tcp : e.protocol == Int32(RT_PROTO_UDP) ? .udp : .none
            self = .portMapped(transport: transport, protocol: proto, externalPort: Int(e.external_port), localAddress: address)
        case Int32(RT_EVENT_PORTMAP_FAILED): self = .portMapFailed(transport: transport, localAddress: address, message: message)
        case Int32(RT_EVENT_EXTERNAL_IP): self = .externalAddress(address)
        case Int32(RT_EVENT_STORAGE_MOVED): self = .storageMoved(id: id, path: message)
        case Int32(RT_EVENT_STORAGE_MOVE_FAILED): self = .storageMoveFailed(id: id, message: message)
        case Int32(RT_EVENT_SESSION_STATS):
            var c = SessionCounters()
            c.dhtNodes = Int(e.value)
            c.uploadedPayload = e.sent_payload
            c.downloadedPayload = e.recv_payload
            c.uploadedTotal = e.sent_total
            c.downloadedTotal = e.recv_total
            c.connectedPeers = Int(e.peers_connected)
            self = .sessionStats(c)
        default: return nil
        }
    }
}

func cstr(_ buffer: [CChar]) -> String {
    buffer.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } ?? "" }
}
