import Foundation
import Network

/// Minimal HTTP/1.1 server on Network.framework: keep-alive, pipelining (handled in order),
/// `Expect: 100-continue`, chunked request bodies, an idle timeout and a connection cap.
public final class WebAPIListener: @unchecked Sendable {
    public typealias Handler = @Sendable (WebAPIRequest) async -> WebAPIResponse
    public enum Bind: Sendable, Equatable { case loopback, allInterfaces }

    private let queue = DispatchQueue(label: "riptide.webapi")
    private let handler: Handler
    private let onFailure: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: Connection] = [:]
    public let maxConnections: Int
    public let idleTimeout: TimeInterval

    /// - onFailure: the listener died after it had started (reported once).
    public init(maxConnections: Int = 64, idleTimeout: TimeInterval = 60, onFailure: (@Sendable (String) -> Void)? = nil,
                handler: @escaping Handler) {
        self.maxConnections = maxConnections
        self.idleTimeout = idleTimeout
        self.onFailure = onFailure
        self.handler = handler
    }

    /// Starts listening and returns the bound port (useful with port 0).
    public func start(port: Int, bind: Bind) async throws -> Int {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: max(0, port))) ?? .any
        let l: NWListener
        switch bind {
        case .loopback:
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
            l = try NWListener(using: params)
        case .allInterfaces:
            l = try NWListener(using: params, on: nwPort)
        }
        lock.withLock { listener = l }
        let once = OnceFlag()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if once.claim() { cont.resume(returning: Int(l.port?.rawValue ?? 0)) }
                case .failed(let error), .waiting(let error):
                    if once.claim() {
                        l.cancel()
                        self?.lock.withLock { if self?.listener === l { self?.listener = nil } }
                        cont.resume(throwing: error)
                    } else {
                        self?.onFailure?(Self.describe(error, port: port))
                        l.cancel()
                    }
                case .cancelled:
                    if once.claim() { cont.resume(throwing: CancellationError()) }
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.start(queue: queue)
        }
    }

    /// Closes the listener and every connection; returns once the port is released.
    public func stop() async {
        let (l, open): (NWListener?, [Connection]) = lock.withLock {
            defer { listener = nil; connections = [:] }
            return (listener, Array(connections.values))
        }
        for c in open { queue.async { c.close() } }
        guard let l else { return }
        let once = OnceFlag()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            l.stateUpdateHandler = { state in
                if case .cancelled = state, once.claim() { cont.resume() }
            }
            l.cancel()
            queue.asyncAfter(deadline: .now() + 2) { if once.claim() { cont.resume() } }
        }
    }

    public var connectionCount: Int { lock.withLock { connections.count } }

    /// "Port 8080 is already in use" etc.
    public static func describe(_ error: Error, port: Int) -> String {
        if let nw = error as? NWError, case .posix(let code) = nw {
            switch code {
            case .EADDRINUSE: return "Port \(String(port)) is already in use."
            case .EACCES: return "Not allowed to listen on port \(String(port))."
            case .EADDRNOTAVAIL: return "The address isn't available on this Mac."
            default: return "Couldn't listen on port \(String(port)): \(code)"
            }
        }
        return "Couldn't listen on port \(String(port)): \(error.localizedDescription)"
    }

    private func accept(_ nw: NWConnection) {
        let peer = Self.peer(nw.endpoint)
        let c = Connection(nw, queue: queue, handler: handler, idleTimeout: idleTimeout,
                           clientAddress: peer.address, clientIsLoopback: peer.loopback) { [weak self] id in
            self?.lock.withLock { _ = self?.connections.removeValue(forKey: id) }
        }
        let accepted = lock.withLock {
            guard listener != nil, connections.count < maxConnections else { return false }
            connections[ObjectIdentifier(c)] = c
            return true
        }
        guard accepted else { nw.cancel(); return }
        c.start()
    }

    static func peer(_ endpoint: NWEndpoint) -> (address: String, loopback: Bool) {
        guard case .hostPort(let host, _) = endpoint else { return ("unknown", false) }
        switch host {
        case .ipv4(let a):
            return (strip("\(a)"), a.isLoopback)
        case .ipv6(let a):
            if a.isLoopback { return (strip("\(a)"), true) }
            if a.isIPv4Mapped, let v4 = a.asIPv4 { return (strip("\(v4)"), v4.isLoopback) }
            return (strip("\(a)"), false)
        case .name(let name, _):
            return (name, name == "localhost")
        @unknown default:
            return ("unknown", false)
        }
    }

    /// Drops the "%lo0" scope suffix.
    private static func strip(_ s: String) -> String { s.split(separator: "%").first.map(String.init) ?? s }

    /// One client connection. All state is touched on `queue` only.
    private final class Connection: @unchecked Sendable {
        private let nw: NWConnection
        private let queue: DispatchQueue
        private let handler: Handler
        private let idleTimeout: TimeInterval
        private let clientAddress: String
        private let clientIsLoopback: Bool
        private let onClose: @Sendable (ObjectIdentifier) -> Void
        private var buffer = Data()
        private var busy = false
        private var closed = false
        private var peerFinished = false
        private var sentContinue = false
        private var generation = 0

        init(_ nw: NWConnection, queue: DispatchQueue, handler: @escaping Handler, idleTimeout: TimeInterval,
             clientAddress: String, clientIsLoopback: Bool, onClose: @escaping @Sendable (ObjectIdentifier) -> Void) {
            self.nw = nw
            self.queue = queue
            self.handler = handler
            self.idleTimeout = idleTimeout
            self.clientAddress = clientAddress
            self.clientIsLoopback = clientIsLoopback
            self.onClose = onClose
        }

        func start() {
            nw.stateUpdateHandler = { [self] state in
                switch state {
                case .failed, .cancelled: close()
                default: break
                }
            }
            nw.start(queue: queue)
            touch()
            receive()
        }

        private func receive() {
            nw.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [self] data, _, isComplete, error in
                if let data, !data.isEmpty {
                    buffer.append(data)
                    touch()
                }
                if isComplete || error != nil { peerFinished = true }
                process()
            }
        }

        /// Takes the next request off the buffer, or reads more. One request is handled at a time.
        private func process() {
            guard !busy, !closed else { return }
            do {
                switch try WebAPIRequestParser.parse(&buffer, clientAddress: clientAddress, clientIsLoopback: clientIsLoopback) {
                case .request(let request):
                    busy = true
                    sentContinue = false
                    let keepAlive = request.keepAlive && !peerFinished
                    let headOnly = request.method == "HEAD"
                    let handler = handler
                    Task {
                        let response = await handler(request)
                        self.queue.async { self.send(response, keepAlive: keepAlive, headOnly: headOnly) }
                    }
                case .needMore(let expectsContinue):
                    if peerFinished { close(); return }
                    if expectsContinue && !sentContinue {
                        sentContinue = true
                        nw.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                    }
                    receive()
                }
            } catch {
                busy = true
                let status = (error as? WebAPIHTTPError)?.status ?? 400
                send(.text(WebAPIResponse.reason(status), status: status), keepAlive: false, headOnly: false)
            }
        }

        private func send(_ response: WebAPIResponse, keepAlive: Bool, headOnly: Bool) {
            guard !closed else { return }
            var data = response.serialized(keepAlive: keepAlive)
            if headOnly, let end = data.range(of: Data("\r\n\r\n".utf8)) { data = Data(data[..<end.upperBound]) }
            nw.send(content: data, completion: .contentProcessed { [self] error in
                busy = false
                touch()
                if error != nil || !keepAlive { close(); return }
                process()
            })
        }

        /// Restarts the idle timer.
        private func touch() {
            generation &+= 1
            let current = generation
            queue.asyncAfter(deadline: .now() + idleTimeout) { [weak self] in
                guard let self, !self.closed, !self.busy, self.generation == current else { return }
                self.close()
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            nw.cancel()
            onClose(ObjectIdentifier(self))
        }
    }
}
