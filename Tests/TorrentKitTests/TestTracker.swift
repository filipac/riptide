import Foundation
import Network
@testable import TorrentKit

/// A tiny HTTP BitTorrent tracker on 127.0.0.1 that records every announce
/// (User-Agent header and peer_id) and hands out the peers it has seen.
final class TestTracker: @unchecked Sendable {
    struct Announce: Sendable {
        let userAgent: String
        let peerID: [UInt8]
        let port: Int
        let infoHash: [UInt8]
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test-tracker")
    private let lock = NSLock()
    private var _announces: [Announce] = []
    private var swarm: [[UInt8]: Set<Int>] = [:]
    private(set) var port: UInt16 = 0
    /// When set, every announce is rejected with this "failure reason" (like a private tracker would).
    var failureReason: String? {
        get { lock.withLock { _failureReason } }
        set { lock.withLock { _failureReason = newValue } }
    }
    private var _failureReason: String?

    var announces: [Announce] { lock.withLock { _announces } }
    var announceURL: String { "http://127.0.0.1:\(port)/announce" }

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 0)
        listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port?.rawValue ?? 0
    }

    deinit { listener.cancel() }

    private final class Reader: @unchecked Sendable {
        var buffer = Data()
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        read(conn, Reader())
    }

    private func read(_ conn: NWConnection, _ reader: Reader) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, error in
            if let data { reader.buffer.append(data) }
            if reader.buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                respond(conn, request: String(decoding: reader.buffer, as: UTF8.self))
            } else if !done && error == nil {
                read(conn, reader)
            } else {
                conn.cancel()
            }
        }
    }

    private func respond(_ conn: NWConnection, request: String) {
        let lines = request.components(separatedBy: "\r\n")
        let target = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let ua = lines.first { $0.lowercased().hasPrefix("user-agent:") }
            .map { String($0.dropFirst("user-agent:".count)).trimmingCharacters(in: .whitespaces) } ?? ""
        let query = target.split(separator: "?", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        var params: [String: [UInt8]] = [:]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            params[String(kv[0])] = Self.percentDecode(String(kv[1]))
        }
        let peerPort = Int(String(decoding: params["port"] ?? [], as: UTF8.self)) ?? 0
        let hash = params["info_hash"] ?? []
        var compact = Data()
        lock.withLock {
            _announces.append(Announce(userAgent: ua, peerID: params["peer_id"] ?? [], port: peerPort, infoHash: hash))
            for other in swarm[hash, default: []] where other != peerPort {
                compact.append(contentsOf: [127, 0, 0, 1, UInt8(other >> 8), UInt8(other & 0xff)])
            }
            if peerPort > 0 { swarm[hash, default: []].insert(peerPort) }
        }
        let body: Data
        if let reason = failureReason {
            body = Bencode.encode(.dict(["failure reason": .bytes(Data(reason.utf8))]))
        } else {
            body = Bencode.encode(.dict(["interval": .int(5), "min interval": .int(1), "peers": .bytes(compact)]))
        }
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
    }

    static func percentDecode(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        let bytes = Array(s.utf8)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%"), i + 2 < bytes.count,
               let v = UInt8(String(decoding: bytes[(i + 1)...(i + 2)], as: UTF8.self), radix: 16) {
                out.append(v)
                i += 3
            } else {
                out.append(bytes[i] == UInt8(ascii: "+") ? UInt8(ascii: " ") : bytes[i])
                i += 1
            }
        }
        return out
    }
}

/// Polls `condition` until it holds or the deadline passes.
func waitUntil(timeout: TimeInterval, interval: TimeInterval = 0.2, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: interval)
    }
    return condition()
}

func makeTempDir(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("riptide-tests-\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Settings for an isolated loopback session: no DHT/LSD/UPnP, a free port, no IPv6.
func loopbackSettings(identity: ClientIdentity = .default) -> [String: String] {
    var s = EngineSettings()
    s.peerPort = 0
    s.portMappingEnabled = false
    s.dhtEnabled = false
    s.lsdEnabled = false
    s.ipv6Mode = .disabled
    s.downloadQueueEnabled = false
    s.identity = identity
    var lt = s.libtorrentSettings(listenInterfaces: "127.0.0.1:0", openFileLimit: 1024)
    lt["listen_interfaces"] = "127.0.0.1:0"
    lt["allow_multiple_connections_per_ip"] = "true"
    return lt
}
