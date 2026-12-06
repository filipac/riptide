import CoreGraphics
import Foundation
import Testing
@testable import TorrentKit

@Suite struct SwarmLayoutTests {
    let size = CGSize(width: 1000, height: 700)

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
    private func torrent(_ id: String, slot: Int, peers: Int, capacity: Int = 14) -> SwarmLayout.Torrent {
        SwarmLayout.Torrent(id: id, slot: slot, peers: (0..<peers).map { .init(key: "\(id)|p\($0)", slot: $0) }, peerCapacity: capacity)
    }

    @Test func centerTorrentsAndPeersAreAllPlaced() throws {
        let torrents = (0..<5).map { torrent("t\($0)", slot: $0, peers: 8) }
        let pos = SwarmLayout.positions(for: torrents, ringCapacity: 8, in: size)
        #expect(pos.count == 1 + 5 + 40)
        let center = try #require(pos[SwarmLayout.centerKey])
        #expect(center == CGPoint(x: 500, y: 350))
        for t in torrents {
            let node = try #require(pos[t.id])
            for p in t.peers {
                let peer = try #require(pos[p.key])
                #expect(distance(peer, center) > distance(node, center), "peers sit outside their torrent")
                #expect(peer.x >= 0 && peer.x <= size.width && peer.y >= 0 && peer.y <= size.height)
            }
        }
    }

    @Test func positionsDependOnSlotsNotOnWhoElseIsThere() {
        // A peer's place doesn't move when other peers come or go (same slot, same capacity).
        let full = SwarmLayout.positions(for: [torrent("a", slot: 0, peers: 6), torrent("b", slot: 1, peers: 0)], ringCapacity: 4, in: size)
        let fewer = SwarmLayout.positions(for: [torrent("a", slot: 0, peers: 2), torrent("b", slot: 1, peers: 0)], ringCapacity: 4, in: size)
        #expect(full["a|p1"] == fewer["a|p1"])
        #expect(full["a"] == fewer["a"])
    }

    @Test func slotZeroSitsStraightOut() throws {
        let pos = SwarmLayout.positions(for: [torrent("a", slot: 0, peers: 3), torrent("b", slot: 1, peers: 0)], ringCapacity: 2, in: size)
        let center = try #require(pos[SwarmLayout.centerKey]), node = try #require(pos["a"]), first = try #require(pos["a|p0"])
        let angle = { (p: CGPoint) in atan2(Double(p.y - center.y), Double(p.x - center.x)) }
        #expect(abs(angle(node) - angle(first)) < 0.001)
    }

    @Test func focusModePutsTheTorrentInTheMiddle() throws {
        let t = torrent("a", slot: 0, peers: 6, capacity: 8)
        let pos = SwarmLayout.positions(for: [t], ringCapacity: 1, in: CGSize(width: 340, height: 400), torrentAtCenter: true)
        #expect(pos[SwarmLayout.centerKey] == nil)
        let node = try #require(pos["a"])
        #expect(node == CGPoint(x: 170, y: 200))
        for p in t.peers {
            let point = try #require(pos[p.key])
            #expect(point.x >= 0 && point.x <= 340 && point.y >= 0 && point.y <= 400, "\(p.key) at \(point)")
            #expect(hypot(point.x - node.x, point.y - node.y) > 60)
        }
    }

    @Test func widthsAndSpeedsGrowButStayBounded() {
        #expect(SwarmLayout.width(forRate: 0) == 1)
        #expect(SwarmLayout.width(forRate: 50_000) < SwarmLayout.width(forRate: 5_000_000))
        #expect(SwarmLayout.width(forRate: 10_000_000_000) <= 9)
        #expect(SwarmLayout.flowSpeed(forRate: 0) == 0)
        #expect(SwarmLayout.flowSpeed(forRate: 10_000_000_000) <= 160)
    }
}

@Suite struct SlotAllocatorTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 0)

    private func slots(_ r: (slots: [(key: String, slot: Int)], capacity: Int)) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: r.slots.map { ($0.key, $0.slot) })
    }

    @Test func membersKeepTheirSlotsWhateverTheirSpeed() {
        var a = SlotAllocator(tiers: [6, 10, 14])
        let first = slots(a.assign(group: "t", members: [("fast", 900), ("mid", 500), ("slow", 100)], now: t0))
        #expect(first == ["fast": 0, "mid": 1, "slow": 2])
        // Speeds flip: nobody moves.
        let later = slots(a.assign(group: "t", members: [("fast", 1), ("mid", 2), ("slow", 9_999)], now: t0 + 1))
        #expect(later == first)
    }

    @Test func newcomersTakeFreedSlotsAfterTheGracePeriod() {
        var a = SlotAllocator(tiers: [6], grace: 8)
        _ = a.assign(group: "t", members: [("a", 3), ("b", 2), ("c", 1)], now: t0)
        // b drops out briefly: its slot is held, the newcomer gets the next free one.
        let brief = slots(a.assign(group: "t", members: [("a", 3), ("c", 1), ("new", 5)], now: t0 + 2))
        #expect(brief == ["a": 0, "c": 2, "new": 3])
        // b is back within the grace period: same slot.
        #expect(slots(a.assign(group: "t", members: [("a", 3), ("b", 2), ("c", 1), ("new", 5)], now: t0 + 5))["b"] == 1)
        // Gone for longer than the grace period: its slot goes to the next newcomer.
        _ = a.assign(group: "t", members: [("a", 3), ("c", 1), ("new", 5)], now: t0 + 6)
        let after = slots(a.assign(group: "t", members: [("a", 3), ("c", 1), ("new", 5), ("late", 1)], now: t0 + 20))
        #expect(after["late"] == 1)
    }

    @Test func capacityGrowsInTiersAndNeverShrinks() {
        var a = SlotAllocator(tiers: [6, 10, 14], grace: 0)
        #expect(a.assign(group: "t", members: (0..<3).map { ("p\($0)", 1) }, now: t0).capacity == 6)
        #expect(a.assign(group: "t", members: (0..<8).map { ("p\($0)", 1) }, now: t0 + 1).capacity == 10)
        #expect(a.assign(group: "t", members: [("p0", 1)], now: t0 + 2).capacity == 10)
        // Full at the top tier: extra members wait for a free slot.
        let crowded = a.assign(group: "t", members: (0..<20).map { ("q\($0)", $0) }, now: t0 + 3)
        #expect(crowded.capacity == 14)
        #expect(crowded.slots.count == 14)
        #expect(Set(crowded.slots.map(\.key)).contains("q19"), "the fastest newcomers get the free slots")
    }
}
