import Foundation
import TorrentKit

/// The Web API's view of the app: reads and changes AppModel on the main actor.
/// Engine detail calls (files, trackers) run off the main actor; libtorrent's API is thread-safe.
@MainActor
final class AppWebAPIBackend: WebAPIBackend {
    private weak var server: WebAPIServer?

    init(server: WebAPIServer) { self.server = server }

    private var model: AppModel? { server?.model }

    func state() async -> WebAPIState {
        guard let server, let model else { return WebAPIState() }
        let groups = Dictionary(model.library.groups.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let torrents = model.torrents.map { t in
            let meta = model.library.torrents[t.id]
            let limits = server.speedLimits[t.id]
            return WebAPITorrent(status: t, category: meta?.groupID.flatMap { groups[$0]?.name } ?? "",
                                 ratioLimit: Self.ratioLimit(meta), inactiveSeedingTimeLimit: Self.idleLimit(meta),
                                 downloadLimit: limits?.download ?? 0, uploadLimit: limits?.upload ?? 0,
                                 lastActivity: server.lastActivity[t.id])
        }
        return WebAPIState(
            torrents: torrents,
            categories: model.library.groups.map { WebAPICategory(name: $0.name, savePath: $0.savePath ?? "") },
            settings: model.settings, counters: model.sessionCounters,
            allTimeDownloaded: model.allTime.downloaded, allTimeUploaded: model.allTime.uploaded,
            freeSpace: server.freeSpace,
            connectionStatus: model.session == nil ? "disconnected" : model.listenFailures.isEmpty ? "connected" : "firewalled",
            externalIPv4: model.externalIPv4 ?? "", libtorrentVersion: TorrentSession.libtorrentVersion)
    }

    func files(_ id: String) async -> [TorrentFile]? {
        guard let model, let session = model.session, model.status(id) != nil else { return nil }
        return await Task.detached { session.files(id) }.value
    }

    func trackers(_ id: String) async -> [TrackerInfo]? {
        guard let model, let session = model.session, model.status(id) != nil else { return nil }
        return await Task.detached { session.trackers(id) }.value
    }

    func add(_ request: WebAPIAddRequest) async -> WebAPIAddResult {
        guard let model else { return WebAPIAddResult(failures: ["The torrent engine isn't running."]) }
        // qBittorrent creates unknown categories on add; Riptide groups match names case-insensitively.
        let group = request.category.map { model.library.ensureGroup(named: $0) }
        var result = WebAPIAddResult()
        for source in request.sources {
            let label: String
            do {
                let added: TorrentSession.AddResult
                switch source {
                case .magnet(let link):
                    label = model.magnetEntry(link).name
                    added = try model.addTorrent(.magnet(link), group: group, savePath: request.savePath, start: request.start)
                case .torrentFile(let data, let name):
                    label = name
                    // libtorrent reads the file during add, so a temporary copy is enough.
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("riptide-webapi-\(UUID().uuidString).torrent")
                    try data.write(to: url)
                    defer { try? FileManager.default.removeItem(at: url) }
                    added = try model.addTorrent(.torrentFile(url), group: group, savePath: request.savePath, start: request.start)
                }
                result.added.append(added.id)
                if added.duplicate {
                    model.log("Web API: already added \(label)")
                    continue
                }
                if request.ratioLimit != nil || request.inactiveSeedingTimeLimit != nil {
                    Self.applyShareLimits([added.id], ratio: request.ratioLimit, inactive: request.inactiveSeedingTimeLimit, model: model)
                }
                if request.downloadLimit != nil || request.uploadLimit != nil {
                    model.setSpeedLimits([added.id], download: request.downloadLimit, upload: request.uploadLimit)
                }
                if request.sequential { model.setSequential([added.id], true) }
                if request.addToTopOfQueue { model.moveInQueue([added.id], .top) }
                model.log("Web API added \(label)" + (request.category.map { " to \($0)" } ?? ""))
            } catch {
                result.failures.append(error.localizedDescription)
                model.log("Web API couldn't add a torrent: \(error.localizedDescription)")
            }
        }
        return result
    }

    func perform(_ command: WebAPICommand) async throws {
        guard let model else { throw WebAPIError.conflict("The torrent engine isn't running.") }
        switch command {
        case .start(let ids): model.start(Set(ids))
        case .stop(let ids): model.pause(Set(ids))
        case .setForceStart(let ids, let on): model.start(Set(ids), force: on)
        case .delete(let ids, let deleteFiles): model.remove(Set(ids), deleteData: deleteFiles)
        case .recheck(let ids): model.recheck(Set(ids))
        case .reannounce(let ids): model.reannounce(Set(ids))
        case .queue(let ids, let move):
            // Keep the selection's relative order: top and down go back to front, bottom and up front to back.
            let position = Dictionary(model.torrents.map { ($0.id, $0.queuePosition) }, uniquingKeysWith: { a, _ in a })
            let ordered = ids.sorted { (position[$0] ?? .max) < (position[$1] ?? .max) }
            let sequence = move == .top || move == .down ? ordered.reversed() : ordered
            for id in sequence { model.moveInQueue([id], move) }
        case .setCategory(let ids, let name):
            model.assign(Set(ids), to: name.isEmpty ? nil : group(named: name, in: model)?.id)
        case .createCategory(let name, let savePath):
            model.library.ensureGroup(named: name, savePath: savePath.isEmpty ? nil : savePath)
        case .editCategory(let name, let savePath):
            if let i = model.library.groups.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                model.library.groups[i].savePath = savePath.isEmpty ? nil : savePath
            }
        case .removeCategories(let names):
            for name in names { if let g = group(named: name, in: model) { model.library.deleteGroup(g.id) } }
        case .setLocation(let ids, let path):
            do {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            } catch {
                throw WebAPIError.conflict("Cannot make save path")
            }
            guard FileManager.default.isWritableFile(atPath: path) else { throw WebAPIError.forbidden("Cannot write to directory") }
            model.setLocation(Set(ids), to: URL(fileURLWithPath: path, isDirectory: true))
        case .setShareLimits(let ids, let ratio, let inactive):
            Self.applyShareLimits(ids, ratio: ratio, inactive: inactive, model: model)
        case .setFilePriority(let id, let files, let priority):
            for file in files { model.setFilePriority(id, file: file, priority: priority) }
        case .setSpeedLimits(let ids, let download, let upload):
            model.setSpeedLimits(Set(ids), download: download, upload: upload)
        case .updateSettings(let update):
            var s = model.settings
            update.apply(to: &s)
            model.settings = s
        }
    }

    func log(_ message: String) async { model?.log(message) }

    // MARK: Mapping

    private func group(named name: String, in model: AppModel) -> TorrentGroup? {
        model.library.groups.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    static func ratioLimit(_ meta: TorrentMeta?) -> Double {
        switch meta?.ratioMode ?? .global {
        case .global: -2
        case .unlimited: -1
        case .custom: meta?.ratioLimit ?? 2
        }
    }

    static func idleLimit(_ meta: TorrentMeta?) -> Int {
        switch meta?.idleMode ?? .global {
        case .global: -2
        case .unlimited: -1
        case .custom: meta?.idleMinutes ?? 30
        }
    }

    /// qBittorrent: -2 = global limit, -1 = no limit, otherwise the value. Riptide's idle limit is
    /// qBittorrent's "inactive seeding time" (minutes without upload).
    static func applyShareLimits(_ ids: [String], ratio: Double?, inactive: Int?, model: AppModel) {
        guard ratio != nil || inactive != nil else { return }
        var library = model.library
        for id in ids {
            var meta = library.torrents[id] ?? TorrentMeta()
            if let ratio {
                switch ratio {
                case ..<(-1.5): meta.ratioMode = .global
                case ..<0: meta.ratioMode = .unlimited
                default:
                    meta.ratioMode = .custom
                    meta.ratioLimit = ratio
                }
            }
            if let inactive {
                switch inactive {
                case ..<(-1): meta.idleMode = .global
                case ..<0: meta.idleMode = .unlimited
                default:
                    meta.idleMode = .custom
                    meta.idleMinutes = max(1, inactive)
                }
            }
            library.torrents[id] = meta
        }
        model.library = library
    }
}
