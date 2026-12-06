import Foundation

/// What one Riptide sends another over the local network ("Send to ▸ Mac"): the .torrent files plus where the
/// sender can be reached as a peer, so the receiver connects straight to it (private torrents can't discover
/// local peers). One framed message per connection: a 4-byte big-endian length, then JSON. The receiver answers
/// with a framed `ShareReply`.
public struct ShareMessage: Codable, Equatable, Sendable {
    public struct Item: Codable, Equatable, Sendable {
        public var name: String
        /// The .torrent file (base64 in the JSON), or
        public var torrent: Data?
        /// a magnet link (e.g. one opened in the Add sheet and sent on instead of added).
        public var magnet: String?
        public init(name: String, torrent: Data) { self.name = name; self.torrent = torrent }
        public init(name: String, magnet: String) { self.name = name; self.magnet = magnet }
    }

    public static let currentVersion = 1
    /// Bonjour service type; also listed under NSBonjourServices in Info.plist.
    public static let serviceType = "_riptide._tcp"
    /// Upper bounds a receiver enforces before reading a body (a .torrent is usually well under 1 MB).
    public static let maxBytes = 64 << 20
    public static let maxTorrents = 500

    public var version = currentVersion
    /// The sender's computer name, shown on the receiver.
    public var from: String
    /// The sender's instance id (Bonjour TXT `id`), so a Mac doesn't list itself.
    public var instance: String
    /// Sender addresses as "ip:port" / "[ipv6]:port", best first.
    public var peers: [String]
    public var torrents: [Item]

    public init(from: String, instance: String, peers: [String], torrents: [Item]) {
        self.from = from
        self.instance = instance
        self.peers = peers
        self.torrents = torrents
    }

    public enum FrameError: Error, LocalizedError, Equatable {
        case tooLarge(Int), invalid(String)
        public var errorDescription: String? {
            switch self {
            case .tooLarge(let n): "Message too large (\(n) bytes)"
            case .invalid(let why): "Invalid message: \(why)"
            }
        }
    }

    public func framed() throws -> Data { try Self.frame(JSONEncoder().encode(self)) }

    public static func decode(_ body: Data) throws -> ShareMessage {
        let message: ShareMessage
        do { message = try JSONDecoder().decode(ShareMessage.self, from: body) } catch { throw FrameError.invalid("not a share message") }
        guard message.version == currentVersion else { throw FrameError.invalid("version \(message.version)") }
        guard !message.torrents.isEmpty, message.torrents.count <= maxTorrents else { throw FrameError.invalid("\(message.torrents.count) torrents") }
        guard message.torrents.allSatisfy({ $0.torrent != nil || $0.magnet?.hasPrefix("magnet:") == true }) else {
            throw FrameError.invalid("an item without a .torrent or magnet link")
        }
        return message
    }

    /// 4-byte big-endian length + body.
    public static func frame(_ body: Data) -> Data {
        var length = UInt32(body.count).bigEndian
        return Data(bytes: &length, count: 4) + body
    }

    /// The body length announced by a 4-byte header.
    public static func bodyLength(header: Data) throws -> Int {
        guard header.count == 4 else { throw FrameError.invalid("short header") }
        let n = header.reduce(0) { $0 << 8 | Int($1) }
        guard n > 0 else { throw FrameError.invalid("empty") }
        guard n <= maxBytes else { throw FrameError.tooLarge(n) }
        return n
    }
}

/// The receiver's answer.
public struct ShareReply: Codable, Equatable, Sendable {
    /// Torrents shown to the user for adding.
    public var received: Int
    public var error: String?
    public init(received: Int, error: String? = nil) { self.received = received; self.error = error }
}
