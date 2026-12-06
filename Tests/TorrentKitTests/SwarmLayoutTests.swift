import CoreGraphics
import Testing
@testable import TorrentKit

@Suite struct SwarmLayoutTests {
    let size = CGSize(width: 1000, height: 700)

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    @Test func centerTorrentsAndPeersAreAllPlaced() throws {
        let torrents = (0..<5).map { i in SwarmLayout.Torrent(id: "t\(i)", peers: (0..<8).map { "t\(i)|p\($0)" }) }
        let pos = SwarmLayout.positions(for: torrents, in: size)
        #expect(pos.count == 1 + 5 + 40)
        let center = try #require(pos[SwarmLayout.centerKey])
        #expect(center == CGPoint(x: 500, y: 350))
        for t in torrents {
            let node = try #require(pos[t.id])
            for p in t.peers {
                let peer = try #require(pos[p])
                #expect(distance(peer, center) > distance(node, center), "peers sit outside their torrent")
                #expect(peer.x >= 0 && peer.x <= size.width && peer.y >= 0 && peer.y <= size.height)
            }
        }
    }

    @Test func layoutIsStableRegardlessOfInputOrder() {
        let a = SwarmLayout.Torrent(id: "a", peers: ["a|1", "a|2"])
        let b = SwarmLayout.Torrent(id: "b", peers: ["b|1"])
        #expect(SwarmLayout.positions(for: [a, b], in: size) == SwarmLayout.positions(for: [b, a], in: size))
    }

    @Test func fastestPeerSitsStraightOut() throws {
        let t = SwarmLayout.Torrent(id: "a", peers: ["a|fast", "a|2", "a|3"])
        let other = SwarmLayout.Torrent(id: "b", peers: [])
        let pos = SwarmLayout.positions(for: [t, other], in: size)
        let center = try #require(pos[SwarmLayout.centerKey]), node = try #require(pos["a"]), fast = try #require(pos["a|fast"])
        let angle = { (p: CGPoint) in atan2(Double(p.y - center.y), Double(p.x - center.x)) }
        #expect(abs(angle(node) - angle(fast)) < 0.001)
    }

    @Test func widthsAndSpeedsGrowButStayBounded() {
        #expect(SwarmLayout.width(forRate: 0) == 1)
        #expect(SwarmLayout.width(forRate: 50_000) < SwarmLayout.width(forRate: 5_000_000))
        #expect(SwarmLayout.width(forRate: 10_000_000_000) <= 9)
        #expect(SwarmLayout.flowSpeed(forRate: 0) == 0)
        #expect(SwarmLayout.flowSpeed(forRate: 10_000_000_000) <= 160)
    }

    @Test func focusModePutsTheTorrentInTheMiddle() throws {
        let t = SwarmLayout.Torrent(id: "a", peers: (0..<6).map { "a|\($0)" })
        let pos = SwarmLayout.positions(for: [t], in: CGSize(width: 340, height: 400), torrentAtCenter: true)
        #expect(pos[SwarmLayout.centerKey] == nil)
        let node = try #require(pos["a"])
        #expect(node == CGPoint(x: 170, y: 200))
        for k in t.peers {
            let p = try #require(pos[k])
            #expect(p.x >= 0 && p.x <= 340 && p.y >= 0 && p.y <= 400, "\(k) at \(p)")
            #expect(hypot(p.x - node.x, p.y - node.y) > 60)
        }
    }
}
