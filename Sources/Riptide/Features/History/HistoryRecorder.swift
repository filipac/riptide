import Charts
import SwiftUI
import TorrentKit

/// Daily transfer history (overall, per tracker, per group) for the Statistics window's charts.
/// Overall traffic comes from the engine's session counters; the breakdowns from the growth of each torrent's
/// lifetime counters. Kept in history.json (daily buckets in local time, ~2 years), flushed every minute.
@MainActor
@Observable
final class HistoryRecorder: AppFeature {
    /// Bumped when the charts should redraw (on load and at every flush, not every second).
    private(set) var revision = 0
    @ObservationIgnored private(set) var ledger = HistoryLedger()
    @ObservationIgnored private var store: JSONStore<HistoryState>?
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var lastFlush = Date()
    /// Torrent id → tracker host its traffic is filed under (from its tracker list, refreshed off the main thread).
    @ObservationIgnored private var trackerHosts: [String: String] = [:]
    @ObservationIgnored private var lastTrackerRefresh: Date?
    @ObservationIgnored private var refreshingTrackers = false

    private static let flushInterval: TimeInterval = 60
    private static let trackerRefreshInterval: TimeInterval = 300

    func start(model: AppModel) {
        let store = JSONStore<HistoryState>(url: model.stateDirectory.appendingPathComponent("history.json"))
        self.store = store
        ledger = HistoryLedger(state: store.load() ?? HistoryState())
        revision += 1
    }

    func tick(model: AppModel) {
        guard store != nil else { return }
        let now = Date()
        record(model, now: now)
        refreshTrackersIfNeeded(model, now: now)
        if now.timeIntervalSince(lastFlush) >= Self.flushInterval { flush(model) }
    }

    private func record(_ model: AppModel, now: Date) {
        let c = model.sessionCounters
        if ledger.recordSession(Traffic(up: c.uploadedPayload, down: c.downloadedPayload), at: now) { dirty = true }
        let samples = model.torrents.map { t in
            HistoryLedger.Sample(id: t.id, uploaded: t.uploaded, downloaded: t.downloaded,
                                 group: model.library.groupID(of: t.id)?.uuidString ?? "",
                                 tracker: trackerHosts[t.id] ?? HistoryLedger.trackerKey(trackers: [], currentTracker: t.currentTracker))
        }
        if ledger.recordTorrents(samples, at: now) { dirty = true }
    }

    func handle(_ event: EngineEvent, model: AppModel) {
        if case .torrentRemoved(let id) = event {
            ledger.forget(id)
            trackerHosts[id] = nil
            dirty = true
        }
    }

    func stop(model: AppModel) {
        guard store != nil else { return }
        record(model, now: Date())
        flush(model)
    }

    private func flush(_ model: AppModel) {
        lastFlush = Date()
        guard dirty, let store else { return }
        if !model.torrents.isEmpty { ledger.retainTorrents(Set(model.torrents.map(\.id))) }
        ledger.prune(now: lastFlush)
        do {
            try store.save(ledger.state)
            dirty = false
        } catch {
            model.log("Couldn't save transfer history: \(error.localizedDescription)")
        }
        revision += 1
    }

    /// Every few minutes, or sooner when a torrent has no host yet (just added, first launch).
    private func refreshTrackersIfNeeded(_ model: AppModel, now: Date) {
        guard !refreshingTrackers, let session = model.session, !model.torrents.isEmpty else { return }
        let age = lastTrackerRefresh.map { now.timeIntervalSince($0) } ?? .infinity
        let unknown = model.torrents.contains { trackerHosts[$0.id] == nil }
        guard age >= Self.trackerRefreshInterval || (unknown && age >= 30) else { return }
        refreshingTrackers = true
        lastTrackerRefresh = now
        let torrents = model.torrents.map { (id: $0.id, current: $0.currentTracker) }
        Task.detached(priority: .utility) { [weak self] in
            var hosts: [String: String] = [:]
            for t in torrents {
                let list = session.trackers(t.id).map { (url: $0.url, tier: $0.tier) }
                hosts[t.id] = HistoryLedger.trackerKey(trackers: list, currentTracker: t.current)
            }
            await self?.trackersRefreshed(hosts)
        }
    }

    private func trackersRefreshed(_ hosts: [String: String]) {
        refreshingTrackers = false
        trackerHosts.merge(hosts) { $1 }
    }
}

// MARK: - Charts

enum HistoryRange: String, CaseIterable, Identifiable {
    case days30, months12
    var id: Self { self }
    var label: String { self == .days30 ? "30 Days" : "12 Months" }
}

extension HistoryLedger.Breakdown {
    var label: String {
        switch self {
        case .total: "Total"
        case .group: "By Group"
        case .tracker: "By Tracker"
        }
    }
}

/// Section in the Statistics window: daily (30 days) or monthly (12 months) upload/download bars, in total
/// or broken down by group or tracker.
struct HistoryChartsSection: View {
    @Environment(AppModel.self) private var model
    @AppStorage("historyRange") private var range: HistoryRange = .days30
    @AppStorage("historyBreakdown") private var breakdown: HistoryLedger.Breakdown = .total

    var body: some View {
        let recorder = model.features.history
        let _ = recorder.revision
        let ledger = recorder.ledger
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Transfer history").font(.headline)
                Text("uploaded above the line, downloaded below").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("Breakdown", selection: $breakdown) {
                    ForEach(HistoryLedger.Breakdown.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Picker("Range", selection: $range) {
                    ForEach(HistoryRange.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            Group {
                if ledger.isEmpty {
                    Text("No history yet. Riptide records how much it uploads and downloads each day; the charts fill in from today.")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    HistoryChart(data: chartData(ledger))
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func chartData(_ ledger: HistoryLedger) -> HistoryChart.Data {
        let granularity: HistoryLedger.Granularity = range == .days30 ? .day : .month
        let count = range == .days30 ? 30 : 12
        let now = Date()
        let points = ledger.series(breakdown, granularity: granularity, count: count, endingAt: now)
        let buckets = ledger.buckets(granularity, count: count, endingAt: now)
        var data = HistoryChart.Data(points: points, series: [], buckets: buckets, granularity: granularity,
                                     calendar: ledger.calendar)
        switch breakdown {
        case .total:
            break   // colored by direction
        case .group:
            let groups = Set(model.library.groups.map(\.id.uuidString))
            data.series = model.library.groups.map { .init(key: $0.id.uuidString, name: $0.name, color: Color(hex: $0.colorHex)) }
                + [.init(key: "", name: "No group", color: .gray), .init(key: "deleted", name: "Deleted groups", color: .secondary)]
            data.relabel { $0.isEmpty || groups.contains($0) ? $0 : "deleted" }
        case .tracker:
            // Colors follow the host's all-time rank, so switching the range doesn't repaint them.
            let palette: [Color] = [.blue, .orange, .purple, .teal, .pink, .brown]
            let named = Array(ledger.seriesKeys(.tracker).filter { !$0.isEmpty }.prefix(palette.count))
            data.series = named.enumerated().map { .init(key: $1, name: $1, color: palette[$0]) }
                + [.init(key: "other", name: "Other trackers", color: .gray), .init(key: "", name: "No tracker", color: .secondary)]
            data.relabel { $0.isEmpty || named.contains($0) ? $0 : "other" }
        }
        let used = Set(data.points.map(\.series))
        data.series.removeAll { !used.contains($0.key) }
        return data
    }
}

/// The bars. Upload goes up, download goes down, so both directions and a breakdown fit one chart
/// with a single byte axis.
struct HistoryChart: View {
    struct Series: Hashable {
        let key: String
        let name: String
        let color: Color
    }

    struct Data {
        var points: [HistoryLedger.Point]
        /// Empty = total (colored by direction).
        var series: [Series]
        var buckets: [Date]
        var granularity: HistoryLedger.Granularity
        var calendar: Calendar

        /// Files series under other keys (deleted groups, minor trackers), merging what lands together.
        mutating func relabel(_ key: (String) -> String) {
            var merged: [Date: [String: Traffic]] = [:]
            for p in points { merged[p.bucket, default: [:]][key(p.series), default: Traffic()] += p.traffic }
            points = merged.sorted { $0.key < $1.key }.flatMap { bucket, row in
                row.sorted { $0.key < $1.key }.map { HistoryLedger.Point(bucket: bucket, series: $0.key, traffic: $0.value) }
            }
        }
    }

    let data: Data
    @State private var selection: Date?

    private var unit: Calendar.Component { data.granularity == .day ? .day : .month }
    private var isTotal: Bool { data.series.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            chart.frame(height: 210)
            summary
        }
    }

    private var chart: some View {
        let names = Dictionary(data.series.map { ($0.key, $0.name) }, uniquingKeysWith: { a, _ in a })
        let domain = isTotal ? ["Uploaded", "Downloaded"] : data.series.map(\.name)
        let colors = isTotal ? [Color.green, Color.blue] : data.series.map(\.color)
        let width = MarkDimension.ratio(0.65)
        return Chart {
            ForEach(data.points) { p in
                let up = isTotal ? "Uploaded" : names[p.series] ?? p.series
                let down = isTotal ? "Downloaded" : names[p.series] ?? p.series
                if p.traffic.up > 0 {
                    BarMark(x: .value("Date", p.bucket, unit: unit), y: .value("Bytes", Double(p.traffic.up)), width: width)
                        .foregroundStyle(by: .value("Series", up))
                        .cornerRadius(2)
                }
                if p.traffic.down > 0 {
                    BarMark(x: .value("Date", p.bucket, unit: unit), y: .value("Bytes", -Double(p.traffic.down)), width: width)
                        .foregroundStyle(by: .value("Series", down))
                        .cornerRadius(2)
                }
            }
            // Plain colors: hierarchical styles (.secondary) inside a chart pick up the series scale.
            RuleMark(y: .value("Zero", 0)).foregroundStyle(Color.primary.opacity(0.3)).lineStyle(StrokeStyle(lineWidth: 1))
            if let selected = selectedBucket {
                RectangleMark(x: .value("Selected", selected, unit: unit))
                    .foregroundStyle(Color.primary.opacity(0.07))
                    .zIndex(-1)
                // The tooltip rides on its own invisible mark so it draws above the bars, not under them with the band.
                RuleMark(x: .value("Selected", selected, unit: unit))
                    .foregroundStyle(Color.clear)
                    .zIndex(1)
                    .annotation(position: .top, spacing: 0, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        tooltip(for: selected)
                    }
            }
        }
        .chartForegroundStyleScale(domain: domain, range: colors)
        .chartXScale(domain: xDomain)
        .chartXAxis {
            if data.granularity == .day {
                AxisMarks(values: .stride(by: .day, count: 7)) { _ in
                    AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                }
            } else {
                AxisMarks(values: .stride(by: .month)) { _ in
                    AxisValueLabel(format: .dateTime.month(.abbreviated), centered: true)
                }
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let v = value.as(Double.self) { Text(v == 0 ? "0" : Fmt.bytes(Int64(abs(v)))) }
                }
            }
        }
        .chartLegend(position: .bottom, alignment: .leading)
        .chartXSelection(value: $selection)
    }

    private var xDomain: ClosedRange<Date> {
        let first = data.buckets.first ?? Date()
        let lastStart = data.buckets.last ?? first
        let end = data.calendar.date(byAdding: unit, value: 1, to: lastStart) ?? lastStart
        return first...end
    }

    /// The bucket under the pointer (selection gives a raw date).
    private var selectedBucket: Date? {
        guard let selection else { return nil }
        return data.buckets.last { $0 <= selection }
    }

    private func label(_ bucket: Date) -> String {
        data.granularity == .day ? bucket.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
                                 : bucket.formatted(.dateTime.month(.wide).year())
    }

    private func tooltip(for bucket: Date) -> some View {
        let rows = data.points.filter { $0.bucket == bucket }
        let total = rows.reduce(Traffic()) { $0 + $1.traffic }
        let names = Dictionary(data.series.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        return VStack(alignment: .leading, spacing: 3) {
            Text(label(bucket)).font(.caption.weight(.semibold))
            Text("↑ \(Fmt.bytes(total.up))   ↓ \(Fmt.bytes(total.down))").font(.caption).monospacedDigit()
            if !isTotal {
                ForEach(rows.sorted { $0.traffic.sum > $1.traffic.sum }.prefix(6), id: \.series) { p in
                    HStack(spacing: 5) {
                        Circle().fill(names[p.series]?.color ?? .gray).frame(width: 7, height: 7)
                        Text(names[p.series]?.name ?? p.series).lineLimit(1)
                        Spacer(minLength: 8)
                        Text("↑ \(Fmt.bytes(p.traffic.up))  ↓ \(Fmt.bytes(p.traffic.down))").monospacedDigit()
                    }
                    .font(.caption2)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: 280, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
        .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
    }

    private var summary: some View {
        let total = data.points.reduce(Traffic()) { $0 + $1.traffic }
        let span = data.granularity == .day ? "Last 30 days" : "Last 12 months"
        return Text("\(span): ↑ \(Fmt.bytes(total.up)) uploaded · ↓ \(Fmt.bytes(total.down)) downloaded")
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
    }
}
