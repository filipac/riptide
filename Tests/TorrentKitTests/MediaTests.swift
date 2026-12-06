import Foundation
import Testing
@testable import TorrentKit

struct MediaTests {
    static func file(_ index: Int, _ path: String, _ size: Int64, priority: Int = 4, downloaded: Int64 = 0) -> TorrentFile {
        TorrentFile(index: index, path: path, size: size, downloaded: downloaded, priority: priority)
    }

    // MARK: Main media file

    @Test func picksLargestVideo() {
        let files = [Self.file(0, "Movie/Sample/movie-sample.mkv", 50_000_000),
                     Self.file(1, "Movie/movie.nfo", 2_000),
                     Self.file(2, "Movie/Movie.2026.1080p.MKV", 8_000_000_000),
                     Self.file(3, "Movie/Soundtrack.flac", 9_000_000_000),
                     Self.file(4, "Movie/extras.mp4", 700_000_000)]
        #expect(MediaFiles.mainFile(files)?.index == 2)   // video beats a larger audio file
    }

    @Test func fallsBackToAudioAndSkipsUnwanted() {
        let album = [Self.file(0, "Album/01.flac", 30_000_000), Self.file(1, "Album/02.flac", 45_000_000),
                     Self.file(2, "Album/cover.jpg", 900_000)]
        #expect(MediaFiles.mainFile(album)?.index == 1)

        // A skipped file only counts when no wanted file is media.
        let pack = [Self.file(0, "S01/E01.mkv", 2_000_000_000, priority: 0), Self.file(1, "S01/E02.mkv", 1_500_000_000)]
        #expect(MediaFiles.mainFile(pack)?.index == 1)
        let allSkipped = [Self.file(0, "a.mkv", 2_000, priority: 0), Self.file(1, "b.mkv", 1_000, priority: 0)]
        #expect(MediaFiles.mainFile(allSkipped)?.index == 0)

        #expect(MediaFiles.mainFile([Self.file(0, "Linux.iso", 4_000_000_000)]) == nil)
        #expect(MediaFiles.mainFile([]) == nil)
        // Equal sizes: the first one in the torrent.
        #expect(MediaFiles.mainFile([Self.file(0, "a.mp4", 10), Self.file(1, "b.mp4", 10)])?.index == 0)
    }

    @Test func playThreshold() {
        let mb: Int64 = 1_048_576
        #expect(MediaFiles.playThreshold(fileSize: 30 * mb) == 30 * mb)          // small file: all of it
        #expect(MediaFiles.playThreshold(fileSize: 700 * mb) == 50 * mb)         // at least 50 MB
        #expect(MediaFiles.playThreshold(fileSize: 4_000 * mb) == 200 * mb)      // 5 %
    }

    @Test func playerPreferenceFallsBack() {
        #expect(MediaPlayer.automatic.resolved(installed: [.iina, .vlc]) == .iina)
        #expect(MediaPlayer.automatic.resolved(installed: [.vlc]) == .vlc)
        #expect(MediaPlayer.automatic.resolved(installed: []) == .systemDefault)
        #expect(MediaPlayer.vlc.resolved(installed: [.iina, .vlc]) == .vlc)
        #expect(MediaPlayer.vlc.resolved(installed: [.iina]) == .iina)            // uninstalled since
        #expect(MediaPlayer.systemDefault.resolved(installed: [.iina]) == .systemDefault)
        #expect(MediaPlayer.iina.bundleID == "com.colliderli.iina")
    }

    @Test func mediaSettingsDecodeWithDefaults() throws {
        let s = try JSONDecoder().decode(MediaSettings.self, from: Data("{}".utf8))
        #expect(s == MediaSettings())
        let v = try JSONDecoder().decode(MediaSettings.self, from: Data(#"{"player":"vlc","playerChosen":true}"#.utf8))
        #expect(v.player == .vlc && v.playerChosen)
    }

    // MARK: Missing data

    @Test func missingFileMessages() {
        #expect(MissingData.mentionsMissingFiles("No such file or directory"))
        #expect(MissingData.mentionsMissingFiles("/Users/x/Media/TV/Show/e01.mkv: No such file or directory"))
        #expect(!MissingData.mentionsMissingFiles("Permission denied"))
        #expect(!MissingData.mentionsMissingFiles("No space left on device"))
        #expect(!MissingData.mentionsMissingFiles(""))
        #expect(MissingData.missingPath(inFileError: "/Volumes/Media: TV/e01.mkv: No such file or directory")
                == "/Volumes/Media: TV/e01.mkv")
        #expect(MissingData.missingPath(inFileError: "partfile: No such file or directory") == nil)
        #expect(MissingData.missingPath(inFileError: "/a/b: Permission denied") == nil)
    }

    @Test func diskCheckScope() {
        let seeding = TorrentStatus(id: "a", name: "A", rawState: 5, isSeeding: true, isFinished: true, totalDone: 100)
        #expect(MissingData.shouldCheckDisk(seeding))
        // A fresh download hasn't written anything yet: no folder is expected.
        #expect(!MissingData.shouldCheckDisk(TorrentStatus(id: "b", name: "B", rawState: 3)))
        // Complete once, now back at 0 % (libtorrent rechecked after the data vanished): checked.
        #expect(MissingData.shouldCheckDisk(TorrentStatus(id: "c", name: "C", rawState: 3, completedDate: Date())))
        #expect(!MissingData.shouldCheckDisk(TorrentStatus(id: "d", name: "D", rawState: 1, totalDone: 100)))   // checking
        #expect(!MissingData.shouldCheckDisk(TorrentStatus(id: "e", name: "E", isMovingStorage: true, totalDone: 100)))
        #expect(!MissingData.shouldCheckDisk(TorrentStatus(id: "f", name: "F", hasMetadata: false, totalDone: 100)))
        // Paused seeds still expect their data.
        #expect(MissingData.shouldCheckDisk(TorrentStatus(id: "g", name: "G", isPaused: true, isAutoManaged: false, totalDone: 100)))
    }

    @Test func goneFromDisk() {
        #expect(MissingData.topLevelItems(["Show/e01.mkv", "Show/Subs/e01.srt", "Show/e02.mkv"]) == ["Show"])
        #expect(MissingData.topLevelItems(["movie.mkv"]) == ["movie.mkv"])
        let present: Set<String> = ["/m/TV/Show"]
        #expect(!MissingData.isGoneFromDisk(savePath: "/m/TV", items: ["Show"]) { present.contains($0) })
        #expect(MissingData.isGoneFromDisk(savePath: "/m/Movies", items: ["Show"]) { present.contains($0) })
        #expect(!MissingData.isGoneFromDisk(savePath: "/m/TV", items: []) { _ in false })
    }

    @Test func missingRules() {
        let erroring = TorrentStatus(id: "a", name: "A", error: "No such file or directory", rawState: 5)
        #expect(MissingData.isMissing(erroring, goneFromDisk: false, fileErrorPending: false))
        let denied = TorrentStatus(id: "b", name: "B", error: "Permission denied", rawState: 5)
        #expect(!MissingData.isMissing(denied, goneFromDisk: false, fileErrorPending: false))
        #expect(MissingData.isMissing(denied, goneFromDisk: true, fileErrorPending: false))
        let seeding = TorrentStatus(id: "c", name: "C", rawState: 5, totalDone: 1)
        #expect(!MissingData.isMissing(seeding, goneFromDisk: false, fileErrorPending: false))
        #expect(MissingData.isMissing(seeding, goneFromDisk: true, fileErrorPending: false))
        #expect(MissingData.isMissing(seeding, goneFromDisk: false, fileErrorPending: true))
        // While rechecking (e.g. after Locate) an old disk result doesn't count.
        let checking = TorrentStatus(id: "d", name: "D", rawState: 1, totalDone: 1)
        #expect(!MissingData.isMissing(checking, goneFromDisk: true, fileErrorPending: true))
    }

    @Test func locateResolvesSavePath() {
        let disk: Set<String> = ["/Volumes/X/TV", "/Volumes/X/TV/Show.S01", "/Volumes/X/Movies/movie.mkv"]
        let exists = { (p: String) in disk.contains(p) }
        // Picked the folder that contains the torrent's folder.
        #expect(MissingData.savePath(forChosen: "/Volumes/X/TV", items: ["Show.S01"], exists: exists) == "/Volumes/X/TV")
        // Picked the torrent's own folder: use its parent.
        #expect(MissingData.savePath(forChosen: "/Volumes/X/TV/Show.S01/", items: ["Show.S01"], exists: exists) == "/Volumes/X/TV")
        #expect(MissingData.savePath(forChosen: "/Volumes/X/Movies", items: ["movie.mkv"], exists: exists) == "/Volumes/X/Movies")
        // Not there (e.g. the folder was renamed): refuse rather than download everything again.
        #expect(MissingData.savePath(forChosen: "/Volumes/X/Movies", items: ["Show.S01"], exists: exists) == nil)
        #expect(MissingData.savePath(forChosen: "/Volumes/X/Other", items: [], exists: exists) == "/Volumes/X/Other")
    }
}
