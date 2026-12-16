import Foundation
import Testing
@testable import TorrentKit

@Suite(.serialized)
struct EngineTests {
    /// Creates a ~6 MB payload directory and a .torrent for it announcing to `tracker`.
    func makePayload(in dir: URL, tracker: String?) throws -> (data: URL, torrent: URL) {
        let content = dir.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
        var rng = SystemRandomNumberGenerator()
        for (name, size) in [("a.bin", 4 * 1024 * 1024 + 123), ("sub/b.bin", 2 * 1024 * 1024)] {
            let url = content.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &rng) }).write(to: url)
        }
        let torrent = dir.appendingPathComponent("payload.torrent")
        try TorrentSession.createTorrent(from: content, to: torrent, tracker: tracker, pieceSize: 256 * 1024)
        return (content, torrent)
    }

    @Test func seedAndLeechOverLoopbackWithSpoofedIdentity() throws {
        let tracker = try TestTracker()
        let root = try makeTempDir("swarm")
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, torrent) = try makePayload(in: root, tracker: tracker.announceURL)
        let info = try TorrentSession.readTorrentInfo(torrent)
        #expect(info.name == "payload")
        #expect(info.fileCount == 2)

        let identity = ClientIdentity.qBittorrent(5, 3, 1)
        let seeder = try TorrentSession(stateDirectory: root.appendingPathComponent("seeder-state"),
                                        settings: loopbackSettings(identity: identity))
        let leecher = try TorrentSession(stateDirectory: root.appendingPathComponent("leecher-state"),
                                         settings: loopbackSettings(identity: identity))
        defer { seeder.close(); leecher.close() }

        // Seeder: data already on disk, so the hash check is skipped (seed mode).
        var seedReq = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: root.path)
        seedReq.seedModeIfComplete = true
        seedReq.startMode = .forced
        let seeded = try seeder.add(seedReq)
        #expect(seeded.usedSeedMode)
        #expect(seeded.id == info.id)

        let downloads = root.appendingPathComponent("downloads", isDirectory: true)
        var leechReq = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: downloads.path)
        leechReq.startMode = .queued
        let leeched = try leecher.add(leechReq)
        #expect(!leeched.usedSeedMode)

        #expect(waitUntil(timeout: 15) { seeder.listenPort > 0 && leecher.listenPort > 0 })
        // The tracker introduces them; also connect directly so the test doesn't depend on announce timing.
        _ = waitUntil(timeout: 3) { tracker.announces.count >= 2 }
        leecher.connectPeer(leeched.id, ip: "127.0.0.1", port: seeder.listenPort)

        let done = waitUntil(timeout: 60) {
            _ = seeder.pollEvents(); _ = leecher.pollEvents()
            return leecher.statuses().first?.isSeeding == true
        }
        #expect(done, "leecher should finish: \(String(describing: leecher.statuses().first))")

        for name in ["a.bin", "sub/b.bin"] {
            let original = try Data(contentsOf: root.appendingPathComponent("payload/\(name)"))
            let copy = try Data(contentsOf: downloads.appendingPathComponent("payload/\(name)"))
            #expect(original == copy, "\(name) differs")
        }

        // What the tracker saw: qBittorrent's user agent and peer-id prefix.
        let announces = tracker.announces
        #expect(!announces.isEmpty)
        for a in announces {
            #expect(a.userAgent == "qBittorrent/5.3.1")
            #expect(String(decoding: a.peerID.prefix(8), as: UTF8.self) == "-qB5310-")
            #expect(a.peerID.count == 20)
        }
        // What the other peer saw in the extension handshake.
        let peerNames = seeder.peers(seeded.id).map(\.client) + leecher.peers(leeched.id).map(\.client)
        #expect(peerNames.allSatisfy { $0.contains("qBittorrent") }, "peer clients: \(peerNames)")
    }

    /// "Local network first" relies on this: the global upload limit doesn't reach local peers (libtorrent's local
    /// peer class), so capping it slows internet peers only. 6 MB at 16 KB/s would take six minutes.
    @Test func globalUploadLimitDoesNotReachLocalPeers() throws {
        let root = try makeTempDir("local-class")
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, torrent) = try makePayload(in: root, tracker: nil)
        var seederSettings = loopbackSettings()
        seederSettings["upload_rate_limit"] = String(16 * 1024)
        let seeder = try TorrentSession(stateDirectory: root.appendingPathComponent("seeder-state"), settings: seederSettings)
        let leecher = try TorrentSession(stateDirectory: root.appendingPathComponent("leecher-state"), settings: loopbackSettings())
        defer { seeder.close(); leecher.close() }
        // The app replaces libtorrent's peer class filter with defaults + its own subnets: loopback must stay local.
        #expect(seeder.setLocalNetworks([("85.1.2.0", "85.1.2.255"), ("2a02:2f08:8903:5c01::", "2a02:2f08:8903:5c01:ffff:ffff:ffff:ffff")]) == 2)

        var seedReq = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: root.path)
        seedReq.seedModeIfComplete = true
        seedReq.startMode = .forced
        _ = try seeder.add(seedReq)
        var leechReq = TorrentSession.AddRequest(source: .torrentFile(torrent),
                                                 savePath: root.appendingPathComponent("downloads").path)
        leechReq.startMode = .forced
        let leeched = try leecher.add(leechReq)
        #expect(waitUntil(timeout: 15) { seeder.listenPort > 0 && leecher.listenPort > 0 })
        leecher.connectPeer(leeched.id, ip: "127.0.0.1", port: seeder.listenPort)

        let start = Date()
        let done = waitUntil(timeout: 30) {
            _ = seeder.pollEvents(); _ = leecher.pollEvents()
            return leecher.statuses().first?.isSeeding == true
        }
        #expect(done, "a 16 KB/s global cap must not slow a loopback peer (took \(Date().timeIntervalSince(start)) s)")
    }

    /// The control for the test above, and what priority upload relies on: a per-torrent limit (the torrent's own
    /// peer class) does reach local peers.
    @Test func perTorrentUploadLimitReachesLocalPeers() throws {
        let root = try makeTempDir("torrent-class")
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, torrent) = try makePayload(in: root, tracker: nil)
        let seeder = try TorrentSession(stateDirectory: root.appendingPathComponent("seeder-state"), settings: loopbackSettings())
        let leecher = try TorrentSession(stateDirectory: root.appendingPathComponent("leecher-state"), settings: loopbackSettings())
        defer { seeder.close(); leecher.close() }

        var seedReq = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: root.path)
        seedReq.seedModeIfComplete = true
        seedReq.startMode = .forced
        let seeded = try seeder.add(seedReq)
        seeder.setLimits(seeded.id, downloadBps: 0, uploadBps: 16 * 1024)
        var leechReq = TorrentSession.AddRequest(source: .torrentFile(torrent),
                                                 savePath: root.appendingPathComponent("downloads").path)
        leechReq.startMode = .forced
        let leeched = try leecher.add(leechReq)
        #expect(waitUntil(timeout: 15) { seeder.listenPort > 0 && leecher.listenPort > 0 })
        leecher.connectPeer(leeched.id, ip: "127.0.0.1", port: seeder.listenPort)

        _ = waitUntil(timeout: 5) { _ = seeder.pollEvents(); _ = leecher.pollEvents(); return false }
        let progress = leecher.statuses().first?.progress ?? 1
        #expect(progress < 0.5, "a 16 KB/s per-torrent cap should hold a loopback peer back (progress \(progress))")
    }

    /// The LAN-copy bug: the sender restarted (several times) mid-download, the receiver's reconnects failed until
    /// libtorrent gave up on it (max_failcount), and with no tracker/DHT/PEX nothing brought it back. Re-adding the
    /// peer (Add Peer…, or Riptide's retry of remembered peers) must connect it again.
    @Test func reAddedPeerRecoversAfterTheSenderRestarted() throws {
        let root = try makeTempDir("gave-up")
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, torrent) = try makePayload(in: root, tracker: nil)
        func startSeeder(_ name: String, port: Int, limited: Bool) throws -> TorrentSession {
            var settings = loopbackSettings()
            settings["listen_interfaces"] = "127.0.0.1:\(port)"
            let seeder = try TorrentSession(stateDirectory: root.appendingPathComponent(name), settings: settings)
            var req = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: root.path)
            req.seedModeIfComplete = true
            req.startMode = .forced
            let id = try seeder.add(req).id
            if limited { seeder.setLimits(id, downloadBps: 0, uploadBps: 32 * 1024) }
            return seeder
        }
        // A free port to reuse for the restarted sender.
        let probe = try TorrentSession(stateDirectory: root.appendingPathComponent("probe"), settings: loopbackSettings())
        #expect(waitUntil(timeout: 10) { probe.listenPort > 0 })
        let port = probe.listenPort
        probe.close()

        var leecherSettings = loopbackSettings()
        leecherSettings["max_failcount"] = "1"
        leecherSettings["min_reconnect_time"] = "1"
        let leecher = try TorrentSession(stateDirectory: root.appendingPathComponent("leecher-state"), settings: leecherSettings)
        defer { leecher.close() }
        var leechReq = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: root.appendingPathComponent("downloads").path)
        leechReq.startMode = .forced
        let id = try leecher.add(leechReq).id
        func progress() -> Double { _ = leecher.pollEvents(); return leecher.statuses().first?.progress ?? 0 }

        // 1. Downloading from the (throttled) sender.
        let first = try startSeeder("seeder-1", port: port, limited: true)
        #expect(waitUntil(timeout: 10) { first.listenPort == port })
        leecher.connectPeer(id, ip: "127.0.0.1", port: port)
        #expect(waitUntil(timeout: 15) { _ = first.pollEvents(); return progress() > 0 }, "transfer starts")
        // 2. The sender goes away; the leecher's reconnects fail until it gives up.
        first.close()
        _ = waitUntil(timeout: 4) { _ = progress(); return false }
        // 3. The sender is back on the same port; re-adding the peer (what Riptide's retry does) reconnects it.
        let second = try startSeeder("seeder-2", port: port, limited: false)
        defer { second.close() }
        #expect(waitUntil(timeout: 10) { second.listenPort == port })
        leecher.connectPeer(id, ip: "127.0.0.1", port: port)
        let done = waitUntil(timeout: 20) { _ = second.pollEvents(); return leecher.statuses().first?.isSeeding == true }
        #expect(done, "the re-added peer should connect: \(String(describing: leecher.statuses().first))")
    }

    /// Downloading from a peer added by hand (no tracker): pause, delete the file, verify local data, resume.
    /// The download must pick up again by itself (on the owner's laptop it sat at 0 % until an app restart).
    @Test func deletedFileAndRecheckResumesTheDownload() throws {
        let root = try makeTempDir("recheck")
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, torrent) = try makePayload(in: root, tracker: nil)
        let seeder = try TorrentSession(stateDirectory: root.appendingPathComponent("seeder-state"), settings: loopbackSettings())
        let leecher = try TorrentSession(stateDirectory: root.appendingPathComponent("leecher-state"), settings: loopbackSettings())
        defer { seeder.close(); leecher.close() }
        var seedReq = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: root.path)
        seedReq.seedModeIfComplete = true
        seedReq.startMode = .forced
        let seeded = try seeder.add(seedReq)
        seeder.setLimits(seeded.id, downloadBps: 0, uploadBps: 64 * 1024)
        let downloads = root.appendingPathComponent("downloads")
        var leechReq = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: downloads.path)
        leechReq.startMode = .queued
        let id = try leecher.add(leechReq).id
        #expect(waitUntil(timeout: 10) { seeder.listenPort > 0 && leecher.listenPort > 0 })
        leecher.connectPeer(id, ip: "127.0.0.1", port: seeder.listenPort)
        func status() -> TorrentStatus? { _ = seeder.pollEvents(); _ = leecher.pollEvents(); return leecher.statuses().first }
        #expect(waitUntil(timeout: 15) { (status()?.progress ?? 0) > 0.05 }, "transfer starts")

        // What happened on the laptop: pause, delete the file, verify local data, resume.
        leecher.pause(id)
        _ = waitUntil(timeout: 2) { _ = status(); return false }
        try FileManager.default.removeItem(at: downloads)
        leecher.recheck(id)
        _ = waitUntil(timeout: 3) { _ = status(); return false }
        leecher.resume(id, force: false)
        seeder.setLimits(seeded.id, downloadBps: 0, uploadBps: 0)
        let done = waitUntil(timeout: 30) { status()?.isSeeding == true }
        #expect(done, "after the recheck the download should continue: \(String(describing: status()))")
    }

    /// The iPad app is often killed rather than quit (a reinstall, iPadOS ending a suspended app), so nothing is saved
    /// at exit. A periodic `saveResumeData(onlyIfModified:)` must leave enough on disk to resume where it was.
    @Test func periodicResumeSaveKeepsProgressAfterAKill() throws {
        let root = try makeTempDir("killed")
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, torrent) = try makePayload(in: root, tracker: nil)
        let seeder = try TorrentSession(stateDirectory: root.appendingPathComponent("seeder-state"), settings: loopbackSettings())
        defer { seeder.close() }
        let state = root.appendingPathComponent("leecher-state")
        let leecher = try TorrentSession(stateDirectory: state, settings: loopbackSettings())
        var seedReq = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: root.path)
        seedReq.seedModeIfComplete = true
        seedReq.startMode = .forced
        let seeded = try seeder.add(seedReq)
        seeder.setLimits(seeded.id, downloadBps: 0, uploadBps: 256 * 1024)
        let downloads = root.appendingPathComponent("downloads")
        var leechReq = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: downloads.path)
        leechReq.startMode = .forced
        let id = try leecher.add(leechReq).id
        let resumeFile = leecher.resumeDirectory.appendingPathComponent("\(id).fastresume")
        #expect(waitUntil(timeout: 10) { _ = leecher.pollEvents(); return FileManager.default.fileExists(atPath: resumeFile.path)
            && seeder.listenPort > 0 && leecher.listenPort > 0 })
        let atAdd = try Data(contentsOf: resumeFile)
        leecher.connectPeer(id, ip: "127.0.0.1", port: seeder.listenPort)
        func progress() -> Double { _ = seeder.pollEvents(); _ = leecher.pollEvents(); return leecher.statuses().first?.progress ?? 0 }
        #expect(waitUntil(timeout: 20) { progress() > 0.2 }, "transfer starts")

        leecher.saveResumeData(onlyIfModified: true)
        #expect(waitUntil(timeout: 5) { _ = progress(); return (try? Data(contentsOf: resumeFile)) != atAdd }, "resume file rewritten")
        let saved = progress()
        // What a killed app leaves behind: the state folder as it is now (closing would save again).
        let killed = root.appendingPathComponent("killed-state")
        try FileManager.default.copyItem(at: state, to: killed)
        leecher.close()

        let relaunched = try TorrentSession(stateDirectory: killed, settings: loopbackSettings())
        defer { relaunched.close() }
        #expect(relaunched.restoreSavedTorrents().restored == [id])
        #expect(waitUntil(timeout: 10) {
            guard let s = relaunched.statuses().first else { return false }
            return s.activity != .checking && s.progress >= saved * 0.9
        }, "progress kept after the kill: saved \(saved), now \(String(describing: relaunched.statuses().first?.progress))")
    }

    @Test func queueMovesPreserveSelectedOrderAndRespectBoundaries() throws {
        let root = try makeTempDir("move-selection")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try TorrentSession(stateDirectory: root, settings: loopbackSettings())
        defer { session.close() }
        for i in 1...6 {
            let magnet = "magnet:?xt=urn:btih:" + String(repeating: String(i), count: 40)
            var request = TorrentSession.AddRequest(source: .magnet(magnet), savePath: root.path)
            request.startMode = .paused
            try session.add(request)
        }
        func queue() -> [String] {
            session.statuses().sorted { $0.queuePosition < $1.queuePosition }.map(\.id)
        }
        let q = queue()
        try #require(q.count == 6)
        session.moveInQueue([q[0], q[1], q[3], q[4]], .up)
        #expect(queue() == [q[0], q[1], q[3], q[4], q[2], q[5]])
        session.moveInQueue([q[3], q[4], q[2], q[5]], .down)
        #expect(queue() == [q[0], q[1], q[3], q[4], q[2], q[5]])
        session.moveInQueue([q[3], q[4]], .down)
        #expect(queue() == q)
        session.moveInQueue([q[4], q[1], q[2]], .top)
        #expect(queue() == [q[1], q[2], q[4], q[0], q[3], q[5]])
        session.moveInQueue([q[2], q[1], q[4]], .bottom)
        #expect(queue() == [q[0], q[3], q[5], q[1], q[2], q[4]])
        session.moveInQueue(Set(q), .up)
        session.moveInQueue(Set(q), .down)
        #expect(queue() == [q[0], q[3], q[5], q[1], q[2], q[4]])
    }

    @Test func resumeDataSurvivesRestartAndRemoveDeletesIt() throws {
        let root = try makeTempDir("resume")
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, torrent) = try makePayload(in: root, tracker: nil)
        let state = root.appendingPathComponent("state")

        var id = ""
        do {
            let session = try TorrentSession(stateDirectory: state, settings: loopbackSettings())
            var req = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: root.path)
            req.seedModeIfComplete = true
            req.startMode = .paused
            req.uploaded = 12_345
            id = try session.add(req).id
            _ = waitUntil(timeout: 5) { _ = session.pollEvents(); return FileManager.default.fileExists(
                atPath: session.resumeDirectory.appendingPathComponent("\(id).fastresume").path) }
            session.close()
        }
        let reopened = try TorrentSession(stateDirectory: state, settings: loopbackSettings())
        let restored = reopened.restoreSavedTorrents()
        #expect(restored.restored == [id])
        #expect(restored.failed.isEmpty)
        let st = try #require(reopened.statuses().first)
        #expect(st.isPaused && !st.isAutoManaged, "user-paused state is kept")
        #expect(st.uploaded >= 12_345, "historic upload total is kept")

        // Duplicate adds are reported, not added twice.
        #expect(try reopened.add(TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: root.path)).duplicate)

        #expect(reopened.remove(id, deleteFiles: false))
        #expect(!FileManager.default.fileExists(atPath: reopened.resumeDirectory.appendingPathComponent("\(id).fastresume").path))
        reopened.close()
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("payload/a.bin").path), "data kept")
    }

    @Test func queueRespectsDownloadLimitAndForceStartBypassesIt() throws {
        let root = try makeTempDir("queue")
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = loopbackSettings()
        settings["active_downloads"] = "1"
        settings["dont_count_slow_torrents"] = "false"
        settings["auto_manage_interval"] = "1"
        let session = try TorrentSession(stateDirectory: root.appendingPathComponent("state"), settings: settings)
        defer { session.close() }

        // Three torrents nobody seeds: with one download slot only one may run.
        var ids: [String] = []
        for i in 0..<3 {
            let dir = root.appendingPathComponent("t\(i)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let (_, torrent) = try makePayload(in: dir, tracker: nil)
            let req = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: root.appendingPathComponent("dl\(i)").path)
            ids.append(try session.add(req).id)
        }
        let settled = waitUntil(timeout: 15) {
            let st = session.statuses()
            return st.filter { !$0.isPaused }.count == 1 && st.filter { $0.activity == .queued }.count == 2
        }
        #expect(settled, "\(session.statuses().map { ($0.activity, $0.isPaused, $0.isAutoManaged) })")

        // Move to Top hands the single download slot to that torrent.
        let waiting = try #require(session.statuses().first { $0.activity == .queued })
        session.moveInQueue(waiting.id, .top)
        let promoted = waitUntil(timeout: 15) {
            let st = session.statuses()
            return st.first { $0.id == waiting.id }?.isPaused == false && st.first { $0.id == waiting.id }?.queuePosition == 0
        }
        #expect(promoted, "\(session.statuses().map { ($0.id.prefix(6), $0.queuePosition, $0.isPaused) })")
        #expect(waitUntil(timeout: 10) { session.statuses().filter { !$0.isPaused }.count == 1 })

        // Force start the last queued one: now two run.
        let queued = try #require(session.statuses().first { $0.activity == .queued })
        session.resume(queued.id, force: true)
        #expect(waitUntil(timeout: 10) { session.statuses().filter { !$0.isPaused }.count == 2 })
        #expect(session.statuses().first { $0.id == queued.id }?.isForced == true)

        // Pausing by the user takes it out of the queue entirely.
        session.pause(ids[0])
        #expect(waitUntil(timeout: 10) { session.statuses().first { $0.id == ids[0] }?.activity == .paused })
    }
}

/// A taken port must fail loudly instead of libtorrent quietly picking another one.
@Test func occupiedPortFailsInsteadOfFallingBack() throws {
    let root = try makeTempDir("port")
    defer { try? FileManager.default.removeItem(at: root) }
    // Occupy a loopback port with a plain listening socket.
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
    listen(fd, 1)
    _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
    let port = Int(UInt16(bigEndian: addr.sin_port))

    var settings = loopbackSettings()
    settings["listen_interfaces"] = "127.0.0.1:\(port)"
    let session = try TorrentSession(stateDirectory: root, settings: settings)
    defer { session.close() }
    var events: [EngineEvent] = []
    let failed = waitUntil(timeout: 10) {
        events += session.pollEvents()
        return events.contains { if case .listenFailed(_, let p, _, let code, _) = $0 { p == port && code == Int(EADDRINUSE) } else { false } }
    }
    #expect(failed, "expected EADDRINUSE on \(port), got \(events)")
    #expect(!events.contains { if case .listenSucceeded = $0 { true } else { false } }, "no fallback port")
    #expect(PortOwnership.listeners(port: port).contains { $0.pid == getpid() && $0.proto == .tcp })
}

/// A private tracker's rejection text must reach the UI, not just "tracker sent a failure message".
@Test func trackerFailureReasonIsReported() throws {
    let tracker = try TestTracker()
    tracker.failureReason = "Unregistered torrent"
    let root = try makeTempDir("failure")
    defer { try? FileManager.default.removeItem(at: root) }
    let payload = root.appendingPathComponent("file.bin")
    try Data(repeating: 7, count: 300_000).write(to: payload)
    let torrent = root.appendingPathComponent("file.torrent")
    try TorrentSession.createTorrent(from: payload, to: torrent, tracker: tracker.announceURL, pieceSize: 64 * 1024)
    let session = try TorrentSession(stateDirectory: root.appendingPathComponent("state"), settings: loopbackSettings())
    defer { session.close() }
    var req = TorrentSession.AddRequest(source: .torrentFile(torrent), savePath: root.path)
    req.seedModeIfComplete = true
    req.startMode = .forced
    let id = try session.add(req).id

    var events: [EngineEvent] = []
    let reported = waitUntil(timeout: 15) {
        events += session.pollEvents()
        return session.trackers(id).first?.status == .error
    }
    #expect(reported)
    let info = try #require(session.trackers(id).first)
    #expect(info.message == "Unregistered torrent", "got \(info.message)")
    #expect(info.endpoints.contains { $0.status == .error && $0.message == "Unregistered torrent" })
    events += session.pollEvents()
    #expect(events.contains { if case .trackerError(let eid, let url, let m) = $0 { eid == id && m == "Unregistered torrent" && url == tracker.announceURL } else { false } },
            "events: \(events)")

    // When the tracker accepts the torrent again, a reply event clears the error.
    tracker.failureReason = nil
    session.reannounce(id)
    let recovered = waitUntil(timeout: 15) {
        events += session.pollEvents()
        return events.contains { if case .trackerReply(let eid, _) = $0 { eid == id } else { false } }
    }
    #expect(recovered)
}

/// Bridge calls the feature modules build on: magnet links, .torrent export, tracker replacement,
/// IP filter and the extended creator.
@Test func extraTorrentOperations() throws {
    let root = try makeTempDir("extra")
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appendingPathComponent("content", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(repeating: 1, count: 200_000).write(to: dir.appendingPathComponent("a.bin"))
    try Data(repeating: 2, count: 100_000).write(to: dir.appendingPathComponent("b.bin"))

    var opts = TorrentSession.CreateOptions(source: dir, output: root.appendingPathComponent("c.torrent"))
    opts.trackers = [["http://tracker.example/announce"], ["http://backup.example/announce"]]
    opts.comment = "hello"
    opts.isPrivate = true
    opts.sourceTag = "RIP"
    opts.format = .v1
    var progressCalls = 0
    let id = try TorrentSession.createTorrent(opts) { _, _ in progressCalls += 1 }
    #expect(progressCalls > 0)
    let info = try TorrentSession.readTorrentInfo(opts.output)
    #expect(info.id == id, "id \(info.id) vs \(id)"); #expect(info.isPrivate); #expect(info.comment == "hello", "comment \(info.comment)"); #expect(info.fileCount == 2)
    // The source tag changes the info-hash.
    opts.sourceTag = ""
    opts.output = root.appendingPathComponent("untagged.torrent")
    #expect(try TorrentSession.createTorrent(opts) != id)

    let session = try TorrentSession(stateDirectory: root.appendingPathComponent("state"), settings: loopbackSettings())
    defer { session.close() }
    var req = TorrentSession.AddRequest(source: .torrentFile(root.appendingPathComponent("c.torrent")), savePath: root.path)
    req.startMode = .paused
    #expect(try session.add(req).id == id)

    #expect(waitUntil(timeout: 5) { session.statuses().first?.isPrivate == true }, "private flag reaches the status")
    let magnet = try #require(session.magnetURI(id))
    #expect(magnet.hasPrefix("magnet:?xt=urn:btih:\(id)"))

    let exported = root.appendingPathComponent("exported.torrent")
    try session.saveTorrentFile(id, to: exported)
    #expect(try TorrentSession.readTorrentInfo(exported).id == id)

    #expect(session.replaceTrackers(id, [("http://new.example/announce", 0), ("http://new2.example/announce", 1)]))
    #expect(session.trackers(id).map(\.url) == ["http://new.example/announce", "http://new2.example/announce"])

    #expect(session.setIPFilter([("10.0.0.0", "10.255.255.255"), ("2001:db8::", "2001:db8::ffff"), ("bad", "1.2.3.4")]) == 2)
    #expect(session.setIPFilter([]) == 0)
}

/// "Send to" and Export .torrent on a torrent made with Create Torrent (v1, v2 or hybrid; with or without trackers; in
/// seed mode) must produce a .torrent with the same info-hash.
@Test(arguments: [TorrentSession.CreateOptions.Format.hybrid, .v2, .v1])
func exportsCreatedTorrents(format: TorrentSession.CreateOptions.Format) throws {
    let root = try makeTempDir("export-\(format)")
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("movie.mkv")
    try Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: file)
    var opts = TorrentSession.CreateOptions(source: file, output: root.appendingPathComponent("movie.torrent"))
    opts.format = format
    opts.comment = "made by a test"
    // Hybrid: private with tracker tiers; v2: tiers; v1: no tracker at all (like the test torrent that failed).
    opts.isPrivate = format == .hybrid
    if format != .v1 { opts.trackers = [["http://a.example/announce", "http://a2.example/announce"], ["http://b.example/announce"]] }
    let id = try TorrentSession.createTorrent(opts) { _, _ in }

    let session = try TorrentSession(stateDirectory: root.appendingPathComponent("state"), settings: loopbackSettings())
    defer { session.close() }
    var req = TorrentSession.AddRequest(source: .torrentFile(opts.output), savePath: root.path)
    req.seedModeIfComplete = true
    req.startMode = .forced
    #expect(try session.add(req).id == id)
    #expect(waitUntil(timeout: 5) { session.statuses().first?.isSeeding == true })

    let exported = root.appendingPathComponent("exported.torrent")
    try session.saveTorrentFile(id, to: exported)
    let info = try TorrentSession.readTorrentInfo(exported)
    #expect(info.id == id)
    #expect(info.isPrivate == (format == .hybrid))
    #expect(info.comment == "made by a test")

    // The export loads back (with its piece layers) and keeps the tracker tiers.
    let other = try TorrentSession(stateDirectory: root.appendingPathComponent("state2"), settings: loopbackSettings())
    defer { other.close() }
    var again = TorrentSession.AddRequest(source: .torrentFile(exported), savePath: root.path)
    again.startMode = .paused
    #expect(try other.add(again).id == id)
    let trackers = other.trackers(id).map { "\($0.tier):\($0.url)" }
    #expect(trackers == (format == .v1 ? [] : ["0:http://a.example/announce", "0:http://a2.example/announce", "1:http://b.example/announce"]))
}

/// iPadOS can give the app a new sandbox path on reinstall: the files are still there, under a new absolute
/// path. resetSavePath points the torrent at it without moving anything; a re-check then finds every piece.
@Test func resetSavePathFindsMovedFiles() throws {
    let root = try makeTempDir("reset-path")
    defer { try? FileManager.default.removeItem(at: root) }
    let old = root.appendingPathComponent("old", isDirectory: true)
    try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
    let file = old.appendingPathComponent("movie.mkv")
    try Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }).write(to: file)
    var opts = TorrentSession.CreateOptions(source: file, output: root.appendingPathComponent("movie.torrent"))
    opts.format = .hybrid
    let id = try TorrentSession.createTorrent(opts) { _, _ in }

    let session = try TorrentSession(stateDirectory: root.appendingPathComponent("state"), settings: loopbackSettings())
    defer { session.close() }
    var req = TorrentSession.AddRequest(source: .torrentFile(opts.output), savePath: old.path)
    req.startMode = .forced
    #expect(try session.add(req).id == id)
    #expect(waitUntil(timeout: 10) { session.statuses().first?.isSeeding == true })

    // "Reinstall": the folder moves.
    let new = root.appendingPathComponent("new", isDirectory: true)
    try FileManager.default.moveItem(at: old, to: new)
    #expect(session.resetSavePath(id, to: new.path))
    #expect(waitUntil(timeout: 5) { session.statuses().first?.savePath == new.path })
    session.recheck(id)
    #expect(waitUntil(timeout: 15) {
        guard let s = session.statuses().first else { return false }
        return s.isSeeding && s.progress == 1 && s.activity != .checking
    }, "re-check at the new path finds the data: \(String(describing: session.statuses().first))")
}

/// iPad reinstall: the sandbox folder moved while the app wasn't running. Restoring with the new path keeps the
/// saved progress (no re-check); without it libtorrent finds no files and starts from 0 %.
@Test func restoreWithMovedPathKeepsProgress() throws {
    let root = try makeTempDir("restore-moved")
    defer { try? FileManager.default.removeItem(at: root) }
    let containers = root.appendingPathComponent("Containers/Data/Application", isDirectory: true)
    let old = containers.appendingPathComponent("\(UUID().uuidString)/Documents", isDirectory: true)
    try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
    let file = old.appendingPathComponent("movie.mkv")
    try Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 13) }).write(to: file)
    let opts = TorrentSession.CreateOptions(source: file, output: root.appendingPathComponent("movie.torrent"))
    let id = try TorrentSession.createTorrent(opts) { _, _ in }
    let state = root.appendingPathComponent("state")
    do {
        let session = try TorrentSession(stateDirectory: state, settings: loopbackSettings())
        var req = TorrentSession.AddRequest(source: .torrentFile(opts.output), savePath: old.path)
        req.startMode = .forced
        _ = try session.add(req)
        #expect(waitUntil(timeout: 10) { _ = session.pollEvents(); return session.statuses().first?.isSeeding == true })
        session.close()  // saves resume data with all pieces
    }
    let new = containers.appendingPathComponent("\(UUID().uuidString)/Documents", isDirectory: true)
    try FileManager.default.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: old, to: new)

    let session = try TorrentSession(stateDirectory: state, settings: loopbackSettings())
    defer { session.close() }
    var asked: [String] = []
    let restored = session.restoreSavedTorrents { saved in
        asked.append(saved)
        return DownloadFolders.currentPath(of: saved, documents: new.path, picked: [], moved: [])
    }
    #expect(restored.restored == [id])
    #expect(asked == [old.path])
    #expect(waitUntil(timeout: 10) {
        _ = session.pollEvents()
        guard let s = session.statuses().first else { return false }
        return s.savePath == new.path && s.isSeeding && s.progress == 1
    }, "restored at the new path: \(String(describing: session.statuses().first))")
}

/// LAN peers see "Riptide/…" in the extension handshake while the identity (qBittorrent by default) stays for
/// everyone else; loopback is in the local class like the LAN. Cleared, the identity's user agent is sent again.
@Test func localPeersSeeTheLANClientName() throws {
    let root = try makeTempDir("lan-name")
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("data.bin")
    try Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: file)
    let opts = TorrentSession.CreateOptions(source: file, output: root.appendingPathComponent("data.torrent"))
    _ = try TorrentSession.createTorrent(opts) { _, _ in }

    func clientSeen(lanName: String?) throws -> String {
        let run = root.appendingPathComponent(UUID().uuidString)
        let seeder = try TorrentSession(stateDirectory: run.appendingPathComponent("seeder"), settings: loopbackSettings())
        let leecher = try TorrentSession(stateDirectory: run.appendingPathComponent("leecher"), settings: loopbackSettings())
        defer { seeder.close(); leecher.close() }
        seeder.setLANClientName(lanName)
        var seed = TorrentSession.AddRequest(source: .torrentFile(opts.output), savePath: root.path)
        seed.seedModeIfComplete = true
        seed.startMode = .forced
        let seeded = try seeder.add(seed)
        seeder.setLimits(seeded.id, downloadBps: 0, uploadBps: 16 * 1024)  // keep the connection up a while
        var leech = TorrentSession.AddRequest(source: .torrentFile(opts.output), savePath: run.appendingPathComponent("dl").path)
        leech.startMode = .forced
        let id = try leecher.add(leech).id
        #expect(waitUntil(timeout: 10) { seeder.listenPort > 0 && leecher.listenPort > 0 })
        leecher.connectPeer(id, ip: "127.0.0.1", port: seeder.listenPort)
        var client = ""
        _ = waitUntil(timeout: 10) {
            _ = seeder.pollEvents(); _ = leecher.pollEvents()
            client = leecher.peers(id).first { !$0.client.isEmpty }?.client ?? ""
            return !client.isEmpty
        }
        return client
    }
    #expect(try clientSeen(lanName: "Riptide/9.9") == "Riptide/9.9")
    #expect(try clientSeen(lanName: nil) == ClientIdentity.default.userAgent)
}
