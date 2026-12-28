import Foundation
import Observation
import Testing
import TorrentKit
@testable import Riptide

/// Exercise the production projection, observation and sorting without starting the app or engine.
@MainActor @Observable private final class Source: TorrentListSource {
    var torrents: [TorrentStatus]
    var listPoll: UInt64 = 0
    var sortOrder: [KeyPathComparator<TorrentRow>]
    var trackerErrors: [String: String] = [:]
    var lanUploads: Set<String> = []
    var filter = StatusFilter.all
    var search = ""
    @ObservationIgnored var reads = 0
    @ObservationIgnored var logs: [String] = []

    init(_ count: Int = 3, sort: SortKey = .queue) {
        sortOrder = [sort.natural]
        torrents = (0..<count).map { i in
            TorrentStatus(id: String(format: "%040x", i), name: "Synthetic \(i)", rawState: 5,
                          isSeeding: true, isFinished: true, progress: 1, totalSize: 1_000_000_000,
                          totalWanted: 1_000_000_000, totalWantedDone: 1_000_000_000, totalDone: 1_000_000_000,
                          uploaded: 100_000, downloaded: 1_000_000_000, addedDate: Date(timeIntervalSince1970: 1000),
                          completedDate: Date(timeIntervalSince1970: 1050), queuePosition: -1)
        }
    }

    var listInput: TorrentListInput {
        reads += 1
        let matching = torrents.filter { filter.matches($0, trackerErrors: Set(trackerErrors.keys)) }
        let rows = SearchQuery(search).filter(matching, name: \.name).map {
            TorrentRow($0, group: nil, stoppedBySeedLimit: false, trackerError: trackerErrors[$0.id],
                       lanUpload: lanUploads.contains($0.id))
        }
        return TorrentListInput(rows: rows, sortOrder: sortOrder, filter: .status(filter), search: search)
    }

    func tick() {
        var next = torrents
        for i in next.indices {
            next[i].seedingSeconds += 1
            next[i].activeSeconds += 1
        }
        torrents = next
        listPoll += 1
    }

    func log(_ line: String) { logs.append(line) }
}

@MainActor private final class Invalidations {
    var count = 0
    func observe(_ read: () -> Void) {
        withObservationTracking(read) { [weak self] in
            MainActor.assumeIsolated { self?.count += 1 }
        }
    }
}

@MainActor @Suite struct TorrentListPresentationTests {
    /// Drain the queued end-of-poll refresh without guessing a timeout.
    private func drain() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test(arguments: [SortKey.queue, .status])
    func sixtyTimerTicks(_ key: SortKey) async {
        let source = Source(62, sort: key)
        let list = TorrentListPresentation(debug: true)
        list.updateWindow(.visible, source: source)
        let initial = list.rows
        let raw = Invalidations(), display = Invalidations()
        display.observe { _ = list.rows }
        for _ in 0..<60 {
            // The old list read the sorted projection directly during body evaluation.
            raw.observe { _ = source.listInput.sortedRows }
            source.tick()
            await drain()
            #expect(list.rows == initial)
        }
        #expect(raw.count == 60)
        #expect(display.count == 0)
        #expect(source.logs.filter { $0.contains("0/30 published") }.count == 2)
        print("\(key.rawValue), 62 seeds × 60 ticks: direct \(raw.count), displayed \(display.count) invalidations")

        let id = source.torrents[0].id
        source.torrents[0].uploadRate = 65_536
        source.tick()
        await drain()
        let speed = list.rows
        #expect(display.count == 1)
        #expect(speed.map(\.id) == initial.map(\.id))
        #expect(speed[0].uploadRate == 65_536)
        #expect(speed.dropFirst() == initial.dropFirst())

        source.lanUploads = [id]
        await drain()
        let expectedIndex = key == .status ? 61 : 0
        #expect(list.rows[expectedIndex].id == id)
        #expect(list.rows[expectedIndex].statusText.contains("local network"))
        var changes = TorrentRowChanges()
        changes.include(from: speed, to: list.rows)
        #expect(changes == TorrentRowChanges(updated: 1, moved: key == .status ? 1 : 0))

        source.lanUploads = []
        source.trackerErrors[id] = "Synthetic"
        await drain()
        #expect(list.rows[expectedIndex].id == id)
        #expect(list.rows[expectedIndex].trackerError == "Synthetic")
    }

    @Test(arguments: [TorrentWindowVisibility.parked, .closed, .covered])
    func hiddenWindowDoesNoProjectionWorkUntilReveal(_ hidden: TorrentWindowVisibility) async {
        let source = Source()
        let list = TorrentListPresentation(debug: true)
        list.updateWindow(.visible, source: source)
        let initial = list.rows
        source.tick() // Already queued when the close/move arrives.
        list.updateWindow(hidden, source: source)
        let changes = Invalidations()
        changes.observe { _ = list.rows }
        for i in 1...60 {
            source.torrents[0].uploadRate = i * 1024
            source.tick()
            await drain()
        }
        #expect(source.reads == 1)
        #expect(source.listPoll == 61)
        #expect(list.rows == initial)
        #expect(changes.count == 0)
        source.torrents.removeLast()
        list.updateWindow(.visible, source: source)
        #expect(list.rows.count == 2)
        #expect(list.rows.first?.uploadRate == 60 * 1024)
        #expect(changes.count == 1)
        #expect(source.logs.last?.contains("reveal after 61 polls") == true)
        await drain()
        #expect(source.reads == 2)
    }

    @Test func independentWindowsAndFastReattachment() async {
        let source = Source()
        let first = TorrentListPresentation(), second = TorrentListPresentation()
        first.updateWindow(.parked, source: source)
        second.updateWindow(.visible, source: source)
        #expect(source.reads == 1)
        source.torrents[1].uploadRate = 2048
        source.tick()
        await drain()
        #expect(first.rows.isEmpty)
        #expect(second.rows[1].uploadRate == 2048)
        first.updateWindow(.visible, source: source)
        #expect(first.rows == second.rows)
        source.torrents[1].uploadRate = 8192
        first.suspend()
        first.updateWindow(.visible, source: source)
        second.updateWindow(.visible, showingList: false, source: source) // Swarm Map
        #expect(first.rows[1].uploadRate == 8192)
        await drain()
        #expect(source.reads == 4)
        #expect(second.rows[1].uploadRate == 2048)
        first.updateWindow(.closed, source: source)
        second.updateWindow(.visible, source: source)
        source.torrents[1].uploadRate = 4096
        source.tick()
        await drain()
        #expect(second.rows[1].uploadRate == 4096)
        #expect(first.rows[1].uploadRate == 8192)
    }

    @Test func searchFilterAndSecondarySortUpdateBetweenPolls() async {
        let source = Source()
        let list = TorrentListPresentation()
        list.updateWindow(.visible, source: source)
        let ids = list.rows.map(\.id)
        source.sortOrder = [SortKey.queue.natural, SortKey.name.comparator(.reverse)]
        await drain()
        #expect(list.rows.map(\.id) == Array(ids.reversed()))
        source.filter = .trackerErrors
        source.trackerErrors[ids[0]] = "Offline"
        source.trackerErrors[ids[2]] = "Timeout"
        await drain()
        #expect(list.rows.map(\.id) == [ids[2], ids[0]])
        #expect(source.reads == 3)
        list.updateWindow(.parked, source: source)
        source.search = "Synthetic 0"
        source.sortOrder = [SortKey.name.natural]
        list.updateWindow(.visible, source: source)
        #expect(list.rows.map(\.id) == [ids[0]])
        source.trackerErrors.removeAll()
        await drain()
        #expect(list.rows.isEmpty)
        #expect(source.listPoll == 0)
    }

    @Test func changesCountStableIDsAndVisibleValues() {
        let source = Source(4)
        let rows = source.listInput.rows
        var changes = TorrentRowChanges()
        changes.include(from: Array(rows.dropFirst()), to: Array(rows.dropLast()))
        #expect(changes == TorrentRowChanges(added: 1, removed: 1))
        var t = source.torrents[0]
        t.savePath = "/new"
        t.uploadRate = 1023
        let rounded = TorrentRow(t, group: nil, stoppedBySeedLimit: false, session: (0, 1_048_575))
        #expect(rounded == rows[0])
        let session = TorrentRow(t, group: nil, stoppedBySeedLimit: false, session: (0, 1_048_576))
        changes.include(from: [rounded], to: [session])
        #expect(changes.updated == 1)
    }

    @Test func visibilityUsesIndividualScreensAndRespectsLiveResize() {
        let left = CGRect(x: -1200, y: 0, width: 1000, height: 800)
        let right = CGRect(x: 0, y: 0, width: 1000, height: 800)
        func state(_ x: CGFloat, _ y: CGFloat, exposed: Bool = true, resizing: Bool = false) -> TorrentWindowVisibility {
            .evaluate(frame: CGRect(x: x, y: y, width: 202, height: 300),
                      screens: [right, left], exposed: exposed, resizing: resizing)
        }
        #expect(state(-900, 0) == .visible)
        #expect(state(-201, 0) == .parked) // One point on each screen across the gap.
        #expect(state(999, 0) == .parked)
        #expect(state(40, 799) == .parked)
        #expect(state(-1401, -299) == .parked)
        #expect(state(1010, 50) == .parked)
        #expect(state(-200, 0) == .visible)
        #expect(state(999, 0, resizing: true) == .visible)
        #expect(state(100, 0, exposed: false) == .covered)
        let sliver = CGRect(x: 999, y: 748, width: 1644, height: 1083)
        #expect(TorrentWindowVisibility.evaluate(frame: sliver, screens: [right], exposed: true) == .parked)
        #expect(TorrentWindowVisibility.evaluate(frame: sliver, screens: [right], exposed: true,
                                                accessibilityActive: true) == .visible)
        #expect(TorrentWindowVisibility.evaluate(frame: sliver, screens: [right], exposed: false,
                                                accessibilityActive: true) == .covered)
    }

    @Test func parkedTableRetainsMountedRowsAndRestoresFromBothEnds() throws {
        func crop(_ range: Range<Int>) throws -> ParkedTableRows {
            try #require(ParkedTableRows(count: 72, visible: NSRange(range), height: 970, rowHeight: 24))
        }
        let top = try crop(0..<41)
        #expect(top.range == 0..<40)
        #expect(top.firstExpansion(count: 72) == nil)
        let middle = try crop(12..<53)
        #expect(middle.range == 13..<53)
        #expect(middle.firstExpansion(count: 72) == 0..<53)
        #expect(middle.firstExpansion(count: 18) == nil) // Filter changed in a second window.
        #expect(middle.firstExpansion(count: 0) == nil)
        let end = try crop(32..<72)
        #expect(end.range == 32..<72)
        #expect(end.firstExpansion(count: 72) == nil)
        #expect(end.firstExpansion(count: 75) == 0..<72)
    }

    @Test func parkedTableSkipsSmallOrUnmeasuredViews() {
        #expect(ParkedTableRows(count: 3, visible: NSRange(0..<3), height: 100, rowHeight: 24) == nil)
        #expect(ParkedTableRows(count: 72, visible: NSRange(0..<0), height: 0, rowHeight: 24) == nil)
        #expect(ParkedTableRows(count: 72, visible: NSRange(0..<40), height: 970, rowHeight: 0) == nil)
        #expect(ParkedTableRows(count: 72, visible: NSRange(location: NSNotFound, length: 0),
                               height: 970, rowHeight: 24) == nil)
        #expect(ParkedTableRows(count: 18, visible: NSRange(10..<40), height: 970, rowHeight: 24) == nil)
    }
}
