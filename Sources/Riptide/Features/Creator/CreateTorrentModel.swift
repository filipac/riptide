import AppKit
import SwiftUI
import TorrentKit

/// State of the Create Torrent window: the form, the background job and its result.
@MainActor
@Observable
final class CreateTorrentModel {
    enum Phase: Equatable {
        case editing
        case creating(done: Int, total: Int)
        case created(CreatedTorrent)
        case failed(String)
    }

    struct CreatedTorrent: Equatable {
        let id: String
        let file: URL
        let name: String
        /// The folder holding the content: the save path when seeding it.
        let contentFolder: URL
        var added = false
    }

    /// A tracker list used by torrents in the library ("Use Trackers From").
    struct TrackerSet: Identifiable, Hashable {
        var id: String { text }
        let label: String
        let text: String
    }

    // Content
    private(set) var source: SourceSummary?
    private(set) var scanningURL: URL?
    private(set) var scanError: String?
    private(set) var output: URL?

    // Fields
    var trackersText = ""
    var webSeedsText = ""
    var comment = ""
    var sourceTag = ""
    var isPrivate = false
    var rememberTrackers = true
    /// 0 = automatic.
    var pieceSize = 0
    var format: TorrentFormat = .hybrid
    var seedGroup: UUID?

    private(set) var phase: Phase = .editing
    private(set) var seedError: String?
    private(set) var trackerSets: [TrackerSet] = []

    @ObservationIgnored private var job: TorrentCreation?
    @ObservationIgnored private var store: JSONStore<CreatorPreferences>?
    @ObservationIgnored private var prefs = CreatorPreferences()
    @ObservationIgnored private var keychainRead = false
    /// The user named the file in the Save panel; otherwise the name follows the content.
    @ObservationIgnored private var outputPicked = false
    @ObservationIgnored private var chosenFolder: URL?

    // MARK: Derived

    var tiers: [[String]] { TrackerTiers.parse(trackersText) }
    var usesPublicTrackers: Bool { !Set(tiers.joined()).isDisjoint(with: TrackerTiers.publicTrackers) }

    /// Fills in open public trackers and clears the private flag (private torrents can't use DHT or peer
    /// exchange, which public torrents rely on as much as on trackers).
    func usePublicTrackers() {
        trackersText = TrackerTiers.publicTrackersText
        isPrivate = false
    }
    var invalidTrackers: [String] { tiers.joined().filter { !TrackerTiers.isAnnounceURL($0) } }
    var webSeeds: [String] { TrackerTiers.urls(in: webSeedsText) }
    var invalidWebSeeds: [String] { webSeeds.filter { !TrackerTiers.isWebSeedURL($0) } }
    var automaticPieceSize: Int { PieceSize.automatic(for: source?.totalSize ?? 0) }
    var effectivePieceSize: Int { pieceSize > 0 ? pieceSize : automaticPieceSize }
    var isCreating: Bool { if case .creating = phase { true } else { false } }

    func pieceCount(_ size: Int) -> Int? {
        source.map { PieceSize.pieceCount(fileSizes: $0.fileSizes, pieceSize: size, format: format) }
    }

    /// Why Create is unavailable; nil when ready.
    var blocker: String? {
        if let url = scanningURL { return "Reading “\(url.lastPathComponent)”…" }
        guard let source else { return "Choose a file or folder to share." }
        if source.totalSize == 0 { return "“\(source.name)” has no data to share." }
        if !invalidTrackers.isEmpty { return "Fix the tracker URLs first." }
        if !invalidWebSeeds.isEmpty { return "Web seeds must be http or https URLs." }
        if output == nil { return "Choose where to save the torrent file." }
        return nil
    }

    // MARK: Preferences

    func load(stateDirectory: URL) {
        guard store == nil else { return }
        let store = JSONStore<CreatorPreferences>(url: stateDirectory.appendingPathComponent("creator.json"))
        self.store = store
        prefs = store.load() ?? CreatorPreferences()
        sourceTag = prefs.sourceTag
        isPrivate = prefs.isPrivate
        format = prefs.format
        rememberTrackers = prefs.rememberTrackers
        seedGroup = prefs.seedGroup
    }

    /// The window opened: start a fresh form after a finished job, fill in the remembered trackers and
    /// collect the library's tracker lists.
    func windowAppeared(model: AppModel) {
        load(stateDirectory: model.stateDirectory)
        switch phase {
        case .created, .failed: startOver(keepContent: false)
        case .editing, .creating: break
        }
        if !keychainRead, prefs.hasSavedTrackers {
            keychainRead = true
            Task {
                let saved = await Task.detached { CreatorKeychain.load() }.value
                if let saved, trackersText.isEmpty { trackersText = saved }
            }
        }
        loadTrackerSets(model: model)
    }

    private func loadTrackerSets(model: AppModel) {
        guard let session = model.session else { return }
        let ids = model.torrents.map(\.id)
        Task {
            let sets = await Task.detached {
                TrackerTiers.commonSets(ids.map { id in
                    TrackerTiers.tiers(from: session.trackers(id).map { (url: $0.url, tier: $0.tier) })
                })
            }.value
            // Labels name hosts only: the URLs carry passkeys.
            trackerSets = sets.map { set in
                let hosts = TrackerTiers.hosts(set.tiers)
                let shown = hosts.prefix(3).joined(separator: ", ") + (hosts.count > 3 ? " +\(hosts.count - 3)" : "")
                return TrackerSet(label: "\(shown) (\(set.count) torrent\(set.count == 1 ? "" : "s"))",
                                  text: TrackerTiers.format(set.tiers))
            }
        }
    }

    private func remember() {
        let trackers = TrackerTiers.format(tiers)
        let keep = rememberTrackers && !trackers.isEmpty
        prefs.sourceTag = sourceTag.trimmingCharacters(in: .whitespacesAndNewlines)
        prefs.isPrivate = isPrivate
        prefs.format = format
        prefs.rememberTrackers = rememberTrackers
        prefs.hasSavedTrackers = keep
        save()
        Task.detached { if keep { CreatorKeychain.save(trackers) } else { CreatorKeychain.delete() } }
    }

    private func save() { try? store?.save(prefs) }

    // MARK: Content and output

    func chooseSource() {
        let panel = NSOpenPanel()
        panel.title = "Choose Content to Share"
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if let source { panel.directoryURL = source.url.deletingLastPathComponent() }
        if panel.runModal() == .OK, let url = panel.url { setSource(url) }
    }

    func setSource(_ url: URL) {
        guard !isCreating else { return }
        if phase != .editing { startOver(keepContent: true) }
        scanningURL = url
        scanError = nil
        Task {
            let result = await Task.detached { Result { try SourceSummary.scan(url) } }.value
            guard scanningURL == url else { return } // a newer choice won
            scanningURL = nil
            switch result {
            case .success(let summary):
                source = summary
                outputPicked = false
                updateOutput()
            case .failure(let error):
                scanError = "Couldn't read “\(url.lastPathComponent)”: \(error.localizedDescription)"
            }
        }
    }

    /// `<content name>.torrent` in the folder the user chose last, else next to the content (or in
    /// Downloads when that folder is read-only); numbered so an existing file is never replaced unasked.
    private func updateOutput() {
        guard let source, !outputPicked else { return }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let folder = chosenFolder ?? TorrentFileNaming.defaultFolder(for: source.url, downloads: downloads) {
            FileManager.default.isWritableFile(atPath: $0.path)
        }
        output = TorrentFileNaming.uniqueURL(for: source.name, in: folder)
    }

    func chooseOutput() {
        let panel = NSSavePanel()
        panel.title = "Save Torrent File"
        panel.allowedContentTypes = [CreatorTools.torrentType]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = output?.lastPathComponent ?? TorrentFileNaming.fileName(for: source?.name ?? "")
        panel.directoryURL = output?.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        output = url
        outputPicked = true
        chosenFolder = url.deletingLastPathComponent()
    }

    // MARK: Creating

    func create(model: AppModel) {
        guard blocker == nil, !isCreating, let source, let output else { return }
        var o = TorrentSession.CreateOptions(source: source.url, output: output)
        o.trackers = tiers
        o.webSeeds = webSeeds
        o.comment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        o.sourceTag = sourceTag.trimmingCharacters(in: .whitespacesAndNewlines)
        o.isPrivate = isPrivate
        o.pieceSize = effectivePieceSize
        o.format = format.engineFormat
        // "created by" names the same client the identity shows trackers when announcing.
        let agent = model.settings.identity.userAgent
        o.creator = agent.isEmpty ? "Riptide" : agent
        remember()

        let creation = TorrentCreation(o)
        job = creation
        seedError = nil
        phase = .creating(done: 0, total: pieceCount(o.pieceSize) ?? 0)
        let trackers = o.trackers.joined().count
        model.log("Creating \(output.lastPathComponent) (\(source.fileCount) file\(source.fileCount == 1 ? "" : "s"), "
                  + "\(PieceSize.label(o.pieceSize)) pieces, \(format.title)\(isPrivate ? ", private" : ""), "
                  + "\(trackers) tracker\(trackers == 1 ? "" : "s"))")
        Task {
            let result: Result<String, Error>
            do {
                result = .success(try await creation.run { done, total in
                    Task { @MainActor in self.progressed(creation, done, total) }
                })
            } catch {
                result = .failure(error)
            }
            finished(creation, result, source: source, model: model)
        }
    }

    private func progressed(_ creation: TorrentCreation, _ done: Int, _ total: Int) {
        guard job === creation, case .creating(let shown, _) = phase, done > shown else { return }
        phase = .creating(done: done, total: total)
    }

    private func finished(_ creation: TorrentCreation, _ result: Result<String, Error>, source: SourceSummary, model: AppModel) {
        guard job === creation else { return } // cancelled; the user moved on
        job = nil
        let file = creation.options.output
        switch result {
        case .success(let id):
            phase = .created(CreatedTorrent(id: id, file: file, name: source.name,
                                            contentFolder: source.url.deletingLastPathComponent()))
            model.log("Created \(file.path)")
        case .failure(let error) where error is CancellationError:
            phase = .editing
        case .failure(let error):
            phase = .failed(error.localizedDescription)
            model.log("Couldn't create \(file.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Stops waiting. libtorrent finishes hashing in the background; its output is discarded.
    func cancel(model: AppModel) {
        guard let job else { return }
        job.cancel()
        self.job = nil
        phase = .editing
        model.log("Cancelled creating \(job.options.output.lastPathComponent)")
    }

    // MARK: After creating

    func revealCreated() {
        guard case .created(let c) = phase else { return }
        NSWorkspace.shared.activateFileViewerSelecting([c.file])
    }

    /// Adds the new torrent with its content's folder as save path; libtorrent checks the files, then seeds.
    func startSeeding(model: AppModel) {
        guard case .created(var c) = phase, !c.added else { return }
        do {
            let r = try model.addTorrent(.torrentFile(c.file), group: seedGroup, savePath: c.contentFolder.path,
                                         start: true, select: true)
            model.log(r.duplicate ? "Already in the list: \(c.name)" : "Seeding \(c.name) from \(c.contentFolder.path)")
            c.added = true
            phase = .created(c)
            seedError = nil
            prefs.seedGroup = seedGroup
            save()
        } catch {
            seedError = "Couldn't add it: \(error.localizedDescription)"
        }
    }

    /// Back to the form. `keepContent` (Create Another) keeps the content and settings, e.g. to make a second
    /// torrent of the same files for another tracker; otherwise the content, web seeds and comment are cleared.
    func startOver(keepContent: Bool) {
        guard !isCreating else { return }
        phase = .editing
        seedError = nil
        if keepContent {
            outputPicked = false
            updateOutput()
        } else {
            source = nil
            output = nil
            scanError = nil
            webSeedsText = ""
            comment = ""
            pieceSize = 0
            outputPicked = false
        }
    }
}
