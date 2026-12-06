import Foundation
import Testing
@testable import TorrentKit

@Suite struct ShareMessageTests {
    @Test func roundTripsThroughAFrame() throws {
        let message = ShareMessage(from: "Mac mini", instance: "abc", peers: ["192.168.1.133:15927", "[2a02::1]:15927"],
                                   torrents: [.init(name: "a", torrent: Data([0, 1, 2, 255]))])
        let frame = try message.framed()
        let length = try ShareMessage.bodyLength(header: frame.prefix(4))
        #expect(length == frame.count - 4)
        #expect(try ShareMessage.decode(frame.dropFirst(4)) == message)
    }

    @Test func rejectsBadFrames() {
        #expect(throws: ShareMessage.FrameError.tooLarge(ShareMessage.maxBytes + 1)) {
            try ShareMessage.bodyLength(header: ShareMessage.frame(Data(count: 0)).prefix(0) + withUnsafeBytes(of: UInt32(ShareMessage.maxBytes + 1).bigEndian) { Data($0) })
        }
        #expect(throws: ShareMessage.FrameError.self) { try ShareMessage.bodyLength(header: Data([0, 0, 0, 0])) }
        #expect(throws: ShareMessage.FrameError.self) { try ShareMessage.bodyLength(header: Data([0, 1])) }
        #expect(throws: ShareMessage.FrameError.self) { try ShareMessage.decode(Data("{}".utf8)) }
        let empty = ShareMessage(from: "x", instance: "y", peers: [], torrents: [])
        #expect(throws: ShareMessage.FrameError.self) { try ShareMessage.decode(JSONEncoder().encode(empty)) }
    }

    @Test func carriesMagnetLinks() throws {
        let message = ShareMessage(from: "Mac", instance: "i", peers: [],
                                   torrents: [.init(name: "m", magnet: "magnet:?xt=urn:btih:abc"), .init(name: "t", torrent: Data([1]))])
        #expect(try ShareMessage.decode(message.framed().dropFirst(4)) == message)
        let bad = ShareMessage(from: "Mac", instance: "i", peers: [], torrents: [.init(name: "x", magnet: "https://example.com")])
        #expect(throws: ShareMessage.FrameError.self) { try ShareMessage.decode(JSONEncoder().encode(bad)) }
    }
}
