import AppKit
import SwiftUI
import TorrentKit

/// IP blocklists (URLs, local files, Transmission's), manually banned peers and the peer-country database.
/// Everything blocked goes into libtorrent's session IP filter in one `setIPFilter` call. With no lists and no
/// bans the filter is never touched, so it stays empty.
///
/// Files in the state folder: `blocklist.json` (BlocklistState) and `Blocklist/` with the last good copy of each
/// list (`<id>.list`, as downloaded, possibly compressed) and the DB-IP database (`dbip-country-lite.csv.gz`).
@MainActor
@Observable
final class Blocklist: AppFeature {
    private(set) var state = BlocklistState() { didSet { save() } }
    /// Ranges in the session filter after the last apply (nil until something was applied).
    private(set) var appliedCount: Int?
    private(set) var isApplying = false
    /// Sources being downloaded or re-read.
    private(set) var updating: Set<UUID> = []
    private(set) var countryDatabase: CountryDatabase?
    private(set) var countryBusy = false
    private(set) var transmissionBusy = false
    /// Result of the last Transmission import, shown under its button.
    var transmissionMessage: String?

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var store: JSONStore<BlocklistState>?
    @ObservationIgnored private var dataDirectory: URL?
    /// Parsed ranges per source, so a ban or toggle re-applies without re-reading every list.
    @ObservationIgnored private var parsed: [UUID: IPRangeSet] = [:]
    @ObservationIgnored private var applyGeneration = 0
    /// Peer IP → country code ("" = not covered); the Peers tab asks every second.
    @ObservationIgnored private var countryCache: [String: String] = [:]
    @ObservationIgnored private var lastAutoCheck = Date.distantPast

    // MARK: Lifecycle

    func start(model: AppModel) {
        self.model = model
        dataDirectory = model.stateDirectory.appendingPathComponent("Blocklist", isDirectory: true)
        let store = JSONStore<BlocklistState>(url: model.stateDirectory.appendingPathComponent("blocklist.json"))
        state = store.load() ?? BlocklistState()
        self.store = store
        if state.hasRules { scheduleApply() }
        if state.countriesEnabled { loadCountryDatabase() }
    }

    func tick(model: AppModel) {
        let now = Date()
        guard now.timeIntervalSince(lastAutoCheck) >= 60 else { return }
        lastAutoCheck = now
        for id in state.dueSources(at: now, fileModified: Self.modificationDate) { update(id) }
        if !countryBusy, state.countryDatabaseDue(at: now) { downloadCountryDatabase() }
    }

    func stop(model: AppModel) { save() }

    private func save() {
        guard let store else { return }
        do { try store.save(state) } catch { model?.log("Couldn't save blocklist settings: \(error.localizedDescription)") }
    }

    private func cacheURL(_ id: UUID) -> URL? { dataDirectory?.appendingPathComponent("\(id.uuidString).list") }
    private var countryURL: URL? { dataDirectory?.appendingPathComponent("dbip-country-lite.csv.gz") }

    private func index(_ id: UUID) -> Int? { state.sources.firstIndex { $0.id == id } }

    // MARK: Sources

    /// Adds a list URL and downloads it. Returns an error message for an unusable URL.
    func addURL(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host != nil else { return "Enter an http(s) URL." }
        guard !state.sources.contains(where: { $0.kind == .url && $0.location == trimmed }) else { return "That list is already added." }
        let source = BlocklistSource(name: BlocklistSource.name(forURL: trimmed), kind: .url, location: trimmed)
        state.sources.append(source)
        update(source.id)
        return nil
    }

    func addFile(_ url: URL) {
        guard !state.sources.contains(where: { $0.kind == .file && $0.location == url.path }) else { return }
        let source = BlocklistSource(name: url.lastPathComponent, kind: .file, location: url.path)
        state.sources.append(source)
        update(source.id)
    }

    func remove(_ id: UUID) {
        guard let i = index(id) else { return }
        let source = state.sources.remove(at: i)
        parsed[id] = nil
        if let file = cacheURL(id) { try? FileManager.default.removeItem(at: file) }
        model?.log("Blocklist removed: \(source.name)")
        scheduleApply()
    }

    func setEnabled(_ id: UUID, _ enabled: Bool) {
        guard let i = index(id), state.sources[i].enabled != enabled else { return }
        state.sources[i].enabled = enabled
        scheduleApply()
    }

    func setUpdateInterval(days: Int) { state.updateIntervalDays = days }

    func updateAll() { state.sources.filter(\.enabled).forEach { update($0.id) } }

    /// Downloads (URL) or re-reads (file) a list; on success replaces the stored copy and re-applies the filter.
    /// A failure keeps the previous copy in use and is shown on the source.
    func update(_ id: UUID) {
        guard let i = index(id), !updating.contains(id), let destination = cacheURL(id) else { return }
        let source = state.sources[i]
        updating.insert(id)
        state.sources[i].lastAttempt = Date()
        Task {
            do {
                let data = try await Self.fetch(source)
                let result = try await Task.detached(priority: .utility) { () throws -> BlocklistParser.Result in
                    let result = try BlocklistParser.parse(data)
                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    try data.write(to: destination, options: .atomic)
                    return result
                }.value
                guard let i = index(id) else {
                    // Removed while downloading.
                    try? FileManager.default.removeItem(at: destination)
                    updating.remove(id)
                    return
                }
                parsed[id] = result.ranges
                state.sources[i].rangeCount = result.ranges.count
                state.sources[i].format = result.format
                state.sources[i].lastUpdated = Date()
                state.sources[i].lastError = nil
                model?.log("Blocklist \(source.name): \(result.ranges.count) ranges"
                           + (result.invalid > 0 ? " (\(result.invalid) unreadable lines skipped)" : ""))
                if state.sources.first(where: { $0.id == id })?.enabled == true { scheduleApply() }
            } catch {
                if let i = index(id) { state.sources[i].lastError = error.localizedDescription }
                model?.log("Blocklist \(source.name) update failed: \(error.localizedDescription)")
            }
            updating.remove(id)
        }
    }

    private nonisolated static func fetch(_ source: BlocklistSource) async throws -> Data {
        switch source.kind {
        case .file:
            return try Data(contentsOf: URL(fileURLWithPath: source.location), options: .mappedIfSafe)
        case .url:
            guard var components = URLComponents(string: source.location) else { throw URLError(.badURL) }
            // App Transport Security blocks plain HTTP; the common list hosts serve the same file over HTTPS.
            if components.scheme?.lowercased() == "http" { components.scheme = "https" }
            guard let url = components.url else { throw URLError(.badURL) }
            var request = URLRequest(url: url, timeoutInterval: 120)
            request.setValue("Riptide", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw DownloadError.http(http.statusCode)
            }
            return data
        }
    }

    enum DownloadError: Error, LocalizedError {
        case http(Int)
        var errorDescription: String? {
            switch self {
            case .http(let code): "The server answered HTTP \(code) (\(HTTPURLResponse.localizedString(forStatusCode: code)))."
            }
        }
    }

    private nonisolated static func modificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    // MARK: Applying

    /// Rebuilds the session filter from the enabled lists and the bans, off the main thread (big lists have
    /// hundreds of thousands of ranges). Requests during a running apply coalesce into one more run.
    func scheduleApply() {
        applyGeneration += 1
        if !isApplying { runApply() }
    }

    private struct Job: Sendable {
        let id: UUID
        let cached: IPRangeSet?
        let file: URL?
    }

    private struct ApplyOutcome: Sendable {
        var parsed: [UUID: IPRangeSet] = [:]
        var errors: [UUID: String] = [:]
        var applied = 0
        var bans = 0
    }

    private func runApply() {
        guard let session = model?.session else { return }
        isApplying = true
        let generation = applyGeneration
        let jobs = state.sources.filter(\.enabled).map { Job(id: $0.id, cached: parsed[$0.id], file: cacheURL($0.id)) }
        let bans = state.bans
        Task {
            let outcome = await Task.detached(priority: .utility) { Self.compile(jobs, bans: bans, session: session) }.value
            // An update that finished meanwhile already stored newer ranges; removed sources are dropped.
            for (id, ranges) in outcome.parsed where parsed[id] == nil {
                guard let i = index(id) else { continue }
                parsed[id] = ranges
                if state.sources[i].rangeCount != ranges.count { state.sources[i].rangeCount = ranges.count }
            }
            for (id, message) in outcome.errors {
                if let i = index(id) { state.sources[i].lastError = message }
            }
            if appliedCount != outcome.applied {
                model?.log("IP filter: \(outcome.applied) ranges blocked (\(jobs.count) lists, \(outcome.bans) bans)")
            }
            appliedCount = outcome.applied
            if generation != applyGeneration { runApply() } else { isApplying = false }
        }
    }

    private nonisolated static func compile(_ jobs: [Job], bans: [BannedPeer], session: TorrentSession) -> ApplyOutcome {
        var outcome = ApplyOutcome()
        var sets: [IPRangeSet] = []
        for job in jobs {
            if let cached = job.cached {
                sets.append(cached)
                continue
            }
            guard let file = job.file, let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
                outcome.errors[job.id] = "Not downloaded yet. Use Update to fetch it."
                continue
            }
            do {
                let ranges = try BlocklistParser.parse(data).ranges
                outcome.parsed[job.id] = ranges
                sets.append(ranges)
            } catch {
                outcome.errors[job.id] = error.localizedDescription
            }
        }
        let banRanges = bans.compactMap { BlocklistParser.parseEntry($0.address) }
        outcome.bans = banRanges.count
        let all = IPRangeSet.union(sets + banRanges)
        outcome.applied = session.setIPFilter(all.filterRanges)
        return outcome
    }

    // MARK: Banned peers

    func isBanned(_ ip: String) -> Bool { state.bans.contains { $0.address == ip } }

    /// From the Peers tab: blocks the peer's address (libtorrent disconnects it when the filter changes).
    func ban(_ peers: [PeerInfo], torrentName: String?) {
        var added: [String] = []
        for p in peers where !isBanned(p.ip) && !added.contains(p.ip) {
            let note = [p.client.isEmpty ? nil : p.client, torrentName].compactMap { $0 }.joined(separator: " · ")
            state.bans.append(BannedPeer(address: p.ip, note: note))
            added.append(p.ip)
        }
        guard !added.isEmpty else { return }
        model?.log("Banned peer\(added.count == 1 ? "" : "s") \(added.joined(separator: ", "))")
        scheduleApply()
    }

    /// A typed address, CIDR block or range. Returns an error message when it can't be read.
    func addBan(_ text: String) -> String? {
        let entry = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BlocklistParser.parseEntry(entry) != nil else { return "Enter an IP address, a CIDR block (1.2.3.0/24) or a range (1.2.3.4-1.2.3.9)." }
        guard !isBanned(entry) else { return "Already banned." }
        state.bans.append(BannedPeer(address: entry, note: "Added manually"))
        scheduleApply()
        return nil
    }

    func unban(_ addresses: Set<String>) {
        let before = state.bans.count
        state.bans.removeAll { addresses.contains($0.address) }
        guard state.bans.count != before else { return }
        model?.log("Unbanned \(addresses.sorted().joined(separator: ", "))")
        scheduleApply()
    }

    // MARK: Transmission

    /// Imports the lists in Transmission's blocklists folder (read-only: their data is copied into our state
    /// folder). Transmission's downloaded list keeps its URL when the preferences have one, so it auto-updates.
    func importFromTransmission() {
        guard !transmissionBusy, let directory = dataDirectory else { return }
        transmissionBusy = true
        transmissionMessage = nil
        let existing = Set(state.sources.map(\.location))
        Task {
            let (found, imported) = await Task.detached(priority: .utility) { () -> (Int, [BlocklistSource]) in
                let prefs = TransmissionBlocklists.Preferences(TransmissionImporter.readPreferences())
                let lists = TransmissionBlocklists.scan()
                var out: [BlocklistSource] = []
                for found in lists {
                    var source: BlocklistSource
                    if found.name == "blocklist", let url = prefs.url {
                        guard !existing.contains(url) else { continue }
                        source = BlocklistSource(name: BlocklistSource.name(forURL: url), kind: .url, location: url)
                    } else {
                        guard !existing.contains(found.file.path) else { continue }
                        source = BlocklistSource(name: found.name, kind: .file, location: found.file.path)
                    }
                    guard let data = try? Data(contentsOf: found.file) else { continue }
                    let destination = directory.appendingPathComponent("\(source.id.uuidString).list")
                    do {
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        try data.write(to: destination, options: .atomic)
                    } catch { continue }
                    source.fromTransmission = true
                    source.rangeCount = found.rangeCount
                    source.format = found.isCompiled ? .transmission : nil
                    source.lastUpdated = found.modified ?? Date()
                    source.lastAttempt = Date()
                    out.append(source)
                }
                return (lists.count, out)
            }.value
            transmissionBusy = false
            if imported.isEmpty {
                transmissionMessage = found == 0
                    ? "Transmission has no blocklists (\(TransmissionBlocklists.defaultDirectory.path) has no readable lists)."
                    : "Transmission's blocklists are already imported."
                return
            }
            state.sources += imported
            let ranges = imported.map(\.rangeCount).reduce(0, +)
            transmissionMessage = "Imported \(imported.count) list\(imported.count == 1 ? "" : "s") from Transmission "
                + "(\(ranges.formatted()) ranges)."
            model?.log(transmissionMessage ?? "")
            scheduleApply()
        }
    }

    // MARK: Peer countries

    func setCountriesEnabled(_ on: Bool) {
        guard state.countriesEnabled != on else { return }
        state.countriesEnabled = on
        if on {
            if let file = countryURL, FileManager.default.fileExists(atPath: file.path) { loadCountryDatabase() }
            else { downloadCountryDatabase() }
        } else {
            countryDatabase = nil
            countryCache = [:]
        }
    }

    /// Country code for a peer, nil without a database or when the address isn't covered.
    func country(for ip: String) -> String? {
        guard let db = countryDatabase else { return nil }
        if let hit = countryCache[ip] { return hit.isEmpty ? nil : hit }
        let code = db.country(for: ip) ?? ""
        if countryCache.count > 20_000 { countryCache.removeAll() }
        countryCache[ip] = code
        return code.isEmpty ? nil : code
    }

    private func loadCountryDatabase() {
        guard let file = countryURL, !countryBusy else { return }
        countryBusy = true
        Task {
            do {
                let db = try await Task.detached(priority: .utility) {
                    try CountryDatabase(csv: Data(contentsOf: file, options: .mappedIfSafe))
                }.value
                if state.countriesEnabled {
                    countryDatabase = db
                    countryCache = [:]
                }
            } catch {
                state.countryError = "Couldn't read the country database: \(error.localizedDescription)"
            }
            countryBusy = false
        }
    }

    /// Fetches this month's DB-IP edition (last month's while the new one isn't published yet).
    func downloadCountryDatabase() {
        guard let file = countryURL, !countryBusy else { return }
        countryBusy = true
        state.countryLastAttempt = Date()
        Task {
            do {
                let (data, edition) = try await Self.fetchCountryCSV(now: Date())
                let db = try await Task.detached(priority: .utility) { () throws -> CountryDatabase in
                    let db = try CountryDatabase(csv: data)
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: file, options: .atomic)
                    return db
                }.value
                if state.countriesEnabled {
                    countryDatabase = db
                    countryCache = [:]
                }
                state.countryUpdated = Date()
                state.countryEdition = edition
                state.countryError = nil
                model?.log("Country database \(edition): \(db.rangeCount) ranges")
            } catch {
                state.countryError = error.localizedDescription
                model?.log("Country database download failed: \(error.localizedDescription)")
            }
            countryBusy = false
        }
    }

    private nonisolated static func fetchCountryCSV(now: Date) async throws -> (Data, String) {
        var lastError: Error = URLError(.unknown)
        for monthsBack in 0...1 {
            let date = Calendar(identifier: .gregorian).date(byAdding: .month, value: -monthsBack, to: now) ?? now
            let url = CountryDatabase.downloadURL(for: date)
            do {
                let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 180))
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw DownloadError.http(http.statusCode)
                }
                let edition = url.deletingPathExtension().deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "dbip-country-lite-", with: "")
                return (data, edition)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }
}
