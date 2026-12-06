import CoreGraphics
import Foundation

/// Positions for the Swarm Map: this Mac in the middle, active torrents on a ring around it, each torrent's
/// peers fanned out beyond it (fastest in the middle of the fan). Pure geometry, so it's stable between updates:
/// torrents keep their order (by id), peers their rank, and the view animates between successive layouts.
public enum SwarmLayout {
    public struct Torrent: Sendable, Equatable {
        public let id: String
        /// Peer keys, fastest first (already capped by the caller).
        public let peers: [String]
        public init(id: String, peers: [String]) { self.id = id; self.peers = peers }
    }

    public static let centerKey = "self"

    /// Node key → position. Torrent nodes use their id, peers their key. With `torrentAtCenter` (one torrent,
    /// as in the inspector) the torrent takes the middle and there's no node for this Mac.
    public static func positions(for torrents: [Torrent], in size: CGSize, torrentAtCenter: Bool = false) -> [String: CGPoint] {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        var out: [String: CGPoint] = torrentAtCenter ? [:] : [centerKey: center]
        guard !torrents.isEmpty else { return out }
        let radius = Double(max(40, min(size.width, size.height) / 2 - (torrentAtCenter ? 50 : 70)))
        let ordered = torrents.sorted { $0.id < $1.id }
        let n = ordered.count
        let single = n == 1
        // A lone torrent sits near (or at) the middle so its peers can surround it.
        let ring = single ? (torrentAtCenter ? 0 : radius * 0.18) : radius * 0.42
        let slice = 2 * Double.pi / Double(n)
        for (i, t) in ordered.enumerated() {
            let angle = -Double.pi / 2 + slice * Double(i)
            let node = point(center, ring, angle)
            out[t.id] = node
            let m = t.peers.count
            guard m > 0 else { continue }
            // Peers fan out around their own torrent, pointing away from the middle: the fastest straight out,
            // then alternating sides. A lone torrent gets the whole circle.
            let step = single ? 2 * Double.pi / Double(m) : (m > 1 ? min(slice * 0.85, Double.pi * 0.95) / Double(m - 1) : 0)
            let reach = single ? radius * (torrentAtCenter ? 0.85 : 0.68) : radius * 0.5
            for (rank, key) in t.peers.enumerated() {
                let side = rank == 0 ? 0.0 : (rank % 2 == 1 ? 1.0 : -1.0) * Double((rank + 1) / 2)
                // Two staggered rows so neighbouring labels don't collide.
                let distance = reach * (rank % 2 == 0 ? 1 : 0.78)
                out[key] = point(node, distance, angle + side * step)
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
