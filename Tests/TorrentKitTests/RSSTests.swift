import Foundation
import Testing
@testable import TorrentKit

private let passkey = "0123456789abcdef0123456789abcdef"

private func parse(_ xml: String) throws -> RSSParser.Feed {
    try RSSParser.parse(Data(xml.utf8), now: Date(timeIntervalSince1970: 1_800_000_000))
}

struct RSSParserTests {
    @Test func rss2PrivateTrackerFeed() throws {
        // FileList-style: the passkey'd download URL is the <link>, the size lives in the description.
        let feed = try parse("""
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
          <channel>
            <title>FileList.io RSS</title>
            <image><title>Logo</title><url>https://filelist.io/logo.png</url></image>
            <item>
              <title>Show.Name.S01E05.1080p.WEB.h264-GRP</title>
              <link>https://filelist.io/download.php?id=901&amp;passkey=\(passkey)</link>
              <description><![CDATA[Category: <b>Seriale HD</b><br/>Size: 1,37 GB<br/>Added: today]]></description>
              <pubDate>Sun, 06 Dec 2026 10:15:00 +0200</pubDate>
              <media:title>Not the title</media:title>
            </item>
            <item>
              <title>Movie &amp; Sequel 2026 2160p</title>
              <link>https://filelist.io/download.php?id=902&amp;passkey=\(passkey)</link>
              <guid isPermaLink="false">fl-902</guid>
              <pubDate>Sat, 5 Dec 2026 08:00:00 GMT</pubDate>
              <enclosure url="https://filelist.io/download.php?id=902&amp;passkey=\(passkey)" type="application/x-bittorrent" length="48213"/>
            </item>
          </channel>
        </rss>
        """)
        #expect(feed.title == "FileList.io RSS")
        #expect(feed.items.count == 2)
        let a = feed.items[0]
        #expect(a.title == "Show.Name.S01E05.1080p.WEB.h264-GRP")
        #expect(a.downloadSource == .torrentURL("https://filelist.io/download.php?id=901&passkey=\(passkey)"))
        #expect(a.size == Int64(1.37 * 1_073_741_824))
        #expect(a.summary == "Category: Seriale HD\nSize: 1,37 GB\nAdded: today")
        #expect(a.published == ISO8601DateFormatter().date(from: "2026-12-06T08:15:00Z"))
        // No guid: the id is the link without its passkey, so a passkey reset doesn't make items "new".
        #expect(a.id == "https://filelist.io/download.php?id=901")
        #expect(!a.read)

        let b = feed.items[1]
        #expect(b.title == "Movie & Sequel 2026 2160p")
        #expect(b.id == "fl-902")
        #expect(b.enclosure?.type == "application/x-bittorrent")
        #expect(b.size == nil, "a 48 KB enclosure is the .torrent file, not the content")
        #expect(b.published == ISO8601DateFormatter().date(from: "2026-12-05T08:00:00Z"))
    }

    @Test func atomFeed() throws {
        let feed = try parse("""
        <?xml version="1.0" encoding="utf-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title type="text">Tracker Atom</title>
          <link rel="self" href="https://tracker.example/atom"/>
          <entry>
            <title>Another.Show.2x07.720p</title>
            <id>urn:uuid:1225c695-cfb8-4ebb-aaaa-80da344efa6a</id>
            <link rel="alternate" href="https://tracker.example/details/77"/>
            <link rel="enclosure" type="application/x-bittorrent" length="734003200" href="https://tracker.example/get/77.torrent"/>
            <updated>2026-12-01T12:00:00Z</updated>
            <published>2026-11-30T18:30:00.250Z</published>
            <summary type="html">&lt;p&gt;Total size: 700 MiB&lt;/p&gt;</summary>
          </entry>
        </feed>
        """)
        #expect(feed.title == "Tracker Atom")
        let e = try #require(feed.items.first)
        #expect(e.title == "Another.Show.2x07.720p")
        #expect(e.guid == "urn:uuid:1225c695-cfb8-4ebb-aaaa-80da344efa6a")
        #expect(e.link == "https://tracker.example/details/77")
        #expect(e.downloadSource == .torrentURL("https://tracker.example/get/77.torrent"))
        #expect(e.size == 734_003_200)
        #expect(e.summary == "Total size: 700 MiB")
        #expect(e.published.map { Int($0.timeIntervalSince1970) } == Int(ISO8601DateFormatter().date(from: "2026-11-30T18:30:00Z")!.timeIntervalSince1970))
    }

    @Test func torrentNamespaceAndMagnets() throws {
        let feed = try parse("""
        <rss version="2.0" xmlns:torrent="http://xmlns.ezrss.it/0.1/" xmlns:nyaa="https://nyaa.si/xmlns/nyaa">
          <channel><title>Public</title>
            <item>
              <title>Show S02E01 720p</title>
              <link>https://public.example/torrent/1</link>
              <enclosure url="https://public.example/1.torrent" length="1" type="application/x-bittorrent"/>
              <torrent:contentLength>1500000000</torrent:contentLength>
              <torrent:infoHash>0123456789ABCDEF0123456789ABCDEF01234567</torrent:infoHash>
              <torrent:magnetURI><![CDATA[magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Show]]></torrent:magnetURI>
            </item>
            <item>
              <title>Magnet in link</title>
              <link>magnet:?xt=urn:btih:MFRGGZDFMZTWQ2LKNNWG23TPOBYXE43U&amp;dn=x&amp;tr=https%3A%2F%2Ft.example%2Fannounce</link>
              <guid>m-2</guid>
            </item>
            <item>
              <title>Magnet enclosure</title>
              <enclosure url="magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" type="application/x-bittorrent"/>
              <nyaa:size>1.2 GiB</nyaa:size>
            </item>
            <item>
              <title>Nyaa style</title>
              <link>https://nyaa.example/download/3.torrent</link>
              <nyaa:infoHash>bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb</nyaa:infoHash>
            </item>
          </channel>
        </rss>
        """)
        #expect(feed.items.count == 4)
        let a = feed.items[0]
        #expect(a.infoHash == "0123456789abcdef0123456789abcdef01234567")
        #expect(a.size == 1_500_000_000)
        #expect(a.downloadSource == .magnet("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Show"))

        let b = feed.items[1]
        #expect(b.link == nil)
        #expect(b.magnet?.hasPrefix("magnet:?xt=urn:btih:MFRG") == true)
        // Base32 info-hashes are normalized to hex ("abcdefghijklmnopqrst" in base32).
        #expect(b.infoHash == "6162636465666768696a6b6c6d6e6f7071727374")

        let c = feed.items[2]
        #expect(c.enclosure == nil)
        #expect(c.infoHash == String(repeating: "a", count: 40))
        #expect(c.size == Int64(1.2 * 1_073_741_824))
        #expect(c.id == String(repeating: "a", count: 40), "no guid or link: the info-hash identifies it")

        #expect(feed.items[3].infoHash == String(repeating: "b", count: 40))
    }

    @Test func rdfAndOddDates() throws {
        let feed = try parse("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/"
                 xmlns:dc="http://purl.org/dc/elements/1.1/">
          <channel><title>RDF</title></channel>
          <item><title>One</title><link>https://x.example/1</link><dc:date>2026-12-01T10:00:00+01:00</dc:date></item>
          <item><title>Two</title><link>https://x.example/2</link><pubDate>2026-12-02 10:00:00</pubDate></item>
          <item><title>Three</title><link>https://x.example/3</link><pubDate>Wed, 02 Dec 26 10:00:00 EST</pubDate></item>
        </rdf:RDF>
        """)
        #expect(feed.title == "RDF")
        #expect(feed.items.map(\.title) == ["One", "Two", "Three"])
        #expect(feed.items[0].published == ISO8601DateFormatter().date(from: "2026-12-01T09:00:00Z"))
        #expect(feed.items[1].published == ISO8601DateFormatter().date(from: "2026-12-02T10:00:00Z"))
        #expect(feed.items[2].published == ISO8601DateFormatter().date(from: "2026-12-02T15:00:00Z"))
    }

    @Test func toleratesSloppyTrackerXML() throws {
        // HTML entities and bare & aren't valid XML; CDATA content must stay untouched.
        let feed = try parse("""
        <rss version="2.0"><channel><title>Sloppy&nbsp;Tracker</title>
          <item>
            <title>Film&nbsp;&ndash; Director&#39;s Cut &copy; 2026</title>
            <link>https://t.example/download.php?id=5&passkey=\(passkey)</link>
            <guid>https://t.example/details.php?id=5&amp;hit=1</guid>
          </item>
          <item>
            <title><![CDATA[Tom & Jerry&nbsp;S01E01]]></title>
            <link><![CDATA[https://t.example/download.php?id=6&passkey=\(passkey)]]></link>
            <description>Size: 1 GB &unknownentity; &amp; more</description>
          </item>
          <item><title>Show &lt;Uncut&gt;</title><link>https://t.example/7</link></item>
        </channel></rss>
        """)
        #expect(feed.title == "Sloppy\u{a0}Tracker")
        #expect(feed.items.count == 3)
        #expect(feed.items[2].title == "Show <Uncut>", "titles are text, not HTML")
        #expect(feed.items[0].title == "Film – Director's Cut © 2026")
        #expect(feed.items[0].link == "https://t.example/download.php?id=5&passkey=\(passkey)")
        #expect(feed.items[0].id == "https://t.example/details.php?id=5&hit=1")
        #expect(feed.items[1].title == "Tom & Jerry S01E01")
        #expect(feed.items[1].link == "https://t.example/download.php?id=6&passkey=\(passkey)")
        #expect(feed.items[1].id == "https://t.example/download.php?id=6")
        #expect(feed.items[1].summary == "Size: 1 GB &unknownentity; & more")
        #expect(feed.items[1].size == 1_073_741_824)
    }

    @Test func rejectsNonFeeds() {
        #expect(throws: RSSParser.ParseError.self) { try parse("<html><body>Invalid passkey</body></html>") }
        #expect(throws: RSSParser.ParseError.self) { try parse("not xml at all") }
    }

    @Test func sizesInText() {
        #expect(RSSSizeText.labeled("Seeders: 5, Size: 4.2 GB, Leechers: 1") == Int64(4.2 * 1_073_741_824))
        #expect(RSSSizeText.labeled("Mărime: 700 MB") == Int64(700 * 1_048_576))
        #expect(RSSSizeText.single("x264 · 1,234.5 MB") == Int64(1234.5 * 1_048_576))
        #expect(RSSSizeText.single("700 MB or 1.4 GB") == nil, "ambiguous")
        #expect(RSSSizeText.single("1080p release") == nil)
    }
}

struct RSSFilterTests {
    @Test func wildcards() throws {
        let title = "Show.Name.S01E05.1080p.WEB.h264-GRP"
        func m(_ e: String) throws -> Bool { try RSSTextFilter(e, regex: false).matches(title) }
        #expect(try m("show 1080p"), "whitespace = AND, any order, case-insensitive")
        #expect(try m("1080p show"))
        #expect(try !m("show 720p"))
        #expect(try m("show*1080p"))
        #expect(try !m("1080p*show"), "* keeps the order")
        #expect(try m("S01E0?"))
        #expect(try m("other | show.name"), "| = OR")
        #expect(try !m("other | thing"))
        #expect(try m("*"))
        #expect(try !m(""), "empty matches nothing")
        #expect(try m("show.name"), "dots are literal")
        #expect(try !m("show.nam."))
        #expect(try !m("(GRP)"), "regex characters are literal in wildcard mode")
    }

    @Test func regex() throws {
        let title = "Show.Name.S01E05.1080p.WEB.h264-GRP"
        #expect(try RSSTextFilter(#"^show\.name\.s\d+e\d+"#, regex: true).matches(title))
        #expect(try !RSSTextFilter(#"720p|2160p"#, regex: true).matches(title))
        #expect(throws: RSSTextFilter.InvalidExpression.self) { try RSSTextFilter("(unclosed", regex: true) }
    }

    @Test func ruleFilters() {
        var rule = RSSRule(name: "Show", mustContain: "show 1080p", mustNotContain: "hdr | dv")
        #expect(RSSRuleMatcher(rule).matchesFilters("Show.S01E01.1080p.WEB"))
        #expect(!RSSRuleMatcher(rule).matchesFilters("Show.S01E01.1080p.HDR.WEB"))
        rule.episodeFilter = "S01E02-"
        #expect(!RSSRuleMatcher(rule).matchesFilters("Show.S01E01.1080p.WEB"))
        #expect(RSSRuleMatcher(rule).matchesFilters("Show.S01E02.1080p.WEB"))
        #expect(!RSSRuleMatcher(rule).matchesFilters("Show.1080p.Special"), "no episode number: filter rejects")
        rule.useRegex = true
        rule.mustContain = "(bad"
        #expect(RSSRuleMatcher(rule).error != nil)
        #expect(!RSSRuleMatcher(rule).matchesFilters("Show.S01E02.1080p.WEB"))
    }
}

struct RSSEpisodeTests {
    @Test func extractsEpisodes() {
        func keys(_ t: String) -> [String] { RSSEpisode.parse(t)?.keys ?? [] }
        #expect(keys("Show.Name.S01E05.1080p") == ["S01E05"])
        #expect(keys("show s1e5 720p") == ["S01E05"])
        #expect(keys("Show.S01E05E06.720p") == ["S01E05", "S01E06"])
        #expect(keys("Show.S01E05-E07.720p") == ["S01E05", "S01E06", "S01E07"])
        #expect(keys("Show.S01E05-06.720p") == ["S01E05", "S01E06"])
        #expect(keys("Show.S01E05-1080p") == ["S01E05"], "a resolution isn't an episode range")
        #expect(keys("Show - 3x12 - Title [720p]") == ["S03E12"])
        #expect(keys("Show.1920x1080.Sample") == [])
        #expect(keys("Show.S02.1080p.BluRay") == ["S02"])
        #expect(keys("Show Season 4 Complete") == ["S04"])
        #expect(keys("Late.Show.2026.12.04.Guest.720p") == ["2026-12-04"])
        #expect(keys("Movie.2026.1080p.WEB") == [])
        #expect(RSSEpisode.isRepack("Show.S01E05.REPACK.1080p"))
        #expect(RSSEpisode.isRepack("Show.S01E05.PROPER.720p"))
        #expect(RSSEpisode.isRepack("Show.S01E05.Repack2.720p"))
        #expect(!RSSEpisode.isRepack("Show.S01E05.Unrepackaged.720p"))
    }

    @Test func parsesFilters() throws {
        let p = { (s: Int, e: Int) in RSSEpisodeFilter.Point(season: s, episode: e) }
        #expect(try RSSEpisodeFilter("S01E01-").terms == [.init(lower: p(1, 1), upper: nil)])
        #expect(try RSSEpisodeFilter("1x01-1x10;2x").terms == [
            .init(lower: p(1, 1), upper: p(1, 10)),
            .init(lower: p(2, 0), upper: p(2, Int.max)),
        ])
        // qBittorrent: bare numbers continue the previous season.
        #expect(try RSSEpisodeFilter("1x2;8-15;30-;").terms == [
            .init(lower: p(1, 2), upper: p(1, 2)),
            .init(lower: p(1, 8), upper: p(1, 15)),
            .init(lower: p(1, 30), upper: nil),
        ])
        #expect(try RSSEpisodeFilter(" s02e03 - s03e01 ").terms == [.init(lower: p(2, 3), upper: p(3, 1))])
        #expect(try RSSEpisodeFilter("S03-").terms == [.init(lower: p(3, 0), upper: nil)])
        #expect(throws: RSSEpisodeFilter.ParseError.self) { try RSSEpisodeFilter("abc") }
        #expect(throws: RSSEpisodeFilter.ParseError.self) { try RSSEpisodeFilter("5;") }
        #expect(throws: RSSEpisodeFilter.ParseError.self) { try RSSEpisodeFilter("1x10-1x05") }
        #expect(throws: RSSEpisodeFilter.ParseError.self) { try RSSEpisodeFilter(";") }
    }

    @Test func matchesFilters() throws {
        let f = try RSSEpisodeFilter("1x01-1x10;2x")
        func m(_ title: String, _ filter: RSSEpisodeFilter) -> Bool { filter.matches(RSSEpisode.parse(title)) }
        #expect(m("Show S01E05", f))
        #expect(m("Show S01E10", f))
        #expect(!m("Show S01E11", f))
        #expect(m("Show S02E30", f))
        #expect(!m("Show S03E01", f))
        #expect(m("Show S02 Complete", f), "season pack of a whole season in the filter")
        #expect(!m("Show S01 Complete", f), "season 1 is only partly wanted")
        #expect(!m("Show 2026.12.04", f))
        #expect(m("Show S01E10E11", f), "a double episode matches when any part does")

        let open = try RSSEpisodeFilter("S01E05-")
        #expect(!m("Show S01E04", open))
        #expect(m("Show S01E05", open))
        #expect(m("Show S07E01", open))
        #expect(m("Show S03", open))
        #expect(!m("Show S01", open))
    }
}

struct RSSAutoDownloadTests {
    let feedID = UUID()
    let created = Date(timeIntervalSince1970: 1_800_000_000)

    func item(_ title: String, _ minutes: Double, size: Int64? = nil) -> RSSItem {
        RSSItem(id: title, title: title, link: "https://t.example/dl/\(title.hashValue)", published: created.addingTimeInterval(minutes * 60),
                size: size, firstSeen: created)
    }

    func feed(_ items: [RSSItem]) -> RSSFeed {
        var f = RSSFeed(id: feedID, url: "https://t.example/rss")
        f.items = items.sorted { $0.date > $1.date }
        return f
    }

    @Test func smartEpisodeFilterGrabsEachEpisodeOnceAndAllowsOneRepack() {
        var rules = [RSSRule(name: "Show", mustContain: "show", createdAt: created)]
        let f = feed([
            item("Show.S01E01.720p", 1),
            item("Show.S01E01.1080p", 2),
            item("Show.S01E02.720p", 3),
            item("Show.S01E01.REPACK.720p", 4),
            item("Show.S01E01.PROPER.720p", 5),
            item("Show.S01E02E03.720p", 6),
            item("Show.S01E03.720p", 7),
            item("Other.S01E01.720p", 8),
            item("Show.S01E04.720p", -10),
        ])
        let picked = RSSAutoDownloader.run(feeds: [f], rules: &rules, isDownloaded: { _, _ in false })
        #expect(picked.map(\.item.title) == ["Show.S01E01.720p", "Show.S01E02.720p", "Show.S01E01.REPACK.720p",
                                             "Show.S01E02E03.720p"])
        #expect(Set(rules[0].downloadedEpisodes) == ["S01E01", "S01E02", "S01E03", "S01E01-REPACK"])
        #expect(rules[0].lastMatch != nil)

        // The next refresh (state persisted in the rule) grabs nothing again, and a new episode only once.
        var f2 = f
        f2.merge([item("Show.S01E05.720p", 20), item("Show.S01E05.1080p", 21)], limit: 100)
        let again = RSSAutoDownloader.run(feeds: [f2], rules: &rules, isDownloaded: { _, i in picked.contains { $0.item.id == i.id } })
        #expect(again.map(\.item.title) == ["Show.S01E05.720p"])
    }

    @Test func previewExplainsSkips() {
        var rule = RSSRule(name: "Show", mustContain: "show", minSize: 500, maxSize: 2000, createdAt: created)
        rule.downloadedEpisodes = ["S01E09"]
        let f = feed([
            item("Show.S01E01", -5, size: 1000),
            item("Show.S01E02", 1, size: 100),
            item("Show.S01E03", 2, size: 5000),
            item("Show.S01E04", 3, size: 1000),
            item("Show.S01E04.1080p", 4, size: 1000),
            item("Show.S01E05", 5),
            item("Show.S01E09", 6, size: 1000),
            item("Unrelated", 7),
        ])
        let downloaded = "Show.S01E05"
        let p = RSSAutoDownloader.preview(rule, feeds: [f], isDownloaded: { _, i in i.id == downloaded })
        #expect(p.map(\.item.title) == ["Show.S01E01", "Show.S01E02", "Show.S01E03", "Show.S01E04", "Show.S01E04.1080p",
                                        "Show.S01E05", "Show.S01E09"])
        #expect(p.map(\.result) == [
            .skipped(.publishedBeforeRule), .skipped(.tooSmall), .skipped(.tooLarge), .download(episodeKeys: ["S01E04"]),
            .skipped(.episodeAlreadyDownloaded), .skipped(.alreadyDownloaded), .skipped(.episodeAlreadyDownloaded),
        ])
    }

    @Test func ruleScopeAndPriority() {
        let other = UUID()
        var rules = [
            RSSRule(name: "Elsewhere", feedIDs: [other], mustContain: "*", createdAt: created),
            RSSRule(name: "Disabled", enabled: false, mustContain: "*", createdAt: created),
            RSSRule(name: "First", mustContain: "show", smartEpisodeFilter: false, onlyNewItems: false, createdAt: created),
            RSSRule(name: "Second", mustContain: "*", createdAt: created),
        ]
        let picked = RSSAutoDownloader.run(feeds: [feed([item("Show.A", 1), item("Show.B", 2), item("Movie", -3)])],
                                           rules: &rules, isDownloaded: { _, _ in false })
        #expect(picked.map(\.item.title) == ["Show.A", "Show.B"], "Movie predates the only rule that would take it")
        #expect(picked.allSatisfy { $0.ruleID == rules[2].id })
        #expect(rules[3].lastMatch == nil)
    }

    @Test func historyMergeKeepsReadStateAndBounds() {
        var f = RSSFeed(url: "https://t.example/rss")
        let first = (0..<5).map { item("Ep\($0)", Double($0)) }
        #expect(f.merge(first, limit: 3).count == 5)
        #expect(f.items.count == 5, "never fewer than the feed lists")
        #expect(f.items.first?.title == "Ep4")
        f.items[0].read = true
        let next = [item("Ep5", 5), item("Ep4", 4)]
        #expect(f.merge(next, limit: 3) == ["Ep5"])
        #expect(f.items.map(\.title) == ["Ep5", "Ep4", "Ep3"])
        #expect(f.items[1].read)
        #expect(!f.items[0].read)
        #expect(f.unreadCount == 2)
    }

    @Test func stateDecodesWithMissingFields() throws {
        let json = #"{"feeds":[{"id":"7F0C9E64-8E4E-4C33-9B53-0A4B8A0E6C11","url":"https://t.example/rss"}],"rules":[{"id":"7F0C9E64-8E4E-4C33-9B53-0A4B8A0E6C12","name":"R"}]}"#
        let s = try JSONDecoder().decode(RSSState.self, from: Data(json.utf8))
        #expect(s.feeds.first?.enabled == true)
        #expect(s.rules.first?.smartEpisodeFilter == true)
        #expect(s.settings.refreshMinutes == 30)
        let roundTrip = try JSONDecoder().decode(RSSState.self, from: JSONEncoder().encode(s))
        #expect(roundTrip == s)
    }
}

struct SecretMaskerTests {
    @Test func masksPasskeys() {
        #expect(SecretMasker.mask("https://filelist.io/rss.php?feed=dl&cat=1,2&passkey=\(passkey)")
                == "https://filelist.io/rss.php?feed=dl&cat=1,2&passkey=•••")
        #expect(SecretMasker.mask("https://speedapp.io/rss/\(passkey)/feed.xml") == "https://speedapp.io/rss/•••/feed.xml")
        #expect(SecretMasker.mask("https://t.example/dl/123/a1b2c3d4e5f6a7b8c9d0.torrent") == "https://t.example/dl/123/•••")
        #expect(SecretMasker.mask("https://t.example/download.php?id=901&torrent_pass=short") == "https://t.example/download.php?id=901&torrent_pass=•••")
        #expect(SecretMasker.mask("https://t.example/x?u=a1b2c3d4e5f6a7b8c9d0e1f2") == "https://t.example/x?u=•••", "unknown name, key-like value")
        #expect(SecretMasker.mask("https://user:hunter2@t.example/rss") == "https://•••@t.example/rss")
    }

    @Test func leavesOrdinaryURLsAlone() {
        let plain = "https://example.com/feeds/rss?cat=5&page=2&sort=Show.Name.S01E01"
        #expect(SecretMasker.mask(plain) == plain)
        #expect(SecretMasker.mask("https://t.example/details.php?id=12345") == "https://t.example/details.php?id=12345")
    }

    @Test func masksMagnetTrackers() {
        let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Show&tr=https%3A%2F%2Ft.example%2Fannounce%2Fa1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6&tr=udp%3A%2F%2Fopen.example%3A1337%2Fannounce"
        let masked = SecretMasker.mask(magnet)
        #expect(masked.contains("xt=urn:btih:0123456789abcdef0123456789abcdef01234567"), "the info-hash isn't secret")
        #expect(masked.contains("dn=Show"))
        #expect(masked.contains("tr=https://t.example/announce/•••"))
        #expect(masked.contains("tr=udp://open.example:1337/announce"))
        #expect(!masked.contains("a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6"))
    }

    @Test func masksURLsInText() {
        let text = "Couldn't load https://filelist.io/rss.php?passkey=\(passkey) (HTTP 403)"
        #expect(SecretMasker.maskURLs(in: text) == "Couldn't load https://filelist.io/rss.php?passkey=••• (HTTP 403)")
    }

    @Test func stripsSecretsForStableIDs() {
        #expect(SecretMasker.stripSecrets("https://filelist.io/download.php?id=7&passkey=\(passkey)") == "https://filelist.io/download.php?id=7")
        #expect(SecretMasker.stripSecrets("https://t.example/a?id=7") == "https://t.example/a?id=7")
    }
}
