import AppKit
import SwiftUI
import TorrentKit
import UniformTypeIdentifiers

/// Play (sequential + open in a player) and missing-data handling (detect, Locate…).
@MainActor
@Observable
final class MediaTools: AppFeature {
    static let missingFilter = "media.missing"
    static let playingFilter = "media.playing"

    /// Torrents whose data is gone: an engine/file error about missing files, or not found on disk.
    private(set) var missing: Set<String> = []
    /// Plays waiting for the start of the file to download, by torrent id.
    private(set) var pendingPlays: [String: PendingPlay] = [:]

    struct PendingPlay {
        let name: String
        let file: Int
        let url: URL
        let threshold: Int64
        var downloaded: Int64
        var percent: Int { threshold > 0 ? Int(min(1, Double(downloaded) / Double(threshold)) * 100) : 100 }
    }

    @ObservationIgnored private var settings = MediaSettings()
    @ObservationIgnored private var store: JSONStore<MediaSettings>?

    // Missing data
    @ObservationIgnored private var goneFromDisk: Set<String> = []
    /// Torrent id → the missing file a file error named ("" when it named none). Cleared by a recheck,
    /// a successful Locate, or when the disk check finds it again.
    @ObservationIgnored private var fileErrors: [String: String] = [:]
    /// Torrent id → its top-level items in the save folder (from its file list, which doesn't change).
    @ObservationIgnored private var topLevel: [String: [String]] = [:]
    @ObservationIgnored private var nextDiskCheck = Date().addingTimeInterval(10)
    @ObservationIgnored private var diskCheckRunning = false
    /// Located torrents waiting for libtorrent to switch folders: id → start it after the recheck
    /// (it had stopped with an error).
    @ObservationIgnored private var relocating: [String: Bool] = [:]

    // Play
    @ObservationIgnored private var playPollRunning = false
    @ObservationIgnored private var lastPlayPoll = Date.distantPast

    private static let diskCheckInterval: TimeInterval = 180

    func start(model: AppModel) {
        let store = JSONStore<MediaSettings>(url: model.stateDirectory.appendingPathComponent("media.json"))
        self.store = store
        settings = store.load() ?? MediaSettings()
    }

    func tick(model: AppModel) {
        if !fileErrors.isEmpty {
            // A recheck reads the disk again, so earlier file errors no longer apply.
            for t in model.torrents where t.activity == .checking { fileErrors[t.id] = nil }
        }
        updateMissing(model)
        let now = Date()
        if now >= nextDiskCheck { checkDisk(model) }
        if !pendingPlays.isEmpty, now.timeIntervalSince(lastPlayPoll) >= 2 { pollPlays(model) }
    }

    func handle(_ event: EngineEvent, model: AppModel) {
        switch event {
        case .fileError(let id, let message) where MissingData.mentionsMissingFiles(message):
            fileErrors[id] = MissingData.missingPath(inFileError: message) ?? ""
            nextDiskCheck = min(nextDiskCheck, Date().addingTimeInterval(2))
        case .storageMoved(let id, let path):
            guard let resume = relocating.removeValue(forKey: id) else { return }
            goneFromDisk.remove(id)
            fileErrors[id] = nil
            // libtorrent already rechecks when it found files at the destination; this covers the rest.
            model.recheck([id])
            if resume { model.start([id]) }
            model.log("Locate: verifying \(model.status(id)?.name ?? id) in \(path)")
        case .storageMoveFailed(let id, _):
            relocating[id] = nil
        case .torrentRemoved(let id):
            forget(id)
        default:
            break
        }
    }

    func sidebarFilter(_ key: String, matches torrent: TorrentStatus, model: AppModel) -> Bool? {
        switch key {
        case Self.missingFilter: missing.contains(torrent.id)
        case Self.playingFilter: pendingPlays[torrent.id] != nil
        default: nil
        }
    }

    private func forget(_ id: String) {
        goneFromDisk.remove(id)
        fileErrors[id] = nil
        topLevel[id] = nil
        relocating[id] = nil
        pendingPlays[id] = nil
    }

    // MARK: Missing data

    private func updateMissing(_ model: AppModel) {
        let next = Set(model.torrents.lazy.filter {
            MissingData.isMissing($0, goneFromDisk: self.goneFromDisk.contains($0.id), fileErrorPending: self.fileErrors[$0.id] != nil)
        }.map(\.id))
        guard next != missing else { return }
        for t in model.torrents where next.contains(t.id) && !missing.contains(t.id) {
            model.log("Data missing for \(t.name) (expected in \(t.savePath))")
        }
        missing = next
    }

    /// Off the main thread: does each torrent that should have data still have its top-level folder/file?
    /// Plus whether files named by file errors are back.
    private func checkDisk(_ model: AppModel) {
        guard !diskCheckRunning, let session = model.session else { return }
        nextDiskCheck = Date().addingTimeInterval(Self.diskCheckInterval)
        let jobs = model.torrents.filter(MissingData.shouldCheckDisk).map { DiskJob(id: $0.id, savePath: $0.savePath, items: topLevel[$0.id]) }
        let named = fileErrors.filter { !$0.value.isEmpty }
        guard !jobs.isEmpty || !named.isEmpty else { return }
        diskCheckRunning = true
        Task.detached(priority: .utility) { [weak self] in
            let exists = { (path: String) in FileManager.default.fileExists(atPath: path) }
            var result = DiskResult()
            for job in jobs {
                let items = job.items ?? MissingData.topLevelItems(session.files(job.id).map(\.path))
                if job.items == nil { result.items[job.id] = items }
                if MissingData.isGoneFromDisk(savePath: job.savePath, items: items, exists: exists) { result.gone.insert(job.id) }
            }
            for (id, path) in named where exists(path) { result.back.insert(id) }
            await self?.diskChecked(jobs, result, model: model)
        }
    }

    private struct DiskJob: Sendable {
        let id: String
        let savePath: String
        let items: [String]?
    }

    private struct DiskResult: Sendable {
        var gone = Set<String>()
        var back = Set<String>()
        var items: [String: [String]] = [:]
    }

    private func diskChecked(_ jobs: [DiskJob], _ result: DiskResult, model: AppModel) {
        diskCheckRunning = false
        topLevel.merge(result.items) { $1 }
        let savePaths = Dictionary(model.torrents.map { ($0.id, $0.savePath) }, uniquingKeysWith: { a, _ in a })
        var gone = Set<String>()
        for job in jobs {
            // Torrents located or moved meanwhile keep their previous state until the next check.
            let stale = relocating[job.id] != nil || savePaths[job.id] != job.savePath
            if stale ? goneFromDisk.contains(job.id) : result.gone.contains(job.id) { gone.insert(job.id) }
            if !stale, !result.gone.contains(job.id), fileErrors[job.id] == "" { fileErrors[job.id] = nil }
        }
        goneFromDisk = gone
        for id in result.back { fileErrors[id] = nil }
        topLevel = topLevel.filter { savePaths[$0.key] != nil }
        updateMissing(model)
    }

    /// Context menu "Locate Missing Files…" and the sidebar row: point torrents at the folder that now holds
    /// their data (libtorrent keeps files it finds at the destination instead of moving), then verify.
    /// For torrents whose data is gone, also offers removing them.
    func locate(_ ids: Set<String>, model: AppModel) {
        let selected = model.torrents.filter { ids.contains($0.id) }
        guard !selected.isEmpty, model.session != nil else { return }
        let lost = selected.filter { missing.contains($0.id) }
        // With some torrents missing data, only those are located (the others are fine where they are).
        let torrents = lost.isEmpty ? selected : lost
        if !lost.isEmpty {
            switch askLocateOrRemove(lost) {
            case .alertFirstButtonReturn: break
            case .alertThirdButtonReturn: confirmRemove(lost, model: model); return
            default: return
            }
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.title = "Locate Data"
        panel.message = torrents.count == 1 ? "Choose the folder that now contains “\(torrents[0].name)”."
                                            : "Choose the folder that now contains the data of these \(torrents.count) torrents."
        panel.prompt = "Use Folder"
        panel.directoryURL = Self.nearestExistingFolder(torrents[0].savePath)
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        relocate(torrents, to: folder, model: model)
    }

    private func askLocateOrRemove(_ lost: [TorrentStatus]) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        let folders = Set(lost.map(\.savePath))
        alert.messageText = lost.count == 1 ? "The data of “\(lost[0].name)” is missing"
                                            : "The data of \(lost.count) torrents is missing"
        alert.informativeText = (folders.count == 1 ? "Riptide expected it in \(folders.first ?? ""). " : "")
            + "If you moved it, choose the folder that now contains it: Riptide uses the files there and verifies them. "
            + "If it's gone for good, remove the torrent\(lost.count == 1 ? "" : "s")."
        alert.addButton(withTitle: "Choose Folder…")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: lost.count == 1 ? "Remove Torrent…" : "Remove \(lost.count) Torrents…")
        return alert.runModal()
    }

    private func confirmRemove(_ lost: [TorrentStatus], model: AppModel) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = lost.count == 1 ? "Remove “\(lost[0].name)”?" : "Remove \(lost.count) torrents whose data is missing?"
        alert.informativeText = "They're removed from Riptide. Nothing else is touched: no files are deleted, "
            + "including any that are still there."
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let ids = Set(lost.map(\.id))
        model.remove(ids, deleteData: false)
        ids.forEach(forget)
        missing.subtract(ids)
        model.log("Removed \(ids.count) torrent\(ids.count == 1 ? "" : "s") whose data was missing")
    }

    private func relocate(_ torrents: [TorrentStatus], to folder: URL, model: AppModel) {
        var notFound: [String] = []
        for t in torrents {
            let items = topLevel[t.id] ?? MissingData.topLevelItems(model.session?.files(t.id).map(\.path) ?? [])
            topLevel[t.id] = items
            guard let path = MissingData.savePath(forChosen: folder.path, items: items,
                                                  exists: { FileManager.default.fileExists(atPath: $0) }) else {
                notFound.append(t.name)
                continue
            }
            let resume = t.activity == .error
            if URL(fileURLWithPath: path).standardizedFileURL == URL(fileURLWithPath: t.savePath).standardizedFileURL {
                // Back where it was (e.g. the drive is mounted again): only verify.
                goneFromDisk.remove(t.id)
                fileErrors[t.id] = nil
                model.recheck([t.id])
                if resume { model.start([t.id]) }
                model.log("Locate: \(t.name) is back in \(path); verifying")
            } else {
                relocating[t.id] = resume
                model.setLocation([t.id], to: URL(fileURLWithPath: path, isDirectory: true))
                model.log("Locate: \(t.name) → \(path)")
            }
        }
        updateMissing(model)
        guard !notFound.isEmpty else { return }
        let place = "“\(folder.lastPathComponent)”"
        model.errorMessage = notFound.count == 1
            ? "Couldn't find “\(notFound[0])” in \(place). Choose the folder that contains it (if you renamed it, rename it back first)."
            : "Couldn't find the data of \(notFound.count) torrents in \(place): \(notFound.prefix(5).joined(separator: ", "))\(notFound.count > 5 ? ", …" : "")."
    }

    private static func nearestExistingFolder(_ path: String) -> URL? {
        var p = path
        while !p.isEmpty, p != "/" {
            if FileManager.default.fileExists(atPath: p) { return URL(fileURLWithPath: p, isDirectory: true) }
            p = (p as NSString).deletingLastPathComponent
        }
        return nil
    }

    // MARK: Play

    /// Context menu "Play": opens the torrent's main video/audio file in the preferred player. A file that's
    /// still downloading gets sequential download and high priority, and opens once its start is there.
    /// Holding ⌥ asks for the player again.
    func play(_ id: String, model: AppModel) {
        guard let t = model.status(id), let session = model.session else { return }
        guard t.hasMetadata else {
            model.errorMessage = "“\(t.name)” is still fetching its file list. Try Play again in a moment."
            return
        }
        let files = session.files(id)
        guard let file = MediaFiles.mainFile(files) else {
            model.errorMessage = "“\(t.name)” has no video or audio file to play."
            return
        }
        guard !missing.contains(id) else {
            model.errorMessage = "The data of “\(t.name)” is missing. Use Locate Missing Files… to find it first."
            return
        }
        let url = URL(fileURLWithPath: t.savePath).appendingPathComponent(file.path)
        let installed = Self.installedPlayers()
        if !installed.isEmpty, NSEvent.modifierFlags.contains(.option) || !settings.playerChosen {
            guard choosePlayer(for: url, installed: installed) else { return }
        }
        if file.downloaded >= file.size, FileManager.default.fileExists(atPath: url.path) {
            pendingPlays[id] = nil
            open(url, model: model)
            return
        }

        // Still downloading. libtorrent's sequential mode fetches pieces in order and ignores priorities 1–6, so
        // "high" (6) keeps that order instead of top priority's rarest-first, which would leave holes in the start.
        if !t.isSequential { model.setSequential([id], true) }
        if file.priority < 6 { model.setFilePriority(id, file: file.index, priority: 6) }
        switch t.activity {
        case .paused: model.start([id])
        case .queued: model.start([id], force: true)     // don't wait for a download slot
        default: break
        }
        let threshold = MediaFiles.playThreshold(fileSize: file.size)
        pendingPlays[id] = PendingPlay(name: t.name, file: file.index, url: url, threshold: threshold, downloaded: file.downloaded)
        let earlier = files.contains { $0.index < file.index && $0.priority > 0 && $0.downloaded < $0.size }
        model.log("Play: downloading \(file.path) in order; it opens in \(playerName(for: url)) once \(Fmt.bytes(threshold)) are there"
                  + (earlier ? " (files before it in the torrent download first)" : ""))
        lastPlayPoll = .distantPast
    }

    func cancelPlays(model: AppModel) {
        guard !pendingPlays.isEmpty else { return }
        model.log("Play: cancelled waiting for \(pendingPlays.values.map(\.name).joined(separator: ", "))")
        pendingPlays = [:]
    }

    /// Reads the played files' progress off the main thread (libtorrent answers from its network thread).
    private func pollPlays(_ model: AppModel) {
        guard !playPollRunning, let session = model.session else { return }
        lastPlayPoll = Date()
        for id in pendingPlays.keys where model.status(id) == nil { pendingPlays[id] = nil }
        let jobs = pendingPlays.map { (id: $0.key, file: $0.value.file) }
        guard !jobs.isEmpty else { return }
        playPollRunning = true
        Task.detached(priority: .userInitiated) { [weak self] in
            var progress: [String: Int64] = [:]
            for j in jobs {
                if let f = session.files(j.id).first(where: { $0.index == j.file }) { progress[j.id] = f.downloaded }
            }
            await self?.playsPolled(progress, model: model)
        }
    }

    private func playsPolled(_ progress: [String: Int64], model: AppModel) {
        playPollRunning = false
        for (id, downloaded) in progress {
            guard var p = pendingPlays[id] else { continue }
            let before = p.percent
            p.downloaded = downloaded
            if downloaded >= p.threshold {
                pendingPlays[id] = nil
                model.log("Play: \(Fmt.bytes(downloaded)) of \(p.url.lastPathComponent) downloaded, opening it")
                open(p.url, model: model)
            } else if p.percent != before {
                pendingPlays[id] = p
            }
        }
    }

    private func open(_ url: URL, model: AppModel) {
        let player = settings.player.resolved(installed: Self.installedPlayers())
        let name = playerName(for: url)
        if let bundleID = player.bundleID, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                guard let error else { return }
                Task { @MainActor in
                    model.errorMessage = "Couldn't open \(url.lastPathComponent) in \(name): \(error.localizedDescription)"
                }
            }
        } else if !NSWorkspace.shared.open(url) {
            model.errorMessage = "No app on this Mac opens \(url.lastPathComponent)."
            return
        }
        model.log("Play: opened \(url.lastPathComponent) in \(name)")
    }

    // MARK: Player preference

    static func installedPlayers() -> Set<MediaPlayer> {
        Set([MediaPlayer.iina, .vlc].filter { p in
            p.bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) } != nil
        })
    }

    private static func appURL(_ player: MediaPlayer, for file: URL) -> URL? {
        if let id = player.bundleID { return NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) }
        return UTType(filenameExtension: file.pathExtension).flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
    }

    private static func appName(_ url: URL?) -> String? {
        url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
    }

    private func playerName(for file: URL) -> String {
        let player = settings.player.resolved(installed: Self.installedPlayers())
        return Self.appName(Self.appURL(player, for: file)) ?? "the default app"
    }

    /// Asks which player Play uses (first Play when IINA or VLC is installed, or ⌥-Play). False = cancelled.
    private func choosePlayer(for file: URL, installed: Set<MediaPlayer>) -> Bool {
        let options = [MediaPlayer.iina, .vlc].filter(installed.contains) + [.systemDefault]
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26), pullsDown: false)
        for option in options {
            let app = Self.appURL(option, for: file)
            let name = Self.appName(app) ?? "Default app"
            popup.addItem(withTitle: option == .systemDefault ? "Default app (\(name))" : name)
            if let app, let icon = NSWorkspace.shared.icon(forFile: app.path).copy() as? NSImage {
                icon.size = NSSize(width: 16, height: 16)
                popup.lastItem?.image = icon
            }
        }
        popup.selectItem(at: options.firstIndex(of: settings.player.resolved(installed: installed)) ?? 0)
        let alert = NSAlert()
        alert.messageText = "Play videos and music with"
        alert.informativeText = "Riptide remembers this. To change it later, hold ⌥ Option when you choose Play."
        alert.accessoryView = popup
        alert.addButton(withTitle: "Play")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        settings.player = options[popup.indexOfSelectedItem]
        settings.playerChosen = true
        try? store?.save(settings)
        return true
    }
}

/// Rows in the sidebar's Transfers section: "Missing files" (torrents whose data is gone) and, while Play waits
/// for a download, "Waiting to play". Each shows only when it has something.
struct MissingDataSidebarRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let media = model.features.media
        Group {
            if !media.missing.isEmpty {
                Label("Missing files", systemImage: "questionmark.folder")
                    .badge(media.missing.count)
                    .tag(SidebarItem.feature(MediaTools.missingFilter))
                    .help("Torrents whose data isn't where Riptide expects it")
                    .contextMenu {
                        Button("Locate Missing Files…") { media.locate(media.missing, model: model) }
                    }
            }
            if !media.pendingPlays.isEmpty {
                Label("Waiting to play", systemImage: "play.circle")
                    .badge(Text(badge(media.pendingPlays)))
                    .tag(SidebarItem.feature(MediaTools.playingFilter))
                    .help("Downloading the start of the file in order; it opens when enough is there")
                    .contextMenu {
                        Button("Stop Waiting") { media.cancelPlays(model: model) }
                    }
            }
        }
    }

    private func badge(_ plays: [String: MediaTools.PendingPlay]) -> String {
        plays.count == 1 ? "\(plays.values.first?.percent ?? 0)%" : "\(plays.count)"
    }
}
