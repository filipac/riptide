import CoreGraphics
import Foundation

/// Positions for the Swarm Map: this Mac in the middle, active torrents on a ring around it, each torrent's
/// peers fanned out beyond it. Everything is placed by *slot*, not by speed rank (`SlotAllocator` keeps a node in
/// its slot while it stays on the map), and the geometry is laid out for a slot capacity that only grows in steps,
/// so nodes stay put as speeds change and others come and go.
public enum SwarmLayout {
    public struct Peer: Sendable, Equatable {
        public let key: String
        public let slot: Int
        public init(key: String, slot: Int) { self.key = key; self.slot = slot }
    }

    public struct Torrent: Sendable, Equatable {
        public let id: String
        /// Position on the ring.
        public let slot: Int
        public let peers: [Peer]
        /// Slots the fan is laid out for (≥ every peer's slot + 1).
        public let peerCapacity: Int
        public init(id: String, slot: Int, peers: [Peer], peerCapacity: Int) {
            self.id = id; self.slot = slot; self.peers = peers; self.peerCapacity = max(1, peerCapacity)
        }
    }

    public static let centerKey = "self"

    /// Node key → position. Torrent nodes use their id, peers their key. `ringCapacity` 1 (one torrent) puts the
    /// torrent near the middle with its peers all around; with `torrentAtCenter` (the inspector's map) it takes
    /// the middle and there's no node for this Mac.
    public static func positions(for torrents: [Torrent], ringCapacity: Int, in size: CGSize,
                                 torrentAtCenter: Bool = false) -> [String: CGPoint] {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        var out: [String: CGPoint] = torrentAtCenter ? [:] : [centerKey: center]
        guard !torrents.isEmpty else { return out }
        let radius = Double(max(40, min(size.width, size.height) / 2 - (torrentAtCenter ? 50 : 70)))
        let ringSlots = max(1, ringCapacity)
        let single = ringSlots == 1
        let ring = single ? (torrentAtCenter ? 0 : radius * 0.18) : radius * 0.42
        let slice = 2 * Double.pi / Double(ringSlots)
        for t in torrents {
            let angle = -Double.pi / 2 + slice * Double(t.slot)
            let node = point(center, ring, angle)
            out[t.id] = node
            let m = t.peerCapacity
            // Fan around the torrent, pointing away from the middle: slot 0 straight out, then alternating sides.
            // A lone torrent gets the whole circle.
            let step = single ? 2 * Double.pi / Double(m) : (m > 1 ? min(slice * 0.85, Double.pi * 0.95) / Double(m - 1) : 0)
            let reach = single ? radius * (torrentAtCenter ? 0.85 : 0.68) : radius * 0.5
            for p in t.peers {
                let side = p.slot == 0 ? 0.0 : (p.slot % 2 == 1 ? 1.0 : -1.0) * Double((p.slot + 1) / 2)
                // Two staggered rows so neighbouring labels don't collide.
                let distance = reach * (p.slot % 2 == 0 ? 1 : 0.78)
                out[p.key] = point(node, distance, angle + side * step)
            }
        }
        return out
    }

    /// Line width for a rate (bytes/s): visible at a trickle, thick but bounded at line speed.
    public static func width(forRate rate: Int) -> CGFloat {
        guard rate > 0 else { return 1 }
        return CGFloat(min(9, 1.5 + 1.6 * log10(1 + Double(rate) / 20_000)))
    }

    /// Dash flow speed (points/s) for a rate: faster transfers flow faster, without getting frantic.
    public static func flowSpeed(forRate rate: Int) -> CGFloat {
        guard rate > 0 else { return 0 }
        return CGFloat(min(160, 18 + 30 * log10(1 + Double(rate) / 10_000)))
    }

    private static func point(_ c: CGPoint, _ r: Double, _ a: Double) -> CGPoint {
        CGPoint(x: c.x + CGFloat(r * cos(a)), y: c.y + CGFloat(r * sin(a)))
    }
}

/// Gives map nodes stable slots: a member keeps its slot while it's present (and for `grace` seconds after it
/// leaves, so a brief dip doesn't reshuffle anything); newcomers take the first free slot, faster ones first.
/// Each group's capacity grows through `tiers` when it runs out of room and never shrinks while the group exists.
public struct SlotAllocator: Sendable {
    struct Group: Sendable {
        var slots: [String: Int] = [:]
        var lastSeen: [String: Date] = [:]
        var capacity: Int
    }

    private var groups: [String: Group] = [:]
    private let tiers: [Int]
    private let grace: TimeInterval

    public init(tiers: [Int], grace: TimeInterval = 8) {
        self.tiers = tiers.isEmpty ? [1] : tiers.sorted()
        self.grace = grace
    }

    /// `members`: who wants a slot now, with a weight (speed) that only decides who gets free slots first.
    /// Returns the members that have a slot, by slot, and the group's capacity.
    public mutating func assign(group key: String, members: [(key: String, weight: Int)], now: Date) -> (slots: [(key: String, slot: Int)], capacity: Int) {
        var g = groups[key] ?? Group(capacity: tiers[0])
        let present = Set(members.map(\.key))
        for (member, _) in g.slots where !present.contains(member) {
            if now.timeIntervalSince(g.lastSeen[member] ?? now) > grace {
                g.slots[member] = nil
                g.lastSeen[member] = nil
            }
        }
        for member in present where g.slots[member] != nil { g.lastSeen[member] = now }
        let newcomers = members.filter { g.slots[$0.key] == nil }.sorted { $0.weight > $1.weight }
        let wanted = g.slots.count + newcomers.count
        if wanted > g.capacity { g.capacity = max(g.capacity, tiers.first { $0 >= wanted } ?? tiers.last!) }
        var used = Set(g.slots.values)
        for n in newcomers {
            guard let free = (0..<g.capacity).first(where: { !used.contains($0) }) else { break }
            g.slots[n.key] = free
            g.lastSeen[n.key] = now
            used.insert(free)
        }
        groups[key] = g
        let shown = members.compactMap { m in g.slots[m.key].map { (key: m.key, slot: $0) } }.sorted { $0.slot < $1.slot }
        return (shown, g.capacity)
    }

    /// Forgets groups that aren't on the map any more.
    public mutating func keep(only alive: Set<String>) {
        groups = groups.filter { alive.contains($0.key) }
    }
}
