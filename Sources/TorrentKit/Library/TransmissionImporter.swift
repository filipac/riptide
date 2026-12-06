#if canImport(AppKit)
import AppKit
#endif
import Foundation

/// Reads a Transmission (macOS app) data folder and preferences, read-only, and
/// turns them into an import plan: groups, torrents with their save location,
/// stats, paused state, file selection and seeding limits.
public enum TransmissionImporter {
    public static let bundleID = "org.m0k.transmission"

    public static var defaultDirectory: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Transmission", isDirectory: true)
        #else
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Transmission")  // never exists
        #endif
    }

    public struct Group: Sendable, Hashable {
        public let index: Int
        public let name: String
        public let colorHex: String
        public let downloadPath: String?
    }

    public struct Item: Sendable, Identifiable, Hashable {
        public let id: String               // info-hash (as Riptide will identify it)
        public let name: String
        public let torrentFile: URL
        public let savePath: String
        public let isComplete: Bool
        public let paused: Bool
        public let waitingToStart: Bool
        public let uploaded: Int64
        public let downloaded: Int64
        public let addedDate: Date?
        public let doneDate: Date?
        public let seedingSeconds: Int64
        public let downloadingSeconds: Int64
        public let filePriorities: [Int]   // libtorrent priorities, 0 = skip
        public let fileNames: [String?]     // on-disk names when Transmission renamed files
        public let groupIndex: Int?
        public let labels: [String]
        public let ratioMode: SeedLimitMode
        public let ratioLimit: Double
        public let idleMode: SeedLimitMode
        public let idleMinutes: Int
        public let sequential: Bool
    }

    public struct Plan: Sendable {
        public let directory: URL
        public var groups: [Group]
        public var items: [Item]
        public var warnings: [String]
        public var preferences: Preferences
    }

    /// The subset of Transmission's preferences that map onto Riptide settings.
    public struct Preferences: Sendable, Equatable {
        public var downloadFolder: String?
        public var bindPort: Int?
        public var queueDownload = true, queueDownloadNumber = 3
        public var queueSeed = false, queueSeedNumber = 3
        public var checkStalled = true, stalledMinutes = 30
        public var ratioCheck = false, ratioLimit = 2.0
        public var idleLimitCheck = false, idleLimitMinutes = 30
        public var checkDownload = false, downloadLimit = 100
        public var checkUpload = false, uploadLimit = 100
        public var speedLimit = false, speedLimitDownload = 100, speedLimitUpload = 100
        public var peersTotal = 240, peersTorrent = 60
        public var encryptionPrefer = true, encryptionRequire = false
        public var dht = true, lpd = true, utp = true, natTraversal = true
        public var autoStart = true

        public init() {}

        public init(_ d: [String: Any]) {
            func b(_ k: String, _ def: Bool) -> Bool { (d[k] as? NSNumber)?.boolValue ?? def }
            func i(_ k: String, _ def: Int) -> Int { (d[k] as? NSNumber)?.intValue ?? def }
            func f(_ k: String, _ def: Double) -> Double { (d[k] as? NSNumber)?.doubleValue ?? def }
            downloadFolder = d["DownloadFolder"] as? String
            bindPort = (d["BindPort"] as? NSNumber)?.intValue
            queueDownload = b("Queue", true); queueDownloadNumber = i("QueueDownloadNumber", 3)
            queueSeed = b("QueueSeed", false); queueSeedNumber = i("QueueSeedNumber", 3)
            checkStalled = b("CheckStalled", true); stalledMinutes = i("StalledMinutes", 30)
            ratioCheck = b("RatioCheck", false); ratioLimit = f("RatioLimit", 2)
            idleLimitCheck = b("IdleLimitCheck", false); idleLimitMinutes = i("IdleLimitMinutes", 30)
            checkDownload = b("CheckDownload", false); downloadLimit = i("DownloadLimit", 100)
            checkUpload = b("CheckUpload", false); uploadLimit = i("UploadLimit", 100)
            speedLimit = b("SpeedLimit", false)
            speedLimitDownload = i("SpeedLimitDownloadLimit", 100); speedLimitUpload = i("SpeedLimitUploadLimit", 100)
            peersTotal = i("PeersTotal", 240); peersTorrent = i("PeersTorrent", 60)
            encryptionPrefer = b("EncryptionPrefer", true); encryptionRequire = b("EncryptionRequire", false)
            dht = b("DHTGlobal", true); lpd = b("LocalPeerDiscoveryGlobal", true); utp = b("UTPGlobal", true)
            natTraversal = b("NatTraversal", true)
            autoStart = b("AutoStartDownload", true)
        }

        /// Copies Transmission's behaviour onto Riptide settings. The peer port and
        /// connection limits are left alone: Riptide keeps its own port and leaves
        /// connection caps off unless the user turns them on (the values are carried over).
        public func apply(to s: inout EngineSettings) {
            if let downloadFolder, !downloadFolder.isEmpty { s.defaultSavePath = downloadFolder }
            s.startWhenAdded = autoStart
            s.downloadQueueEnabled = queueDownload; s.downloadQueueSize = max(1, queueDownloadNumber)
            s.seedQueueEnabled = queueSeed; s.seedQueueSize = max(1, queueSeedNumber)
            s.ignoreStalledTorrents = checkStalled; s.stalledMinutes = max(1, stalledMinutes)
            s.ratioLimitEnabled = ratioCheck; s.ratioLimit = ratioLimit
            s.idleLimitEnabled = idleLimitCheck; s.idleLimitMinutes = max(1, idleLimitMinutes)
            s.downloadLimitEnabled = checkDownload; s.downloadLimitKBps = max(1, downloadLimit)
            s.uploadLimitEnabled = checkUpload; s.uploadLimitKBps = max(1, uploadLimit)
            s.altSpeedEnabled = speedLimit
            s.altDownloadKBps = max(1, speedLimitDownload); s.altUploadKBps = max(1, speedLimitUpload)
            s.globalMaxConnections = max(2, peersTotal)
            s.perTorrentMaxConnections = max(2, peersTorrent)
            s.encryption = encryptionRequire ? .required : .enabled
            s.dhtEnabled = dht; s.lsdEnabled = lpd; s.utpEnabled = utp
            s.portMappingEnabled = natTraversal
        }
    }

    /// Transmission's saved preferences (read through cfprefsd so unsynced values are included).
    public static func readPreferences() -> [String: Any] {
        let keys = CFPreferencesCopyKeyList(bundleID as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard let keys else { return [:] }
        let values = CFPreferencesCopyMultiple(keys, bundleID as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return values as? [String: Any] ?? [:]
    }

    public static func plan(directory: URL = defaultDirectory, preferences: [String: Any]? = nil) throws -> Plan {
        let fm = FileManager.default
        let torrentsDir = directory.appendingPathComponent("Torrents", isDirectory: true)
        let resumeDir = directory.appendingPathComponent("Resume", isDirectory: true)
        guard fm.fileExists(atPath: torrentsDir.path) else {
            throw EngineError.message("No Transmission data found at \(directory.path).")
        }
        let prefsDict = preferences ?? readPreferences()
        let prefs = Preferences(prefsDict)
        var warnings: [String] = []

        // Groups (Transmission's Mac app stores them as a keyed archive in its preferences).
        var groups: [Group] = []
        if let data = prefsDict["GroupDicts"] as? Data {
            do { groups = try decodeGroups(data) } catch {
                warnings.append("Couldn't read Transmission's groups (\(error.localizedDescription)); torrents keep their group numbers.")
            }
        }

        // Per-transfer GUI state: group, active, waiting.
        struct GUIState { var group: Int?; var active: Bool; var waiting: Bool }
        var gui: [String: GUIState] = [:]
        let transfers = directory.appendingPathComponent("Transfers.plist")
        if let data = try? Data(contentsOf: transfers),
           let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] {
            for entry in list {
                guard let hash = (entry["TorrentHash"] as? String)?.lowercased() else { continue }
                let group = (entry["GroupValue"] as? NSNumber)?.intValue
                gui[hash] = GUIState(group: (group ?? -1) >= 0 ? group : nil,
                                     active: (entry["Active"] as? NSNumber)?.boolValue ?? true,
                                     waiting: (entry["WaitToStart"] as? NSNumber)?.boolValue ?? false)
            }
        }

        var items: [Item] = []
        let torrentFiles = ((try? fm.contentsOfDirectory(at: torrentsDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "torrent" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for file in torrentFiles {
            let info: TorrentFileInfo
            do { info = try TorrentSession.readTorrentInfo(file) } catch {
                warnings.append("\(file.lastPathComponent): unreadable torrent (\(error.localizedDescription)).")
                continue
            }
            let base = file.deletingPathExtension().lastPathComponent
            let candidates = [resumeDir.appendingPathComponent(base + ".resume"),
                              resumeDir.appendingPathComponent(info.id + ".resume")]
            guard let resumeURL = candidates.first(where: { fm.fileExists(atPath: $0.path) }),
                  let resumeData = try? Data(contentsOf: resumeURL),
                  let resume = try? Bencode.decode(resumeData) else {
                warnings.append("\(info.name): no resume data; it would need a full download, skipped.")
                continue
            }
            let state = gui[info.id] ?? gui[base.lowercased()]
            items.append(makeItem(info: info, file: file, resume: resume, gui: state.map { ($0.group, $0.active, $0.waiting) },
                                  fallbackSavePath: prefs.downloadFolder))
        }
        return Plan(directory: directory, groups: groups, items: items, warnings: warnings, preferences: prefs)
    }

    static func makeItem(info: TorrentFileInfo, file: URL, resume: BValue, gui: (Int?, Bool, Bool)?,
                         fallbackSavePath: String?) -> Item {
        let progress = resume["progress"]
        let complete = ["blocks", "have", "pieces"].contains { progress?[$0]?.string == "all" }
        // Transmission indexes files exactly like the .torrent's file list, so its arrays map 1:1 onto libtorrent's.
        let dnd = resume["dnd"]?.list?.compactMap(\.int) ?? []
        let prio = resume["priority"]?.list?.compactMap(\.int) ?? []
        let names: [String?] = resume["files"]?.list?.map { $0.string } ?? []
        let fileCount = max(dnd.count, prio.count, names.count)
        var priorities: [Int] = []
        if !dnd.isEmpty || !prio.isEmpty {
            priorities = (0..<fileCount).map { i in
                if i < dnd.count, dnd[i] != 0 { return 0 }
                let p = i < prio.count ? prio[i] : 0
                return p < 0 ? 1 : (p > 0 ? 7 : 4)
            }
            if priorities.allSatisfy({ $0 == 4 }) { priorities = [] }
        }

        func mode(_ v: Int64?) -> SeedLimitMode { v == 1 ? .custom : (v == 2 ? .unlimited : .global) }
        let ratio = resume["ratio-limit"]
        let idle = resume["idle-limit"]
        let pausedFlag = resume["paused"]?.int == 1
        let date: (String) -> Date? = { k in resume[k]?.int.flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil } }

        return Item(
            id: info.id,
            name: resume["name"]?.string ?? info.name,
            torrentFile: file,
            savePath: resume["destination"]?.string ?? fallbackSavePath ?? "",
            isComplete: complete,
            paused: pausedFlag || (gui.map { !$0.1 } ?? false),
            waitingToStart: gui?.2 ?? false,
            uploaded: resume["uploaded"]?.int ?? 0,
            downloaded: resume["downloaded"]?.int ?? 0,
            addedDate: date("added-date"),
            doneDate: date("done-date"),
            seedingSeconds: resume["seeding-time-seconds"]?.int ?? 0,
            downloadingSeconds: resume["downloading-time-seconds"]?.int ?? 0,
            filePriorities: priorities,
            fileNames: names,
            groupIndex: gui?.0,
            labels: resume["labels"]?.list?.compactMap(\.string) ?? [],
            ratioMode: mode(ratio?["ratio-mode"]?.int),
            ratioLimit: ratio?["ratio-limit"]?.string.flatMap(Double.init) ?? 2,
            idleMode: mode(idle?["idle-mode"]?.int),
            idleMinutes: Int(idle?["idle-limit"]?.int ?? 30),
            sequential: resume["sequential_download"]?.int == 1)
    }

    /// Decodes Transmission's `GroupDicts` (an NSKeyedArchiver array of dictionaries).
    static func decodeGroups(_ data: Data) throws -> [Group] {
        #if os(macOS)
        let classes: [AnyClass] = [NSArray.self, NSMutableArray.self, NSDictionary.self, NSMutableDictionary.self,
                                   NSString.self, NSNumber.self, NSColor.self, NSPredicate.self, NSData.self]
        guard let array = try NSKeyedUnarchiver.unarchivedObject(ofClasses: classes, from: data) as? [[String: Any]] else {
            throw EngineError.message("unexpected format")
        }
        return array.enumerated().map { offset, dict in
            let index = (dict["Index"] as? NSNumber)?.intValue ?? offset
            let usesCustom = (dict["UsesCustomDownloadLocation"] as? NSNumber)?.boolValue ?? false
            let color = (dict["Color"] as? NSColor).flatMap(hex) ?? TorrentGroup.palette[offset % TorrentGroup.palette.count]
            return Group(index: index, name: dict["Name"] as? String ?? "Group \(index + 1)", colorHex: color,
                         downloadPath: usesCustom ? dict["CustomDownloadLocation"] as? String : nil)
        }
        #else
        throw EngineError.message("Transmission's groups can only be read on macOS")  // no Transmission on iPad
        #endif
    }

    #if os(macOS)
    static func hex(_ color: NSColor) -> String? {
        guard let c = color.usingColorSpace(.sRGB) else { return nil }
        let r = Int((c.redComponent * 255).rounded()), g = Int((c.greenComponent * 255).rounded()),
            b = Int((c.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
    #endif

    // MARK: Applying

    public struct Options: Sendable {
        public var skipHashCheckForComplete = true
        public var importGroups = true
        public var keepPausedState = true
        public var importPreferences = true
        public init() {}
    }

    public struct Report: Sendable {
        public var imported = 0
        public var seedingImmediately = 0
        public var needsCheck = 0
        public var alreadyPresent = 0
        public var failures: [(name: String, error: String)] = []
        public var groupsCreated: [String] = []
        public init() {}
    }

    /// Adds every planned torrent to the session and records groups/limits in `library`.
    public static func apply(_ plan: Plan, options: Options, session: TorrentSession, library: inout LibraryState,
                             progress: ((Int, Int) -> Void)? = nil) -> Report {
        var report = Report()
        var groupMap: [Int: UUID] = [:]
        if options.importGroups {
            let before = Set(library.groups.map(\.name))
            for g in plan.groups {
                groupMap[g.index] = library.ensureGroup(named: g.name, colorHex: g.colorHex, savePath: g.downloadPath)
            }
            report.groupsCreated = library.groups.map(\.name).filter { !before.contains($0) }
        }

        for (n, item) in plan.items.enumerated() {
            progress?(n, plan.items.count)
            var req = TorrentSession.AddRequest(source: .torrentFile(item.torrentFile), savePath: item.savePath)
            if options.keepPausedState && item.paused { req.startMode = .paused } else { req.startMode = .queued }
            req.seedModeIfComplete = options.skipHashCheckForComplete && item.isComplete
            req.uploaded = item.uploaded
            req.downloaded = item.downloaded
            req.addedDate = item.addedDate
            req.completedDate = item.doneDate
            req.seedingSeconds = item.seedingSeconds
            req.activeSeconds = item.seedingSeconds + item.downloadingSeconds
            req.filePriorities = item.filePriorities
            req.fileNames = item.fileNames
            req.sequential = item.sequential
            do {
                let result = try session.add(req)
                if result.duplicate { report.alreadyPresent += 1; continue }
                report.imported += 1
                if result.usedSeedMode { report.seedingImmediately += 1 } else { report.needsCheck += 1 }
                var meta = library.torrents[result.id] ?? TorrentMeta()
                if options.importGroups {
                    if let gi = item.groupIndex {
                        meta.groupID = groupMap[gi] ?? library.ensureGroup(named: "Transmission group \(gi + 1)")
                    } else if let label = item.labels.first {
                        meta.groupID = library.ensureGroup(named: label)
                    }
                }
                meta.ratioMode = item.ratioMode
                meta.ratioLimit = item.ratioLimit
                meta.idleMode = item.idleMode
                meta.idleMinutes = item.idleMinutes
                library.torrents[result.id] = meta
            } catch {
                report.failures.append((item.name, error.localizedDescription))
            }
        }
        progress?(plan.items.count, plan.items.count)
        return report
    }
}
