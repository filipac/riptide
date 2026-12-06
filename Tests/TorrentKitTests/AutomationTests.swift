import Foundation
import Testing
@testable import TorrentKit

struct TorrentCandidateTests {
    @Test func multiFileTorrentGivesNameTrackersFilesAndSize() throws {
        let torrent: BValue = .dict([
            "announce": "https://tracker.filelist.io/announce?passkey=x",
            "announce-list": .list([.list(["https://tracker.filelist.io/announce", "https://thefl.org/announce"]),
                                    .list(["udp://open.example.com:6969/announce"])]),
            "info": .dict([
                "name": "Show.S01.1080p",
                "piece length": 16384,
                "files": .list([
                    .dict(["length": 1000, "path": .list(["E01.mkv"])]),
                    .dict(["length": 24, "path": .list([".pad", "24"]), "attr": "p"]),
                    .dict(["length": 50, "path": .list(["Subs", "E01.srt"])]),
                ]),
            ]),
        ])
        let c = try TorrentCandidate.parse(torrent: Bencode.encode(torrent))
        #expect(c.name == "Show.S01.1080p")
        #expect(c.trackerHosts == ["tracker.filelist.io", "thefl.org", "open.example.com"])
        #expect(c.files == ["E01.mkv", "Subs/E01.srt"])
        #expect(c.totalSize == 1050)
    }

    @Test func singleFileAndV2Torrents() throws {
        let single: BValue = .dict(["info": .dict(["name": "Movie.mp4", "length": 700, "name.utf-8": "Movie.mp4"])])
        let s = try TorrentCandidate.parse(torrent: Bencode.encode(single))
        #expect(s.files == ["Movie.mp4"] && s.totalSize == 700 && s.trackerHosts.isEmpty)

        let v2: BValue = .dict(["info": .dict([
            "name": "Album",
            "meta version": 2,
            "file tree": .dict([
                "01.flac": .dict(["": .dict(["length": 30])]),
                "Art": .dict(["cover.jpg": .dict(["": .dict(["length": 5])])]),
            ]),
        ])])
        let v = try TorrentCandidate.parse(torrent: Bencode.encode(v2))
        #expect(v.files == ["01.flac", "Art/cover.jpg"])
        #expect(v.totalSize == 35)

        #expect(throws: (any Error).self) { try TorrentCandidate.parse(torrent: Data("d3:fooi1ee".utf8)) }
        #expect(throws: (any Error).self) { try TorrentCandidate.parse(torrent: Data("garbage".utf8)) }
    }

    @Test func magnetUsesDisplayNameTrackersAndExactLength() {
        let link = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Some+Show%20S02&xl=4096"
            + "&tr=udp%3A%2F%2Ftracker.example.org%3A1337%2Fannounce&tr.1=https%3A%2F%2FFileList.io%2Fannounce"
        let c = TorrentCandidate.parse(magnet: link)
        #expect(c.name == "Some Show S02")
        #expect(c.trackerHosts == ["tracker.example.org", "filelist.io"])
        #expect(c.totalSize == 4096)
        #expect(c.files.isEmpty)
        #expect(TorrentCandidate.parse(magnet: "magnet:?xt=urn:btih:abc").totalSize == nil)
    }
}

struct GroupRuleTests {
    let tv = UUID(), movies = UUID(), music = UUID()
    let show = TorrentCandidate(name: "Show.S01E02.1080p.WEB", trackerHosts: ["tracker.filelist.io"],
                                files: ["Show.S01E02.1080p.WEB.mkv", "Sample/sample.mkv"], totalSize: 2_000_000_000)

    @Test func trackerHostMatchesDomainAndSubdomainsOnly() {
        #expect(GroupRule(groupID: tv, trackerHosts: ["filelist.io"]).matches(show))
        #expect(GroupRule(groupID: tv, trackerHosts: ["thefl.org", "FileList.io"]).matches(show))
        #expect(GroupRule(groupID: tv, trackerHosts: ["https://tracker.filelist.io/announce"]).matches(show))
        #expect(!GroupRule(groupID: tv, trackerHosts: ["list.io"]).matches(show))
        #expect(!GroupRule(groupID: tv, trackerHosts: ["speedapp.io"]).matches(show))
    }

    @Test func nameContainsAndRegex() {
        #expect(GroupRule(groupID: tv, namePattern: "s01e").matches(show))
        #expect(!GroupRule(groupID: tv, namePattern: "2160p").matches(show))
        #expect(GroupRule(groupID: tv, nameMatch: .regex, namePattern: #"S\d{2}E\d{2}"#).matches(show))
        #expect(!GroupRule(groupID: tv, nameMatch: .regex, namePattern: #"^S\d{2}"#).matches(show))
        let broken = GroupRule(groupID: tv, nameMatch: .regex, namePattern: "(unclosed")
        #expect(broken.patternError != nil)
        #expect(!broken.matches(show))
        #expect(GroupRule(groupID: tv, nameMatch: .contains, namePattern: "(unclosed").patternError == nil)
    }

    @Test func extensionsAndSizeRange() {
        #expect(GroupRule(groupID: tv, fileExtensions: [".MKV"]).matches(show))
        #expect(!GroupRule(groupID: tv, fileExtensions: ["flac", "mp3"]).matches(show))
        #expect(GroupRule(groupID: tv, minSize: 1_000_000_000, maxSize: 2_000_000_000).matches(show))
        #expect(!GroupRule(groupID: tv, minSize: 2_000_000_001).matches(show))
        #expect(!GroupRule(groupID: tv, maxSize: 1_999_999_999).matches(show))
        // Magnets: no files and (without xl) no size, so those conditions can't match.
        let magnet = TorrentCandidate(name: "Show.S01E02", trackerHosts: ["filelist.io"])
        #expect(!GroupRule(groupID: tv, fileExtensions: ["mkv"]).matches(magnet))
        #expect(!GroupRule(groupID: tv, minSize: 1).matches(magnet))
        #expect(GroupRule(groupID: tv, trackerHosts: ["filelist.io"], namePattern: "s01").matches(magnet))
    }

    @Test func allConditionsMustMatchAndEmptyRulesNeverMatch() {
        #expect(GroupRule(groupID: tv, trackerHosts: ["filelist.io"], namePattern: "1080p", fileExtensions: ["mkv"],
                          minSize: 1).matches(show))
        #expect(!GroupRule(groupID: tv, trackerHosts: ["filelist.io"], namePattern: "2160p").matches(show))
        #expect(!GroupRule(groupID: tv).matches(show))
        #expect(!GroupRule(groupID: tv, trackerHosts: [" "], namePattern: "  ", fileExtensions: ["."]).hasConditions)
    }

    @Test func firstEnabledMatchWithAnExistingGroupWins() {
        let rules = [
            GroupRule(groupID: music, enabled: true, fileExtensions: ["flac"]),
            GroupRule(groupID: movies, enabled: false, trackerHosts: ["filelist.io"]),
            GroupRule(groupID: UUID(), trackerHosts: ["filelist.io"]),          // group was deleted
            GroupRule(groupID: tv, namePattern: "S01"),
            GroupRule(groupID: movies, trackerHosts: ["filelist.io"]),
        ]
        let groups: Set = [tv, movies, music]
        #expect(GroupRule.firstMatch(rules, for: show, groups: groups)?.groupID == tv)
        #expect(GroupRule.firstMatch(Array(rules.reversed()), for: show, groups: groups)?.groupID == movies)
        #expect(GroupRule.firstMatch(rules, for: TorrentCandidate(name: "x"), groups: groups) == nil)
    }

    @Test func normalizationAndTolerantDecoding() throws {
        #expect(GroupRule.normalizeHost(" Tracker.Example.org:6969/announce ") == "tracker.example.org")
        #expect(GroupRule.normalizeHost("udp://open.example.com:1337/announce") == "open.example.com")
        #expect(GroupRule.normalizeExtension("..MP4 ") == "mp4")
        let json = #"{"groupID":"\#(tv.uuidString)","trackerHosts":["filelist.io"]}"#
        let r = try JSONDecoder().decode(GroupRule.self, from: Data(json.utf8))
        #expect(r.enabled && r.nameMatch == .contains && r.matches(show))
    }
}

struct SpeedScheduleTests {
    /// January 2024: the 1st is a Monday, the 7th a Sunday.
    static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    func at(_ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
        Self.calendar.date(from: DateComponents(year: 2024, month: 1, day: day, hour: hour, minute: minute, second: second))!
    }

    func active(_ s: SpeedSchedule, _ d: Date) -> Bool { s.isActive(at: d, calendar: Self.calendar) }

    // Weekdays: 1 Sunday, 2 Monday … 6 Friday, 7 Saturday.
    @Test func daytimeWindowOnWeekdaysStartInclusiveEndExclusive() {
        let s = SpeedSchedule(enabled: true, days: [2, 3, 4, 5, 6], start: 9 * 60, end: 17 * 60 + 30)
        #expect(!active(s, at(1, 8, 59, 59)))
        #expect(active(s, at(1, 9, 0)))
        #expect(active(s, at(1, 17, 29, 59)))
        #expect(!active(s, at(1, 17, 30)))
        #expect(!active(s, at(6, 12)))      // Saturday
        #expect(!active(s, at(7, 12)))      // Sunday
        #expect(active(s, at(5, 12)))       // Friday
    }

    @Test func overnightWindowBelongsToTheDayItStarts() {
        // Friday and Saturday nights, 22:00 → 06:00.
        let s = SpeedSchedule(enabled: true, days: [6, 7], start: 22 * 60, end: 6 * 60)
        #expect(!active(s, at(5, 21, 59)))  // Friday evening
        #expect(active(s, at(5, 22, 0)))
        #expect(active(s, at(6, 0, 0)))     // Saturday after midnight
        #expect(active(s, at(6, 5, 59)))
        #expect(!active(s, at(6, 6, 0)))
        #expect(!active(s, at(6, 12)))
        #expect(active(s, at(6, 23)))       // Saturday night
        #expect(active(s, at(7, 3)))        // …into Sunday morning
        #expect(!active(s, at(7, 23)))      // Sunday night isn't selected
        #expect(!active(s, at(1, 3)))       // so Monday morning is off
    }

    @Test func equalStartAndEndMeansAllDay() {
        let s = SpeedSchedule(enabled: true, days: [1, 7], start: 8 * 60, end: 8 * 60)
        #expect(active(s, at(6, 0, 0)) && active(s, at(7, 23, 59)))
        #expect(!active(s, at(5, 23, 59)) && !active(s, at(1, 0, 0)))
        #expect(!active(SpeedSchedule(enabled: true, days: [], start: 0, end: 0), at(3, 12)))
    }

    @Test func nextChangeFindsTheFlip() {
        let cal = Self.calendar
        let weekdays = SpeedSchedule(enabled: true, days: [2, 3, 4, 5, 6], start: 9 * 60, end: 17 * 60)
        #expect(weekdays.nextChange(after: at(1, 8), calendar: cal) == at(1, 9))
        #expect(weekdays.nextChange(after: at(1, 9), calendar: cal) == at(1, 17))
        #expect(weekdays.nextChange(after: at(5, 18), calendar: cal) == at(8, 9))   // Friday evening → Monday
        let overnight = SpeedSchedule(enabled: true, days: [6], start: 22 * 60, end: 6 * 60)
        #expect(overnight.nextChange(after: at(5, 23), calendar: cal) == at(6, 6))
        let weekend = SpeedSchedule(enabled: true, days: [1, 7], start: 0, end: 0)
        #expect(weekend.nextChange(after: at(3, 12), calendar: cal) == at(6, 0))
        #expect(weekend.nextChange(after: at(6, 12), calendar: cal) == at(8, 0))
        #expect(SpeedSchedule(enabled: true, days: Set(1...7), start: 0, end: 0).nextChange(after: at(1, 0), calendar: cal) == nil)
        #expect(SpeedSchedule(enabled: true, days: [], start: 60, end: 120).nextChange(after: at(1, 0), calendar: cal) == nil)
    }

    @Test func manualToggleHoldsUntilTheNextBoundary() {
        let cal = Self.calendar
        let s = SpeedSchedule(enabled: true, days: Set(1...7), start: 9 * 60, end: 17 * 60)
        // Never applied (just enabled or edited): apply what the window says now.
        #expect(s.pendingChange(lastApplied: nil, now: at(1, 10), calendar: cal) == true)
        #expect(s.pendingChange(lastApplied: nil, now: at(1, 20), calendar: cal) == false)
        // Applied at 10:00; the user switched it off by hand at 11:00 → left alone until 17:00.
        #expect(s.pendingChange(lastApplied: at(1, 10), now: at(1, 11), calendar: cal) == nil)
        #expect(s.pendingChange(lastApplied: at(1, 10), now: at(1, 16, 59, 59), calendar: cal) == nil)
        #expect(s.pendingChange(lastApplied: at(1, 10), now: at(1, 17), calendar: cal) == false)
        // A boundary passed while the app wasn't running.
        #expect(s.pendingChange(lastApplied: at(1, 17), now: at(2, 12), calendar: cal) == true)
        // Clock moved backwards: re-apply.
        #expect(s.pendingChange(lastApplied: at(3, 10), now: at(2, 20), calendar: cal) == false)
        var off = s
        off.enabled = false
        #expect(off.pendingChange(lastApplied: nil, now: at(1, 10), calendar: cal) == nil)
    }

    @Test func decodingClampsAndFillsDefaults() throws {
        let s = try JSONDecoder().decode(SpeedSchedule.self, from: Data(#"{"enabled":true,"start":5000,"days":[0,2,9]}"#.utf8))
        #expect(s.enabled && s.start == 1439 && s.end == 17 * 60 && s.days == [2])
    }
}

struct WatchFolderTests {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    func file(_ name: String, _ size: Int64, modified: Double = 0) -> WatchFileSample {
        WatchFileSample(name: name, size: size, modified: Date(timeIntervalSince1970: 1_699_000_000 + modified))
    }

    @Test func fileIsReadyOnceItStopsChanging() {
        var tracker = WatchFolderTracker(settle: 2)
        #expect(tracker.ready(in: [file("a.torrent", 100)], handled: [], now: t0).isEmpty)
        #expect(tracker.ready(in: [file("a.torrent", 100)], handled: [], now: t0 + 1).isEmpty)
        #expect(tracker.ready(in: [file("a.torrent", 100)], handled: [], now: t0 + 2).map(\.name) == ["a.torrent"])
        // Returned once; afterwards the caller has moved it or marked it handled.
        #expect(tracker.ready(in: [file("a.torrent", 100)], handled: [file("a.torrent", 100).signature], now: t0 + 4).isEmpty)
    }

    @Test func growingOrEmptyFilesWait() {
        var tracker = WatchFolderTracker(settle: 2)
        _ = tracker.ready(in: [file("b.torrent", 0)], handled: [], now: t0)
        #expect(tracker.ready(in: [file("b.torrent", 0)], handled: [], now: t0 + 5).isEmpty)
        _ = tracker.ready(in: [file("b.torrent", 10, modified: 1)], handled: [], now: t0 + 6)
        #expect(tracker.ready(in: [file("b.torrent", 20, modified: 2)], handled: [], now: t0 + 8).isEmpty)
        #expect(tracker.ready(in: [file("b.torrent", 20, modified: 2)], handled: [], now: t0 + 9).isEmpty)
        #expect(tracker.ready(in: [file("b.torrent", 20, modified: 2)], handled: [], now: t0 + 10).count == 1)
    }

    @Test func onlyVisibleTorrentFilesCount() {
        #expect(WatchFolderTracker.isCandidate("Show.S01.TORRENT"))
        #expect(!WatchFolderTracker.isCandidate("._Show.torrent"))
        #expect(!WatchFolderTracker.isCandidate(".hidden.torrent"))
        #expect(!WatchFolderTracker.isCandidate("Show.torrent.download"))
        #expect(!WatchFolderTracker.isCandidate("notes.txt"))
        var tracker = WatchFolderTracker(settle: 0)
        let files = [file("x.txt", 5), file(".y.torrent", 5), file("z.torrent", 5)]
        _ = tracker.ready(in: files, handled: [], now: t0)
        #expect(tracker.ready(in: files, handled: [], now: t0).map(\.name) == ["z.torrent"])
    }

    @Test func handledFilesComeBackOnlyWhenChanged() {
        var tracker = WatchFolderTracker(settle: 1)
        let old = file("c.torrent", 50)
        var handled: Set = [old.signature]
        _ = tracker.ready(in: [old], handled: handled, now: t0)
        #expect(tracker.ready(in: [old], handled: handled, now: t0 + 5).isEmpty)
        let replaced = file("c.torrent", 60, modified: 9)
        _ = tracker.ready(in: [replaced], handled: handled, now: t0 + 6)
        #expect(tracker.ready(in: [replaced], handled: handled, now: t0 + 7) == [replaced])
        // Pruning forgets versions that aren't in the folder anymore.
        handled = WatchFolderTracker.prune(handled.union([replaced.signature]), keeping: [replaced])
        #expect(handled == [replaced.signature])
        #expect(WatchFolderTracker.prune(handled, keeping: []).isEmpty)
    }

    @Test func vanishedFilesAreForgotten() {
        var tracker = WatchFolderTracker(settle: 2)
        _ = tracker.ready(in: [file("d.torrent", 5)], handled: [], now: t0)
        _ = tracker.ready(in: [], handled: [], now: t0 + 1)
        // Seen again: the settle time starts over.
        #expect(tracker.ready(in: [file("d.torrent", 5)], handled: [], now: t0 + 2).isEmpty)
        #expect(tracker.ready(in: [file("d.torrent", 5)], handled: [], now: t0 + 4).count == 1)
    }

    @Test func uniqueNamesInTheAddedFolder() {
        #expect(WatchFolderTracker.uniqueName("a.torrent", taken: []) == "a.torrent")
        #expect(WatchFolderTracker.uniqueName("a.torrent", taken: ["a.torrent"]) == "a 2.torrent")
        #expect(WatchFolderTracker.uniqueName("a.torrent", taken: ["a.torrent", "a 2.torrent"]) == "a 3.torrent")
        #expect(WatchFolderTracker.uniqueName("README", taken: ["README"]) == "README 2")
    }

    @Test func listingReadsTopLevelRegularFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("riptide-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Added"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(repeating: 1, count: 42).write(to: dir.appendingPathComponent("one.torrent"))
        try Data().write(to: dir.appendingPathComponent("Added/old.torrent"))
        let samples = try #require(WatchFolderTracker.list(dir))
        #expect(samples.map(\.name) == ["one.torrent"])
        #expect(samples.first?.size == 42)
        #expect(WatchFolderTracker.list(dir.appendingPathComponent("missing")) == nil)
    }

    @Test func folderDecodingDefaults() throws {
        let f = try JSONDecoder().decode(WatchFolder.self, from: Data(#"{"path":"/tmp/w"}"#.utf8))
        #expect(f.enabled && f.afterAdd == .moveToAdded && f.groupID == nil)
    }
}

struct AutomationStateTests {
    @Test func moveDestinationPerGroup() {
        let g = UUID()
        var s = AutomationState()
        #expect(s.moveDestination(group: g, savePath: "/Volumes/Media/Incoming") == nil)
        s.moveOnComplete[g.uuidString] = "/Volumes/Media/TV/"
        #expect(s.moveDestination(group: g, savePath: "/Volumes/Media/Incoming") == "/Volumes/Media/TV")
        #expect(s.moveDestination(group: g, savePath: "/Volumes/Media/TV") == nil)          // already there
        #expect(s.moveDestination(group: g, savePath: "/Volumes/Media/TV/./") == nil)
        #expect(s.moveDestination(group: nil, savePath: "/x") == nil)
        #expect(s.moveDestination(group: UUID(), savePath: "/x") == nil)
    }

    @Test func roundTripsAndToleratesMissingFields() throws {
        var s = AutomationState()
        s.watchFolders = [WatchFolder(path: "/tmp/watch", groupID: UUID(), afterAdd: .trash)]
        s.rules = [GroupRule(groupID: UUID(), trackerHosts: ["filelist.io"], minSize: 5)]
        s.schedule = SpeedSchedule(enabled: true, days: [2, 3], start: 60, end: 120)
        s.scheduleAppliedAt = Date(timeIntervalSince1970: 1_700_000_000)
        s.watchHandled["x"] = [WatchFileSignature(name: "a.torrent", size: 1, modified: 2)]
        let back = try JSONDecoder().decode(AutomationState.self, from: JSONEncoder().encode(s))
        #expect(back == s)
        #expect(try JSONDecoder().decode(AutomationState.self, from: Data("{}".utf8)) == AutomationState())
    }

    @Test func onlyDownloadsThatWereDownloadingCountAsFinished() {
        var tracker = CompletionTracker()
        #expect(!tracker.isRealCompletion("a"))     // loaded already complete
        tracker.update([TorrentStatus(id: "a", name: "A", rawState: 3),
                        TorrentStatus(id: "b", name: "B", rawState: 5),
                        TorrentStatus(id: "c", name: "C", rawState: 1)])
        #expect(tracker.isRealCompletion("a"))      // was downloading
        #expect(!tracker.isRealCompletion("b"))     // already seeding
        #expect(!tracker.isRealCompletion("c"))     // finished a recheck
    }
}

struct NotificationRuleTests {
    @Test func preferencesGateCategories() throws {
        var s = NotificationState()
        #expect(s.allows(.downloadFinished))
        s.disabled = [.watchFolder]
        #expect(!s.allows(.watchFolder) && s.allows(.other))
        s.enabled = false
        #expect(!s.allows(.downloadFinished))
        let decoded = try JSONDecoder().decode(NotificationState.self,
                                               from: Data(#"{"enabled":true,"disabled":["other","fromTheFuture"]}"#.utf8))
        #expect(decoded.disabled == [.other] && decoded.enabled)
    }

    @Test func eachRejectionReasonOncePerTorrent() {
        var s = NotificationState()
        let results = [s.firstRejection(of: "a", reason: "Unregistered torrent"),
                       s.firstRejection(of: "a", reason: "Unregistered torrent"),
                       s.firstRejection(of: "a", reason: "Torrent banned"),
                       s.firstRejection(of: "b", reason: "Unregistered torrent")]
        #expect(results == [true, false, true, true])
        #expect(s.notifiedRejections["a"] == ["Unregistered torrent", "Torrent banned"])
    }

    @Test func networkTroubleIsNotARejection() {
        #expect(TrackerRejection.isRejection("Unregistered torrent"))
        #expect(TrackerRejection.isRejection("Your passkey is invalid"))
        #expect(TrackerRejection.isRejection("tracker sent a failure message"))
        #expect(!TrackerRejection.isRejection("Operation timed out"))
        #expect(!TrackerRejection.isRejection("Connection refused"))
        #expect(!TrackerRejection.isRejection("Host not found (authoritative)"))
        #expect(!TrackerRejection.isRejection("Network is unreachable"))
        #expect(!TrackerRejection.isRejection("Service Unavailable"))
        #expect(!TrackerRejection.isRejection("  "))
    }

    @Test func rejectionsAreCombinedPerReason() {
        let items = (1...5).map { TrackerRejection.Item(torrentID: "\($0)", name: "T\($0)", host: "tracker.filelist.io",
                                                       reason: "Unregistered torrent") }
            + [TrackerRejection.Item(torrentID: "9", name: "Other", host: "speedapp.io", reason: "Banned")]
        let out = TrackerRejection.summarize(items)
        #expect(out.count == 2)
        #expect(out[0].title == "Tracker rejected 5 torrents")
        #expect(out[0].body == "tracker.filelist.io: Unregistered torrent — T1, T2, T3 and 2 more")
        #expect(out[0].torrentID == nil)
        #expect(out[1] == TrackerRejection.Summary(title: "Tracker rejected Other", body: "speedapp.io: Banned", torrentID: "9"))
    }
}
