import Foundation
import Testing
@testable import TorrentKit

struct ShortcutsTests {
    let hash = "0123456789abcdef0123456789abcdef01234567"

    private func parse(_ s: String) -> ParsedURLCommand? { URLCommandParser.parse(URL(string: s)!) }

    private func command(_ s: String) -> URLCommand? {
        guard let p = parse(s), case .success(let c) = p.result else { return nil }
        return c
    }

    private func error(_ s: String) -> String? {
        guard let p = parse(s), case .failure(let e) = p.result else { return nil }
        return e.message
    }

    // MARK: Command words

    @Test func simpleCommands() {
        #expect(command("riptide://pause-all") == .pauseAll(group: nil))
        #expect(command("riptide://resume-all") == .resumeAll(group: nil))
        #expect(command("riptide://start-all") == .resumeAll(group: nil))
        #expect(command("riptide://stop-all") == .pauseAll(group: nil))
        #expect(command("riptide://open") == .open)
        #expect(command("riptide://show") == .open)
        #expect(command("riptide://stats") == .stats)
        #expect(command("riptide://speeds") == .speeds)
        #expect(parse("riptide://Pause-All")?.name == "pause-all")
        #expect(command("RIPTIDE://PAUSE-ALL") == .pauseAll(group: nil))
    }

    @Test func alternativeURLForms() {
        #expect(command("riptide:pause-all") == .pauseAll(group: nil))
        #expect(command("riptide://x-callback-url/resume-all") == .resumeAll(group: nil))
        #expect(command("riptide://x-callback-url/turtle?on=1") == .speedLimit(.on))
    }

    @Test func notOurs() {
        #expect(parse("riptide://connectivity/test") == nil)
        #expect(parse("riptide://settings/network") == nil)
        #expect(parse("riptide://window/open") == nil)
        #expect(parse("riptide://frobnicate") == nil)
        #expect(parse("riptide://x-callback-url") == nil)
        #expect(parse("magnet:?xt=urn:btih:\(hash)") == nil)
        #expect(parse("https://example.com/pause-all") == nil)
    }

    @Test func groupFilter() {
        #expect(command("riptide://pause-all?group=Filme") == .pauseAll(group: "Filme"))
        #expect(command("riptide://resume-all?group=My%20Shows") == .resumeAll(group: "My Shows"))
        #expect(command("riptide://pause-all?group=%20%20") == .pauseAll(group: nil))
        #expect(error("riptide://pause-all?group=a%0Ab") != nil)
        #expect(error("riptide://pause-all?group=\(String(repeating: "x", count: 101))") != nil)
    }

    // MARK: Toggles

    @Test func toggles() {
        #expect(command("riptide://turtle?on=1") == .speedLimit(.on))
        #expect(command("riptide://turtle?on=0") == .speedLimit(.off))
        #expect(command("riptide://turtle?on=toggle") == .speedLimit(.toggle))
        #expect(command("riptide://turtle") == .speedLimit(.toggle))
        #expect(command("riptide://turtle?on=") == .speedLimit(.toggle))
        #expect(command("riptide://turtle?on=TRUE") == .speedLimit(.on))
        #expect(command("riptide://turtle?on=off") == .speedLimit(.off))
        #expect(command("riptide://turtle/on") == .speedLimit(.on))
        #expect(command("riptide://speed-limit?on=yes") == .speedLimit(.on))
        #expect(command("riptide://alt-speed?on=no") == .speedLimit(.off))
        #expect(command("riptide://prioritize-downloads?on=1") == .prioritizeDownloads(.on))
        #expect(command("riptide://prioritize-downloads?on=0") == .prioritizeDownloads(.off))
        #expect(command("riptide://prioritize-downloads") == .prioritizeDownloads(.toggle))
        #expect(error("riptide://turtle?on=maybe")?.contains("maybe") == true)
        #expect(error("riptide://prioritize-downloads?on=2") != nil)
    }

    @Test func switchResolves() {
        #expect(SwitchAction.on.resolve(current: false))
        #expect(SwitchAction.on.resolve(current: true))
        #expect(!SwitchAction.off.resolve(current: true))
        #expect(SwitchAction.toggle.resolve(current: false))
        #expect(!SwitchAction.toggle.resolve(current: true))
        #expect(SwitchAction(parameter: nil) == .toggle)
        #expect(SwitchAction(parameter: "nope") == nil)
    }

    // MARK: Per-torrent

    @Test func pauseAndResumeByHash() {
        let upper = hash.uppercased()
        #expect(command("riptide://pause?hash=\(upper)") == .pause(ids: [hash]))
        let v2 = String(repeating: "ab", count: 32)
        #expect(command("riptide://pause?hash=\(hash),\(v2),\(hash)") == .pause(ids: [hash, v2]))
        #expect(command("riptide://resume?id=\(hash)") == .resume(ids: [hash], force: false))
        #expect(command("riptide://start?hash=\(hash)&force=1") == .resume(ids: [hash], force: true))
        #expect(error("riptide://pause") != nil)
        #expect(error("riptide://pause?hash=xyz") != nil)
        #expect(error("riptide://resume?hash=\(hash)&force=maybe") != nil)
    }

    // MARK: Add

    @Test func addEncodedMagnet() throws {
        let magnet = "magnet:?xt=urn:btih:\(hash)&dn=My%20Movie&tr=http%3A%2F%2Ftracker.example%2Fannounce%3Fpasskey%3Dabc"
        let encoded = try #require(magnet.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let c = command("riptide://add?url=\(encoded)&group=Filme&paused=1")
        #expect(c == .add(AddTorrentCommand(source: .magnet(magnet), group: "Filme", paused: true)))
    }

    @Test func addMagnetEncodedByURLComponents() throws {
        let magnet = "magnet:?xt=urn:btih:\(hash)&dn=Show&tr=udp://tracker.example:1337/announce"
        var comps = URLComponents(string: "riptide://add")!
        comps.queryItems = [URLQueryItem(name: "url", value: magnet), URLQueryItem(name: "group", value: "Seriale")]
        let p = try #require(URLCommandParser.parse(comps.url!))
        #expect(p.result == .success(.add(AddTorrentCommand(source: .magnet(magnet), group: "Seriale"))))
    }

    @Test func addUnencodedMagnetIsReassembled() {
        let url = "riptide://add?url=magnet:?xt=urn:btih:\(hash)&dn=My%20Movie&tr=http%3A%2F%2Ft.example%2Fa&group=Filme&paused=0"
        let expected = "magnet:?xt=urn:btih:\(hash)&dn=My%20Movie&tr=http%3A%2F%2Ft.example%2Fa"
        #expect(command(url) == .add(AddTorrentCommand(source: .magnet(expected), group: "Filme", paused: false)))
    }

    @Test func addMagnetVariants() {
        let base32 = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
        #expect(command("riptide://add?magnet=magnet%3A%3Fxt%3Durn%3Abtih%3A\(base32)")
            == .add(AddTorrentCommand(source: .magnet("magnet:?xt=urn:btih:\(base32)"))))
        let v2 = "1220" + String(repeating: "c", count: 64)
        #expect(command("riptide://add?url=magnet%3A%3Fxt%3Durn%3Abtmh%3A\(v2)")
            == .add(AddTorrentCommand(source: .magnet("magnet:?xt=urn:btmh:\(v2)"))))
    }

    @Test func addRemoteAndLocalTorrents() {
        #expect(command("riptide://add?url=https%3A%2F%2Fexample.com%2Fdownload.php%3Fid%3D5%26passkey%3Dabc")
            == .add(AddTorrentCommand(source: .remoteTorrent(URL(string: "https://example.com/download.php?id=5&passkey=abc")!))))
        // Unencoded: the passkey would otherwise be lost.
        #expect(command("riptide://add?url=https://example.com/dl.php?id=5&passkey=abc&group=Filme")
            == .add(AddTorrentCommand(source: .remoteTorrent(URL(string: "https://example.com/dl.php?id=5&passkey=abc")!),
                                      group: "Filme")))
        #expect(command("riptide://add?url=http%3A%2F%2Fexample.com%2Fa.torrent")
            == .add(AddTorrentCommand(source: .remoteTorrent(URL(string: "http://example.com/a.torrent")!))))
        #expect(command("riptide://add?url=file%3A%2F%2F%2Ftmp%2Fa.torrent")
            == .add(AddTorrentCommand(source: .localTorrent(URL(fileURLWithPath: "/tmp/a.torrent")))))
        #expect(command("riptide://add?url=%2Ftmp%2Fb.torrent")
            == .add(AddTorrentCommand(source: .localTorrent(URL(fileURLWithPath: "/tmp/b.torrent")))))
    }

    @Test func addRejectsBadInput() {
        #expect(error("riptide://add")?.contains("url=") == true)
        #expect(error("riptide://add?url=") != nil)
        #expect(error("riptide://add?url=magnet%3A%3Fdn%3DNoHash") != nil)
        #expect(error("riptide://add?url=magnet%3A%3Fxt%3Durn%3Abtih%3Aabc") != nil)
        #expect(error("riptide://add?url=magnet%3A%3Fxt%3Durn%3Abtih%3A\(hash)zz") != nil)
        #expect(error("riptide://add?url=ftp%3A%2F%2Fexample.com%2Fa.torrent") != nil)
        #expect(error("riptide://add?url=javascript%3Aalert(1)") != nil)
        #expect(error("riptide://add?url=file%3A%2F%2F%2Fetc%2Fpasswd") != nil)
        #expect(error("riptide://add?url=https%3A%2F%2F") != nil)
        #expect(error("riptide://add?url=magnet%3A%3Fxt%3Durn%3Abtih%3A\(hash)&paused=perhaps") != nil)
    }

    @Test func torrentSourceForIntents() throws {
        #expect(try URLCommandParser.torrentSource("  magnet:?xt=urn:btih:\(hash)\n") == .magnet("magnet:?xt=urn:btih:\(hash)"))
        #expect(throws: URLCommandError.self) { try URLCommandParser.torrentSource("not a link") }
        #expect(throws: URLCommandError.self) { try URLCommandParser.torrentSource(String(repeating: "a", count: 70_000)) }
    }

    // MARK: x-callback-url

    @Test func callbacks() throws {
        let p = try #require(parse("riptide://speeds?x-success=shortcuts%3A%2F%2Fx-callback-url%2Fic-success%2F42&x-error=shortcuts%3A%2F%2Fx-callback-url%2Fic-error%2F42"))
        #expect(p.result == .success(.speeds))
        #expect(p.callback.success == URL(string: "shortcuts://x-callback-url/ic-success/42"))
        #expect(p.callback.error == URL(string: "shortcuts://x-callback-url/ic-error/42"))

        // Shortcuts' "Open X-Callback URL" appends the parameters unencoded.
        let q = try #require(parse("riptide://turtle?on=1&x-success=shortcuts://x-callback-url/ic-success/7"))
        #expect(q.result == .success(.speedLimit(.on)))
        #expect(q.callback.success == URL(string: "shortcuts://x-callback-url/ic-success/7"))
    }

    @Test func dangerousCallbacksAreRejected() throws {
        for target in ["file:///Applications/Calculator.app", "riptide://pause-all", "javascript:alert(1)", "smb://server/share"] {
            let encoded = try #require(target.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
            let p = try #require(parse("riptide://speeds?x-success=\(encoded)"))
            #expect(p.callback.success == nil)
            guard case .failure = p.result else { Issue.record("accepted \(target)"); continue }
        }
    }

    @Test func callbackURLsAreEncoded() {
        let cb = XCallback(success: URL(string: "shortcuts://x-callback-url/ic-success/1?a=b")!,
                           error: URL(string: "app://cb")!)
        let ok = cb.successURL([("summary", "↓ 1 MB/s · ↑ 2 KB/s"), ("x", "a&b=c+d")])!.absoluteString
        #expect(ok == "shortcuts://x-callback-url/ic-success/1?a=b&summary=%E2%86%93%201%20MB%2Fs%20%C2%B7%20%E2%86%91%202%20KB%2Fs&x=a%26b%3Dc%2Bd")
        #expect(cb.errorURL(message: "No group named X")?.absoluteString == "app://cb?errorCode=1&errorMessage=No%20group%20named%20X")
        #expect(XCallback().successURL() == nil)
        #expect(XCallback().isEmpty)
    }

    @Test func speedSummary() {
        let s = TransferSpeeds(download: 0, upload: 0, active: 0, total: 1)
        #expect(s.summary.hasSuffix("0 of 1 torrent active"))
        let t = TransferSpeeds(download: 2_000_000, upload: 1000, active: 3, total: 74)
        #expect(t.summary.contains("3 of 74 torrents active"))
        #expect(t.callbackItems.first { $0.0 == "download" }?.1 == "2000000")
        #expect(t.callbackItems.first { $0.0 == "upload" }?.1 == "1000")
    }
}
