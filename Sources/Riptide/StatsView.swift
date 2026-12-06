import SwiftUI
import TorrentKit

/// The Statistics window: live rates, this session, all-time totals, the library (lifetime per-torrent
/// totals, by group), top uploaders, things needing attention and the pre-migration Transmission history.
struct StatsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 12)]

    var body: some View {
        let library = Statistics.totals(model.torrents, transferring: model.transferring)
        let session = model.sessionCounters
        let uptime = Date().timeIntervalSince(model.sessionStart)
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                section("Now") {
                    StatCard(title: "Download", value: Fmt.speedAlways(model.totalDownloadRate), tint: .blue)
                    StatCard(title: "Upload", value: Fmt.speedAlways(model.totalUploadRate), tint: .green)
                    StatCard(title: "Active torrents", value: "\(library.transferringNow)",
                             detail: "of \(library.torrents) · \(library.seeding) seeding")
                    StatCard(title: "Connected peers", value: "\(session.connectedPeers)")
                    StatCard(title: "DHT nodes", value: "\(session.dhtNodes)")
                    StatCard(title: "Port \(String(model.settings.peerPort))", value: model.connectivity.headline.text,
                             tint: model.connectivity.headline.level == .good ? .green : .orange, small: true)
                }

                section("This session", subtitle: "since \(model.sessionStart.formatted(date: .omitted, time: .shortened)) · \(Fmt.duration(Int64(uptime)))") {
                    StatCard(title: "Downloaded", value: Fmt.bytes(session.downloadedPayload))
                    StatCard(title: "Uploaded", value: Fmt.bytes(session.uploadedPayload))
                    StatCard(title: "Ratio", value: ratioText(session.uploadedPayload, session.downloadedPayload))
                    StatCard(title: "Average upload", value: Fmt.speedAlways(uptime > 0 ? Int(Double(session.uploadedPayload) / uptime) : 0))
                    StatCard(title: "Protocol overhead", value: overhead(session),
                             detail: "of \(Fmt.bytes(session.uploadedTotal + session.downloadedTotal)) transferred")
                        .help("Share of traffic that isn't file data: handshakes, piece requests, have messages, keep-alives, peer exchange, DHT and tracker traffic. TCP/IP packet headers aren't counted.")
                }

                section("All time in Riptide", subtitle: "\(model.allTime.sessions) session\(model.allTime.sessions == 1 ? "" : "s") since \(model.allTime.since.formatted(date: .abbreviated, time: .omitted))") {
                    StatCard(title: "Downloaded", value: Fmt.bytes(model.allTime.downloaded))
                    StatCard(title: "Uploaded", value: Fmt.bytes(model.allTime.uploaded))
                    StatCard(title: "Ratio", value: ratioText(model.allTime.uploaded, model.allTime.downloaded))
                    StatCard(title: "Running time", value: Fmt.duration(Int64(model.allTime.activeSeconds)))
                }

                section("Library", subtitle: "lifetime totals of the torrents you have now, including their history from Transmission") {
                    StatCard(title: "Torrents", value: "\(library.torrents)", detail: Fmt.bytes(library.size))
                    StatCard(title: "Uploaded", value: Fmt.bytes(library.uploaded), tint: .green)
                    StatCard(title: "Downloaded", value: Fmt.bytes(library.downloaded), tint: .blue)
                    StatCard(title: "Global ratio", value: Fmt.ratio(library.ratio))
                    StatCard(title: "Average seeding time", value: Fmt.duration(library.torrents > 0 ? library.seedingSeconds / Int64(library.torrents) : 0),
                             detail: "per torrent")
                }

                HistoryChartsSection()
                groupsTable
                topUploaders
                attention

                if let tr = model.transmissionHistory {
                    section("Transmission", subtitle: "its own lifetime totals before the migration (read-only)") {
                        StatCard(title: "Downloaded", value: Fmt.bytes(tr.downloaded))
                        StatCard(title: "Uploaded", value: Fmt.bytes(tr.uploaded))
                        StatCard(title: "Ratio", value: Fmt.ratio(tr.ratio))
                        StatCard(title: "Sessions", value: "\(tr.sessions)", detail: "\(Fmt.duration(tr.activeSeconds)) active")
                        StatCard(title: "Combined ratio", value: Fmt.ratio(Statistics.ratio(
                            uploaded: tr.uploaded + model.allTime.uploaded, downloaded: tr.downloaded + model.allTime.downloaded)),
                                 detail: "Transmission + Riptide")
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 560, minHeight: 400)
    }

    // MARK: Sections

    private var groupsTable: some View {
        let rows = Statistics.byGroup(model.torrents, library: model.library, transferring: model.transferring)
        return VStack(alignment: .leading, spacing: 8) {
            Text("By group").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                GridRow {
                    Text("Group"); Text("Torrents"); Text("Size"); Text("Uploaded"); Text("Ratio"); Text("Active")
                }
                .font(.caption).foregroundStyle(.secondary)
                Divider().gridCellColumns(6)
                ForEach(rows) { r in
                    GridRow {
                        HStack(spacing: 6) {
                            Circle().fill(r.group.map { Color(hex: $0.colorHex) } ?? .gray).frame(width: 8, height: 8)
                            Text(r.group?.name ?? "No group")
                        }
                        Text("\(r.totals.torrents)").gridColumnAlignment(.trailing)
                        Text(Fmt.bytes(r.totals.size)).gridColumnAlignment(.trailing)
                        Text(Fmt.bytes(r.totals.uploaded)).gridColumnAlignment(.trailing)
                        Text(Fmt.ratio(r.totals.ratio)).gridColumnAlignment(.trailing)
                        Text("\(r.totals.transferringNow)").gridColumnAlignment(.trailing)
                    }
                    .monospacedDigit()
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var topUploaders: some View {
        let top = Statistics.topUploaders(model.torrents)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Top uploaders").font(.headline)
            VStack(spacing: 6) {
                ForEach(top) { t in
                    HStack {
                        Text(t.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(Fmt.bytes(t.uploaded)).monospacedDigit()
                        Text("ratio \(Fmt.ratio(t.ratio))").monospacedDigit().foregroundStyle(.secondary).frame(width: 90, alignment: .trailing)
                    }
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder
    private var attention: some View {
        let reasons = Dictionary(grouping: model.trackerErrors.values, by: { $0 }).mapValues(\.count)
            .sorted { $0.value > $1.value }
        let errors = model.count(.errors)
        if !reasons.isEmpty || errors > 0 {
            VStack(alignment: .leading, spacing: 8) {
                Text("Needs attention").font(.headline)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(reasons, id: \.key) { reason, n in
                        Label("\(n) torrent\(n == 1 ? "" : "s"): tracker says “\(reason)”", systemImage: "antenna.radiowaves.left.and.right.slash")
                            .foregroundStyle(.orange)
                    }
                    if errors > 0 {
                        Label("\(errors) torrent\(errors == 1 ? "" : "s") with errors", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                    HStack {
                        if !reasons.isEmpty {
                            Button("Show Tracker Errors") { show(.trackerErrors) }
                        }
                        if errors > 0 { Button("Show Errors") { show(.errors) } }
                    }
                    if reasons.contains(where: { $0.key.localizedCaseInsensitiveContains("unregistered") }) {
                        Text("“Unregistered” means the tracker deleted the torrent (often replaced by a season pack). Seeding it does nothing; remove it and keep the files if you still want them.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    // MARK: Helpers

    private func show(_ filter: StatusFilter) {
        model.sidebarSelection = .status(filter)
        openWindow(id: "main")
    }

    private func overhead(_ c: SessionCounters) -> String {
        let wire = c.uploadedTotal + c.downloadedTotal
        let payload = c.uploadedPayload + c.downloadedPayload
        guard wire > 0, payload > 0 else { return "–" }
        return String(format: "%.1f%%", Double(wire - payload) / Double(wire) * 100)
    }

    /// "–" until something was downloaded or uploaded; ∞ when only uploading.
    private func ratioText(_ up: Int64, _ down: Int64) -> String {
        up == 0 && down == 0 ? "–" : Fmt.ratio(Statistics.ratio(uploaded: up, downloaded: down))
    }

    private func section<Content: View>(_ title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) { content() }
        }
    }
}

struct StatCard: View {
    let title: String
    let value: String
    var detail: String? = nil
    var tint: Color = .primary
    var small = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text(value)
                .font(small ? .callout.weight(.semibold) : .title2.weight(.semibold))
                .foregroundStyle(tint)
                .monospacedDigit()
                .lineLimit(small ? 2 : 1)
                .minimumScaleFactor(0.7)
            if let detail { Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }
}
