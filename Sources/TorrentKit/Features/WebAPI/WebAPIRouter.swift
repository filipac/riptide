import Foundation

/// qBittorrent WebUI API v2: authentication, sessions and endpoint dispatch. Transport-agnostic
/// (WebAPIListener feeds it requests), so tests can call `handle` directly.
public actor WebAPIRouter {
    public typealias Fetch = @Sendable (URL) async throws -> Data

    private var config: WebAPIConfig
    private let backend: any WebAPIBackend
    private var sessions = WebAPISessions()
    private var throttle = WebAPILoginThrottle()
    private var rid = 0
    private let now: @Sendable () -> Date
    private let fetchTorrent: Fetch

    public init(config: WebAPIConfig, backend: any WebAPIBackend, now: @escaping @Sendable () -> Date = { Date() },
                fetchTorrent: @escaping Fetch = WebAPIRouter.download) {
        self.config = config
        self.backend = backend
        self.now = now
        self.fetchTorrent = fetchTorrent
    }

    /// New credentials end every session.
    public func update(config new: WebAPIConfig) {
        if !new.sameCredentials(as: config) { sessions.removeAll() }
        config = new
    }

    public func handle(_ request: WebAPIRequest) async -> WebAPIResponse {
        do {
            return try await route(request)
        } catch let error as WebAPIError {
            return error.response
        } catch let error as WebAPIHTTPError {
            return .text("Bad Request", status: error.status)
        } catch {
            return .text(error.localizedDescription, status: 500)
        }
    }

    // Endpoints that only read; they accept GET as well as POST. Everything else is POST-only,
    // like qBittorrent 4.4.4+, so a cross-site <img> or link can't change anything.
    static let readEndpoints: Set<String> = [
        "app/version", "app/webapiVersion", "app/buildInfo", "app/preferences", "app/defaultSavePath",
        "transfer/info", "transfer/speedLimitsMode", "transfer/downloadLimit", "transfer/uploadLimit",
        "sync/maindata", "torrents/info", "torrents/count", "torrents/properties", "torrents/trackers", "torrents/files",
        "torrents/categories", "torrents/tags", "torrents/downloadLimit", "torrents/uploadLimit",
    ]
    static let writeEndpoints: Set<String> = [
        "auth/logout", "app/setPreferences",
        "transfer/toggleSpeedLimitsMode", "transfer/setSpeedLimitsMode", "transfer/setDownloadLimit", "transfer/setUploadLimit",
        "torrents/add", "torrents/delete", "torrents/pause", "torrents/resume", "torrents/stop", "torrents/start",
        "torrents/recheck", "torrents/reannounce", "torrents/setCategory", "torrents/createCategory",
        "torrents/editCategory", "torrents/removeCategories", "torrents/setLocation", "torrents/topPrio",
        "torrents/bottomPrio", "torrents/increasePrio", "torrents/decreasePrio", "torrents/setForceStart",
        "torrents/setShareLimits", "torrents/filePrio", "torrents/setDownloadLimit", "torrents/setUploadLimit",
        "torrents/createTags", "torrents/addTags", "torrents/removeTags", "torrents/deleteTags",
    ]

    private func route(_ r: WebAPIRequest) async throws -> WebAPIResponse {
        if r.path == "/" || r.path.isEmpty {
            return .text("Riptide Web API (qBittorrent-compatible). Point Sonarr, Radarr or a remote app at this address.")
        }
        guard r.path.hasPrefix("/api/v2/") else { return .text("Not Found", status: 404) }
        var endpoint = String(r.path.dropFirst("/api/v2/".count))
        while endpoint.hasSuffix("/") { endpoint.removeLast() }

        if WebAPIHost.isCrossSite(origin: r.header("Origin"), referer: r.header("Referer"), host: r.header("Host")) {
            return .text("Unauthorized", status: 401)
        }
        let sid = r.cookies["SID"]
        let hasSession = sessions.validate(sid, now: now())
        let bypass = isBypassed(r)
        if endpoint == "auth/login" { return try await login(r, hasSession: hasSession, bypass: bypass) }
        let isRead = Self.readEndpoints.contains(endpoint)
        guard isRead || Self.writeEndpoints.contains(endpoint) else { return .text("Not Found", status: 404) }
        guard hasSession || bypass else { return .text("Forbidden", status: 403) }
        let methodOK = r.method == "POST" || (isRead && (r.method == "GET" || r.method == "HEAD"))
        guard methodOK else { throw WebAPIError.methodNotAllowed }
        let p = try r.parameters()

        switch endpoint {
        case "auth/logout":
            sessions.remove(sid)
            return WebAPIResponse(headers: [("Set-Cookie", "SID=; Max-Age=0; HttpOnly; SameSite=Strict; path=/")])

        // MARK: app
        case "app/version":
            return .text(WebAPIVersion(identity: await backend.state().settings.identity).app)
        case "app/webapiVersion":
            return .text(WebAPIVersion(identity: await backend.state().settings.identity).webAPI)
        case "app/buildInfo":
            let state = await backend.state()
            return .json(["bitness": 64, "boost": "1.89.0", "libtorrent": .string(state.libtorrentVersion),
                          "openssl": "3.6.0", "platform": "macos", "qt": "6.10.1", "zlib": "1.3.1"])
        case "app/preferences":
            return .json(WebAPIMapping.preferences(await backend.state().settings, config: config))
        case "app/setPreferences":
            guard let raw = p["json"], let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
                throw WebAPIError.badRequest("Missing or invalid json parameter")
            }
            let update = WebAPISettingsUpdate(preferences: object)
            if !update.isEmpty { try await backend.perform(.updateSettings(update)) }
            return .text("")
        case "app/defaultSavePath":
            return .text(await backend.state().settings.defaultSavePath)

        // MARK: transfer
        case "transfer/info":
            return .json(.object(WebAPIMapping.transferInfo(await backend.state())))
        case "transfer/speedLimitsMode":
            return .text(await backend.state().settings.altSpeedEnabled ? "1" : "0")
        case "transfer/toggleSpeedLimitsMode":
            var u = WebAPISettingsUpdate()
            u.altSpeedEnabled = !(await backend.state().settings.altSpeedEnabled)
            try await backend.perform(.updateSettings(u))
            return .text("")
        case "transfer/setSpeedLimitsMode":
            guard let mode = p.int("mode"), mode == 0 || mode == 1 else { throw WebAPIError.badRequest("mode must be 0 or 1") }
            var u = WebAPISettingsUpdate()
            u.altSpeedEnabled = mode == 1
            try await backend.perform(.updateSettings(u))
            return .text("")
        case "transfer/downloadLimit":
            return .text(String(WebAPIMapping.globalLimits(await backend.state().settings).down))
        case "transfer/uploadLimit":
            return .text(String(WebAPIMapping.globalLimits(await backend.state().settings).up))
        case "transfer/setDownloadLimit", "transfer/setUploadLimit":
            guard let limit = p.int("limit") else { throw WebAPIError.badRequest("Missing limit") }
            var u = WebAPISettingsUpdate()
            if endpoint == "transfer/setDownloadLimit" { u.downloadLimit = limit } else { u.uploadLimit = limit }
            try await backend.perform(.updateSettings(u))
            return .text("")

        // MARK: sync
        case "sync/maindata":
            return .json(await maindata())

        // MARK: torrents (read)
        case "torrents/info":
            return .json(try await torrentList(p))
        case "torrents/count":
            return .text(String(await backend.state().torrents.count))
        case "torrents/properties":
            let state = await backend.state()
            return .json(WebAPIMapping.properties(try torrent(p["hash"], in: state), settings: state.settings))
        case "torrents/trackers":
            let t = try torrent(p["hash"], in: await backend.state())
            guard let list = await backend.trackers(t.status.id) else { throw WebAPIError.notFound("Torrent hash was not found") }
            return .json(WebAPIMapping.trackers(list, settings: await backend.state().settings))
        case "torrents/files":
            let t = try torrent(p["hash"], in: await backend.state())
            guard let list = await backend.files(t.status.id) else { throw WebAPIError.notFound("Torrent hash was not found") }
            let only = p["indexes"].map { Set($0.split(separator: "|").compactMap { Int($0) }) }
            return .json(WebAPIMapping.files(list, only: only))
        case "torrents/categories":
            return .json(WebAPIMapping.categories(await backend.state().categories))
        case "torrents/tags":
            return .json([])
        case "torrents/downloadLimit", "torrents/uploadLimit":
            let state = await backend.state()
            let ids = Set(try resolve(p["hashes"], in: state))
            let download = endpoint == "torrents/downloadLimit"
            return .json(.object(Dictionary(uniqueKeysWithValues: state.torrents.filter { ids.contains($0.status.id) }.map {
                (WebAPIMapping.hash($0.status.id), WebAPIJSON.int(download ? $0.downloadLimit : $0.uploadLimit))
            })))

        // MARK: torrents (actions)
        case "torrents/add":
            return try await add(p)
        case "torrents/delete":
            try await perform(p, state: await backend.state()) { .delete($0, deleteFiles: p.bool("deleteFiles") ?? false) }
        case "torrents/pause", "torrents/stop":
            try await perform(p, state: await backend.state()) { .stop($0) }
        case "torrents/resume", "torrents/start":
            try await perform(p, state: await backend.state()) { .start($0) }
        case "torrents/recheck":
            try await perform(p, state: await backend.state()) { .recheck($0) }
        case "torrents/reannounce":
            try await perform(p, state: await backend.state()) { .reannounce($0) }
        case "torrents/setForceStart":
            try await perform(p, state: await backend.state()) { .setForceStart($0, p.bool("value") ?? false) }
        case "torrents/topPrio", "torrents/bottomPrio", "torrents/increasePrio", "torrents/decreasePrio":
            let state = await backend.state()
            guard state.settings.downloadQueueEnabled else { throw WebAPIError.conflict("Torrent queueing must be enabled") }
            let move: TorrentSession.QueueMove = switch endpoint {
            case "torrents/topPrio": .top
            case "torrents/bottomPrio": .bottom
            case "torrents/increasePrio": .up
            default: .down
            }
            try await perform(p, state: state) { .queue($0, move) }
        case "torrents/setCategory":
            let state = await backend.state()
            let category = p["category"] ?? ""
            guard category.isEmpty || state.category(named: category) != nil else {
                throw WebAPIError.conflict("Incorrect category name")
            }
            try await perform(p, state: state) { .setCategory($0, category) }
        case "torrents/createCategory":
            let name = try categoryName(p["category"])
            if let existing = await backend.state().category(named: name) {
                // Groups match case-insensitively but Sonarr looks categories up case-sensitively and then
                // creates "tv" next to "TV"; that has to succeed (the group exists) instead of failing its test.
                guard existing.name != name else { throw WebAPIError.conflict("Unable to create category") }
                break
            }
            try await backend.perform(.createCategory(name: name, savePath: p["savePath"] ?? ""))
        case "torrents/editCategory":
            let name = try categoryName(p["category"])
            guard await backend.state().category(named: name) != nil else { throw WebAPIError.conflict("Unable to edit category") }
            try await backend.perform(.editCategory(name: name, savePath: p["savePath"] ?? ""))
        case "torrents/removeCategories":
            let names = (p["categories"] ?? "").split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
            if !names.isEmpty { try await backend.perform(.removeCategories(names)) }
        case "torrents/setLocation":
            let location = (p["location"] ?? "").trimmingCharacters(in: .whitespaces)
            guard !location.isEmpty else { throw WebAPIError.badRequest("Save path cannot be empty") }
            let path = (location as NSString).expandingTildeInPath
            guard path.hasPrefix("/") else { throw WebAPIError.badRequest("Save path must be absolute") }
            try await perform(p, state: await backend.state()) { .setLocation($0, path) }
        case "torrents/setShareLimits":
            let ratio = try ratioLimit(p)
            let inactive = p.int("inactiveSeedingTimeLimit")
            guard ratio != nil || inactive != nil || p.int("seedingTimeLimit") != nil else {
                throw WebAPIError.badRequest("Missing share limits")
            }
            // Riptide has no total-seeding-time limit; seedingTimeLimit is accepted and ignored.
            try await perform(p, state: await backend.state()) { .setShareLimits($0, ratio: ratio, inactiveMinutes: inactive) }
        case "torrents/filePrio":
            try await filePriority(p)
        case "torrents/setDownloadLimit", "torrents/setUploadLimit":
            guard let limit = p.int("limit") else { throw WebAPIError.badRequest("Missing limit") }
            let value = max(0, limit)
            let download = endpoint == "torrents/setDownloadLimit"
            try await perform(p, state: await backend.state()) {
                .setSpeedLimits($0, download: download ? value : nil, upload: download ? nil : value)
            }
        case "torrents/createTags", "torrents/addTags", "torrents/removeTags", "torrents/deleteTags":
            break   // Riptide has groups, not tags; accepted so clients that tag don't fail.
        default:
            return .text("Not Found", status: 404)
        }
        return .text("")
    }

    // MARK: Auth

    /// The localhost bypass needs a loopback peer *and* a loopback Host header: a DNS-rebinding page
    /// reaches 127.0.0.1 too, but under its own hostname.
    private func isBypassed(_ r: WebAPIRequest) -> Bool {
        guard config.bypassLocalhost, r.clientIsLoopback else { return false }
        guard let host = r.header("Host") else { return true }
        return WebAPIHost.isLoopbackName(WebAPIHost.split(host).host)
    }

    private func login(_ r: WebAPIRequest, hasSession: Bool, bypass: Bool) async throws -> WebAPIResponse {
        guard r.method == "POST" else { throw WebAPIError.methodNotAllowed }
        if hasSession { return .text("Ok.") }
        let t = now()
        if bypass { return startSession() }
        if throttle.isBanned(r.clientAddress, now: t) {
            throw WebAPIError.forbidden("Your IP address has been banned after too many failed authentication attempts.")
        }
        let p = try r.parameters()
        let userOK = WebAPIRandom.constantTimeEqual(Data((p["username"] ?? "").utf8), Data(config.username.utf8))
        let passOK = config.password?.verify(p["password"] ?? "") ?? false
        if userOK && passOK {
            throttle.reset(r.clientAddress)
            await backend.log("Web API login from \(r.clientAddress)")
            return startSession()
        }
        let failures = throttle.recordFailure(r.clientAddress, now: t)
        await backend.log("Web API login failed from \(r.clientAddress) (attempt \(failures))"
                          + (throttle.isBanned(r.clientAddress, now: t) ? ", address banned for 10 minutes" : ""))
        return .text("Fails.")
    }

    private func startSession() -> WebAPIResponse {
        let sid = sessions.create(now: now())
        var response = WebAPIResponse.text("Ok.")
        response.headers.append(("Set-Cookie", "SID=\(sid); HttpOnly; SameSite=Strict; path=/"))
        return response
    }

    // MARK: Helpers

    /// `hashes`: "all" or "h1|h2|…". Unknown hashes are ignored, like qBittorrent.
    func resolve(_ hashes: String?, in state: WebAPIState) throws -> [String] {
        guard let hashes = hashes?.trimmingCharacters(in: .whitespacesAndNewlines), !hashes.isEmpty else {
            throw WebAPIError.badRequest("Missing hashes")
        }
        if hashes.lowercased() == "all" { return state.torrents.map(\.status.id) }
        let wanted = Set(hashes.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        return state.torrents.map(\.status.id).filter { wanted.contains(WebAPIMapping.hash($0)) || wanted.contains($0) }
    }

    func torrent(_ hash: String?, in state: WebAPIState) throws -> WebAPITorrent {
        guard let hash = hash?.trimmingCharacters(in: .whitespaces).lowercased(), !hash.isEmpty else {
            throw WebAPIError.badRequest("Missing hash")
        }
        guard let t = state.torrents.first(where: { WebAPIMapping.hash($0.status.id) == hash || $0.status.id == hash }) else {
            throw WebAPIError.notFound("Torrent hash was not found")
        }
        return t
    }

    private func categoryName(_ raw: String?) throws -> String {
        let name = (raw ?? "").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { throw WebAPIError.badRequest("Category cannot be empty") }
        guard !name.contains("\\"), !name.hasPrefix("/"), !name.hasSuffix("/"), !name.contains("//") else {
            throw WebAPIError.conflict("Incorrect category name")
        }
        return name
    }

    /// Non-finite ratios cannot be persisted by JSONEncoder and would block every subsequent library save.
    private func ratioLimit(_ p: WebAPIParameters) throws -> Double? {
        let value = p.double("ratioLimit")
        if value?.isFinite == false { throw WebAPIError.badRequest("Invalid ratio limit") }
        return value
    }

    private func perform(_ p: WebAPIParameters, state: WebAPIState, _ make: ([String]) -> WebAPICommand) async throws {
        let ids = try resolve(p["hashes"], in: state)
        guard !ids.isEmpty else { return }
        try await backend.perform(make(ids))
    }

    private func torrentList(_ p: WebAPIParameters) async throws -> WebAPIJSON {
        let state = await backend.state()
        let legacy = WebAPIVersion(identity: state.settings.identity).legacyStateNames
        var list = state.torrents
        if let filter = p["filter"], !filter.isEmpty {
            list = list.filter { QBTorrentState($0.status).matches(filter: filter, uploadRate: $0.status.uploadRate) }
        }
        if let category = p["category"] { list = list.filter { $0.category.caseInsensitiveCompare(category) == .orderedSame } }
        if let tag = p["tag"], !tag.isEmpty { list = [] }     // no torrent has tags
        if p["hashes"] != nil {
            let ids = Set(try resolve(p["hashes"], in: state))
            list = list.filter { ids.contains($0.status.id) }
        }
        var items = list.map { WebAPIMapping.torrentInfo($0, settings: state.settings, legacy: legacy) }
        if let key = p["sort"], !key.isEmpty {
            items.sort { WebAPIJSON.ascending($0[key], $1[key]) }
            if p.bool("reverse") == true { items.reverse() }
        }
        if var offset = p.int("offset"), offset != 0 {
            if offset < 0 { offset = max(0, items.count + offset) }
            items = Array(items.dropFirst(offset))
        }
        if let limit = p.int("limit"), limit > 0 { items = Array(items.prefix(limit)) }
        return .array(items.map { .object($0) })
    }

    /// Always a full update; clients handle that per the protocol (they just replace their copy).
    private func maindata() async -> WebAPIJSON {
        let state = await backend.state()
        let legacy = WebAPIVersion(identity: state.settings.identity).legacyStateNames
        rid += 1
        var torrents: [String: WebAPIJSON] = [:]
        var trackers: [String: [String]] = [:]
        for t in state.torrents {
            let hash = WebAPIMapping.hash(t.status.id)
            torrents[hash] = .object(WebAPIMapping.torrentInfo(t, settings: state.settings, legacy: legacy))
            if !t.status.currentTracker.isEmpty { trackers[t.status.currentTracker, default: []].append(hash) }
        }
        return .object([
            "categories": WebAPIMapping.categories(state.categories),
            "full_update": true,
            "rid": .int(rid),
            "server_state": WebAPIMapping.serverState(state),
            "tags": [],
            "torrents": .object(torrents),
            "trackers": .object(trackers.mapValues { .array($0.map { .string($0) }) }),
        ])
    }

    private func add(_ p: WebAPIParameters) async throws -> WebAPIResponse {
        var sources: [WebAPIAddRequest.Source] = []
        var failures = 0
        let urls = (p["urls"] ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for link in urls {
            let lower = link.lowercased()
            if lower.hasPrefix("magnet:") {
                sources.append(.magnet(link))
            } else if Self.isInfoHash(link) {
                sources.append(.magnet("magnet:?xt=urn:btih:\(link)"))
            } else if let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                do {
                    sources.append(.torrentFile(try await fetchTorrent(url), name: url.lastPathComponent))
                } catch {
                    failures += 1
                    await backend.log("Web API: couldn't download \(url.host ?? link): \(error.localizedDescription)")
                }
            } else {
                failures += 1
            }
        }
        for file in p.files { sources.append(.torrentFile(file.data, name: file.filename ?? "upload.torrent")) }
        guard !sources.isEmpty else {
            if failures > 0 { return .text("Fails.") }
            throw WebAPIError.badRequest("No torrents or URLs given")
        }
        var request = WebAPIAddRequest(sources: sources)
        if let path = p["savepath"]?.trimmingCharacters(in: .whitespaces), !path.isEmpty {
            request.savePath = (path as NSString).expandingTildeInPath
        }
        if let category = p["category"]?.trimmingCharacters(in: .whitespaces), !category.isEmpty {
            request.category = try categoryName(category)
        }
        // 5.x says "stopped", 4.x "paused".
        if let stopped = p.bool("stopped") ?? p.bool("paused") { request.start = !stopped }
        request.ratioLimit = try ratioLimit(p)
        request.inactiveSeedingTimeLimit = p.int("inactiveSeedingTimeLimit")
        request.downloadLimit = p.int("dlLimit").map { max(0, $0) }
        request.uploadLimit = p.int("upLimit").map { max(0, $0) }
        request.sequential = p.bool("sequentialDownload") ?? false
        request.addToTopOfQueue = p.bool("addToTopOfQueue") ?? false
        let result = await backend.add(request)
        return .text(result.added.isEmpty ? "Fails." : "Ok.")
    }

    static func isInfoHash(_ s: String) -> Bool {
        (s.count == 40 && s.allSatisfy(\.isHexDigit))
            || (s.count == 32 && s.uppercased().allSatisfy { "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".contains($0) })
    }

    private func filePriority(_ p: WebAPIParameters) async throws {
        let t = try torrent(p["hash"], in: await backend.state())
        guard let qb = p.int("priority"), let priority = WebAPIMapping.libtorrentFilePriority(qb: qb) else {
            throw WebAPIError.badRequest("Priority is not valid")
        }
        let raw = (p["id"] ?? "").split(separator: "|")
        let indexes = raw.compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard !raw.isEmpty, indexes.count == raw.count else { throw WebAPIError.badRequest("File IDs must be integers") }
        guard t.status.hasMetadata, let files = await backend.files(t.status.id), !files.isEmpty else {
            throw WebAPIError.conflict("Torrent's metadata has not yet downloaded")
        }
        guard indexes.allSatisfy({ files.indices.contains($0) }) else { throw WebAPIError.conflict("File ID is not valid") }
        try await backend.perform(.setFilePriority(t.status.id, files: indexes.map { files[$0].index }, priority: priority))
    }

    // MARK: Downloading .torrent URLs

    private static let session = URLSession(configuration: .ephemeral)

    /// For `urls=` entries that point at a .torrent file (remote apps send these; Sonarr/Radarr upload files).
    public static let download: Fetch = { url in
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/x-bittorrent, */*", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw EngineError.message("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard data.count <= WebAPIRequestParser.maxBodyBytes else { throw EngineError.message("file too large") }
        return data
    }
}
