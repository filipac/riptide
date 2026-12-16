import Foundation
import Testing
@testable import TorrentKit

struct SessionLifecycleTests {
    @Test func aSingleBackgroundPollPersistsAChangeBeforeSuspension() throws {
        let root = try makeTempDir("background-poll")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        let session = try TorrentSession(stateDirectory: state, settings: loopbackSettings())
        defer { session.close() }
        let source = TorrentSession.AddRequest.Source.magnet("magnet:?xt=urn:btih:" + String(repeating: "2", count: 40))
        var request = TorrentSession.AddRequest(source: source, savePath: root.path)
        request.startMode = .paused
        let id = try session.add(request).id
        _ = session.pollSnapshot()
        #expect(session.setSequential(id, true))
        _ = session.pollSnapshot(savingResumeData: true)

        // Simulate a kill: reopen only what was already on disk, without another tick or close.
        let copy = root.appendingPathComponent("snapshot")
        try FileManager.default.copyItem(at: state, to: copy)
        let reopened = try TorrentSession(stateDirectory: copy, settings: loopbackSettings())
        defer { reopened.close() }
        #expect(reopened.restoreSavedTorrents().restored == [id])
        #expect(reopened.statuses().first?.isSequential == true)
    }

    @Test func closingWhilePollingRejectsLateCallsAndSavesOnce() throws {
        let root = try makeTempDir("concurrent-close")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try TorrentSession(stateDirectory: root, settings: loopbackSettings())
        let source = TorrentSession.AddRequest.Source.magnet("magnet:?xt=urn:btih:" + String(repeating: "3", count: 40))
        var request = TorrentSession.AddRequest(source: source, savePath: root.path)
        request.startMode = .paused
        let id = try session.add(request).id
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for i in 0..<40 {
                if worker % 3 == 0 && i == 8 { session.close() }
                session.requestStats()
                _ = session.pollSnapshot(savingResumeData: i % 8 == 0)
                _ = session.peers(id)
                _ = session.trackers(id)
                _ = session.files(id)
            }
        }
        session.close()
        #expect(session.statuses().isEmpty)
        #expect(session.pollEvents().isEmpty)
        #expect(session.listenPort == 0)
        #expect(!session.isListening)
        #expect(!session.pause(id))
        #expect(!session.remove(id, deleteFiles: false))
        #expect(session.magnetURI(id) == nil)
        #expect(throws: EngineError.self) { try session.add(request) }
        #expect(throws: EngineError.self) { try session.apply(settings: [:]) }
        #expect(throws: EngineError.self) { try session.saveTorrentFile(id, to: root.appendingPathComponent("out")) }
        let reopened = try TorrentSession(stateDirectory: root, settings: loopbackSettings())
        defer { reopened.close() }
        #expect(reopened.restoreSavedTorrents().restored == [id])
    }

    @Test func invalidSettingsThrowWithoutDestroyingThePackTwice() throws {
        #expect(throws: EngineError.self) { try SettingsPack(["not_a_setting": "1"]) }
        #expect(throws: EngineError.self) { try SettingsPack(["download_rate_limit": "x"]) }
    }

    /// A v1-only magnet can turn out to describe a hybrid torrent. libtorrent then prefers
    /// its v2 hash, but the original id still owns the group, limits and resume file.
    @Test func hybridMagnetKeepsItsIDThroughMetadataAndRestart() throws {
        let root = try makeTempDir("hybrid-magnet")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("payload.bin")
        try Data(repeating: 42, count: 512 * 1024).write(to: source)
        let file = root.appendingPathComponent("hybrid.torrent")
        let hybridID = try TorrentSession.createTorrent(.init(source: source, output: file))
        let seed = try TorrentSession(stateDirectory: root.appendingPathComponent("seed"), settings: loopbackSettings())
        defer { seed.close() }
        var seeding = TorrentSession.AddRequest(source: .torrentFile(file), savePath: root.path)
        seeding.startMode = .forced
        seeding.seedModeIfComplete = true
        try seed.add(seeding)
        let uri = try #require(seed.magnetURI(hybridID))
        let xt = try #require(URLComponents(string: uri)?.queryItems?.first { $0.value?.hasPrefix("urn:btih:") == true }?.value)
        let magnet = "magnet:?xt=\(xt)"
        // The inverse direction must also preserve the id of an existing .torrent.
        let existing = try seed.add(.init(source: .magnet(magnet), savePath: root.path))
        #expect(existing.duplicate && existing.id == hybridID)
        #expect(seed.statuses().map(\.id) == [hybridID])
        let state = root.appendingPathComponent("leecher")
        let session = try TorrentSession(stateDirectory: state, settings: loopbackSettings())
        defer { session.close() }
        var request = TorrentSession.AddRequest(source: .magnet(magnet), savePath: root.appendingPathComponent("out").path)
        request.startMode = .forced
        let id = try session.add(request).id
        #expect(id != hybridID)
        try #require(waitUntil(timeout: 5) { seed.listenPort > 0 && session.listenPort > 0 })
        #expect(session.connectPeer(id, ip: "127.0.0.1", port: seed.listenPort))
        var events: [EngineEvent] = []
        try #require(waitUntil(timeout: 15) {
            _ = seed.pollEvents()
            events += session.pollEvents()
            return session.statuses().first?.isSeeding == true
        })
        events += session.pollEvents()
        #expect(events.contains(.metadataReceived(id: id)))
        #expect(session.statuses().map(\.id) == [id])
        #expect(session.pause(id))
        let duplicate = try session.add(.init(source: .torrentFile(file), savePath: root.path))
        #expect(duplicate.duplicate && duplicate.id == id)
        session.close()

        let reopened = try TorrentSession(stateDirectory: state, settings: loopbackSettings())
        defer { reopened.close() }
        #expect(reopened.restoreSavedTorrents().restored == [id])
        let restored = try #require(reopened.statuses().first)
        #expect(restored.id == id && restored.hasMetadata && restored.isPaused)
        #expect(reopened.remove(id, deleteFiles: false))
        #expect(waitUntil(timeout: 2) { reopened.pollEvents().contains(.torrentRemoved(id: id)) })
        reopened.close()
        #expect(try FileManager.default.contentsOfDirectory(atPath: reopened.resumeDirectory.path).isEmpty)
    }

    @Test func removingAndReaddingBeforePollingIgnoresOldAlerts() throws {
        let root = try makeTempDir("replace")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try TorrentSession(stateDirectory: root, settings: loopbackSettings())
        defer { session.close() }
        let source = TorrentSession.AddRequest.Source.magnet("magnet:?xt=urn:btih:" + String(repeating: "4", count: 40))
        var request = TorrentSession.AddRequest(source: source, savePath: root.appendingPathComponent("old").path)
        request.startMode = .paused
        let id = try session.add(request).id
        session.saveResumeData(onlyIfModified: false)
        #expect(session.remove(id, deleteFiles: false))
        request.savePath = root.appendingPathComponent("new").path
        let replacement = try session.add(request)
        #expect(!replacement.duplicate && replacement.id == id)
        let snapshot = session.pollSnapshot(savingResumeData: true)
        #expect(!snapshot.events.contains(.torrentRemoved(id: id)))
        #expect(snapshot.statuses.map(\.savePath) == [request.savePath])
        let resume = session.resumeDirectory.appendingPathComponent("\(id).fastresume")
        #expect(try Bencode.decode(Data(contentsOf: resume))["save_path"]?.string == request.savePath)
        session.saveResumeData(onlyIfModified: false)
        #expect(session.remove(id, deleteFiles: false))
        _ = session.pollSnapshot()
        #expect(!FileManager.default.fileExists(atPath: resume.path))
    }

    @Test func shutdownSavesLatestChangesWithEarlierSavesPending() throws {
        let root = try makeTempDir("pending-save")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try TorrentSession(stateDirectory: root, settings: loopbackSettings())
        let source = TorrentSession.AddRequest.Source.magnet("magnet:?xt=urn:btih:" + String(repeating: "1", count: 40))
        var request = TorrentSession.AddRequest(source: source, savePath: root.path)
        request.startMode = .paused
        let id = try session.add(request).id
        session.saveResumeData(onlyIfModified: false)
        _ = session.statuses() // round trip to the network thread, leaving the old save alerts queued
        #expect(session.setSequential(id, true))
        session.close()

        let reopened = try TorrentSession(stateDirectory: root, settings: loopbackSettings())
        defer { reopened.close() }
        #expect(reopened.restoreSavedTorrents().restored == [id])
        #expect(reopened.statuses().first?.isSequential == true)
    }
}
