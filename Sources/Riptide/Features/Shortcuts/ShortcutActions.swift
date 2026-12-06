import AppKit
import Foundation
import TorrentKit

/// The actions behind riptide:// commands and the Shortcuts (App Intents) actions, so both behave the same.
/// Everything logs what it did to the event log / riptide.log.
@MainActor
enum ShortcutActions {
    /// Prefix for log lines.
    enum Origin: String {
        case url = "URL command"
        case shortcuts = "Shortcuts"
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    struct Added {
        let id: String
        let name: String
        let duplicate: Bool
    }

    // MARK: Pause / resume

    /// Returns how many torrents were paused.
    @discardableResult
    static func pauseAll(group: String?, model: AppModel, via origin: Origin) async throws -> Int {
        await waitForTorrentList(model)
        let ids = try torrentIDs(inGroup: group, model: model)
        model.pause(ids)
        model.log("\(origin.rawValue): paused \(ids.count) torrent\(ids.count == 1 ? "" : "s")\(groupSuffix(group))")
        return ids.count
    }

    /// Starts every torrent (like Transfers ▸ Start All), or only one group's. Returns how many.
    @discardableResult
    static func resumeAll(group: String?, model: AppModel, via origin: Origin) async throws -> Int {
        await waitForTorrentList(model)
        let ids = try torrentIDs(inGroup: group, model: model)
        model.start(ids)
        model.log("\(origin.rawValue): started \(ids.count) torrent\(ids.count == 1 ? "" : "s")\(groupSuffix(group))")
        return ids.count
    }

    @discardableResult
    static func pause(ids: [String], model: AppModel, via origin: Origin) async throws -> Int {
        await waitForTorrentList(model)
        let found = try existing(ids, model: model)
        model.pause(found)
        model.log("\(origin.rawValue): paused \(names(found, model: model))")
        return found.count
    }

    @discardableResult
    static func resume(ids: [String], force: Bool, model: AppModel, via origin: Origin) async throws -> Int {
        await waitForTorrentList(model)
        let found = try existing(ids, model: model)
        model.start(found, force: force)
        model.log("\(origin.rawValue): \(force ? "force-started" : "started") \(names(found, model: model))")
        return found.count
    }

    // MARK: Preferences

    /// Turtle mode (alternative speed limits). Returns the new state.
    @discardableResult
    static func setSpeedLimit(_ action: SwitchAction, model: AppModel, via origin: Origin) -> Bool {
        let on = action.resolve(current: model.settings.altSpeedEnabled)
        if model.settings.altSpeedEnabled != on { model.settings.altSpeedEnabled = on }
        model.log("\(origin.rawValue): speed limit (turtle mode) \(on ? "on" : "off")")
        return on
    }

    @discardableResult
    static func setPrioritizeDownloads(_ action: SwitchAction, model: AppModel, via origin: Origin) -> Bool {
        let on = action.resolve(current: model.settings.prioritizeDownloads)
        if model.settings.prioritizeDownloads != on { model.settings.prioritizeDownloads = on }
        model.log("\(origin.rawValue): prioritize downloads \(on ? "on" : "off")")
        return on
    }

    // MARK: Adding

    /// Adds a magnet, a remote .torrent (downloaded to a temporary file first) or a local .torrent.
    static func add(_ command: AddTorrentCommand, model: AppModel, via origin: Origin) async throws -> Added {
        let source: TorrentSession.AddRequest.Source
        var name: String
        var temporary: URL?
        switch command.source {
        case .magnet(let link):
            source = .magnet(link)
            name = model.magnetEntry(link).name
        case .localTorrent(let url):
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw Failure("Can't read \(url.path)") }
            source = .torrentFile(url)
            name = (try? TorrentSession.readTorrentInfo(url).name) ?? url.lastPathComponent
        case .remoteTorrent(let url):
            let file = try await download(url)
            temporary = file
            source = .torrentFile(file)
            name = (try? TorrentSession.readTorrentInfo(file).name) ?? url.lastPathComponent
        }
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }

        // A missing group is created only once the torrent was added, so a failed add leaves no empty group.
        let existingGroup = command.group.flatMap { group(named: $0, model: model) }
        let result: TorrentSession.AddResult
        do {
            result = try model.addTorrent(source, group: existingGroup?.id, start: command.paused.map { !$0 })
        } catch {
            throw Failure("Couldn't add \(name): \(error.localizedDescription)")
        }
        if let groupName = command.group, existingGroup == nil, !result.duplicate {
            model.assign([result.id], to: model.library.ensureGroup(named: groupName))
        }
        let status = model.status(result.id)
        if let status, status.hasMetadata { name = status.name }
        if result.duplicate {
            model.log("\(origin.rawValue): already added \(name)")
        } else {
            let state = command.paused.map { $0 ? "paused" : "started" } ?? (model.settings.startWhenAdded ? "started" : "paused")
            model.log("\(origin.rawValue): added \(name)\(groupSuffix(command.group)), \(state)")
        }
        return Added(id: result.id, name: name, duplicate: result.duplicate)
    }

    static let maxTorrentFileSize = 20 * 1024 * 1024

    /// Downloads a .torrent to a temporary file. Checks the HTTP status, size and that the body is bencoded.
    private static func download(_ url: URL) async throws -> URL {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/x-bittorrent, */*;q=0.5", forHTTPHeaderField: "Accept")
        let (downloaded, response): (URL, URLResponse)
        do {
            (downloaded, response) = try await URLSession.shared.download(for: request)
        } catch {
            throw Failure("Couldn't download \(url.host ?? url.absoluteString): \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: downloaded) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure("\(url.host ?? "The server") answered HTTP \(http.statusCode)")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: downloaded.path)[.size] as? Int) ?? 0
        guard size > 0, size <= maxTorrentFileSize else {
            throw Failure(size == 0 ? "The download was empty" : "The download is too large for a .torrent file")
        }
        let handle = try FileHandle(forReadingFrom: downloaded)
        let first = try handle.read(upToCount: 1)
        try? handle.close()
        guard first == Data("d".utf8) else {
            throw Failure("\(url.host ?? "The server") didn't return a .torrent file (got \(response.mimeType ?? "unknown content"))")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("RiptideDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(UUID().uuidString + ".torrent")
        try FileManager.default.moveItem(at: downloaded, to: file)
        return file
    }

    // MARK: Windows and info

    static func openMainWindow(model: AppModel, via origin: Origin) {
        DockVisibility.showApp()
        if let open = model.openMainWindowAction {
            open()
        } else {
            // The opener comes from the menu bar item; without it, bring back an existing main window.
            NSApp.windows.first { $0.title == "Riptide" && $0.styleMask.contains(.titled) }?.makeKeyAndOrderFront(nil)
        }
        model.log("\(origin.rawValue): opened the main window")
    }

    static func openStats(model: AppModel, via origin: Origin) {
        DockVisibility.showApp()
        // The Statistics opener comes from the main window; open that first if it never appeared.
        if let open = model.openStatsAction { open() } else { model.openMainWindowAction?() }
        model.log("\(origin.rawValue): opened Statistics")
    }

    static func speeds(model: AppModel) async -> TransferSpeeds {
        await waitForTorrentList(model)
        return TransferSpeeds(download: model.totalDownloadRate, upload: model.totalUploadRate,
                              active: model.transferring.count, total: model.torrents.count)
    }

    // MARK: Helpers

    /// When the command itself launched Riptide, `model.torrents` stays empty until the first poll (~1 s);
    /// wait for it (at most 5 s after launch) so "pause all" doesn't act on an empty list.
    private static func waitForTorrentList(_ model: AppModel) async {
        while model.torrents.isEmpty, model.session != nil, Date().timeIntervalSince(model.sessionStart) < 5 {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Case-insensitive, like `LibraryState.ensureGroup`.
    private static func group(named name: String, model: AppModel) -> TorrentGroup? {
        model.library.groups.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private static func torrentIDs(inGroup name: String?, model: AppModel) throws -> Set<String> {
        guard let name else { return Set(model.torrents.map(\.id)) }
        guard let g = group(named: name, model: model) else { throw Failure("No group named \"\(name)\"") }
        return Set(model.torrents.filter { model.library.groupID(of: $0.id) == g.id }.map(\.id))
    }

    private static func existing(_ ids: [String], model: AppModel) throws -> Set<String> {
        let known = Set(model.torrents.map(\.id))
        let found = ids.filter { known.contains($0) }
        guard !found.isEmpty else { throw Failure("No torrent with hash \(ids.joined(separator: ", "))") }
        let missing = ids.filter { !known.contains($0) }
        if !missing.isEmpty { model.log("Unknown torrent hash\(missing.count == 1 ? "" : "es"): \(missing.joined(separator: ", "))") }
        return Set(found)
    }

    private static func names(_ ids: Set<String>, model: AppModel) -> String {
        let names = ids.sorted().map { id in model.status(id)?.name ?? String(id.prefix(8)) }
        return names.count <= 3 ? names.joined(separator: ", ") : "\(names.count) torrents"
    }

    private static func groupSuffix(_ group: String?) -> String { group.map { " in group \"\($0)\"" } ?? "" }
}
