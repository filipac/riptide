import SwiftUI
import TorrentKit

/// A live map of what's transferring: this Mac in the middle, active torrents around it, their peers fanned out
/// beyond. Lines carry flowing dashes: blue for data coming in, green for data going out; width and flow speed
/// follow the rate. Hover a node for details, click a torrent to inspect it. Peers are fetched only while this
/// view is shown (`SwarmMapSource`: the Mac's AppModel or the iPad's PadModel). Shared by both apps.
///
/// `focus`: one torrent in the middle with all its peers (inspector ▸ Map), instead of the whole app.
struct SwarmMapView: View {
    static let maxTorrents = 12
    static let maxPeersPerTorrent = 14
    static let maxFocusPeers = 28
    /// Below this a connection is only keep-alives: drawn as idle.
    nonisolated static let busyRate = 1024

    let source: any SwarmMapSource
    var focus: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = SwarmMotion()
    @State private var slots = SwarmSlots()
    @State private var hovered: String?

    var body: some View {
        let scene = SwarmScene(source: source, focus: focus, slots: slots)
        ZStack(alignment: .topLeading) {
            if scene.torrents.isEmpty || (focus != nil && scene.peerCount + scene.torrents[0].idlePeers == 0) {
                ContentUnavailableView(focus == nil ? "Nothing Is Transferring" : "No Peers Connected",
                                       systemImage: "point.3.filled.connected.trianglepath.dotted",
                                       description: Text(focus == nil
                                           ? "The map shows torrents that are uploading or downloading and the peers they're connected to."
                                           : "Peers appear here as they connect."))
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { timeline in
                    Canvas { ctx, size in
                        let targets = SwarmLayout.positions(for: scene.layoutInput, ringCapacity: scene.ringCapacity, in: size,
                                                            torrentAtCenter: focus != nil)
                        let positions = motion.step(to: targets, parents: scene.parents, now: timeline.date)
                        SwarmRenderer(scene: scene, positions: positions, hovered: hovered, showCenter: focus == nil,
                                      motion: motion, animate: !reduceMotion).draw(in: &ctx, size: size)
                    }
                }
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point): hovered = motion.hit(point, scene: scene)
                    case .ended: hovered = nil
                    }
                }
                .onTapGesture { point in
                    guard focus == nil else { return }
                    if let key = motion.hit(point, scene: scene), scene.torrent(key) != nil { source.openTorrent(key) }
                }
                if focus == nil { legend(scene) } else { compactLegend(scene) }
                if let hovered, let card = scene.card(for: hovered, source: source) {
                    HoverCard(lines: card)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { source.mapAppeared(focus: focus) }
        .onDisappear { source.mapDisappeared(focus: focus) }
        .background(
            RadialGradient(colors: [Color.accentColor.opacity(0.07), .clear], center: .center, startRadius: 20, endRadius: 600)
        )
    }

    private func compactLegend(_ scene: SwarmScene) -> some View {
        HStack(spacing: 10) {
            Label("In", systemImage: "circle.fill").foregroundStyle(SwarmRenderer.down)
            Label("Out", systemImage: "circle.fill").foregroundStyle(SwarmRenderer.up)
            Label("LAN", systemImage: "circle").foregroundStyle(SwarmRenderer.lan)
            Text("\(scene.peerCount) busy · \(scene.torrents.first?.idlePeers ?? 0) idle").foregroundStyle(.secondary)
        }
        .labelStyle(LegendLabelStyle())
        .font(.caption2)
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }

    private func legend(_ scene: SwarmScene) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Label("Download", systemImage: "circle.fill").foregroundStyle(SwarmRenderer.down)
                Label("Upload", systemImage: "circle.fill").foregroundStyle(SwarmRenderer.up)
                Label("Local network", systemImage: "circle").foregroundStyle(SwarmRenderer.lan)
            }
            .labelStyle(LegendLabelStyle())
            Text("\(scene.torrents.count) active torrent\(scene.torrents.count == 1 ? "" : "s") · \(scene.peerCount) busy peers"
                 + (scene.hiddenTorrents > 0 ? " · \(scene.hiddenTorrents) quieter torrents not shown" : ""))
                .foregroundStyle(.secondary)
            Picker("Refresh", selection: Binding(get: { source.mapRefreshInterval }, set: { source.setMapRefresh($0) })) {
                Text("Every 2 s").tag(2.0)
                Text("Every second").tag(1.0)
                Text("Twice a second").tag(0.5)
                Text("4 times a second").tag(0.25)
            }
            .pickerStyle(.menu)
            .fixedSize()
            .help("How often the map fetches peers and speeds. Faster costs a little CPU, only while a map is open.")
        }
        .font(.caption)
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(12)
    }
}

private struct LegendLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.font(.system(size: 8)); configuration.title.foregroundStyle(.primary) }
    }
}

private struct HoverCard: View {
    let lines: [String]
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(lines.first ?? "").font(.callout.weight(.semibold)).lineLimit(2)
            ForEach(Array(lines.dropFirst().enumerated()), id: \.offset) { Text($0.element).font(.caption).foregroundStyle(.secondary) }
        }
        .monospacedDigit()
        .padding(10)
        .frame(maxWidth: 320, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Scene

/// What the map shows, built from the model once per view update (≈ once a second).
struct SwarmScene {
    struct Peer {
        let key: String
        let info: PeerInfo
        let isLocal: Bool
        var rate: Int { info.downloadRate + info.uploadRate }
        var isIdle: Bool { rate < SwarmMapView.busyRate }
    }
    struct Torrent {
        let status: TorrentStatus
        let title: String
        let slot: Int
        /// In slot order (see `SwarmSlots`), not by speed: nodes keep their place.
        let peers: [Peer]
        let peerSlots: [Int]
        let peerCapacity: Int
        let idlePeers: Int
        var id: String { status.id }
    }

    let torrents: [Torrent]
    let ringCapacity: Int
    let hiddenTorrents: Int
    let totalDown: Int
    let totalUp: Int

    /// Peers actually moving data.
    var peerCount: Int { torrents.reduce(0) { $0 + $1.peers.filter { !$0.isIdle }.count } }
    var layoutInput: [SwarmLayout.Torrent] {
        torrents.map { t in
            SwarmLayout.Torrent(id: t.id, slot: t.slot, peers: zip(t.peers, t.peerSlots).map { SwarmLayout.Peer(key: $0.key, slot: $1) },
                                peerCapacity: t.peerCapacity)
        }
    }
    var parents: [String: String] {
        var out: [String: String] = [:]
        for t in torrents { out[t.id] = SwarmLayout.centerKey; for p in t.peers { out[p.key] = t.id } }
        return out
    }

    @MainActor
    init(source model: any SwarmMapSource, focus: String? = nil, slots: SwarmSlots) {
        let own = model.ownAddresses
        let now = Date()
        func node(_ t: TorrentStatus, slot: Int, _ all: [PeerInfo], includeIdle: Bool) -> Torrent {
            let candidates = includeIdle ? all : all.filter { $0.downloadRate + $0.uploadRate >= SwarmMapView.busyRate }
            let byKey = Dictionary(candidates.map { ("\(t.id)|\($0.id)", $0) }, uniquingKeysWith: { a, _ in a })
            let assigned = slots.peers(of: t.id, focus: focus != nil,
                                       members: byKey.map { (key: $0.key, weight: $0.value.downloadRate + $0.value.uploadRate) }, now: now)
            let peers = assigned.slots.compactMap { s in
                byKey[s.key].map { Peer(key: s.key, info: $0, isLocal: LocalNetwork.isOnLink($0.ip, addresses: own)) }
            }
            let peerSlots = assigned.slots.filter { byKey[$0.key] != nil }.map(\.slot)
            let busyShown = peers.filter { !$0.isIdle }.count
            return Torrent(status: t, title: Self.shortTitle(t.name), slot: slot, peers: peers, peerSlots: peerSlots,
                           peerCapacity: assigned.capacity, idlePeers: max(0, all.count - busyShown))
        }
        if let focus {
            // Inspector ▸ Map: this torrent and every peer (idle ones faded), from the inspector's peer list.
            let peers = model.mapPeers[focus] ?? model.focusPeers(focus)
            torrents = (model.mapStatuses[focus] ?? model.status(focus)).map { [node($0, slot: 0, peers, includeIdle: true)] } ?? []
            ringCapacity = 1
            hiddenTorrents = 0
            totalDown = torrents.first?.status.downloadRate ?? 0
            totalUp = torrents.first?.status.uploadRate ?? 0
            return
        }
        let active = model.torrents.filter { model.transferring.contains($0.id) }.map { model.mapStatuses[$0.id] ?? $0 }
        let ring = slots.torrents(members: active.map { (key: $0.id, weight: $0.downloadRate + $0.uploadRate) }, now: now)
        let byID = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })
        torrents = ring.slots.compactMap { s in byID[s.key].map { node($0, slot: s.slot, model.mapPeers[$0.id] ?? [], includeIdle: false) } }
        ringCapacity = ring.capacity
        hiddenTorrents = active.count - torrents.count
        let fresh = model.mapStatuses.values
        totalDown = fresh.isEmpty ? model.totalDownloadRate : fresh.reduce(0) { $0 + $1.downloadRate }
        totalUp = fresh.isEmpty ? model.totalUploadRate : fresh.reduce(0) { $0 + $1.uploadRate }
    }

    func torrent(_ key: String) -> Torrent? { torrents.first { $0.id == key } }
    func peer(_ key: String) -> (Peer, Torrent)? {
        for t in torrents { if let p = t.peers.first(where: { $0.key == key }) { return (p, t) } }
        return nil
    }

    /// "Severance · S2" / "The Family Plan" instead of the whole release name.
    static func shortTitle(_ name: String) -> String {
        guard let info = ReleaseInfo.parse(name) else { return name.count > 34 ? String(name.prefix(32)) + "…" : name }
        if case .show(let seasons, let episode) = info.kind, let first = seasons.first {
            let s = seasons.count > 1 ? "S\(first)–\(seasons.last!)" : "S\(first)"
            return "\(info.title) · \(s)\(episode.map { "E\($0)" } ?? "")"
        }
        return info.title
    }

    @MainActor
    func card(for key: String, source model: any SwarmMapSource) -> [String]? {
        if key == SwarmLayout.centerKey {
            return ["This Mac", "↓ \(Fmt.speedAlways(totalDown))   ↑ \(Fmt.speedAlways(totalUp))",
                    "\(torrents.count) torrents on the map, \(peerCount) busy peers"]
        }
        if let t = torrent(key) {
            return [t.status.name,
                    "↓ \(Fmt.speedAlways(t.status.downloadRate))   ↑ \(Fmt.speedAlways(t.status.uploadRate))",
                    "\(Fmt.percent(t.status.progress)) · \(t.status.connectedPeers) connected (\(t.peers.filter { !$0.isIdle }.count) busy, \(t.idlePeers) idle)"]
        }
        if let (p, t) = peer(key) {
            let i = p.info
            let address = (i.ip.contains(":") ? "[\(i.ip)]" : i.ip) + ":\(String(i.port))"
            let country = model.country(for: i.ip).map { "\(CountryDatabase.flag($0)) \($0)" }
            let flags = [p.isLocal ? "local network" : nil, i.isIncoming ? "incoming" : "outgoing", i.isUTP ? "µTP" : "TCP",
                         i.isEncrypted ? "encrypted" : nil, i.isSeed ? "seed" : nil].compactMap { $0 }
            return [i.client.isEmpty ? address : i.client,
                    [address, country].compactMap { $0 }.joined(separator: "  "),
                    "↓ \(Fmt.speedAlways(i.downloadRate))   ↑ \(Fmt.speedAlways(i.uploadRate))",
                    "Has \(Fmt.percent(i.progress)) · \(flags.joined(separator: ", "))",
                    "Torrent: \(t.title)"]
        }
        return nil
    }
}

// MARK: - Slots

/// Keeps every node in its place across updates (see `SlotAllocator`): torrents on the ring, peers in each fan.
@MainActor
final class SwarmSlots {
    private var ring = SlotAllocator(tiers: [1, 2, 4, 8, SwarmMapView.maxTorrents])
    private var fans = SlotAllocator(tiers: [6, 10, SwarmMapView.maxPeersPerTorrent])
    private var focusFan = SlotAllocator(tiers: [8, 16, SwarmMapView.maxFocusPeers])

    func torrents(members: [(key: String, weight: Int)], now: Date) -> (slots: [(key: String, slot: Int)], capacity: Int) {
        let result = ring.assign(group: "ring", members: members, now: now)
        fans.keep(only: Set(result.slots.map(\.key)))
        return result
    }

    func peers(of torrent: String, focus: Bool, members: [(key: String, weight: Int)], now: Date) -> (slots: [(key: String, slot: Int)], capacity: Int) {
        if focus {
            focusFan.keep(only: [torrent])
            return focusFan.assign(group: torrent, members: members, now: now)
        }
        return fans.assign(group: torrent, members: members, now: now)
    }
}

// MARK: - Motion

/// Eases nodes towards their layout positions; new nodes grow out of their parent.
@MainActor
final class SwarmMotion {
    private(set) var positions: [String: CGPoint] = [:]
    private var last: Date?
    private var dt: Double = 0
    /// Per line: the rate shown (eased toward the latest sample) and how far its dashes have travelled.
    private var flows: [String: (rate: Double, phase: CGFloat)] = [:]
    private var touched: Set<String> = []

    func step(to targets: [String: CGPoint], parents: [String: String], now: Date) -> [String: CGPoint] {
        dt = min(0.1, max(0, last.map { now.timeIntervalSince($0) } ?? 0))
        last = now
        flows = flows.filter { touched.contains($0.key) }  // lines that weren't drawn last frame are gone
        touched.removeAll(keepingCapacity: true)
        let k = CGFloat(1 - exp(-dt * 5))
        var next: [String: CGPoint] = [:]
        for (key, target) in targets {
            let start = positions[key] ?? parents[key].flatMap { positions[$0] } ?? positions[SwarmLayout.centerKey] ?? target
            next[key] = CGPoint(x: start.x + (target.x - start.x) * k, y: start.y + (target.y - start.y) * k)
        }
        positions = next
        return next
    }

    /// The eased rate and dash phase for a line this frame. The phase advances by the current speed instead of
    /// being time × speed, which jumped whenever a new rate arrived.
    func flow(_ key: String, rate: Int, animate: Bool) -> (rate: Int, phase: CGFloat) {
        touched.insert(key)
        var f = flows[key] ?? (Double(rate), 0)
        f.rate += (Double(rate) - f.rate) * (1 - exp(-dt * 4))
        if animate { f.phase += CGFloat(dt) * SwarmLayout.flowSpeed(forRate: Int(f.rate)) }
        flows[key] = f
        return (Int(f.rate), f.phase)
    }

    /// The node under `point`: torrents and this Mac first (they're bigger), then the nearest peer.
    func hit(_ point: CGPoint, scene: SwarmScene) -> String? {
        func d(_ key: String) -> CGFloat { positions[key].map { hypot($0.x - point.x, $0.y - point.y) } ?? .infinity }
        if positions[SwarmLayout.centerKey] != nil, d(SwarmLayout.centerKey) < 40 { return SwarmLayout.centerKey }
        if let t = scene.torrents.map(\.id).min(by: { d($0) < d($1) }), d(t) < 46 { return t }
        let peers = scene.torrents.flatMap { $0.peers.map(\.key) }
        if let p = peers.min(by: { d($0) < d($1) }), d(p) < 16 { return p }
        return nil
    }
}

// MARK: - Drawing

@MainActor
struct SwarmRenderer {
    static let down = Color.blue
    static let up = Color.green
    static let lan = Color.teal

    let scene: SwarmScene
    let positions: [String: CGPoint]
    let hovered: String?
    var showCenter = true
    let motion: SwarmMotion
    var animate = true

    /// Peers per torrent that get a client/speed label: all of them when there's room (one or two torrents),
    /// fewer as torrents share the map, never under 4; 12 in the inspector's single-torrent map.
    private var labelBudget: Int {
        guard showCenter else { return 12 }
        return max(4, min(SwarmMapView.maxPeersPerTorrent, 28 / max(1, scene.torrents.count)))
    }

    /// With a hovered node, everything not connected to it fades.
    private func emphasis(_ keys: String...) -> Double {
        guard let hovered else { return 1 }
        return keys.contains(hovered) ? 1 : 0.18
    }

    func draw(in ctx: inout GraphicsContext, size: CGSize) {
        let center = positions[SwarmLayout.centerKey] ?? CGPoint(x: size.width / 2, y: size.height / 2)
        // Edges first, nodes on top.
        for t in scene.torrents {
            guard let node = positions[t.id] else { continue }
            let torrentFocus = hovered.map { h in h == t.id || h == SwarmLayout.centerKey || t.peers.contains { $0.key == h } } ?? true
            if showCenter {
                flow(&ctx, key: t.id, from: center, to: node, up: t.status.uploadRate, down: t.status.downloadRate,
                     opacity: torrentFocus ? 1 : 0.15)
            }
            for p in t.peers {
                guard let point = positions[p.key] else { continue }
                flow(&ctx, key: p.key, from: node, to: point, up: p.isIdle ? 0 : p.info.uploadRate, down: p.isIdle ? 0 : p.info.downloadRate,
                     opacity: emphasis(p.key, t.id) * (p.isIdle ? 0.6 : 1))
            }
        }
        for t in scene.torrents {
            for (rank, p) in t.peers.enumerated() {
                guard let point = positions[p.key] else { continue }
                let labelled = (!p.isIdle && rank < labelBudget) || hovered == p.key
                peerNode(&ctx, p, at: point, center: positions[t.id] ?? center, labelled: labelled, opacity: emphasis(p.key, t.id))
            }
        }
        for t in scene.torrents {
            if let node = positions[t.id] {
                let focus = hovered.map { h in h == t.id || h == SwarmLayout.centerKey || t.peers.contains { $0.key == h } } ?? true
                torrentNode(&ctx, t, at: node, opacity: focus ? 1 : 0.25)
            }
        }
        if showCenter { centerNode(&ctx, at: center) }
    }

    /// A connection: a faint base line, plus flowing dashes per direction (out = upload, in = download),
    /// side by side when data flows both ways.
    private func flow(_ ctx: inout GraphicsContext, key: String, from a: CGPoint, to b: CGPoint, up: Int, down: Int, opacity: Double) {
        var base = Path()
        base.move(to: a)
        base.addLine(to: b)
        ctx.stroke(base, with: .color(.secondary.opacity(0.18 * opacity)), lineWidth: 1)
        let length = max(1, hypot(b.x - a.x, b.y - a.y))
        let normal = CGPoint(x: -(b.y - a.y) / length, y: (b.x - a.x) / length)
        let both = up >= SwarmMapView.busyRate && down >= SwarmMapView.busyRate
        // A direction carrying only protocol chatter (under 1 KB/s) gets no flow.
        for (rate, color, outward) in [(up, Self.up, true), (down, Self.down, false)] where rate >= SwarmMapView.busyRate {
            let shift: CGFloat = both ? (outward ? 2.5 : -2.5) : 0
            let start = CGPoint(x: (outward ? a.x : b.x) + normal.x * shift, y: (outward ? a.y : b.y) + normal.y * shift)
            let end = CGPoint(x: (outward ? b.x : a.x) + normal.x * shift, y: (outward ? b.y : a.y) + normal.y * shift)
            var path = Path()
            path.move(to: start)
            path.addLine(to: end)
            // Eased rate and an accumulated dash phase per line: speed changes never make the dashes jump.
            let flowState = motion.flow(key + (outward ? ">" : "<"), rate: rate, animate: animate)
            let width = SwarmLayout.width(forRate: flowState.rate)
            let phase = -flowState.phase
            ctx.stroke(path, with: .color(color.opacity(0.85 * opacity)),
                       style: StrokeStyle(lineWidth: width, lineCap: .round, dash: [max(3, width * 1.6), 9 + width], dashPhase: phase))
        }
    }

    private func peerNode(_ ctx: inout GraphicsContext, _ p: SwarmScene.Peer, at point: CGPoint, center: CGPoint, labelled: Bool, opacity: Double) {
        let r = 3.5 + SwarmLayout.width(forRate: p.rate) * 0.8
        let rect = CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r)
        let share = p.rate > 0 ? Double(p.info.uploadRate) / Double(p.rate) : 0.5
        let fill = p.isIdle ? Color.gray.opacity(0.45) : (share > 0.66 ? Self.up : (share < 0.34 ? Self.down : Color.mint))
        ctx.fill(Path(ellipseIn: rect), with: .color(fill.opacity(opacity)))
        if p.isLocal {
            ctx.stroke(Path(ellipseIn: rect.insetBy(dx: -3, dy: -3)), with: .color(Self.lan.opacity(opacity)), lineWidth: 2)
        }
        guard labelled else { return }
        let speed = p.info.uploadRate >= p.info.downloadRate ? "↑ \(Fmt.speedAlways(p.info.uploadRate))" : "↓ \(Fmt.speedAlways(p.info.downloadRate))"
        let name = (p.isLocal ? "LAN · " : "") + (p.info.client.isEmpty ? p.info.ip : p.info.client)
        let text = Text("\(name)\n\(speed)").font(.system(size: 10)).foregroundColor(.secondary.opacity(opacity))
        let right = point.x >= center.x
        ctx.draw(text, at: CGPoint(x: point.x + (right ? r + 5 : -(r + 5)), y: point.y), anchor: right ? .leading : .trailing)
    }

    private func torrentNode(_ ctx: inout GraphicsContext, _ t: SwarmScene.Torrent, at point: CGPoint, opacity: Double) {
        let title = ctx.resolve(Text(t.title).font(.system(size: 11, weight: .semibold)))
        let detail = ctx.resolve(Text("↓ \(Fmt.speedAlways(t.status.downloadRate))  ↑ \(Fmt.speedAlways(t.status.uploadRate))")
            .font(.system(size: 10)).foregroundColor(.secondary))
        let titleSize = title.measure(in: CGSize(width: 180, height: 40))
        let detailSize = detail.measure(in: CGSize(width: 180, height: 20))
        let width = max(titleSize.width, detailSize.width) + 18
        let height = titleSize.height + detailSize.height + 10
        let rect = CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height)
        let shape = Path(roundedRect: rect, cornerRadius: 9)
        let tint = t.status.downloadRate > t.status.uploadRate ? Self.down : Self.up
        ctx.opacity = opacity
        #if os(macOS)
        let background = Color(nsColor: .windowBackgroundColor)
        #else
        let background = Color(uiColor: .systemBackground)
        #endif
        ctx.fill(shape, with: .color(background.opacity(0.95)))
        ctx.stroke(shape, with: .color(tint.opacity(0.7)), lineWidth: hovered == t.id ? 2.5 : 1.2)
        ctx.draw(title, in: CGRect(x: rect.minX + 9, y: rect.minY + 5, width: width - 18, height: titleSize.height))
        ctx.draw(detail, in: CGRect(x: rect.minX + 9, y: rect.minY + 5 + titleSize.height, width: width - 18, height: detailSize.height))
        ctx.opacity = 1
    }

    private func centerNode(_ ctx: inout GraphicsContext, at point: CGPoint) {
        let r: CGFloat = 34
        let rect = CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r)
        ctx.fill(Path(ellipseIn: rect), with: .linearGradient(Gradient(colors: [Self.down.opacity(0.9), Self.up.opacity(0.9)]),
                                                                startPoint: CGPoint(x: rect.minX, y: rect.minY),
                                                                endPoint: CGPoint(x: rect.maxX, y: rect.maxY)))
        ctx.stroke(Path(ellipseIn: rect.insetBy(dx: -4, dy: -4)), with: .color(.white.opacity(0.35)), lineWidth: 1)
        ctx.draw(Text(Image(systemName: "laptopcomputer")).font(.system(size: 20)).foregroundColor(.white), at: point)
        let label = Text("↓ \(Fmt.speedAlways(scene.totalDown))  ↑ \(Fmt.speedAlways(scene.totalUp))")
            .font(.system(size: 11, weight: .semibold)).foregroundColor(.primary)
        ctx.draw(label, at: CGPoint(x: point.x, y: point.y + r + 14))
    }
}
