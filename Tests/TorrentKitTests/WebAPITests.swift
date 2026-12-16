import Foundation
import Testing
@testable import TorrentKit

// MARK: - Fixtures

private let seedID = String(repeating: "a", count: 40)
private let leechID = String(repeating: "b", count: 40)
private let stoppedID = String(repeating: "c", count: 40)

private actor FakeWebAPIBackend: WebAPIBackend {
    var current: WebAPIState
    var commands: [WebAPICommand] = []
    var adds: [WebAPIAddRequest] = []
    var logs: [String] = []
    var fileList: [String: [TorrentFile]] = [:]

    init(_ state: WebAPIState) { current = state }

    func state() -> WebAPIState { current }
    func files(_ id: String) -> [TorrentFile]? {
        current.torrents.contains { $0.status.id == id } ? fileList[id] ?? [] : nil
    }
    func trackers(_ id: String) -> [TrackerInfo]? {
        guard current.torrents.contains(where: { $0.status.id == id }) else { return nil }
        return [TrackerInfo(url: "https://tracker.invalid/announce", tier: 0, status: .working, message: "", seeds: 5,
                            peers: 2, downloaded: 9, endpoints: [])]
    }
    func add(_ request: WebAPIAddRequest) -> WebAPIAddResult {
        adds.append(request)
        return WebAPIAddResult(added: request.sources.map { _ in seedID })
    }
    func perform(_ command: WebAPICommand) throws { commands.append(command) }
    func log(_ message: String) { logs.append(message) }
    func setFiles(_ files: [TorrentFile], for id: String) { fileList[id] = files }
    func setIdentity(_ identity: ClientIdentity) { current.settings.identity = identity }
}

/// Settable clock for ban expiry.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { value } }
    func advance(_ s: TimeInterval) { lock.withLock { value += s } }
}

private func sampleState() -> WebAPIState {
    let added = Date(timeIntervalSince1970: 1_700_000_000)
    let seed = TorrentStatus(id: seedID, name: "Show.S01E01.mkv", savePath: "/Media/TV", currentTracker: "https://t.invalid/a",
                             rawState: 5, isSeeding: true, isFinished: true, progress: 1, totalSize: 1000, totalWanted: 1000,
                             totalWantedDone: 1000, uploaded: 2500, downloaded: 1000, uploadRate: 4096, connectedSeeds: 1,
                             connectedPeers: 4, scrapeComplete: 10, scrapeIncomplete: 3, addedDate: added,
                             completedDate: added.addingTimeInterval(60), seedingSeconds: 3600, activeSeconds: 4000)
    let leech = TorrentStatus(id: leechID, name: "Movie", savePath: "/Media/Movies", rawState: 3, progress: 0.25,
                              totalSize: 4000, totalWanted: 4000, totalWantedDone: 1000, downloaded: 1000, downloadRate: 0,
                              addedDate: added, fileCount: 3, queuePosition: 0)
    let stopped = TorrentStatus(id: stoppedID, name: "Old", savePath: "/Media/TV", rawState: 5, isPaused: true,
                                isAutoManaged: false, isSeeding: true, isFinished: true, progress: 1, totalSize: 10,
                                totalWanted: 10, totalWantedDone: 10, addedDate: added)
    var settings = EngineSettings()
    settings.defaultSavePath = "/Downloads"
    settings.ratioLimitEnabled = true
    settings.ratioLimit = 2
    return WebAPIState(
        torrents: [
            WebAPITorrent(status: seed, category: "TV", ratioLimit: -2),
            WebAPITorrent(status: leech, category: "Movies", ratioLimit: 1.5, downloadLimit: 1024),
            WebAPITorrent(status: stopped, category: "TV", ratioLimit: -1),
        ],
        categories: [WebAPICategory(name: "TV", savePath: "/Media/TV"), WebAPICategory(name: "Movies", savePath: "/Media/Movies")],
        settings: settings)
}

private func testConfig(password: String? = "secret", bypass: Bool = false) -> WebAPIConfig {
    var c = WebAPIConfig()
    c.enabled = true
    c.password = password.map { WebAPIPasswordHash(password: $0, iterations: 1000) }
    c.bypassLocalhost = bypass
    return c
}

private func request(_ method: String, _ target: String, form: [(String, String)] = [], cookie: String? = nil,
                     headers: [(name: String, value: String)] = [], loopback: Bool = true,
                     address: String = "127.0.0.1") -> WebAPIRequest {
    var h = headers
    if let cookie { h.append(("Cookie", "SID=\(cookie)")) }
    var body = Data()
    if !form.isEmpty {
        h.append(("Content-Type", "application/x-www-form-urlencoded"))
        body = Data(WebAPIForm.encode(form).utf8)
    }
    return WebAPIRequest(method: method, target: target, headers: h, body: body, clientAddress: address,
                         clientIsLoopback: loopback)
}

/// Logs in and returns the SID.
private func login(_ router: WebAPIRouter, password: String = "secret") async throws -> String {
    let r = await router.handle(request("POST", "/api/v2/auth/login", form: [("username", "admin"), ("password", password)]))
    #expect(r.text == "Ok.")
    let cookie = try #require(r.header("Set-Cookie"))
    #expect(cookie.contains("HttpOnly"))
    return try #require(cookie.split(separator: ";").first?.split(separator: "=").last.map(String.init))
}

private func json(_ r: WebAPIResponse) throws -> Any { try JSONSerialization.jsonObject(with: r.body) }

// MARK: - HTTP parsing

@Test func webAPIParsesGETWithQueryAndCookies() throws {
    var buffer = Data("GET /api/v2/torrents/info?filter=seeding&category=TV%20Shows HTTP/1.1\r\nHost: localhost:8080\r\nCookie: a=1; SID=xyz\r\n\r\n".utf8)
    guard case .request(let r) = try WebAPIRequestParser.parse(&buffer) else { Issue.record("no request"); return }
    #expect(r.method == "GET")
    #expect(r.path == "/api/v2/torrents/info")
    #expect(r.query == ["filter": "seeding", "category": "TV Shows"])
    #expect(r.cookies["SID"] == "xyz")
    #expect(r.header("host") == "localhost:8080")
    #expect(r.keepAlive)
    #expect(buffer.isEmpty)
}

@Test func webAPIParsesBodyArrivingInPiecesAndPipelinedRequests() throws {
    let body = "username=admin&password=a%26b+c"
    let first = "POST /api/v2/auth/login HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
    var buffer = Data((first + body.prefix(5)).utf8)
    guard case .needMore(false) = try WebAPIRequestParser.parse(&buffer) else { Issue.record("expected needMore"); return }
    buffer.append(Data(body.dropFirst(5).utf8))
    buffer.append(Data("GET /api/v2/app/version HTTP/1.1\r\nConnection: close\r\n\r\n".utf8))
    guard case .request(let login) = try WebAPIRequestParser.parse(&buffer) else { Issue.record("no request"); return }
    #expect(try login.parameters().values == ["username": "admin", "password": "a&b c"])
    guard case .request(let version) = try WebAPIRequestParser.parse(&buffer) else { Issue.record("no 2nd request"); return }
    #expect(version.path == "/api/v2/app/version")
    #expect(!version.keepAlive)
    #expect(buffer.isEmpty)
}

@Test func webAPIParsesChunkedBodiesAndExpectContinue() throws {
    var waiting = Data("POST /x HTTP/1.1\r\nContent-Length: 10\r\nExpect: 100-continue\r\n\r\n".utf8)
    guard case .needMore(true) = try WebAPIRequestParser.parse(&waiting) else { Issue.record("expected 100-continue"); return }

    var buffer = Data("POST /x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n6;ext=1\r\npedia!\r\n".utf8)
    guard case .needMore = try WebAPIRequestParser.parse(&buffer) else { Issue.record("expected needMore"); return }
    buffer.append(Data("0\r\n\r\n".utf8))
    guard case .request(let r) = try WebAPIRequestParser.parse(&buffer) else { Issue.record("no request"); return }
    #expect(String(decoding: r.body, as: UTF8.self) == "Wikipedia!")
}

@Test func webAPIRejectsOversizedAndMalformedRequests() {
    var big = Data("POST /x HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n".utf8)
    #expect(throws: WebAPIHTTPError.bodyTooLarge) { try WebAPIRequestParser.parse(&big) }
    var bad = Data("NONSENSE\r\n\r\n".utf8)
    #expect(throws: WebAPIHTTPError.self) { try WebAPIRequestParser.parse(&bad) }
    var huge = Data(repeating: UInt8(ascii: "a"), count: WebAPIRequestParser.maxHeaderBytes + 1)
    #expect(throws: WebAPIHTTPError.headersTooLarge) { try WebAPIRequestParser.parse(&huge) }
}

@Test func webAPIParsesMultipartFromSonarrAndDotNet() throws {
    // Binary content that contains CRLF and a partial boundary must survive untouched.
    let torrent = Data([0x64, 0x38, 0x3A, 0x0D, 0x0A, 0x2D, 0x2D, 0x78, 0x00, 0xFF, 0x65])
    // Sonarr builds the body itself with quoted parameters.
    var sonarr = Data("-----------------------------8dc1\r\nContent-Disposition: form-data; name=\"category\"\r\n\r\ntv-sonarr\r\n".utf8)
    sonarr.append(Data("-----------------------------8dc1\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"Show.torrent\"\r\nContent-Type: application/x-bittorrent\r\n\r\n".utf8))
    sonarr.append(torrent)
    sonarr.append(Data("\r\n-----------------------------8dc1--\r\n".utf8))
    let r = WebAPIRequest(method: "POST", target: "/api/v2/torrents/add",
                          headers: [("Content-Type", "multipart/form-data; boundary=---------------------------8dc1")], body: sonarr)
    let p = try r.parameters()
    #expect(p["category"] == "tv-sonarr")
    #expect(p.files == [WebAPIMultipartPart(name: "torrents", filename: "Show.torrent", contentType: "application/x-bittorrent", data: torrent)])

    // .NET's MultipartFormDataContent: quoted boundary, unquoted names, RFC 5987 filename*.
    var dotnet = Data("--b-1\r\nContent-Disposition: form-data; name=torrents; filename=x.torrent; filename*=utf-8''Sh%C3%B6w.torrent\r\n\r\n".utf8)
    dotnet.append(torrent)
    dotnet.append(Data("\r\n--b-1\r\nContent-Disposition: form-data; name=paused\r\n\r\ntrue\r\n--b-1--".utf8))
    let parts = try WebAPIMultipart.parse(dotnet, boundary: try #require(WebAPIMultipart.boundary(from: "multipart/form-data; boundary=\"b-1\"")))
    #expect(parts.count == 2)
    #expect(parts[0].filename == "Shöw.torrent")
    #expect(parts[0].data == torrent)
    #expect(parts[1].name == "paused")
    #expect(String(decoding: parts[1].data, as: UTF8.self) == "true")
}

@Test func webAPIJSONSerializesTypesDeterministically() {
    let v: WebAPIJSON = ["b": 1, "a": .double(0.5), "c": [true, .null, "q\"\n"], "d": .double(2)]
    #expect(v.serialized == #"{"a":0.5,"b":1,"c":[true,null,"q\"\n"],"d":2.0}"#)
}

// MARK: - Auth

@Test func webAPIPasswordHashMatchesPBKDF2Vectors() {
    // RFC 7914 §11 / common PBKDF2-HMAC-SHA256 test vectors.
    let one = WebAPIPasswordHash.derive(password: "password", salt: Data("salt".utf8), iterations: 1)
    #expect(one.map { String(format: "%02x", $0) }.joined() == "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
    let many = WebAPIPasswordHash.derive(password: "password", salt: Data("salt".utf8), iterations: 4096)
    #expect(many.map { String(format: "%02x", $0) }.joined() == "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a")

    let hash = WebAPIPasswordHash(password: "hunter2", iterations: 1000)
    #expect(hash.verify("hunter2"))
    #expect(!hash.verify("hunter3"))
    #expect(!hash.verify(""))
    #expect(hash.salt.count == 16)
    #expect(WebAPIPasswordHash(password: "hunter2", iterations: 1000).hash != hash.hash)   // salted
}

@Test func webAPIConfigRefusesUnsafeListening() {
    var c = WebAPIConfig()
    #expect(c.listenProblem != nil)                 // no password, no bypass
    c.bypassLocalhost = true
    #expect(c.listenProblem == nil)                 // localhost only, bypass
    c.bindAllInterfaces = true
    #expect(c.listenProblem?.contains("password") == true)
    c.password = WebAPIPasswordHash(password: "x", iterations: 1000)
    #expect(c.listenProblem == nil)
}

@Test func webAPIRequiresLoginAndSetsSessionCookie() async throws {
    let router = WebAPIRouter(config: testConfig(), backend: FakeWebAPIBackend(sampleState()))
    #expect(await router.handle(request("GET", "/api/v2/app/version")).status == 403)
    let bad = await router.handle(request("POST", "/api/v2/auth/login", form: [("username", "admin"), ("password", "nope")]))
    #expect(bad.status == 200 && bad.text == "Fails.")
    #expect(bad.header("Set-Cookie") == nil)
    #expect(await router.handle(request("GET", "/api/v2/auth/login")).status == 405)

    let sid = try await login(router)
    #expect(await router.handle(request("GET", "/api/v2/app/version", cookie: sid)).text == "v5.3.1")
    #expect(await router.handle(request("GET", "/api/v2/app/version", cookie: "forged")).status == 403)
    #expect(await router.handle(request("GET", "/api/v2/nope/nothing", cookie: sid)).status == 404)
    // Actions are POST-only.
    #expect(await router.handle(request("GET", "/api/v2/torrents/stop?hashes=all", cookie: sid)).status == 405)

    #expect(await router.handle(request("POST", "/api/v2/auth/logout", cookie: sid)).status == 200)
    #expect(await router.handle(request("GET", "/api/v2/app/version", cookie: sid)).status == 403)
}

@Test func webAPIBansAfterRepeatedFailures() async throws {
    let clock = TestClock()
    let backend = FakeWebAPIBackend(sampleState())
    let router = WebAPIRouter(config: testConfig(), backend: backend, now: { clock.now })
    for _ in 0..<5 {
        let r = await router.handle(request("POST", "/api/v2/auth/login", form: [("username", "admin"), ("password", "x")],
                                            address: "10.0.0.9"))
        #expect(r.text == "Fails.")
    }
    let banned = await router.handle(request("POST", "/api/v2/auth/login", form: [("username", "admin"), ("password", "secret")],
                                             address: "10.0.0.9"))
    #expect(banned.status == 403)
    // Other addresses are unaffected; the ban expires.
    _ = try await login(router)
    clock.advance(601)
    let after = await router.handle(request("POST", "/api/v2/auth/login", form: [("username", "admin"), ("password", "secret")],
                                            address: "10.0.0.9"))
    #expect(after.text == "Ok.")
    #expect(await backend.logs.contains { $0.contains("banned") })
}

@Test func webAPILocalhostBypassAndCSRF() async throws {
    let router = WebAPIRouter(config: testConfig(password: nil, bypass: true), backend: FakeWebAPIBackend(sampleState()))
    let local = await router.handle(request("GET", "/api/v2/app/webapiVersion", headers: [("Host", "localhost:8080")]))
    #expect(local.status == 200 && local.text == "2.11.4")
    // A DNS-rebinding page reaches 127.0.0.1 under its own name: no bypass.
    #expect(await router.handle(request("GET", "/api/v2/app/version", headers: [("Host", "attacker.example:8080")])).status == 403)
    #expect(await router.handle(request("GET", "/api/v2/app/version", headers: [("Host", "192.168.1.5:8080")],
                                        loopback: false, address: "192.168.1.9")).status == 403)
    // Login from a bypassed client succeeds without credentials (qBittorrent behaviour).
    #expect(await router.handle(request("POST", "/api/v2/auth/login", headers: [("Host", "127.0.0.1:8080")])).text == "Ok.")
    // Origin/Referer must match Host.
    let csrf = await router.handle(request("POST", "/api/v2/torrents/stop", form: [("hashes", "all")],
                                           headers: [("Host", "127.0.0.1:8080"), ("Origin", "http://evil.example")]))
    #expect(csrf.status == 401)
    let same = await router.handle(request("POST", "/api/v2/torrents/stop", form: [("hashes", "all")],
                                           headers: [("Host", "127.0.0.1:8080"), ("Referer", "http://127.0.0.1:8080/index.html")]))
    #expect(same.status == 200)
}

// MARK: - Mapping

@Test func webAPIMapsRiptideStatesToQBittorrent() {
    func state(_ t: TorrentStatus) -> String { QBTorrentState(t).rawValue }
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 5, isSeeding: true, isFinished: true, uploadRate: 10)) == "uploading")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 5, isSeeding: true, isFinished: true)) == "stalledUP")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 5, isPaused: true, isAutoManaged: false, isFinished: true)) == "stoppedUP")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 5, isPaused: true, isAutoManaged: true, isFinished: true)) == "queuedUP")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 5, isAutoManaged: false, isFinished: true)) == "forcedUP")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 3, downloadRate: 10)) == "downloading")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 3)) == "stalledDL")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 3, isPaused: true, isAutoManaged: false)) == "stoppedDL")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 3, isPaused: true, isAutoManaged: true)) == "queuedDL")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 3, isAutoManaged: false, downloadRate: 1)) == "forcedDL")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 1)) == "checkingDL")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 1, isFinished: true)) == "checkingUP")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 7)) == "checkingResumeData")
    #expect(state(TorrentStatus(id: "x", name: "", rawState: 2, hasMetadata: false)) == "metaDL")
    #expect(state(TorrentStatus(id: "x", name: "", isMovingStorage: true)) == "moving")
    #expect(state(TorrentStatus(id: "x", name: "", error: "disk full")) == "error")
    #expect(state(TorrentStatus(id: "x", name: "", error: "No such file or directory")) == "missingFiles")
    #expect(QBTorrentState.stoppedUP.name(legacy: true) == "pausedUP")
}

@Test func webAPIVersionFollowsIdentity() {
    #expect(WebAPIVersion(identity: .default).app == "v5.3.1")
    #expect(WebAPIVersion(identity: .default).webAPI == "2.11.4")
    let old = WebAPIVersion(identity: .qBittorrent(4, 6, 7))
    #expect(old.app == "v4.6.7" && old.webAPI == "2.9.3" && old.legacyStateNames)
    #expect(WebAPIVersion(identity: .riptide).app == "v5.3.1")   // non-qBittorrent identities still look like 5.3.1
}

@Test func webAPITorrentsInfoMatchesQBittorrentFields() async throws {
    let router = WebAPIRouter(config: testConfig(), backend: FakeWebAPIBackend(sampleState()))
    let sid = try await login(router)
    let r = await router.handle(request("GET", "/api/v2/torrents/info", cookie: sid))
    #expect(r.header("Content-Type") == "application/json")
    let list = try #require(try json(r) as? [[String: Any]])
    #expect(list.count == 3)
    let seed = try #require(list.first { $0["hash"] as? String == seedID })
    #expect(seed["state"] as? String == "uploading")
    #expect(seed["category"] as? String == "TV")
    #expect(seed["save_path"] as? String == "/Media/TV")
    #expect(seed["content_path"] as? String == "/Media/TV/Show.S01E01.mkv")
    #expect(seed["ratio"] as? Double == 2.5)
    #expect(seed["ratio_limit"] as? Double == -2)
    #expect(seed["max_ratio"] as? Double == 2)         // global limit applies
    #expect(seed["eta"] as? Int == 8_640_000)
    #expect(seed["num_complete"] as? Int == 10)
    #expect(seed["num_leechs"] as? Int == 3)
    #expect(seed["priority"] as? Int == 0)
    #expect(seed["added_on"] as? Int == 1_700_000_000)
    #expect(seed["completion_on"] as? Int == 1_700_000_060)
    // Types as qBittorrent sends them (Sonarr's models are typed).
    let raw = r.text
    #expect(raw.contains("\"progress\":1.0"))
    #expect(raw.contains("\"force_start\":false"))
    #expect(raw.contains("\"seeding_time\":3600"))

    let leech = try #require(list.first { $0["hash"] as? String == leechID })
    #expect(leech["state"] as? String == "stalledDL")
    #expect(leech["priority"] as? Int == 1)
    #expect(leech["amount_left"] as? Int == 3000)
    #expect(leech["dl_limit"] as? Int == 1024)
    #expect(leech["root_path"] as? String == "/Media/Movies/Movie")
    let stopped = try #require(list.first { $0["hash"] as? String == stoppedID })
    #expect(stopped["state"] as? String == "stoppedUP")
    #expect(stopped["max_ratio"] as? Double == -1)
}

@Test func webAPITorrentsInfoFiltersSortsAndPages() async throws {
    let router = WebAPIRouter(config: testConfig(), backend: FakeWebAPIBackend(sampleState()))
    let sid = try await login(router)
    func hashes(_ query: String) async throws -> [String] {
        let r = await router.handle(request("GET", "/api/v2/torrents/info?\(query)", cookie: sid))
        return try #require(try json(r) as? [[String: Any]]).compactMap { $0["hash"] as? String }
    }
    #expect(try await hashes("category=tv") == [seedID, stoppedID])     // case-insensitive, like Riptide groups
    #expect(try await hashes("category=") == [])
    #expect(try await hashes("filter=seeding") == [seedID])
    #expect(try await hashes("filter=completed") == [seedID, stoppedID])
    #expect(try await hashes("filter=stopped") == [stoppedID])
    #expect(try await hashes("filter=downloading") == [leechID])
    #expect(try await hashes("filter=stalled") == [leechID])
    #expect(try await hashes("sort=size&reverse=true") == [leechID, seedID, stoppedID])
    #expect(try await hashes("sort=name") == [leechID, stoppedID, seedID])
    #expect(try await hashes("sort=name&limit=1&offset=1") == [stoppedID])
    #expect(try await hashes("hashes=\(seedID)|\(stoppedID.uppercased())") == [seedID, stoppedID])
}

@Test func webAPIDetailsCategoriesAndSync() async throws {
    let backend = FakeWebAPIBackend(sampleState())
    let router = WebAPIRouter(config: testConfig(), backend: backend)
    let sid = try await login(router)

    #expect(await router.handle(request("GET", "/api/v2/torrents/properties?hash=\(String(repeating: "f", count: 40))", cookie: sid)).status == 404)
    let props = try #require(try json(await router.handle(request("GET", "/api/v2/torrents/properties?hash=\(seedID)", cookie: sid))) as? [String: Any])
    #expect(props["save_path"] as? String == "/Media/TV")
    #expect(props["seeding_time"] as? Int == 3600)

    let trackers = try #require(try json(await router.handle(request("GET", "/api/v2/torrents/trackers?hash=\(seedID)", cookie: sid))) as? [[String: Any]])
    #expect(trackers.count == 4)
    #expect(trackers[0]["url"] as? String == "** [DHT] **")
    #expect(trackers[3]["status"] as? Int == 2)

    let cats = try #require(try json(await router.handle(request("GET", "/api/v2/torrents/categories", cookie: sid))) as? [String: [String: String]])
    #expect(cats["TV"] == ["name": "TV", "savePath": "/Media/TV"])

    let prefs = try #require(try json(await router.handle(request("GET", "/api/v2/app/preferences", cookie: sid))) as? [String: Any])
    #expect(prefs["save_path"] as? String == "/Downloads")
    #expect(prefs["max_ratio_enabled"] as? Bool == true)
    #expect(prefs["temp_path_enabled"] as? Bool == false)
    #expect(prefs["queueing_enabled"] as? Bool == true)
    #expect(prefs["dht"] as? Bool == true)

    let main1 = try #require(try json(await router.handle(request("GET", "/api/v2/sync/maindata?rid=0", cookie: sid))) as? [String: Any])
    let main2 = try #require(try json(await router.handle(request("GET", "/api/v2/sync/maindata?rid=1", cookie: sid))) as? [String: Any])
    #expect(main1["full_update"] as? Bool == true)
    #expect((main2["rid"] as? Int ?? 0) > (main1["rid"] as? Int ?? 0))
    #expect((main1["torrents"] as? [String: Any])?.count == 3)
    #expect((main1["server_state"] as? [String: Any])?["connection_status"] as? String == "connected")

    await backend.setIdentity(.qBittorrent(4, 6, 7))
    #expect(await router.handle(request("GET", "/api/v2/app/version", cookie: sid)).text == "v4.6.7")
    let legacy = await router.handle(request("GET", "/api/v2/torrents/info?hashes=\(stoppedID)", cookie: sid))
    #expect(legacy.text.contains("\"state\":\"pausedUP\""))
}

@Test func webAPIActionsBecomeCommands() async throws {
    let backend = FakeWebAPIBackend(sampleState())
    let router = WebAPIRouter(config: testConfig(), backend: backend)
    let sid = try await login(router)
    func post(_ path: String, _ form: [(String, String)]) async -> WebAPIResponse {
        await router.handle(request("POST", "/api/v2/\(path)", form: form, cookie: sid))
    }

    #expect(await post("torrents/stop", [("hashes", "\(seedID)|\(leechID)")]).status == 200)
    #expect(await post("torrents/resume", [("hashes", "all")]).status == 200)
    #expect(await post("torrents/delete", [("hashes", leechID), ("deleteFiles", "true")]).status == 200)
    #expect(await post("torrents/setForceStart", [("hashes", seedID), ("value", "true")]).status == 200)
    #expect(await post("torrents/setCategory", [("hashes", seedID), ("category", "Nope")]).status == 409)
    #expect(await post("torrents/setCategory", [("hashes", seedID), ("category", "movies")]).status == 200)
    #expect(await post("torrents/createCategory", [("category", "TV")]).status == 409)
    #expect(await post("torrents/createCategory", [("category", "tv")]).status == 200)     // no-op: group "TV" exists
    #expect(await post("torrents/createCategory", [("category", "tv-sonarr"), ("savePath", "/Media/Sonarr")]).status == 200)
    #expect(await post("torrents/createCategory", [("category", "")]).status == 400)
    #expect(await post("torrents/topPrio", [("hashes", leechID)]).status == 200)
    #expect(await post("torrents/setShareLimits", [("hashes", seedID), ("ratioLimit", "nan")]).status == 400)
    #expect(await post("torrents/add", [("urls", seedID), ("ratioLimit", "inf")]).status == 400)
    #expect(await post("torrents/setShareLimits", [("hashes", seedID), ("ratioLimit", "1.5"), ("seedingTimeLimit", "-2"),
                                                  ("inactiveSeedingTimeLimit", "-1")]).status == 200)
    #expect(await post("torrents/setUploadLimit", [("hashes", seedID), ("limit", "51200")]).status == 200)
    #expect(await post("torrents/setLocation", [("hashes", seedID), ("location", "relative/path")]).status == 400)
    #expect(await post("transfer/toggleSpeedLimitsMode", []).status == 200)
    #expect(await post("app/setPreferences", [("json", #"{"dl_limit": 102400, "max_ratio_enabled": false, "listen_port": 1}"#)]).status == 200)

    var base = EngineSettings()
    base.altSpeedEnabled = false
    base.dhtEnabled = false
    var expectedPrefs = WebAPISettingsUpdate()
    expectedPrefs.downloadLimit = 102400
    expectedPrefs.maxRatioEnabled = false
    var toggle = WebAPISettingsUpdate()
    toggle.altSpeedEnabled = true
    #expect(await backend.commands == [
        .stop([seedID, leechID]),
        .start([seedID, leechID, stoppedID]),
        .delete([leechID], deleteFiles: true),
        .setForceStart([seedID], true),
        .setCategory([seedID], "movies"),
        .createCategory(name: "tv-sonarr", savePath: "/Media/Sonarr"),
        .queue([leechID], .top),
        .setShareLimits([seedID], ratio: 1.5, inactiveMinutes: -1),
        .setSpeedLimits([seedID], download: nil, upload: 51200),
        .updateSettings(toggle),
        .updateSettings(expectedPrefs),     // listen_port is not remotely editable
    ])
    var applied = base
    expectedPrefs.apply(to: &applied)
    #expect(applied.downloadLimitEnabled && applied.downloadLimitKBps == 100 && !applied.ratioLimitEnabled)
}

@Test func webAPIQueueAndFilePriorityRules() async throws {
    var state = sampleState()
    state.settings.downloadQueueEnabled = false
    let backend = FakeWebAPIBackend(state)
    await backend.setFiles([
        TorrentFile(index: 0, path: "Movie/a.mkv", size: 10, downloaded: 0, priority: 4),
        TorrentFile(index: 2, path: "Movie/b.nfo", size: 1, downloaded: 1, priority: 0),   // index 1 is a pad file
        TorrentFile(index: 3, path: "Movie/c.srt", size: 1, downloaded: 0, priority: 7),
    ], for: leechID)
    let router = WebAPIRouter(config: testConfig(), backend: backend)
    let sid = try await login(router)
    func post(_ path: String, _ form: [(String, String)]) async -> WebAPIResponse {
        await router.handle(request("POST", "/api/v2/\(path)", form: form, cookie: sid))
    }
    #expect(await post("torrents/topPrio", [("hashes", leechID)]).status == 409)
    #expect(await post("torrents/filePrio", [("hash", leechID), ("id", "1|2"), ("priority", "1")]).status == 200)
    #expect(await post("torrents/filePrio", [("hash", leechID), ("id", "0"), ("priority", "3")]).status == 400)
    #expect(await post("torrents/filePrio", [("hash", leechID), ("id", "5"), ("priority", "7")]).status == 409)
    #expect(await backend.commands == [.setFilePriority(leechID, files: [2, 3], priority: 4)])

    let files = try #require(try json(await router.handle(request("GET", "/api/v2/torrents/files?hash=\(leechID)", cookie: sid))) as? [[String: Any]])
    #expect(files.map { $0["index"] as? Int } == [0, 1, 2])
    #expect(files.map { $0["priority"] as? Int } == [1, 0, 7])
    #expect(files[1]["name"] as? String == "Movie/b.nfo")
}

@Test func webAPIAddParsesURLsFilesAndOptions() async throws {
    let backend = FakeWebAPIBackend(sampleState())
    let fetched = Data("d4:infod4:name1:xee".utf8)
    let router = WebAPIRouter(config: testConfig(), backend: backend, fetchTorrent: { url in
        #expect(url.host == "127.0.0.1")
        return fetched
    })
    let sid = try await login(router)
    let magnet = "magnet:?xt=urn:btih:\(seedID)&dn=Show"
    let r = await router.handle(request("POST", "/api/v2/torrents/add", form: [
        ("urls", "\(magnet)\n\(leechID)\nhttp://127.0.0.1:1/file.torrent\nnot a url"), ("category", "tv-sonarr"),
        ("stopped", "true"), ("savepath", "/Media/Sonarr"), ("ratioLimit", "2"), ("addToTopOfQueue", "true"),
    ], cookie: sid))
    #expect(r.text == "Ok.")
    let add = try #require(await backend.adds.first)
    #expect(add.sources == [.magnet(magnet), .magnet("magnet:?xt=urn:btih:\(leechID)"), .torrentFile(fetched, name: "file.torrent")])
    #expect(add.category == "tv-sonarr")
    #expect(add.start == false)
    #expect(add.savePath == "/Media/Sonarr")
    #expect(add.ratioLimit == 2)
    #expect(add.addToTopOfQueue)

    let empty = await router.handle(request("POST", "/api/v2/torrents/add", form: [("urls", "nonsense")], cookie: sid))
    #expect(empty.text == "Fails.")
}

// MARK: - End to end

@Test func webAPIServesRealHTTPOnLoopback() async throws {
    let backend = FakeWebAPIBackend(sampleState())
    let router = WebAPIRouter(config: testConfig(), backend: backend)
    let listener = WebAPIListener { await router.handle($0) }
    let port = try await listener.start(port: 0, bind: .loopback)
    #expect(port > 0)
    let base = "http://127.0.0.1:\(port)/api/v2"

    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.timeoutIntervalForRequest = 10
    let session = URLSession(configuration: config)
    func send(_ path: String, method: String = "GET", body: Data? = nil, contentType: String? = nil,
              cookie: String? = nil) async throws -> (Int, String, HTTPURLResponse) {
        var req = URLRequest(url: URL(string: base + path)!)
        req.httpMethod = method
        req.httpBody = body
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let cookie { req.setValue("SID=\(cookie)", forHTTPHeaderField: "Cookie") }
        let (data, response) = try await session.data(for: req)
        let http = try #require(response as? HTTPURLResponse)
        return (http.statusCode, String(decoding: data, as: UTF8.self), http)
    }
    let form = "application/x-www-form-urlencoded"

    #expect(try await send("/app/version").0 == 403)
    #expect(try await send("/auth/login", method: "POST", body: Data("username=admin&password=wrong".utf8), contentType: form).1 == "Fails.")
    let (status, text, http) = try await send("/auth/login", method: "POST", body: Data("username=admin&password=secret".utf8), contentType: form)
    #expect(status == 200 && text == "Ok.")
    let setCookie = try #require(http.value(forHTTPHeaderField: "Set-Cookie"))
    let sid = try #require(setCookie.split(separator: ";").first?.split(separator: "=", maxSplits: 1).last.map(String.init))

    #expect(try await send("/app/version", cookie: sid).1 == "v5.3.1")
    let info = try await send("/torrents/info?category=TV", cookie: sid)
    #expect(info.0 == 200)
    #expect(try #require(try JSONSerialization.jsonObject(with: Data(info.1.utf8)) as? [[String: Any]]).count == 2)

    // Sonarr-style multipart upload of a .torrent file.
    let torrent = Data([0x64, 0x0D, 0x0A, 0x2D, 0x2D, 0x00, 0xFF, 0x65])
    var body = Data("--XyZ\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"a.torrent\"\r\nContent-Type: application/x-bittorrent\r\n\r\n".utf8)
    body.append(torrent)
    body.append(Data("\r\n--XyZ\r\nContent-Disposition: form-data; name=\"category\"\r\n\r\ntv-sonarr\r\n--XyZ--\r\n".utf8))
    let added = try await send("/torrents/add", method: "POST", body: body, contentType: "multipart/form-data; boundary=XyZ", cookie: sid)
    #expect(added.0 == 200 && added.1 == "Ok.")
    let add = try #require(await backend.adds.first)
    #expect(add.sources == [.torrentFile(torrent, name: "a.torrent")])
    #expect(add.category == "tv-sonarr")

    #expect(try await send("/torrents/pause", method: "POST", body: Data("hashes=all".utf8), contentType: form, cookie: sid).0 == 200)
    #expect(await backend.commands == [.stop([seedID, leechID, stoppedID])])

    // A second server can't take the same port; the error names the problem.
    let other = WebAPIListener { _ in .text("") }
    do {
        _ = try await other.start(port: port, bind: .loopback)
        Issue.record("second listener started on a busy port")
        await other.stop()
    } catch {
        #expect(WebAPIListener.describe(error, port: port).contains("already in use"))
    }

    await listener.stop()
    await #expect(throws: (any Error).self) { _ = try await send("/app/version", cookie: sid) }
}
