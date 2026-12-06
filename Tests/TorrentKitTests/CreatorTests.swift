import Foundation
import Testing
@testable import TorrentKit

struct CreatorTests {
    @Test func trackerTextBecomesTiers() {
        let text = """

          https://filelist.io/announce/KEY
        https://thefl.org/announce/KEY


        udp://backup.example:6969/announce\r
        https://filelist.io/announce/KEY
        """
        #expect(TrackerTiers.parse(text) == [
            ["https://filelist.io/announce/KEY", "https://thefl.org/announce/KEY"],
            ["udp://backup.example:6969/announce"],
        ], "blank lines start tiers (several count as one), duplicates are dropped, CRLF and spaces are trimmed")
        #expect(TrackerTiers.parse("") == [])
        #expect(TrackerTiers.parse("\n\n  \n") == [])
        let tiers = [["http://a/announce", "http://b/announce"], ["http://c/announce"]]
        #expect(TrackerTiers.parse(TrackerTiers.format(tiers)) == tiers)
    }

    @Test func trackerURLValidationAndHosts() {
        #expect(TrackerTiers.isAnnounceURL("https://tracker.example/announce/abc"))
        #expect(TrackerTiers.isAnnounceURL("udp://tracker.example:1337"))
        #expect(!TrackerTiers.isAnnounceURL("tracker.example/announce"))
        #expect(!TrackerTiers.isAnnounceURL("ftp://tracker.example/"))
        #expect(TrackerTiers.isWebSeedURL("https://mirror.example/files/"))
        #expect(!TrackerTiers.isWebSeedURL("udp://mirror.example/"))
        #expect(TrackerTiers.urls(in: " a \n\n b a\r\nc ") == ["a", "b", "c"])
        #expect(TrackerTiers.hosts([["https://filelist.io/x/KEY", "https://thefl.org/x/KEY"], ["https://filelist.io/y"]])
            == ["filelist.io", "thefl.org"], "labels show hosts, never the passkey path")
    }

    @Test func trackerSetsFromExistingTorrents() {
        let fl = TrackerTiers.tiers(from: [(url: "https://thefl.org/a", tier: 0), (url: "https://filelist.io/a", tier: 0),
                                           (url: "udp://backup/a", tier: 1)])
        #expect(fl == [["https://thefl.org/a", "https://filelist.io/a"], ["udp://backup/a"]], "order within a tier is kept")
        let speed = [["https://speedapp.io/a"]]
        let sets = TrackerTiers.commonSets([fl, speed, fl, [], fl])
        #expect(sets.map(\.count) == [3, 1])
        #expect(sets.first?.tiers == fl)
    }

    @Test func automaticPieceSize() {
        let KiB = 1024, MiB = 1024 * 1024
        let GiB: Int64 = 1 << 30
        #expect(PieceSize.automatic(for: 0) == 16 * KiB)
        #expect(PieceSize.automatic(for: 10 * Int64(MiB)) == 16 * KiB)
        #expect(PieceSize.automatic(for: 40 * Int64(MiB)) == 32 * KiB)
        #expect(PieceSize.automatic(for: 400 * Int64(MiB)) == 256 * KiB)
        #expect(PieceSize.automatic(for: GiB) == 512 * KiB, "exactly 2048 pieces")
        #expect(PieceSize.automatic(for: GiB + 1) == 1 * MiB)
        #expect(PieceSize.automatic(for: 3 * GiB) == 2 * MiB)
        #expect(PieceSize.automatic(for: 12 * GiB) == 8 * MiB)
        #expect(PieceSize.automatic(for: 100 * GiB) == 16 * MiB, "capped at 16 MiB")
        for total in stride(from: Int64(1), to: 200 * GiB, by: 7_777_777_777) {
            let size = PieceSize.automatic(for: total)
            #expect(size.nonzeroBitCount == 1 && PieceSize.choices.contains(size))
            #expect(size == PieceSize.automaticMaximum
                    || PieceSize.pieceCount(fileSizes: [total], pieceSize: size, format: .v1) <= 2048)
        }
        #expect(PieceSize.choices.first == 16 * KiB && PieceSize.choices.last == 64 * MiB && PieceSize.choices.count == 13)
        #expect(PieceSize.label(16 * KiB) == "16 KiB" && PieceSize.label(4 * MiB) == "4 MiB")
    }

    @Test func pieceCountDependsOnFormat() {
        let sizes: [Int64] = [100_000, 20_000, 1]
        // v1 packs files back to back; v2/hybrid start each file on a piece boundary.
        #expect(PieceSize.pieceCount(fileSizes: sizes, pieceSize: 16384, format: .v1) == 8)
        #expect(PieceSize.pieceCount(fileSizes: sizes, pieceSize: 16384, format: .hybrid) == 7 + 2 + 1)
        #expect(PieceSize.pieceCount(fileSizes: sizes, pieceSize: 16384, format: .v2) == 10)
        #expect(PieceSize.pieceCount(fileSizes: [], pieceSize: 16384, format: .v1) == 0)
    }

    @Test func exportNamesAreUniqueAndSafe() {
        let names = TorrentFileNaming.uniqueFileNames(
            for: ["Show S01", "Show S01", "show s01", "a/b: c", ".hidden", "", "Other"],
            existing: ["Show S01.torrent", "notes.txt"])
        #expect(names == ["Show S01 (2).torrent", "Show S01 (3).torrent", "show s01 (4).torrent", "a-b- c.torrent",
                          "hidden.torrent", "Untitled.torrent", "Other.torrent"])
        #expect(TorrentFileNaming.fileName(for: String(repeating: "é", count: 300)).utf8.count <= 255)

        let folder = URL(fileURLWithPath: "/data/Movies/Film")
        let downloads = URL(fileURLWithPath: "/Users/x/Downloads")
        #expect(TorrentFileNaming.defaultFolder(for: folder, downloads: downloads) { _ in true }.path == "/data/Movies")
        #expect(TorrentFileNaming.defaultFolder(for: folder, downloads: downloads) { _ in false } == downloads)
    }

    @Test func uniqueURLSkipsExistingFiles() throws {
        let dir = try makeTempDir("naming")
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(TorrentFileNaming.uniqueURL(for: "Film", in: dir).lastPathComponent == "Film.torrent")
        try Data().write(to: dir.appendingPathComponent("Film.torrent"))
        #expect(TorrentFileNaming.uniqueURL(for: "Film", in: dir).lastPathComponent == "Film (2).torrent")
    }

    @Test func preferencesDecodeTolerantly() throws {
        let decoded = try JSONDecoder().decode(CreatorPreferences.self, from: Data(#"{"sourceTag":"FL","format":"v9"}"#.utf8))
        #expect(decoded.sourceTag == "FL" && decoded.format == .hybrid && decoded.rememberTrackers && !decoded.isPrivate)
        var p = CreatorPreferences()
        p.isPrivate = true
        p.format = .v1
        p.seedGroup = UUID()
        #expect(try JSONDecoder().decode(CreatorPreferences.self, from: JSONEncoder().encode(p)) == p)
    }

    func makeContent(_ root: URL) throws -> URL {
        let dir = root.appendingPathComponent("My Upload", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Extras"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 100_000).write(to: dir.appendingPathComponent("movie.mkv"))
        try Data(repeating: 2, count: 20_000).write(to: dir.appendingPathComponent("Extras/sample.mkv"))
        try Data(repeating: 3, count: 6_148).write(to: dir.appendingPathComponent(".DS_Store"))
        return dir
    }

    @Test func scanCountsFilesAndFlagsHiddenOnes() throws {
        let root = try makeTempDir("scan")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try makeContent(root)
        let s = try SourceSummary.scan(dir)
        #expect(s.isDirectory && s.name == "My Upload")
        #expect(s.fileCount == 2 && s.totalSize == 120_000, "hidden files are left out by default")
        #expect(s.hiddenFiles == [".DS_Store"])
        let all = try SourceSummary.scan(dir, includingHidden: true)
        #expect(all.fileCount == 3 && all.totalSize == 126_148)
        // The created torrent matches the scan: .DS_Store is skipped unless asked for.
        var opts = TorrentSession.CreateOptions(source: dir, output: root.appendingPathComponent("skip.torrent"))
        opts.format = .v1
        try TorrentSession.createTorrent(opts)
        #expect(try TorrentSession.readTorrentInfo(opts.output).fileCount == 2)
        opts.skipHiddenFiles = false
        opts.output = root.appendingPathComponent("all.torrent")
        try TorrentSession.createTorrent(opts)
        #expect(try TorrentSession.readTorrentInfo(opts.output).fileCount == 3)
        let single = try SourceSummary.scan(dir.appendingPathComponent("movie.mkv"))
        #expect(!single.isDirectory && single.fileSizes == [100_000] && single.hiddenFiles.isEmpty)
        #expect(throws: (any Error).self) { try SourceSummary.scan(root.appendingPathComponent("missing")) }
    }

    /// End to end: private flag, tiers, web seed, source tag and piece size end up in the written .torrent.
    @Test func createsPrivateTorrentWithTiersAndSourceTag() async throws {
        let root = try makeTempDir("create")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try makeContent(root)
        let output = root.appendingPathComponent("out/My Upload.torrent")
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)

        let tiers = TrackerTiers.parse("https://filelist.io/announce/KEY\nhttps://thefl.org/announce/KEY\n\nudp://backup.example:6969")
        var o = TorrentSession.CreateOptions(source: dir, output: output)
        o.trackers = tiers
        o.webSeeds = ["https://mirror.example/files/"]
        o.comment = "Riptide test"
        o.sourceTag = "FL"
        o.isPrivate = true
        o.pieceSize = PieceSize.minimum
        o.format = TorrentFormat.hybrid.engineFormat
        let calls = Counter()
        let id = try await TorrentCreation(o).run { done, total in
            #expect(done <= total)
            calls.increment()
        }
        #expect(calls.value > 0)

        let info = try TorrentSession.readTorrentInfo(output)
        #expect(info.id == id && info.isPrivate && info.name == "My Upload" && info.comment == "Riptide test")
        #expect(info.totalSize > 126_148, "hybrid torrents count their pad files")

        let torrent = try Bencode.decode(Data(contentsOf: output))
        let announceList = torrent["announce-list"]?.list?.map { $0.list?.compactMap(\.string) ?? [] }
        #expect(announceList == tiers)
        #expect(torrent["announce"]?.string == "https://filelist.io/announce/KEY")
        #expect(torrent["url-list"]?.string == "https://mirror.example/files/"
                || torrent["url-list"]?.list?.compactMap(\.string) == ["https://mirror.example/files/"])
        let infoDict = try #require(torrent["info"])
        #expect(infoDict["source"]?.string == "FL")
        #expect(infoDict["private"]?.int == 1)
        #expect(infoDict["piece length"]?.int == Int64(PieceSize.minimum))
        #expect(infoDict["meta version"]?.int == 2, "hybrid carries v2 metadata")
        let pieces = try #require(infoDict["pieces"]?.data)
        let scan = try SourceSummary.scan(dir)
        #expect(pieces.count / 20 == PieceSize.pieceCount(fileSizes: scan.fileSizes, pieceSize: PieceSize.minimum, format: .hybrid),
                "piece count shown in the picker matches what libtorrent wrote")

        // No staging leftovers next to the output.
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.deletingLastPathComponent().path) == ["My Upload.torrent"])
    }

    @Test func v1TorrentPieceCountMatches() async throws {
        let root = try makeTempDir("create-v1")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try makeContent(root)
        var o = TorrentSession.CreateOptions(source: dir, output: root.appendingPathComponent("v1.torrent"))
        o.format = TorrentFormat.v1.engineFormat
        o.pieceSize = 32 * 1024
        _ = try await TorrentCreation(o).run()
        #expect(try TorrentSession.readTorrentInfo(o.output).totalSize == 120_000, ".DS_Store is skipped")
        let info = try #require(try Bencode.decode(Data(contentsOf: o.output))["info"])
        #expect(info["meta version"] == nil)
        #expect(info["private"] == nil || info["private"]?.int == 0)
        let pieces = try #require(info["pieces"]?.data)
        #expect(pieces.count / 20 == PieceSize.pieceCount(fileSizes: try SourceSummary.scan(dir).fileSizes,
                                                          pieceSize: 32 * 1024, format: .v1))
    }

    @Test func cancelLeavesNoOutputAndKeepsExistingFile() async throws {
        let root = try makeTempDir("cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let content = root.appendingPathComponent("big.bin")
        try Data(repeating: 7, count: 8_000_000).write(to: content)
        let output = root.appendingPathComponent("big.torrent")
        try Data("previous".utf8).write(to: output)

        var o = TorrentSession.CreateOptions(source: content, output: output)
        o.pieceSize = PieceSize.minimum
        let creation = TorrentCreation(o)
        let task = Task { try await creation.run() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(creation.isCancelled)
        // The hashing thread may still be running; once it's done nothing may have been written.
        creation.waitUntilFinished()
        #expect(try String(contentsOf: output, encoding: .utf8) == "previous")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["big.bin", "big.torrent"])

        // Cancelling midway through hashing behaves the same. Hashing 8 MB takes milliseconds, so the
        // progress callback holds the hashing thread until the cancel went through.
        let second = TorrentCreation(o)
        let hashing = Counter(), cancelled = DispatchSemaphore(value: 0)
        let run = Task {
            try await second.run { _, _ in
                hashing.increment()
                cancelled.wait()
            }
        }
        #expect(waitUntil(timeout: 10, interval: 0.01) { hashing.value > 0 })
        second.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        cancelled.signal()
        second.waitUntilFinished()
        #expect(try String(contentsOf: output, encoding: .utf8) == "previous")
    }

    @Test func failedCreationReportsError() async throws {
        let root = try makeTempDir("fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let o = TorrentSession.CreateOptions(source: root.appendingPathComponent("missing"),
                                             output: root.appendingPathComponent("x.torrent"))
        await #expect(throws: EngineError.self) { try await TorrentCreation(o).run() }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("x.torrent").path))
    }

    @Test func publicTrackersAreOneTierEachAndValid() {
        let tiers = TrackerTiers.parse(TrackerTiers.publicTrackersText)
        #expect(tiers.count == TrackerTiers.publicTrackers.count)
        #expect(tiers.allSatisfy { $0.count == 1 })
        #expect(TrackerTiers.publicTrackers.allSatisfy(TrackerTiers.isAnnounceURL))
    }
}

/// Thread-safe counter for progress callbacks (they run on the hashing thread).
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}
