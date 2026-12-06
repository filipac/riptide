import Foundation
import SwiftUI
import TorrentKit

/// RSS feeds and auto-download rules (qBittorrent-style). State lives in rss.json; feeds refresh from
/// `tick`, matching items are added through `AppModel.addTorrent`. Feed and download URLs carry
/// private-tracker passkeys, so everything logged or shown goes through `SecretMasker`.
@MainActor
@Observable
final class RSSManager: AppFeature {
    private(set) var feeds: [RSSFeed] = []
    private(set) var rules: [RSSRule] = [] { didSet { matchers = rules.filter(\.enabled).map(RSSRuleMatcher.init) } }
    var settings = RSSSettings() {
        didSet {
            guard settings != oldValue else { return }
            scheduleSave()
            if settings.autoDownload && !oldValue.autoDownload { scheduleProcessing() }
        }
    }
    /// Oldest first.
    private(set) var downloads: [RSSDownloadRecord] = []
    private(set) var refreshing: Set<UUID> = []
    /// Item keys (`key(feedID, item)`) whose .torrent is being fetched.
    private(set) var inFlight: Set<String> = []
    /// Ids (info-hashes) of the torrents in the list, to show feed items that are already there.
    private(set) var torrentIDs: Set<String> = []
    /// Item key → its download record, and the info-hashes added from feeds (indexes over `downloads`).
    private var downloadedItems: [String: RSSDownloadRecord] = [:]
    private var downloadedHashes = Set<String>()

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var store: JSONStore<RSSState>?
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var matchers: [RSSRuleMatcher] = []
    /// Failed auto-downloads: retried after a pause, given up on after a few tries (in memory only).
    @ObservationIgnored private var failures: [String: (count: Int, last: Date)] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var processTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var pendingNotices: [(title: String, rule: String?)] = []
    @ObservationIgnored private let http = URLSession(configuration: .ephemeral)

    static let failureNoticeThreshold = 3
    static let maxTorrentBytes = 20 << 20

    // MARK: Lifecycle

    func start(model: AppModel) {
        self.model = model
        let store = JSONStore<RSSState>(url: model.stateDirectory.appendingPathComponent("rss.json"))
        self.store = store
        let loadedState = store.load()
        if loadedState == nil, FileManager.default.fileExists(atPath: store.url.path) {
            // Don't let the next save overwrite feeds we failed to read.
            let backup = store.url.appendingPathExtension("unreadable")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: store.url, to: backup)
            model.log("RSS: couldn't read rss.json; kept a copy as rss.json.unreadable")
        }
        let state = loadedState ?? RSSState()
        feeds = state.feeds
        rules = state.rules
        settings = state.settings
        downloads = state.downloads
        rebuildDownloadIndex()
        loaded = true
        scheduleProcessing()
    }

    func tick(model: AppModel) {
        guard loaded else { return }
        // Only assign on change: views reading this shouldn't redraw with every 1 s status poll.
        if model.torrents.count != torrentIDs.count || !model.torrents.allSatisfy({ torrentIDs.contains($0.id) }) {
            torrentIDs = Set(model.torrents.map(\.id))
        }
        let now = Date()
        for feed in feeds where feed.enabled && !refreshing.contains(feed.id) {
            let minutes = max(feed.refreshMinutes ?? settings.refreshMinutes, RSSSettings.minimumRefreshMinutes)
            if now.timeIntervalSince(feed.lastAttempt ?? .distantPast) >= Double(minutes * 60) { refresh(feed.id) }
        }
    }

    func stop(model: AppModel) {
        saveTask?.cancel()
        save()
    }

    // MARK: Feeds

    func feed(_ id: UUID) -> RSSFeed? { feeds.first { $0.id == id } }

    var totalUnread: Int { feeds.reduce(0) { $0 + $1.unreadCount } }

    @discardableResult
    func addFeed(url: String, name: String, refreshMinutes: Int?, enabled: Bool = true) throws -> UUID {
        let url = try Self.validatedURL(url)
        let feed = RSSFeed(url: url, name: name.trimmingCharacters(in: .whitespaces), refreshMinutes: refreshMinutes,
                           enabled: enabled)
        feeds.append(feed)
        model?.log("RSS: added feed \(feed.displayName) (\(SecretMasker.mask(url)))")
        scheduleSave()
        // Load the items once even when automatic refresh is off, so the feed isn't empty.
        refresh(feed.id)
        return feed.id
    }

    /// Edits a feed's settings; a nil `url` keeps the current one.
    func updateFeed(_ id: UUID, url: String?, name: String, refreshMinutes: Int?, enabled: Bool) throws {
        guard let i = feeds.firstIndex(where: { $0.id == id }) else { return }
        var urlChanged = false
        if let url, !url.trimmingCharacters(in: .whitespaces).isEmpty {
            let valid = try Self.validatedURL(url)
            urlChanged = valid != feeds[i].url
            feeds[i].url = valid
        }
        feeds[i].name = name.trimmingCharacters(in: .whitespaces)
        feeds[i].refreshMinutes = refreshMinutes
        feeds[i].enabled = enabled
        if urlChanged {
            feeds[i].consecutiveFailures = 0
            feeds[i].lastError = nil
        }
        scheduleSave()
        if enabled && (urlChanged || feeds[i].lastRefresh == nil) { refresh(id) }
    }

    func removeFeed(_ id: UUID) {
        guard let feed = feed(id) else { return }
        feeds.removeAll { $0.id == id }
        // A rule watching only this feed would otherwise fall back to "all feeds".
        for i in rules.indices where rules[i].feedIDs.contains(id) {
            rules[i].feedIDs.removeAll { $0 == id }
            if rules[i].feedIDs.isEmpty { rules[i].enabled = false }
        }
        model?.log("RSS: removed feed \(feed.displayName)")
        scheduleSave()
    }

    func refreshAll() { feeds.filter(\.enabled).forEach { refresh($0.id) } }

    func refresh(_ id: UUID) {
        guard let model, let i = feeds.firstIndex(where: { $0.id == id }), !refreshing.contains(id) else { return }
        refreshing.insert(id)
        feeds[i].lastAttempt = Date()
        let urlString = feeds[i].url
        let userAgent = model.settings.identity.userAgent
        Task {
            let result: Result<RSSParser.Feed, Error>
            do {
                let data = try await self.fetch(urlString, userAgent: userAgent,
                                                accept: "application/rss+xml, application/atom+xml, application/xml;q=0.9, */*;q=0.8")
                let now = Date()
                result = .success(try await Task.detached { try RSSParser.parse(data, now: now) }.value)
            } catch {
                result = .failure(error)
            }
            self.finishRefresh(id, result)
        }
    }

    private func finishRefresh(_ id: UUID, _ result: Result<RSSParser.Feed, Error>) {
        refreshing.remove(id)
        guard let i = feeds.firstIndex(where: { $0.id == id }) else { return }
        switch result {
        case .success(let parsed):
            let recovered = feeds[i].consecutiveFailures >= Self.failureNoticeThreshold
            if let title = parsed.title, !title.isEmpty { feeds[i].title = title }
            let new = feeds[i].merge(parsed.items, limit: settings.maxItemsPerFeed)
            feeds[i].lastRefresh = Date()
            feeds[i].lastError = nil
            feeds[i].consecutiveFailures = 0
            if !new.isEmpty || recovered {
                model?.log("RSS: \(feeds[i].displayName): \(new.count) new item\(new.count == 1 ? "" : "s")\(recovered ? " (feed works again)" : "")")
            }
            scheduleSave()
            if !new.isEmpty { scheduleProcessing() }
        case .failure(let error):
            let message = Self.describe(error)
            feeds[i].lastError = message
            feeds[i].consecutiveFailures += 1
            let name = feeds[i].displayName
            model?.log("RSS: couldn't refresh \(name): \(message)")
            if feeds[i].consecutiveFailures == Self.failureNoticeThreshold {
                model?.features.notifications.post("RSS feed failing",
                                                   "\(name) failed \(Self.failureNoticeThreshold) times in a row: \(message)")
            }
            scheduleSave()
        }
    }

    // MARK: Items

    static func key(_ feedID: UUID, _ itemID: String) -> String { feedID.uuidString + "/" + itemID }

    func setRead(_ keys: Set<String>, _ read: Bool) {
        var changed = false
        for f in feeds.indices {
            let prefix = feeds[f].id.uuidString + "/"
            guard keys.contains(where: { $0.hasPrefix(prefix) }) else { continue }
            for i in feeds[f].items.indices where feeds[f].items[i].read != read
                && keys.contains(prefix + feeds[f].items[i].id) {
                feeds[f].items[i].read = read
                changed = true
            }
        }
        if changed { scheduleSave() }
    }

    /// nil = every feed.
    func markAllRead(_ feedID: UUID?) {
        for f in feeds.indices where feedID == nil || feeds[f].id == feedID {
            for i in feeds[f].items.indices { feeds[f].items[i].read = true }
        }
        scheduleSave()
    }

    enum ItemState: Equatable {
        case new, read, downloading
        case downloaded(rule: String?)
        case matched(rule: String)

        var label: String {
            switch self {
            case .new: "New"
            case .read: ""
            case .downloading: "Downloading…"
            case .downloaded(let rule): rule.map { "Downloaded · \($0)" } ?? "Downloaded"
            case .matched(let rule): "Matches \(rule)"
            }
        }
    }

    func state(of item: RSSItem, feedID: UUID) -> ItemState {
        let key = Self.key(feedID, item.id)
        if inFlight.contains(key) { return .downloading }
        if isDownloaded(feedID, item) {
            let ruleID = downloadedItems[key]?.ruleID
            return .downloaded(rule: ruleID.flatMap { id in rules.first { $0.id == id }?.name })
        }
        _ = rules.count  // observe rule edits (the compiled matchers aren't observed)
        if let m = matchers.first(where: { $0.rule.applies(to: feedID) && $0.matchesFilters(item.title) }) {
            return .matched(rule: m.rule.name.isEmpty ? "Untitled rule" : m.rule.name)
        }
        return item.read ? .read : .new
    }

    /// Added before (by Riptide's RSS history, or a torrent with the item's info-hash is in the list).
    func isDownloaded(_ feedID: UUID, _ item: RSSItem) -> Bool {
        if downloadedItems[Self.key(feedID, item.id)] != nil { return true }
        guard let hash = item.infoHash else { return false }
        return downloadedHashes.contains(hash) || torrentIDs.contains(hash)
    }

    // MARK: Rules

    /// New rules are enabled but download nothing until "Must contain" is filled in (empty matches nothing).
    func addRule() -> UUID {
        let rule = RSSRule(name: "New Rule")
        rules.append(rule)
        scheduleSave()
        return rule.id
    }

    func updateRule(_ rule: RSSRule) {
        guard let i = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[i] = rule
        scheduleSave()
        scheduleProcessing()
    }

    func setRuleEnabled(_ id: UUID, _ enabled: Bool) {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[i].enabled = enabled
        scheduleSave()
        if enabled { scheduleProcessing() }
    }

    func removeRule(_ id: UUID) {
        rules.removeAll { $0.id == id }
        scheduleSave()
    }

    func moveRules(from source: IndexSet, to destination: Int) {
        rules.move(fromOffsets: source, toOffset: destination)
        scheduleSave()
    }

    /// The smart filter's memory of a rule; afterwards its episodes can be downloaded again.
    func forgetEpisodes(of id: UUID) {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[i].downloadedEpisodes = []
        scheduleSave()
    }

    func preview(_ rule: RSSRule) -> [RSSAutoDownloader.Candidate] {
        RSSAutoDownloader.preview(rule, feeds: feeds, isDownloaded: isDownloaded)
    }

    func clearDownloadHistory() {
        downloads = []
        rebuildDownloadIndex()
        model?.log("RSS: download history cleared")
        scheduleSave()
    }

    // MARK: Downloading

    /// Coalesces triggers (refreshes, rule edits) into one pass over all items.
    private func scheduleProcessing() {
        processTask?.cancel()
        processTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.processAutoDownload()
        }
    }

    private func processAutoDownload() {
        guard loaded, settings.autoDownload, model?.session != nil, !matchers.isEmpty else { return }
        var updated = rules
        let now = Date()
        let decisions = RSSAutoDownloader.run(feeds: feeds.filter(\.enabled), rules: &updated, now: now) { feedID, item in
            let key = Self.key(feedID, item.id)
            if inFlight.contains(key) || isDownloaded(feedID, item) { return true }
            // Back off after a failure (15 min), give up after 5 tries.
            if let f = failures[key], f.count >= 5 || now.timeIntervalSince(f.last) < 900 { return true }
            return false
        }
        guard !decisions.isEmpty else { return }
        rules = updated
        scheduleSave()
        for d in decisions {
            guard let rule = rules.first(where: { $0.id == d.ruleID }) else { continue }
            let group = rule.groupID.flatMap { id in model?.library.group(id)?.id }
            Task {
                do {
                    try await self.download(d.item, feedID: d.feedID, ruleID: rule.id, group: group, savePath: rule.savePath,
                                            start: rule.addPaused ? false : nil)
                    self.failures[Self.key(d.feedID, d.item.id)] = nil
                    self.notice(d.item.title, rule: rule.name)
                } catch {
                    self.autoDownloadFailed(d, rule: rule, error: error)
                }
            }
        }
    }

    private func autoDownloadFailed(_ d: RSSAutoDownloader.Decision, rule: RSSRule, error: Error) {
        let key = Self.key(d.feedID, d.item.id)
        let count = (failures[key]?.count ?? 0) + 1
        failures[key] = (count, Date())
        // Let the episode be picked again (this release on a retry, or another one).
        if let i = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[i].downloadedEpisodes.removeAll { d.episodeKeys.contains($0) }
            scheduleSave()
        }
        let message = Self.describe(error)
        model?.log("RSS: couldn't download \(d.item.title) (rule \(rule.name)): \(message)")
        if count == 1 || count == 5 {
            model?.features.notifications.post("RSS download failed",
                                               "\(d.item.title): \(message)\(count == 5 ? " — giving up" : "")")
        }
    }

    /// Adds an item (Download button or a rule). Magnets are added directly; .torrent URLs are fetched with the
    /// client's User-Agent into a temporary file first.
    @discardableResult
    func download(_ item: RSSItem, feedID: UUID, ruleID: UUID? = nil, group: UUID?, savePath: String? = nil,
                  start: Bool?) async throws -> TorrentSession.AddResult {
        guard let model else { throw EngineError.message("The torrent engine isn't running.") }
        guard let source = item.downloadSource else { throw EngineError.message("The item has no download link.") }
        let key = Self.key(feedID, item.id)
        guard !inFlight.contains(key) else { throw EngineError.message("Already downloading.") }
        inFlight.insert(key)
        defer { inFlight.remove(key) }
        let result: TorrentSession.AddResult
        switch source {
        case .magnet(let link):
            result = try model.addTorrent(.magnet(link), group: group, savePath: savePath, start: start)
        case .torrentURL(let url):
            let data = try await fetch(url, userAgent: model.settings.identity.userAgent,
                                       accept: "application/x-bittorrent, */*;q=0.8")
            // Trackers answer bad passkeys or rate limits with an HTML page and status 200.
            guard data.first == UInt8(ascii: "d") else {
                throw EngineError.message("The server didn't return a .torrent file.")
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Riptide-RSS", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(UUID().uuidString + ".torrent")
            try data.write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            result = try model.addTorrent(.torrentFile(file), group: group, savePath: savePath, start: start)
        }
        record(item, feedID: feedID, infoHash: result.id, ruleID: ruleID)
        model.log("RSS: \(result.duplicate ? "already in the list" : "added") \(item.title)"
                  + (ruleID.flatMap { id in rules.first { $0.id == id } }.map { " (rule \($0.name))" } ?? ""))
        return result
    }

    private func record(_ item: RSSItem, feedID: UUID, infoHash: String?, ruleID: UUID?) {
        downloads.append(RSSDownloadRecord(feedID: feedID, itemID: item.id, title: item.title,
                                           infoHash: infoHash?.lowercased() ?? item.infoHash, ruleID: ruleID))
        if downloads.count > RSSState.maxDownloadRecords { downloads.removeFirst(downloads.count - RSSState.maxDownloadRecords) }
        if let r = downloads.last {
            downloadedItems[Self.key(feedID, item.id)] = r
            if let h = r.infoHash { downloadedHashes.insert(h) }
        }
        if let f = feeds.firstIndex(where: { $0.id == feedID }), let i = feeds[f].items.firstIndex(where: { $0.id == item.id }) {
            feeds[f].items[i].read = true
            if feeds[f].items[i].infoHash == nil { feeds[f].items[i].infoHash = downloads.last?.infoHash }
        }
        scheduleSave()
    }

    private func rebuildDownloadIndex() {
        downloadedItems = Dictionary(downloads.map { (Self.key($0.feedID, $0.itemID), $0) }, uniquingKeysWith: { _, new in new })
        downloadedHashes = Set(downloads.compactMap(\.infoHash))
    }

    /// Batches auto-download notifications (a new rule can match several items at once).
    private func notice(_ title: String, rule: String) {
        pendingNotices.append((title, rule))
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            let n = self.pendingNotices
            self.pendingNotices = []
            if n.count == 1, let one = n.first {
                self.model?.features.notifications.post("Downloading from RSS", "\(one.title)\(one.rule.map { " — \($0)" } ?? "")")
            } else if n.count > 1 {
                let names = n.prefix(3).map(\.title).joined(separator: "\n") + (n.count > 3 ? "\n…" : "")
                self.model?.features.notifications.post("Downloading \(n.count) items from RSS", names)
            }
        }
    }

    // MARK: Networking

    private func fetch(_ urlString: String, userAgent: String, accept: String) async throws -> Data {
        guard let url = URL(string: urlString) else { throw EngineError.message("Invalid URL") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let (data, response) = try await http.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw EngineError.message("HTTP \(http.statusCode) (\(HTTPURLResponse.localizedString(forStatusCode: http.statusCode)))")
        }
        guard data.count <= Self.maxTorrentBytes else { throw EngineError.message("The response is too large.") }
        return data
    }

    static func validatedURL(_ raw: String) throws -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("feed://") { s = "https://" + s.dropFirst(7) }
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            throw EngineError.message("Enter an http:// or https:// feed address.")
        }
        return s
    }

    /// Error text safe to show and log: URLs inside it are masked.
    static func describe(_ error: Error) -> String {
        SecretMasker.maskURLs(in: error.localizedDescription)
    }

    // MARK: Persistence

    private func scheduleSave() {
        guard loaded else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    private func save() {
        guard loaded, let store else { return }
        var state = RSSState()
        state.feeds = feeds
        state.rules = rules
        state.settings = settings
        state.downloads = downloads
        do { try store.save(state) } catch { model?.log("RSS: couldn't save rss.json: \(error.localizedDescription)") }
    }
}
