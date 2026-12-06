import Foundation
import Testing
@testable import TorrentKit

struct HistoryTests {
    /// Fixed zone so day boundaries don't depend on the machine running the tests.
    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Bucharest")!
        return c
    }()

    static func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0, _ s: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: s))!
    }

    static func sample(_ id: String, up: Int64, down: Int64, group: String = "g1", tracker: String = "t.example") -> HistoryLedger.Sample {
        .init(id: id, uploaded: up, downloaded: down, group: group, tracker: tracker)
    }

    @Test func dayKeysUseLocalTime() {
        let ledger = HistoryLedger(calendar: Self.calendar)
        // 23:30 local on Dec 6 is 21:30 UTC — still Dec 6 here.
        #expect(ledger.dayKey(Self.date(2026, 12, 6, 23, 30)) == "2026-12-06")
        #expect(ledger.dayKey(Self.date(2026, 12, 7, 0, 10)) == "2026-12-07")
        #expect(ledger.date(ofDay: "2026-12-07") == Self.date(2026, 12, 7, 0, 0))
    }

    @Test func sessionCountersFoldIntoDays() {
        var ledger = HistoryLedger(calendar: Self.calendar)
        let day = Self.date(2026, 12, 6)
        let idle = ledger.recordSession(Traffic(), at: day)
        #expect(!idle)
        let moved = ledger.recordSession(Traffic(up: 100, down: 40), at: day)
        #expect(moved)
        ledger.recordSession(Traffic(up: 150, down: 40), at: day)
        #expect(ledger.state.days["2026-12-06"]?.total == Traffic(up: 150, down: 40))
        // Day rollover: only the growth after midnight lands on the new day.
        ledger.recordSession(Traffic(up: 170, down: 50), at: Self.date(2026, 12, 6, 23, 59, 59))
        ledger.recordSession(Traffic(up: 200, down: 55), at: Self.date(2026, 12, 7, 0, 0, 1))
        #expect(ledger.state.days["2026-12-06"]?.total == Traffic(up: 170, down: 50))
        #expect(ledger.state.days["2026-12-07"]?.total == Traffic(up: 30, down: 5))
        // Counters that restart from zero (new engine session) count in full.
        ledger.recordSession(Traffic(up: 10, down: 1), at: Self.date(2026, 12, 7, 1))
        #expect(ledger.state.days["2026-12-07"]?.total == Traffic(up: 40, down: 6))
    }

    @Test func torrentGrowthGoesToGroupAndTracker() {
        var ledger = HistoryLedger(calendar: Self.calendar)
        let day = Self.date(2026, 12, 6)
        // First sight sets the baseline only: earlier history (e.g. from Transmission) can't be dated.
        ledger.recordTorrents([Self.sample("a", up: 5_000, down: 1_000), Self.sample("b", up: 0, down: 0, group: "", tracker: "")], at: day)
        #expect(ledger.state.days.isEmpty)
        #expect(ledger.isEmpty)
        ledger.recordTorrents([Self.sample("a", up: 5_300, down: 1_000), Self.sample("b", up: 10, down: 90, group: "", tracker: "")], at: day)
        let d = ledger.state.days["2026-12-06"]
        #expect(d?.groups["g1"] == Traffic(up: 300, down: 0))
        #expect(d?.groups[""] == Traffic(up: 10, down: 90))
        #expect(d?.trackers["t.example"] == Traffic(up: 300, down: 0))
        #expect(d?.trackers[""] == Traffic(up: 10, down: 90))
        #expect(d?.total == Traffic())    // the total comes from session counters
        let unchanged = ledger.recordTorrents([Self.sample("a", up: 5_300, down: 1_000)], at: day)
        #expect(!unchanged)
    }

    @Test func restartDoesNotDoubleCount() throws {
        var ledger = HistoryLedger(calendar: Self.calendar)
        let day = Self.date(2026, 12, 6)
        ledger.recordTorrents([Self.sample("a", up: 1_000, down: 0)], at: day)
        ledger.recordTorrents([Self.sample("a", up: 1_500, down: 0)], at: day)
        ledger.recordSession(Traffic(up: 500, down: 0), at: day)

        // Save, relaunch: the engine reports the same lifetime counters and fresh session counters.
        let data = try JSONEncoder().encode(ledger.state)
        var relaunched = HistoryLedger(state: try JSONDecoder().decode(HistoryState.self, from: data), calendar: Self.calendar)
        relaunched.recordTorrents([Self.sample("a", up: 1_500, down: 0)], at: day)
        relaunched.recordSession(Traffic(), at: day)
        #expect(relaunched.state.days["2026-12-06"]?.groups["g1"] == Traffic(up: 500, down: 0))
        #expect(relaunched.state.days["2026-12-06"]?.total == Traffic(up: 500, down: 0))
        relaunched.recordTorrents([Self.sample("a", up: 1_600, down: 0)], at: day)
        relaunched.recordSession(Traffic(up: 100, down: 0), at: day)
        #expect(relaunched.state.days["2026-12-06"]?.groups["g1"] == Traffic(up: 600, down: 0))
        #expect(relaunched.state.days["2026-12-06"]?.total == Traffic(up: 600, down: 0))
    }

    @Test func countersGoingBackwardsRebaseline() {
        // After a crash libtorrent's resume data can be older than our last flush: 1_500 accounted, engine says 1_200.
        var state = HistoryState()
        state.lastSeen["a"] = Traffic(up: 1_500, down: 0)
        var ledger = HistoryLedger(state: state, calendar: Self.calendar)
        let day = Self.date(2026, 12, 6)
        ledger.recordTorrents([Self.sample("a", up: 1_200, down: 0)], at: day)
        #expect(ledger.state.days.isEmpty)
        #expect(ledger.state.lastSeen["a"] == Traffic(up: 1_200, down: 0))
        // What it moves from there on is new traffic.
        ledger.recordTorrents([Self.sample("a", up: 1_450, down: 0)], at: day)
        #expect(ledger.state.days["2026-12-06"]?.groups["g1"] == Traffic(up: 250, down: 0))
    }

    @Test func dailyAndMonthlySeries() {
        var state = HistoryState()
        func put(_ key: String, _ up: Int64, _ down: Int64, group: String = "g1") {
            var d = DayTraffic()
            d.total = Traffic(up: up, down: down)
            d.groups[group] = Traffic(up: up, down: down)
            d.trackers["t.example"] = Traffic(up: up, down: down)
            state.days[key] = d
        }
        put("2026-12-06", 10, 1)
        put("2026-12-01", 20, 2, group: "g2")
        put("2026-11-30", 30, 3)
        put("2026-11-06", 40, 4)
        put("2025-12-31", 50, 5)        // outside the last 12 months
        put("2026-12-07", 99, 99)       // after the end date
        let ledger = HistoryLedger(state: state, calendar: Self.calendar)
        let end = Self.date(2026, 12, 6, 18)

        let days = ledger.series(.total, granularity: .day, count: 30, endingAt: end)
        #expect(days.count == 30)                                   // zeros included
        #expect(days.first?.bucket == Self.date(2026, 11, 7, 0, 0))
        #expect(days.last?.bucket == Self.date(2026, 12, 6, 0, 0))
        #expect(days.last?.traffic == Traffic(up: 10, down: 1))
        #expect(days.reduce(Traffic()) { $0 + $1.traffic } == Traffic(up: 60, down: 6))   // Nov 6 is day 31

        let months = ledger.series(.total, granularity: .month, count: 12, endingAt: end)
        #expect(months.count == 12)
        #expect(months.first?.bucket == Self.date(2026, 1, 1, 0, 0))
        #expect(months.last?.traffic == Traffic(up: 30, down: 3))
        #expect(months[10].traffic == Traffic(up: 70, down: 7))     // November

        let byGroup = ledger.series(.group, granularity: .month, count: 12, endingAt: end)
        #expect(byGroup.filter { $0.bucket == Self.date(2026, 12, 1, 0, 0) }.map(\.series) == ["g1", "g2"])
        #expect(byGroup.allSatisfy { !$0.traffic.isZero })
        #expect(ledger.seriesKeys(.group) == ["g1", "g2"])          // by all-time volume
    }

    @Test func pruneKeepsAboutTwoYears() {
        var state = HistoryState()
        for key in ["2024-12-01", "2024-12-06", "2025-06-01", "2026-12-06"] {
            var d = DayTraffic()
            d.total = Traffic(up: 1, down: 1)
            state.days[key] = d
        }
        var ledger = HistoryLedger(state: state, calendar: Self.calendar)
        ledger.prune(now: Self.date(2026, 12, 6))
        #expect(ledger.state.days.keys.sorted() == ["2024-12-06", "2025-06-01", "2026-12-06"])
    }

    @Test func compactEncoding() throws {
        var state = HistoryState()
        var d = DayTraffic()
        d.total = Traffic(up: 123, down: 45)
        state.days["2026-12-06"] = d
        state.lastSeen["abc"] = Traffic(up: 7, down: 8)
        let json = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        #expect(json.contains("\"123:45\""))
        #expect(json.contains("\"7:8\""))
        #expect(!json.contains("groups"))
        #expect(try JSONDecoder().decode(HistoryState.self, from: Data(json.utf8)) == state)
    }

    @Test func trackerKeyPrefersFirstTracker() {
        let list = [(url: "https://thefl.org/announce.php?passkey=x", tier: 1),
                    (url: "https://FileList.io/announce.php?passkey=x", tier: 0),
                    (url: "udp://other.example:80/announce", tier: 0)]
        #expect(HistoryLedger.trackerKey(trackers: list, currentTracker: "https://thefl.org/a") == "filelist.io")
        #expect(HistoryLedger.trackerKey(trackers: [], currentTracker: "udp://t.example:6969/announce") == "t.example")
        #expect(HistoryLedger.trackerKey(trackers: [], currentTracker: "") == "")
    }
}
