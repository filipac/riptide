import Foundation

/// Bytes moved in one bucket. Encoded as "up:down" so the history file stays one line per entry.
public struct Traffic: Codable, Hashable, Sendable {
    public var up: Int64
    public var down: Int64

    public init(up: Int64 = 0, down: Int64 = 0) {
        self.up = up
        self.down = down
    }

    public var isZero: Bool { up == 0 && down == 0 }
    public var sum: Int64 { up + down }

    public static func + (a: Traffic, b: Traffic) -> Traffic { Traffic(up: a.up + b.up, down: a.down + b.down) }
    public static func += (a: inout Traffic, b: Traffic) { a = a + b }

    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        let parts = s.split(separator: ":")
        guard parts.count == 2, let u = Int64(parts[0]), let d = Int64(parts[1]) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "expected up:down"))
        }
        up = u
        down = d
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode("\(up):\(down)")
    }
}

/// One local calendar day: overall traffic plus the per-group and per-tracker breakdown.
public struct DayTraffic: Codable, Equatable, Sendable {
    /// From the engine's session counters (everything Riptide moved, incl. torrents removed since).
    public var total = Traffic()
    /// Group id (`uuidString`), "" = no group. From per-torrent counters.
    public var groups: [String: Traffic] = [:]
    /// Tracker host, "" = no tracker. From per-torrent counters.
    public var trackers: [String: Traffic] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey { case total, groups, trackers }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        total = (try? c.decodeIfPresent(Traffic.self, forKey: .total)) ?? Traffic()
        groups = (try? c.decodeIfPresent([String: Traffic].self, forKey: .groups)) ?? [:]
        trackers = (try? c.decodeIfPresent([String: Traffic].self, forKey: .trackers)) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(total, forKey: .total)
        if !groups.isEmpty { try c.encode(groups, forKey: .groups) }
        if !trackers.isEmpty { try c.encode(trackers, forKey: .trackers) }
    }
}

/// What history.json holds.
public struct HistoryState: Codable, Equatable, Sendable {
    /// "yyyy-MM-dd" in local time → traffic. Days without traffic aren't stored.
    public var days: [String: DayTraffic] = [:]
    /// Torrent id → its all-time counters already accounted, so a restart doesn't count them again.
    public var lastSeen: [String: Traffic] = [:]

    public init() {}
}

/// Daily transfer history: folds counter growth into local-time day buckets and answers chart queries.
public struct HistoryLedger: Sendable {
    public private(set) var state: HistoryState
    public let calendar: Calendar
    /// Session counters folded in so far. The engine restarts them from zero each launch, so not persisted.
    private var sessionAccounted = Traffic()

    /// `autoupdatingCurrent` follows time-zone changes (travel), so "today" stays the user's local day.
    public init(state: HistoryState = HistoryState(), calendar: Calendar = .autoupdatingCurrent) {
        self.state = state
        self.calendar = calendar
    }

    public var isEmpty: Bool { state.days.values.allSatisfy { $0.total.isZero && $0.groups.isEmpty && $0.trackers.isEmpty } }

    // MARK: Recording

    /// Folds the growth of the engine's session counters (cumulative since launch) into the day of `date`.
    /// Returns true when the state changed.
    @discardableResult
    public mutating func recordSession(_ counters: Traffic, at date: Date) -> Bool {
        // Counters below what we accounted mean the engine restarted: everything it reports is new.
        let up = counters.up >= sessionAccounted.up ? counters.up - sessionAccounted.up : counters.up
        let down = counters.down >= sessionAccounted.down ? counters.down - sessionAccounted.down : counters.down
        sessionAccounted = counters
        guard up > 0 || down > 0 else { return false }
        state.days[dayKey(date), default: DayTraffic()].total += Traffic(up: up, down: down)
        return true
    }

    /// One torrent's lifetime counters and where its traffic is filed.
    public struct Sample: Sendable {
        public var id: String
        public var uploaded: Int64
        public var downloaded: Int64
        /// Group id string, "" = no group.
        public var group: String
        /// Tracker host, "" = no tracker.
        public var tracker: String

        public init(id: String, uploaded: Int64, downloaded: Int64, group: String, tracker: String) {
            self.id = id
            self.uploaded = uploaded
            self.downloaded = downloaded
            self.group = group
            self.tracker = tracker
        }
    }

    /// Folds the growth of each torrent's lifetime counters into the group and tracker buckets of the day of `date`.
    /// A torrent seen for the first time only sets its baseline (what it moved before — e.g. in Transmission —
    /// can't be dated). Counters that went backwards (resume data older than our last flush after a crash)
    /// re-baseline: only growth within one run of the counter is real traffic. Returns true when the state changed.
    @discardableResult
    public mutating func recordTorrents(_ samples: [Sample], at date: Date) -> Bool {
        var changed = false
        var key: String?
        for s in samples {
            let now = Traffic(up: s.uploaded, down: s.downloaded)
            guard let last = state.lastSeen[s.id] else {
                state.lastSeen[s.id] = now
                changed = true
                continue
            }
            guard now != last else { continue }
            let delta = Traffic(up: max(0, now.up - last.up), down: max(0, now.down - last.down))
            state.lastSeen[s.id] = now
            changed = true
            guard !delta.isZero else { continue }
            let k = key ?? dayKey(date)
            key = k
            state.days[k, default: DayTraffic()].groups[s.group, default: Traffic()] += delta
            state.days[k, default: DayTraffic()].trackers[s.tracker, default: Traffic()] += delta
        }
        return changed
    }

    /// Drops the per-torrent baseline (torrent removed).
    public mutating func forget(_ id: String) { state.lastSeen[id] = nil }

    /// Drops baselines of torrents that are gone.
    public mutating func retainTorrents(_ ids: Set<String>) {
        state.lastSeen = state.lastSeen.filter { ids.contains($0.key) }
    }

    /// Drops days older than `days` before `now` (~2 years by default).
    public mutating func prune(keepingDays days: Int = 731, now: Date) {
        guard let cutoff = calendar.date(byAdding: .day, value: -days, to: now) else { return }
        let oldest = dayKey(cutoff)
        state.days = state.days.filter { $0.key >= oldest }
    }

    // MARK: Day keys

    /// "yyyy-MM-dd" of `date` in the ledger's calendar (local time). Sorts chronologically as a string.
    public func dayKey(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Start of the day a key names, in the ledger's calendar.
    public func date(ofDay key: String) -> Date? {
        let p = key.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))
    }

    // MARK: Queries

    public enum Breakdown: String, CaseIterable, Sendable { case total, group, tracker }
    public enum Granularity: Sendable { case day, month }

    /// One bar: traffic of one series (a group id, tracker host, or "" for the total) in one bucket.
    public struct Point: Identifiable, Equatable, Sendable {
        public var id: String { "\(bucket.timeIntervalSince1970)|\(series)" }
        public var bucket: Date
        public var series: String
        public var traffic: Traffic

        public init(bucket: Date, series: String, traffic: Traffic) {
            self.bucket = bucket
            self.series = series
            self.traffic = traffic
        }
    }

    /// Start dates of the last `count` days or months ending with the one containing `end`, oldest first.
    public func buckets(_ granularity: Granularity, count: Int, endingAt end: Date) -> [Date] {
        let unit: Calendar.Component = granularity == .day ? .day : .month
        guard let last = calendar.dateInterval(of: unit, for: end)?.start else { return [] }
        return (0..<max(0, count)).reversed().compactMap { calendar.date(byAdding: unit, value: -$0, to: last) }
    }

    /// Traffic per bucket and series over the last `count` days or months ending with `end`.
    /// The total has a point for every bucket (zeros included); breakdowns only list series that moved data.
    public func series(_ breakdown: Breakdown, granularity: Granularity, count: Int, endingAt end: Date) -> [Point] {
        let starts = buckets(granularity, count: count, endingAt: end)
        guard let first = starts.first else { return [] }
        let firstKey = dayKey(first), lastKey = dayKey(end)
        var sums: [Date: [String: Traffic]] = [:]
        for (key, day) in state.days where key >= firstKey && key <= lastKey {
            guard let dayStart = date(ofDay: key) else { continue }
            let bucket = granularity == .day ? dayStart : (calendar.dateInterval(of: .month, for: dayStart)?.start ?? dayStart)
            switch breakdown {
            case .total: sums[bucket, default: [:]]["", default: Traffic()] += day.total
            case .group: for (k, t) in day.groups { sums[bucket, default: [:]][k, default: Traffic()] += t }
            case .tracker: for (k, t) in day.trackers { sums[bucket, default: [:]][k, default: Traffic()] += t }
            }
        }
        var points: [Point] = []
        for b in starts {
            let row = sums[b] ?? [:]
            if breakdown == .total {
                points.append(Point(bucket: b, series: "", traffic: row[""] ?? Traffic()))
            } else {
                for (k, t) in row.sorted(by: { $0.key < $1.key }) where !t.isZero {
                    points.append(Point(bucket: b, series: k, traffic: t))
                }
            }
        }
        return points
    }

    /// Series keys of a breakdown ordered by all-time volume, largest first — a stable order for colors,
    /// so switching the range doesn't repaint series.
    public func seriesKeys(_ breakdown: Breakdown) -> [String] {
        var totals: [String: Int64] = [:]
        for day in state.days.values {
            switch breakdown {
            case .total: totals["", default: 0] += day.total.sum
            case .group: for (k, t) in day.groups { totals[k, default: 0] += t.sum }
            case .tracker: for (k, t) in day.trackers { totals[k, default: 0] += t.sum }
            }
        }
        return totals.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
    }

    // MARK: Tracker host

    /// The tracker a torrent's traffic is filed under: the host of its first tracker (lowest tier, list order),
    /// which stays the same while mirrors in a tier take turns; else the host it last announced to; "" for none.
    public static func trackerKey(trackers: [(url: String, tier: Int)], currentTracker: String) -> String {
        let ordered = trackers.enumerated().sorted { ($0.element.tier, $0.offset) < ($1.element.tier, $1.offset) }
        for t in ordered { if let h = host(of: t.element.url) { return h } }
        return host(of: currentTracker) ?? ""
    }

    static func host(of url: String) -> String? {
        guard let h = URL(string: url.trimmingCharacters(in: .whitespaces))?.host, !h.isEmpty else { return nil }
        return h.lowercased()
    }
}
