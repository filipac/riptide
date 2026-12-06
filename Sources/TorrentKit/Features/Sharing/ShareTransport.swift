import Foundation
import Network

/// The wire side of "Send to": one framed `ShareMessage` per TCP connection, answered by a framed `ShareReply`
/// (see ShareMessage). Shared by the Mac and iPad apps.
public enum ShareTransport {
    public enum WireError: LocalizedError {
        case closed, timedOut
        public var errorDescription: String? {
            switch self {
            case .closed: "The connection closed early"
            case .timedOut: "The other device didn't answer"
            }
        }
    }

    /// Reads one length-prefixed frame (size-checked before the body is read).
    public static func readFrame(_ c: NWConnection, _ done: @escaping @Sendable (Result<Data, Error>) -> Void) {
        c.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, _, error in
            if let error { return done(.failure(error)) }
            guard let header, header.count == 4 else { return done(.failure(WireError.closed)) }
            let length: Int
            do { length = try ShareMessage.bodyLength(header: header) } catch { return done(.failure(error)) }
            c.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, error in
                if let error { return done(.failure(error)) }
                guard let body, body.count == length else { return done(.failure(WireError.closed)) }
                done(.success(body))
            }
        }
    }

    /// Sends `reply` and closes the connection.
    public static func reply(_ reply: ShareReply, on c: NWConnection) {
        let data = ShareMessage.frame((try? JSONEncoder().encode(reply)) ?? Data())
        c.send(content: data, completion: .contentProcessed { _ in c.cancel() })
    }

    /// Connects to `endpoint`, sends `message` and waits (up to 20 s) for the reply.
    public static func deliver(_ message: ShareMessage, to endpoint: NWEndpoint, queue: DispatchQueue) async -> Result<ShareReply, Error> {
        let frame: Data
        do { frame = try message.framed() } catch { return .failure(error) }
        return await withCheckedContinuation { continuation in
            let once = Once(continuation)
            let c = NWConnection(to: endpoint, using: .tcp)
            c.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    c.send(content: frame, completion: .contentProcessed { error in
                        if let error { c.cancel(); return once.finish(.failure(error)) }
                        readFrame(c) { result in
                            c.cancel()
                            once.finish(result.flatMap { body in Result { try JSONDecoder().decode(ShareReply.self, from: body) } })
                        }
                    })
                case .failed(let error), .waiting(let error):
                    c.cancel()
                    once.finish(.failure(error))
                default: break
                }
            }
            c.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 20) {
                c.cancel()
                once.finish(.failure(WireError.timedOut))
            }
        }
    }

    /// The remote address of a connection, without an interface scope ("fe80::1%en0" → "fe80::1").
    public static func host(of endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        let text: String = switch host {
        case .ipv4(let a): "\(a)"
        case .ipv6(let a): "\(a)"
        case .name(let n, _): n
        @unknown default: ""
        }
        return text.split(separator: "%").first.map(String.init)
    }

    /// A safe file name for a received .torrent.
    public static func fileName(_ name: String) -> String {
        let cleaned = name.map { "/:\\".contains($0) ? "-" : $0 }
        return String(String(cleaned).prefix(120))
    }

    /// Resumes a continuation once, whichever callback comes first.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result<ShareReply, Error>, Never>?
        init(_ c: CheckedContinuation<Result<ShareReply, Error>, Never>) { continuation = c }
        func finish(_ result: Result<ShareReply, Error>) {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume(returning: result)
        }
    }
}
