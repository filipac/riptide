import AppKit
import Foundation
import Testing
@testable import TorrentKit

struct IdentityTests {
    @Test func qBittorrentFingerprintMatchesLibtorrentScheme() {
        let id = ClientIdentity.qBittorrent(5, 3, 1)
        #expect(id.userAgent == "qBittorrent/5.3.1")
        #expect(id.peerFingerprint == "-qB5310-")
        #expect(ClientIdentity.qBittorrent(4, 6, 7).peerFingerprint == "-qB4670-")
        #expect(ClientIdentity.fingerprint("qB", 4, 10, 11) == "-qB4AB0-")
        #expect(ClientIdentity.default == ClientIdentity.qBittorrent(5, 3, 1))
    }

    @Test func validationCatchesBadInput() {
        #expect(ClientIdentity.default.validationErrors.isEmpty)
        #expect(!ClientIdentity(presetID: "custom", userAgent: "", peerFingerprint: "-XX0000-").validationErrors.isEmpty)
        #expect(!ClientIdentity(presetID: "custom", userAgent: "a\r\nb", peerFingerprint: "-XX0000-").validationErrors.isEmpty)
        #expect(!ClientIdentity(presetID: "custom", userAgent: "x", peerFingerprint: String(repeating: "a", count: 21)).validationErrors.isEmpty)
        #expect(ClientIdentity.default.samplePeerID.utf8.count == 20)
    }

    @Test func identityReachesLibtorrentSettings() {
        var s = EngineSettings()
        s.identity = .qBittorrent(4, 6, 7)
        let lt = s.libtorrentSettings(listenInterfaces: "0.0.0.0:15927", openFileLimit: 4096)
        #expect(lt["user_agent"] == "qBittorrent/4.6.7")
        #expect(lt["peer_fingerprint"] == "-qB4670-")
        #expect(lt["handshake_client_version"] == "")
    }
}

struct SettingsTests {
    let snapshot = NetworkSnapshot(addresses: [
        InterfaceAddress(interface: "en8", family: .v4, address: "192.168.1.133", prefixLength: 24),
        InterfaceAddress(interface: "en8", family: .v6, address: "2001:db8::1", prefixLength: 64, flags: [.autoconf, .secured]),
        InterfaceAddress(interface: "en8", family: .v6, address: "2001:db8::2", prefixLength: 64, flags: [.autoconf, .temporary]),
        InterfaceAddress(interface: "en0", family: .v4, address: "192.168.1.188", prefixLength: 24),
        InterfaceAddress(interface: "en0", family: .v6, address: "2001:db8::3", prefixLength: 64, flags: [.autoconf, .secured]),
        InterfaceAddress(interface: "lo0", family: .v4, address: "127.0.0.1", prefixLength: 8, isLoopback: true),
    ], primaryInterface: "en8")

    @Test func defaultsAreUnlimitedOnPort15927AndOneInterface() {
        let s = EngineSettings()
        #expect(s.peerPort == 15927)
        #expect(s.networkInterface == nil)
        #expect(!s.globalMaxConnectionsEnabled && !s.perTorrentMaxConnectionsEnabled)
        #expect(!s.globalUploadSlotsEnabled && !s.perTorrentUploadSlotsEnabled)
        // Automatic = default-route interface only, stable IPv6 only: no loopback, no Wi-Fi, no temporary.
        #expect(s.listenInterfaces(snapshot: snapshot) == "192.168.1.133:15927,[2001:db8::1]:15927")
        let lt = s.libtorrentSettings(listenInterfaces: s.listenInterfaces(snapshot: snapshot), openFileLimit: 10240)
        #expect(lt["connections_limit"] == "8192")
        #expect(lt["choking_algorithm"] == "2")
        #expect(lt["active_seeds"] == "-1")
        #expect(lt["announce_to_all_trackers"] == "false", "one mirror per tier, like qBittorrent")
        #expect(lt["announce_to_all_tiers"] == "true")
        #expect(s.perTorrentConnectionLimit == -1)
    }

    @Test func interfaceAndIPv6Modes() {
        var s = EngineSettings()
        s.ipv6Mode = .allAddresses
        #expect(s.listenInterfaces(snapshot: snapshot) == "192.168.1.133:15927,[2001:db8::1]:15927,[2001:db8::2]:15927")
        s.ipv6Mode = .disabled
        #expect(s.listenInterfaces(snapshot: snapshot) == "192.168.1.133:15927")
        s.ipv6Mode = .stableOnly
        s.networkInterface = "en0"
        #expect(s.listenInterfaces(snapshot: snapshot) == "192.168.1.188:15927,[2001:db8::3]:15927")
        s.networkInterface = "en9"   // gone: fall back to the default route
        #expect(s.listenInterfaces(snapshot: snapshot) == "192.168.1.133:15927,[2001:db8::1]:15927")
        s.networkInterface = EngineSettings.allInterfaces
        #expect(s.listenInterfaces(snapshot: snapshot) == "0.0.0.0:15927,[2001:db8::1]:15927,[2001:db8::3]:15927")
        s.ipv6Mode = .allAddresses
        #expect(s.listenInterfaces(snapshot: snapshot) == "0.0.0.0:15927,[::]:15927")
        // Offline (no default route): every interface.
        #expect(EngineSettings().listenInterfaces(snapshot: NetworkSnapshot(addresses: [], primaryInterface: nil)) == "0.0.0.0:15927")
    }

    @Test func cellularOffMeansWiFiOnlyOrNothing() {
        let wifi = NetworkSnapshot(addresses: [
            InterfaceAddress(interface: "en0", family: .v4, address: "192.168.1.50", prefixLength: 24),
            InterfaceAddress(interface: "pdp_ip0", family: .v4, address: "10.20.30.40", prefixLength: 32),
        ], primaryInterface: "en0")
        let cellularOnly = NetworkSnapshot(addresses: [
            InterfaceAddress(interface: "pdp_ip0", family: .v4, address: "10.20.30.40", prefixLength: 32),
        ], primaryInterface: nil)
        var s = EngineSettings()
        s.ipv6Mode = .disabled

        // Default: cellular allowed. Wi-Fi when there is some, otherwise every interface; outgoing unbound.
        #expect(s.mobileNetworking(snapshot: wifi) == ("192.168.1.50:15927", "", false))
        #expect(s.mobileNetworking(snapshot: cellularOnly) == ("0.0.0.0:15927", "", false))

        // Cellular off: Wi-Fi only, outgoing TCP bound to it; without Wi-Fi nothing listens and outgoing stays
        // bound to the (down) Wi-Fi interface, so connections fail instead of using cellular.
        s.allowCellular = false
        #expect(s.mobileNetworking(snapshot: wifi) == ("192.168.1.50:15927", "en0", false))
        #expect(s.mobileNetworking(snapshot: cellularOnly) == ("", "en0", true))
        #expect(s.libtorrentSettings(listenInterfaces: "", openFileLimit: 1024, outgoingInterfaces: "en0")["outgoing_interfaces"] == "en0")
        #expect(EngineSettings().libtorrentSettings(listenInterfaces: "", openFileLimit: 1024)["outgoing_interfaces"] == "")
    }

    @Test func limits() {
        var s = EngineSettings()
        s.globalMaxConnectionsEnabled = true
        s.globalMaxConnections = 300
        s.globalUploadSlotsEnabled = true
        s.globalUploadSlots = 12
        s.altSpeedEnabled = true
        let lt = s.libtorrentSettings(listenInterfaces: "0.0.0.0:1", openFileLimit: 10240)
        #expect(lt["connections_limit"] == "300")
        #expect(lt["unchoke_slots_limit"] == "12")
        #expect(lt["choking_algorithm"] == "0")
        #expect(lt["download_rate_limit"] == String(500 * 1024))
    }

    @Test func decodingToleratesMissingAndRetiredKeys() throws {
        let json = #"{"peerPort": 5000, "diagnosticsInterface": "en0"}"#
        let s = try JSONDecoder().decode(EngineSettings.self, from: Data(json.utf8))
        #expect(s.peerPort == 5000)
        #expect(s.identity == .default)
        #expect(s.ipv6Mode == .stableOnly)
        #expect(s.networkInterface == nil)
    }

    @Test func everyGeneratedSettingIsKnownToLibtorrent() throws {
        for profile in PerformanceProfile.allCases {
            var s = EngineSettings()
            s.performance = profile
            s.globalUploadSlotsEnabled = profile == .balanced
            // Throws if libtorrent rejects a name or value.
            _ = try SettingsPack(s.libtorrentSettings(listenInterfaces: s.listenInterfaces(snapshot: snapshot), openFileLimit: 4096))
        }
    }
}

struct BencodeTests {
    @Test func impossibleStringLengthsThrowInsteadOfOverflowing() throws {
        for input in ["\(Int.max):x", "d1:k\(Int.max):e", "3:ab", "2"] {
            #expect(throws: Bencode.DecodeError.self) { try Bencode.decode(Data(input.utf8)) }
        }
        #expect(try Bencode.decode(Data("0:".utf8)) == "")
    }

    @Test func roundTrip() throws {
        let v: BValue = .dict(["a": 1, "b": .list(["x", .int(-3)]), "c": .dict(["d": "e"])])
        let encoded = Bencode.encode(v)
        #expect(String(decoding: encoded, as: UTF8.self) == "d1:ai1e1:bl1:xi-3ee1:cd1:d1:eee")
        #expect(try Bencode.decode(encoded) == v)
        #expect(throws: (any Error).self) { try Bencode.decode(Data("d1:a".utf8)) }
    }
}

struct LibraryStateTests {
    @Test func bulkEditsPreserveOtherTorrentsAndGroupSettings() {
        var lib = LibraryState()
        let group = lib.ensureGroup(named: "Shows")
        lib.assign(["a", "b", "c"], to: group)
        lib.torrents["a"]?.priorityUpload = true
        lib.torrents["a"]?.stoppedBySeedLimit = true
        lib.torrents["c"]?.stoppedBySeedLimit = true
        let unselected = lib.torrents["c"]
        lib.clearSeedStops(["a", "b", "unknown"])
        #expect(lib.torrents["a"]?.priorityUpload == true)
        #expect(lib.torrents["a"]?.stoppedBySeedLimit == false)
        #expect(lib.torrents["unknown"] == nil)
        #expect(lib.groupID(of: "a") == group)
        lib.removeTorrents(["a", "b"])
        #expect(lib.torrents.count == 1 && lib.torrents["c"] == unselected)
        #expect(lib.group(group)?.name == "Shows")
    }

    @Test func groupsAssignAndDelete() {
        var lib = LibraryState()
        let tv = lib.ensureGroup(named: "TV", savePath: "/tmp/tv")
        #expect(lib.ensureGroup(named: "tv") == tv, "case-insensitive reuse")
        lib.assign(["a", "b"], to: tv)
        #expect(lib.groupID(of: "a") == tv)
        lib.deleteGroup(tv)
        #expect(lib.groupID(of: "a") == nil)
        #expect(lib.groups.isEmpty)
    }
}

@Suite(.serialized)
struct TransmissionImportTests {
    /// Builds a Transmission-like data folder around a real single-file torrent.
    func makeTransmissionFolder(dataPresent: Bool) throws -> (root: URL, transmission: URL, prefs: [String: Any], infoID: String) {
        let root = try makeTempDir("tr")
        let media = root.appendingPathComponent("Media/TV", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let payload = media.appendingPathComponent("Show.S01E01.mkv")
        try Data((0..<(700 * 1024)).map { UInt8($0 % 251) }).write(to: payload)
        let tr = root.appendingPathComponent("Transmission", isDirectory: true)
        for d in ["Torrents", "Resume"] {
            try FileManager.default.createDirectory(at: tr.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        let tmpTorrent = root.appendingPathComponent("x.torrent")
        try TorrentSession.createTorrent(from: payload, to: tmpTorrent, tracker: nil, pieceSize: 64 * 1024)
        let info = try TorrentSession.readTorrentInfo(tmpTorrent)
        try FileManager.default.moveItem(at: tmpTorrent, to: tr.appendingPathComponent("Torrents/\(info.id).torrent"))
        if !dataPresent { try FileManager.default.removeItem(at: payload) }

        let resume: BValue = .dict([
            "destination": .bytes(Data(media.path.utf8)),
            "name": "Show.S01E01.mkv",
            "added-date": 1_795_711_719, "done-date": 1_795_713_172,
            "uploaded": 5_644_466_737, "downloaded": 20_227_429_780,
            "seeding-time-seconds": 854_716, "downloading-time-seconds": 452,
            "paused": 0,
            "dnd": .list([0]), "priority": .list([0]),
            "files": .list(["Show.S01E01.mkv"]),
            "labels": .list([]),
            "progress": .dict(["blocks": "all", "pieces": "all"]),
            "ratio-limit": .dict(["ratio-limit": "3.500000", "ratio-mode": 1]),
            "idle-limit": .dict(["idle-limit": 45, "idle-mode": 0]),
        ])
        try Bencode.encode(resume).write(to: tr.appendingPathComponent("Resume/\(info.id).resume"))

        let transfers: [[String: Any]] = [["TorrentHash": info.id, "GroupValue": 1, "Active": true, "WaitToStart": false]]
        try PropertyListSerialization.data(fromPropertyList: transfers, format: .binary, options: 0)
            .write(to: tr.appendingPathComponent("Transfers.plist"))

        let groups: NSArray = [
            NSMutableDictionary(dictionary: ["Index": 0, "Name": "Seriale", "Color": NSColor.systemRed,
                                             "UsesCustomDownloadLocation": true, "CustomDownloadLocation": media.path]),
            NSMutableDictionary(dictionary: ["Index": 1, "Name": "Filme", "Color": NSColor.systemOrange,
                                             "UsesCustomDownloadLocation": false]),
        ]
        let archived = try NSKeyedArchiver.archivedData(withRootObject: groups, requiringSecureCoding: false)
        let prefs: [String: Any] = ["GroupDicts": archived, "DownloadFolder": media.path, "Queue": true,
                                    "QueueDownloadNumber": 1, "RatioLimit": 5, "PeersTotal": 3000, "BindPort": 64734]
        return (root, tr, prefs, info.id)
    }

    @Test func planReadsGroupsResumeAndPreferences() throws {
        let f = try makeTransmissionFolder(dataPresent: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let plan = try TransmissionImporter.plan(directory: f.transmission, preferences: f.prefs)
        #expect(plan.warnings.isEmpty, "\(plan.warnings)")
        #expect(plan.groups.map(\.name) == ["Seriale", "Filme"])
        #expect(plan.groups[0].downloadPath?.hasSuffix("Media/TV") == true)
        #expect(plan.groups[0].colorHex.hasPrefix("#"))
        let item = try #require(plan.items.first)
        #expect(item.id == f.infoID)
        #expect(item.isComplete)
        #expect(item.groupIndex == 1)
        #expect(item.uploaded == 5_644_466_737)
        #expect(item.ratioMode == .custom && item.ratioLimit == 3.5)
        #expect(item.idleMode == .global)
        #expect(item.filePriorities.isEmpty, "all-normal priorities collapse to default")

        var settings = EngineSettings()
        plan.preferences.apply(to: &settings)
        #expect(settings.downloadQueueEnabled && settings.downloadQueueSize == 1)
        #expect(settings.ratioLimit == 5 && !settings.ratioLimitEnabled)
        #expect(settings.globalMaxConnections == 3000 && !settings.globalMaxConnectionsEnabled, "limit carried over, still off")
        #expect(settings.peerPort == 15927, "Transmission's port is not imported")
    }

    @Test func applySeedsCompleteTorrentsImmediately() throws {
        let f = try makeTransmissionFolder(dataPresent: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let plan = try TransmissionImporter.plan(directory: f.transmission, preferences: f.prefs)
        let session = try TorrentSession(stateDirectory: f.root.appendingPathComponent("state"), settings: loopbackSettings())
        defer { session.close() }
        var library = LibraryState()
        let report = TransmissionImporter.apply(plan, options: .init(), session: session, library: &library)
        #expect(report.imported == 1 && report.seedingImmediately == 1 && report.needsCheck == 0)
        #expect(report.groupsCreated == ["Seriale", "Filme"])
        let filme = try #require(library.groups.first { $0.name == "Filme" })
        #expect(library.groupID(of: f.infoID) == filme.id)
        #expect(library.torrents[f.infoID]?.ratioMode == .custom)

        #expect(waitUntil(timeout: 10) { session.statuses().first?.activity == .seeding })
        let st = try #require(session.statuses().first)
        #expect(st.isSeedMode, "no hash check was needed")
        #expect(st.uploaded == 5_644_466_737)
        #expect(st.savePath.hasSuffix("Media/TV"))

        // Importing again adds nothing.
        let again = TransmissionImporter.apply(plan, options: .init(), session: session, library: &library)
        #expect(again.alreadyPresent == 1 && again.imported == 0)
    }

    @Test func missingDataFallsBackToHashCheck() throws {
        let f = try makeTransmissionFolder(dataPresent: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let plan = try TransmissionImporter.plan(directory: f.transmission, preferences: f.prefs)
        let session = try TorrentSession(stateDirectory: f.root.appendingPathComponent("state"), settings: loopbackSettings())
        defer { session.close() }
        var library = LibraryState()
        let report = TransmissionImporter.apply(plan, options: .init(), session: session, library: &library)
        #expect(report.imported == 1 && report.seedingImmediately == 0 && report.needsCheck == 1)
    }
}

/// Read-only dry run against the real Transmission data on this Mac:
///   RIPTIDE_REAL_TRANSMISSION=1 swift test --filter realTransmissionPlan
@Test(.enabled(if: ProcessInfo.processInfo.environment["RIPTIDE_REAL_TRANSMISSION"] != nil))
func realTransmissionPlan() throws {
    let plan = try TransmissionImporter.plan()
    let complete = plan.items.filter(\.isComplete)
    let fm = FileManager.default
    let dataPresent = complete.filter { item in
        guard let files = try? TorrentSession.readTorrentFiles(item.torrentFile) else { return false }
        return files.enumerated().allSatisfy { i, f in
            f.size < 0 || fm.fileExists(atPath: URL(fileURLWithPath: item.savePath)
                .appendingPathComponent((i < item.fileNames.count ? item.fileNames[i] : nil) ?? f.path).path)
        }
    }
    print("REAL PLAN: \(plan.items.count) torrents, \(complete.count) complete, \(dataPresent.count) complete with data on disk")
    print("REAL PLAN groups: \(plan.groups.map { g in "\(g.name)=\(g.colorHex) \(g.downloadPath ?? "-") (\(plan.items.filter { i in i.groupIndex == g.index }.count))" })")
    print("REAL PLAN ungrouped: \(plan.items.filter { $0.groupIndex == nil }.count), paused: \(plan.items.filter(\.paused).count), custom ratio: \(plan.items.filter { $0.ratioMode != .global }.count), renamed files: \(plan.items.filter { !$0.fileNames.isEmpty }.count)")
    print("REAL PLAN prefs: queue \(plan.preferences.queueDownload)/\(plan.preferences.queueDownloadNumber), peers \(plan.preferences.peersTotal)/\(plan.preferences.peersTorrent), ratio \(plan.preferences.ratioCheck) \(plan.preferences.ratioLimit)")
    print("REAL PLAN warnings: \(plan.warnings)")
    #expect(plan.items.count > 0)
}

struct StatisticsTests {
    @Test func allTimeAbsorbsCumulativeCountersAcrossSessions() {
        var s = AllTimeStats()
        s.beginSession()
        var c = SessionCounters()
        c.uploadedPayload = 100; c.downloadedPayload = 40
        s.absorb(c)
        c.uploadedPayload = 250
        s.absorb(c)
        #expect(s.uploaded == 250 && s.downloaded == 40)
        s.beginSession()                      // new engine: counters restart at 0
        c.uploadedPayload = 10; c.downloadedPayload = 0
        s.absorb(c)
        #expect(s.uploaded == 260 && s.downloaded == 40 && s.sessions == 2)
        #expect(s.ratio == 6.5)
    }

    @Test func libraryTotalsAndGroups() {
        var lib = LibraryState()
        let tv = lib.ensureGroup(named: "TV")
        lib.assign(["a"], to: tv)
        let a = TorrentStatus(id: "a", name: "A", rawState: 5, isSeeding: true, totalWanted: 100, totalWantedDone: 100, uploaded: 300, downloaded: 0)
        let b = TorrentStatus(id: "b", name: "B", rawState: 5, isSeeding: true, totalWanted: 50, totalWantedDone: 50, uploaded: 25, downloaded: 50)
        let t = Statistics.totals([a, b], transferring: ["a"])
        #expect(t.torrents == 2 && t.size == 150 && t.uploaded == 325 && t.downloaded == 150 && t.transferringNow == 1)
        #expect(abs(t.ratio - 325.0 / 150.0) < 1e-9)
        let g = Statistics.byGroup([a, b], library: lib)
        #expect(g.map { $0.group?.name ?? "-" } == ["TV", "-"])
        #expect(Statistics.topUploaders([b, a]).first?.id == "a")
    }

    @Test func readsTransmissionStatsFile() throws {
        let dir = try makeTempDir("trstats")
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"downloaded-bytes": 1634868965915, "files-added": 345, "seconds-active": 4946115, "session-count": 52, "uploaded-bytes": 7552620612455}"#.utf8)
            .write(to: dir.appendingPathComponent("stats.json"))
        let h = try #require(TransferHistory.transmission(directory: dir))
        #expect(h.uploaded == 7_552_620_612_455 && h.sessions == 52)
        #expect(abs(h.ratio - 4.6197) < 0.001)
    }
}

struct PrioritizeDownloadsTests {
    @Test func capsUploadsOnlyWhileDownloading() {
        var s = EngineSettings()
        s.prioritizeDownloads = true
        s.prioritizedUploadKBps = 300
        #expect(s.libtorrentSettings(listenInterfaces: "x", openFileLimit: 4096, downloadsActive: false)["upload_rate_limit"] == "0")
        #expect(s.libtorrentSettings(listenInterfaces: "x", openFileLimit: 4096, downloadsActive: true)["upload_rate_limit"] == String(300 * 1024))
        // A stricter existing limit wins.
        s.uploadLimitEnabled = true
        s.uploadLimitKBps = 100
        #expect(s.libtorrentSettings(listenInterfaces: "x", openFileLimit: 4096, downloadsActive: true)["upload_rate_limit"] == String(100 * 1024))
        s.prioritizeDownloads = false
        s.uploadLimitEnabled = false
        #expect(s.libtorrentSettings(listenInterfaces: "x", openFileLimit: 4096, downloadsActive: true)["upload_rate_limit"] == "0")
    }
}

struct ShownRateTests {
    @Test func decayingRatesAreHiddenWhenNothingIsTransferring() {
        #expect(TorrentStatus.shownRate(157_000, paused: false, nothingLeft: true) == 0, "finished download")
        #expect(TorrentStatus.shownRate(157_000, paused: true, nothingLeft: false) == 0, "paused")
        #expect(TorrentStatus.shownRate(157_000, paused: false, nothingLeft: false) == 157_000, "still downloading")
    }
}

struct RecentDownloadsTests {
    @Test func completedSinceUsesFinishDateAndRequiresCompletion() {
        let now = Date()
        let recent = TorrentStatus(id: "a", name: "A", totalWanted: 10, totalWantedDone: 10, completedDate: now.addingTimeInterval(-3600))
        let old = TorrentStatus(id: "b", name: "B", totalWanted: 10, totalWantedDone: 10, completedDate: now.addingTimeInterval(-86400 * 3))
        let unfinished = TorrentStatus(id: "c", name: "C", totalWanted: 10, totalWantedDone: 5, completedDate: now)
        let since = now.addingTimeInterval(-86400)
        #expect(recent.completed(since: since))
        #expect(!old.completed(since: since))
        #expect(!unfinished.completed(since: since))
    }
}

struct PublicTorrentTests {
    @Test func noSeedingDefaultsOffAndRoundTrips() throws {
        let old = try JSONDecoder().decode(TorrentMeta.self, from: Data(#"{"stoppedBySeedLimit": true}"#.utf8))
        #expect(!old.noSeeding, "library files from before the option keep seeding")
        var meta = TorrentMeta()
        meta.noSeeding = true
        let back = try JSONDecoder().decode(TorrentMeta.self, from: JSONEncoder().encode(meta))
        #expect(back.noSeeding)
        let settings = try JSONDecoder().decode(EngineSettings.self, from: Data("{}".utf8))
        #expect(!settings.publicByDefault)
    }
}
