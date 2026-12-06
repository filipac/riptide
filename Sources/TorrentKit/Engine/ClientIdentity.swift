import Foundation

/// What trackers and peers see: the HTTP User-Agent on tracker announces, the
/// client name in the BitTorrent extension handshake ("v"), and the peer-id prefix.
public struct ClientIdentity: Codable, Hashable, Sendable {
    public var presetID: String
    public var userAgent: String
    public var peerFingerprint: String

    public init(presetID: String, userAgent: String, peerFingerprint: String) {
        self.presetID = presetID
        self.userAgent = userAgent
        self.peerFingerprint = peerFingerprint
    }

    public struct Preset: Identifiable, Hashable, Sendable {
        public let id: String
        public let title: String
        public let identity: ClientIdentity
        /// True when the wire behaviour matches too (same engine: libtorrent).
        public let sameEngine: Bool
        public let note: String
    }

    public static let customID = "custom"
    public static let riptideID = "riptide"

    /// libtorrent's generate_fingerprint(): "-" + 2-char client code + 4 version chars + "-".
    public static func fingerprint(_ code: String, _ major: Int, _ minor: Int, _ revision: Int, _ tag: Int = 0) -> String {
        func ch(_ v: Int) -> Character {
            if (0..<10).contains(v) { return Character(UnicodeScalar(48 + v)!) }
            if v >= 10 && v < 36 { return Character(UnicodeScalar(65 + v - 10)!) }
            return "0"
        }
        return "-" + code.prefix(2) + String([ch(major), ch(minor), ch(revision), ch(tag)]) + "-"
    }

    public static func qBittorrent(_ major: Int, _ minor: Int, _ patch: Int) -> ClientIdentity {
        ClientIdentity(presetID: "qbittorrent-\(major).\(minor).\(patch)",
                       userAgent: "qBittorrent/\(major).\(minor).\(patch)",
                       peerFingerprint: fingerprint("qB", major, minor, patch, 0))
    }

    public static let riptide = ClientIdentity(presetID: riptideID, userAgent: "Riptide/0.1.0",
                                               peerFingerprint: fingerprint("RT", 0, 1, 0, 0))

    /// Latest stable qBittorrent (5.3.1, 24 Nov 2026), whose default build also uses libtorrent 2.1.
    public static let `default` = qBittorrent(5, 3, 1)

    public static let presets: [Preset] = {
        var list: [Preset] = []
        let qb: [(Int, Int, Int, String)] = [
            (5, 3, 1, "Latest stable. Same libtorrent 2.1 generation as Riptide."),
            (5, 2, 4, "Previous stable series."),
            (5, 1, 4, "Last 2025 release."),
            (4, 6, 7, "Last 4.x release; whitelisted almost everywhere."),
            (4, 5, 5, ""),
            (4, 3, 9, "Very old but still on many whitelists."),
        ]
        for (a, b, c, note) in qb {
            let identity = qBittorrent(a, b, c)
            list.append(Preset(id: identity.presetID, title: "qBittorrent \(a).\(b).\(c)", identity: identity,
                               sameEngine: true, note: note))
        }
        list.append(Preset(
            id: "transmission-4.0.6", title: "Transmission 4.0.6",
            identity: ClientIdentity(presetID: "transmission-4.0.6", userAgent: "Transmission/4.0.6",
                                     peerFingerprint: fingerprint("TR", 4, 0, 6, 0)),
            sameEngine: false,
            note: "Different engine: announce parameters and handshake differ from real Transmission."))
        list.append(Preset(id: riptideID, title: "Riptide (honest)", identity: riptide, sameEngine: true,
                           note: "Identify as this app."))
        return list
    }()

    public static func preset(id: String) -> Preset? { presets.first { $0.id == id } }

    /// Problems that would make libtorrent reject the identity or produce a malformed peer id.
    public var validationErrors: [String] {
        var errors: [String] = []
        if userAgent.trimmingCharacters(in: .whitespaces).isEmpty { errors.append("User agent is empty.") }
        if userAgent.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) { errors.append("User agent can't contain line breaks.") }
        let fpBytes = peerFingerprint.utf8.count
        if fpBytes == 0 { errors.append("Peer ID prefix is empty.") }
        if fpBytes > 20 { errors.append("Peer ID prefix must be at most 20 bytes.") }
        if !peerFingerprint.allSatisfy({ $0.isASCII }) { errors.append("Peer ID prefix must be ASCII.") }
        return errors
    }

    /// Example of a full peer id: the prefix followed by libtorrent's random bytes.
    public var samplePeerID: String {
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyz")
        let fill = max(0, 20 - peerFingerprint.utf8.count)
        return peerFingerprint + String((0..<fill).map { _ in alphabet.randomElement()! })
    }

    var libtorrentSettings: [String: String] {
        // An empty handshake_client_version makes libtorrent send the user agent in the
        // extension handshake, which is what real qBittorrent does.
        ["user_agent": userAgent, "peer_fingerprint": peerFingerprint, "handshake_client_version": ""]
    }
}
